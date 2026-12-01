//! The UniFFI face of `pinnace-core`, for the Swift and Kotlin apps: device identities, the host's `Listener`, a
//! client's `connect`, and `Connection`s that send and receive frames. Frame payloads cross as bytes; each app encodes
//! and decodes them itself, by the spec.

uniffi::setup_scaffolding!();

use std::future::poll_fn;
use std::net::{Ipv6Addr, SocketAddr};
use std::pin::pin;
use std::sync::{Arc, LazyLock};

use pinnace_core::tls::{self, AcceptedKeys};
use pinnace_core::transport::{self, Carrier};
use pinnace_core::wire::{self, Channel};
use pinnace_core::identity;
use tokio::runtime::Runtime;
use tokio::sync::{Mutex, watch};

/// Where the core's sockets, timers and tasks live. The apps poll this crate's futures on their own executors' threads,
/// which tokio knows nothing of, so `on_runtime` enters it around every poll.
static RUNTIME: LazyLock<Runtime> = LazyLock::new(|| {
    tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .thread_name("pinnace-core")
        .build()
        .expect("a tokio runtime")
});

async fn on_runtime<F: Future>(future: F) -> F::Output {
    let mut future = pin!(future);
    poll_fn(|context| {
        let _entered = RUNTIME.enter();
        future.as_mut().poll(context)
    })
    .await
}

#[derive(Debug, thiserror::Error, uniffi::Error)]
#[uniffi(flat_error)]
pub enum PinnaceError {
    /// The peer broke the protocol.
    #[error("{0}")]
    Protocol(String),
    /// Nothing came from the peer for longer than its phase allows.
    #[error("{0}")]
    Dead(String),
    /// The connection or listener is closed, by either end.
    #[error("closed")]
    Closed,
    /// The way to the peer: resolving, sockets, TLS, QUIC.
    #[error("{0}")]
    Network(String),
    /// A device key or certificate that can't be used.
    #[error("{0}")]
    Identity(String),
}

impl From<transport::Error> for PinnaceError {
    fn from(error: transport::Error) -> Self {
        match &error {
            transport::Error::Closed => PinnaceError::Closed,
            transport::Error::Dead(_) => PinnaceError::Dead(error.to_string()),
            _ if error.is_protocol_error() => PinnaceError::Protocol(error.to_string()),
            _ => PinnaceError::Network(error.to_string()),
        }
    }
}

impl From<identity::Error> for PinnaceError {
    fn from(error: identity::Error) -> Self {
        PinnaceError::Identity(error.to_string())
    }
}

#[uniffi::remote(Enum)]
pub enum Channel {
    Control,
    Video,
    Audio,
    Input,
    Blob,
    Ping,
    Pong,
    Report,
    VideoPart,
    Bottle,
}

#[uniffi::remote(Enum)]
pub enum Carrier {
    Stream,
    Quic,
}

/// A frame as `Connection` hands it over: inflated, and a video packet sent in parts already joined.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct Frame {
    pub channel: Channel,
    pub payload: Vec<u8>,
}

impl From<wire::Frame> for Frame {
    fn from(frame: wire::Frame) -> Self {
        Frame { channel: frame.channel, payload: frame.payload.into() }
    }
}

/// This device's key pair and certificate. The app keeps `certificate` and `private_key` and gives them back to
/// `from_der` on the next launch.
#[derive(uniffi::Object)]
pub struct Identity(identity::Identity);

#[uniffi::export]
impl Identity {
    #[uniffi::constructor]
    pub fn generate() -> Result<Arc<Self>, PinnaceError> {
        Ok(Arc::new(Identity(identity::Identity::generate()?)))
    }

    /// The certificate and the PKCS #8 private key, both DER.
    #[uniffi::constructor]
    pub fn from_der(certificate: Vec<u8>, private_key: Vec<u8>) -> Result<Arc<Self>, PinnaceError> {
        Ok(Arc::new(Identity(identity::Identity::from_der(certificate, private_key)?)))
    }

    /// The key other devices know this one by (section 1).
    pub fn key(&self) -> String {
        self.0.key().to_string()
    }

    pub fn certificate(&self) -> Vec<u8> {
        self.0.certificate().to_vec()
    }

    pub fn private_key(&self) -> Vec<u8> {
        self.0.private_key_der().to_vec()
    }
}

/// One session with a peer. One task may wait in `recv` while others `send`. `close`, or letting go of it, ends it.
#[derive(uniffi::Object)]
pub struct Connection {
    carrier: Carrier,
    peer_key: String,
    peer_ip: String,
    sender: transport::Sender,
    connection: Mutex<Option<transport::Connection>>,
    closed: watch::Sender<bool>,
}

impl Connection {
    fn new(connection: transport::Connection) -> Arc<Self> {
        Arc::new(Connection {
            carrier: connection.carrier(),
            peer_key: connection.peer_key().to_string(),
            peer_ip: connection.address().ip().to_string(),
            sender: connection.sender(),
            connection: Mutex::new(Some(connection)),
            closed: watch::Sender::new(false),
        })
    }
}

#[uniffi::export]
impl Connection {
    pub fn carrier(&self) -> Carrier {
        self.carrier
    }

    /// The key the peer's certificate holds. A host decides admission by it.
    pub fn peer_key(&self) -> String {
        self.peer_key.clone()
    }

    /// The address the peer's packets came from, without a port. A host counts unadmitted clients by it.
    pub fn peer_ip(&self) -> String {
        self.peer_ip.clone()
    }

    /// Sends `frame` the way its channel goes on this carrier.
    pub async fn send(&self, frame: Frame) -> Result<(), PinnaceError> {
        let frame = wire::Frame::new(frame.channel, frame.payload).map_err(transport::Error::from)?;
        on_runtime(self.sender.send(frame)).await?;
        Ok(())
    }

    /// The next frame from the peer. Pings are answered and not returned. After an error the connection is done.
    pub async fn recv(&self) -> Result<Frame, PinnaceError> {
        on_runtime(async {
            let mut closed = self.closed.subscribe();
            let mut connection = self.connection.lock().await;
            let Some(open) = connection.as_mut() else { return Err(PinnaceError::Closed) };
            let frame = tokio::select! {
                frame = open.recv() => frame,
                _ = closed.wait_for(|closed| *closed) => Err(transport::Error::Closed),
            };
            if *self.closed.borrow() {
                *connection = None;
            }
            Ok(frame?.into())
        })
        .await
    }

    /// A host calls this as it lets the client in, before it sends `hello`.
    pub fn admit(&self) {
        self.sender.admit();
    }

    /// Either end calls this as the `session` phase begins, with `sessionReady`.
    pub fn enter_session(&self) {
        self.sender.enter_session();
    }

    /// The bytes of video handed to `send` that haven't gone out yet. An encoder skips pictures while this is large.
    pub fn video_backlog(&self) -> u64 {
        self.sender.video_backlog() as u64
    }

    /// Ends the connection. A `recv` waiting returns `Closed`.
    pub fn close(&self) {
        self.closed.send_replace(true);
        if let Ok(mut connection) = self.connection.try_lock() {
            *connection = None;
        }
    }
}

/// A host's port: TCP and UDP, every address, both handed to the same admission.
#[derive(uniffi::Object)]
pub struct Listener {
    port: u16,
    listener: Mutex<Option<transport::Listener>>,
    closed: watch::Sender<bool>,
}

#[uniffi::export]
impl Listener {
    /// Listens on `port`, or on one the system picks if it is 0, as `identity`. Every client key gets through the
    /// handshake; the host decides on it after (section 6).
    #[uniffi::constructor]
    pub async fn bind(identity: Arc<Identity>, port: u16) -> Result<Arc<Self>, PinnaceError> {
        let config = tls::server_config(&identity.0, AcceptedKeys::Any)
            .map_err(|error| PinnaceError::Identity(error.to_string()))?;
        let address = SocketAddr::from((Ipv6Addr::UNSPECIFIED, port));
        let listener = on_runtime(transport::Listener::bind(address, Arc::new(config))).await?;
        Ok(Arc::new(Listener {
            port: listener.local_addr().port(),
            listener: Mutex::new(Some(listener)),
            closed: watch::Sender::new(false),
        }))
    }

    pub fn port(&self) -> u16 {
        self.port
    }

    /// The next client past TLS and the preamble, by either carrier. `Closed` once the listener is.
    pub async fn accept(&self) -> Result<Arc<Connection>, PinnaceError> {
        on_runtime(async {
            let mut closed = self.closed.subscribe();
            let mut listener = self.listener.lock().await;
            let Some(open) = listener.as_mut() else { return Err(PinnaceError::Closed) };
            let connection = tokio::select! {
                connection = open.accept() => connection,
                _ = closed.wait_for(|closed| *closed) => None,
            };
            if *self.closed.borrow() {
                *listener = None;
            }
            connection.map(Connection::new).ok_or(PinnaceError::Closed)
        })
        .await
    }

    /// Stops listening. An `accept` waiting returns `Closed`; connections already accepted go on.
    pub fn close(&self) {
        self.closed.send_replace(true);
        if let Ok(mut listener) = self.listener.try_lock() {
            *listener = None;
        }
    }
}

/// Connects to the host at `host` (a name or an address) and `port` by both carriers, keeping the first that finishes
/// its handshake, QUIC if both do. Only a host whose key is `host_key` gets through; any does when it is nil, as while
/// pairing. A name with several addresses is tried an address at a time.
#[uniffi::export]
pub async fn connect(
    identity: Arc<Identity>,
    host: String,
    port: u16,
    host_key: Option<String>,
) -> Result<Arc<Connection>, PinnaceError> {
    let accepted = host_key.map_or(AcceptedKeys::Any, |key| AcceptedKeys::only([key]));
    let config = Arc::new(
        tls::client_config(&identity.0, accepted).map_err(|error| PinnaceError::Identity(error.to_string()))?,
    );
    on_runtime(async {
        let addresses = tokio::net::lookup_host((host.as_str(), port))
            .await
            .map_err(|error| PinnaceError::Network(format!("{host}: {error}")))?;
        let mut failure = PinnaceError::Network(format!("{host} has no address"));
        for address in addresses {
            match transport::connect(address, config.clone()).await {
                Ok(connection) => return Ok(Connection::new(connection)),
                Err(error) => failure = error.into(),
            }
        }
        Err(failure)
    })
    .await
}
