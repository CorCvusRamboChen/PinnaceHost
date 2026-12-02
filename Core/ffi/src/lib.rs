//! The UniFFI face of `pinnace-core`, for the Swift and Kotlin apps: device identities, the host's `Listener`, a
//! client's `connect`, and `Connection`s that send and receive frames. Frame payloads cross as bytes; each app encodes
//! and decodes them itself, by the spec.

uniffi::setup_scaffolding!();

use std::future::poll_fn;
use std::net::{Ipv6Addr, SocketAddr};
use std::pin::pin;
use std::sync::{Arc, LazyLock, OnceLock};

use pinnace_core::tls::{self, AcceptedKeys};
use pinnace_core::transport::{self, Carrier, IceServer, Mapping, PathKind};
use pinnace_core::wire::{self, Channel};
use pinnace_core::identity;
use tokio::runtime::Runtime;
use tokio::sync::{Mutex, oneshot, watch};

/// Where the core's sockets, timers and tasks live. The apps poll this crate's futures on their own executors' threads,
/// which tokio knows nothing of, so `on_runtime` enters it around every poll.
static RUNTIME: LazyLock<Runtime> = LazyLock::new(|| {
    let mut builder = tokio::runtime::Builder::new_multi_thread();
    // The phone runs one stream, which two threads keep up with; one per core would be six, competing with decoding
    // and the interface for the performance cores.
    #[cfg(target_os = "ios")]
    builder.worker_threads(2);
    // The Mac's sessions are a few streams too; one thread per core would be as many as it has, for no more throughput.
    #[cfg(target_os = "macos")]
    builder.worker_threads(4);
    builder.enable_all().thread_name("pinnace-core").build().expect("a tokio runtime")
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

/// What a connection's packets travel over: an address without ICE, or ICE's selected pair by its candidate types.
#[uniffi::remote(Enum)]
pub enum PathKind {
    Direct,
    Lan,
    Punched,
    Relayed,
    Unknown,
}

/// A frame as `Connection` hands it over: inflated, and a video packet sent in parts already joined.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct Frame {
    pub channel: Channel,
    pub payload: Vec<u8>,
    /// For a video packet received, the microseconds from its first byte to its last: how long the path took to carry
    /// it, which with its size gives the path's capacity. Zero otherwise, and ignored by `send`.
    #[uniffi(default = 0)]
    pub took_us: u32,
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
    path_kind: PathKind,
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
            path_kind: connection.path_kind(),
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

    /// The path as it was when the connection was made.
    pub fn path_kind(&self) -> PathKind {
        self.path_kind
    }

    /// QUIC's current round-trip estimate in milliseconds; 0 on the stream carrier, which has none.
    pub fn rtt_ms(&self) -> u32 {
        self.sender.rtt().map_or(0, |rtt| u32::try_from(rtt.as_millis()).unwrap_or(u32::MAX))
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
            let received = tokio::select! {
                received = open.recv_timed() => received,
                _ = closed.wait_for(|closed| *closed) => Err(transport::Error::Closed),
            };
            if *self.closed.borrow() {
                *connection = None;
            }
            let (frame, took) = received?;
            Ok(Frame {
                channel: frame.channel,
                payload: frame.payload.into(),
                took_us: u32::try_from(took.as_micros()).unwrap_or(u32::MAX),
            })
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
            // Its ICE agent closes on the runtime, and the app's thread that calls this is not one.
            let _entered = RUNTIME.enter();
            *connection = None;
        }
    }
}

impl Drop for Connection {
    fn drop(&mut self) {
        let _entered = RUNTIME.enter();
        drop(self.connection.get_mut().take());
    }
}

/// A STUN or TURN server from an `iceServers` entry (section 11). Empty `username` and `credential` mean none.
#[uniffi::remote(Record)]
pub struct IceServer {
    pub url: String,
    pub username: String,
    pub credential: String,
}

/// How a side's NAT maps its sockets, from what the STUN servers saw (section 11). It goes in the signal beside the
/// candidates.
#[uniffi::remote(Enum)]
pub enum Mapping {
    Independent,
    Dependent,
    Unknown,
}

/// Where the ICE and TURN libraries' log records go, for the app to write them to its own log.
#[uniffi::export(with_foreign)]
pub trait LogSink: Send + Sync {
    fn record(&self, level: String, target: String, message: String);
}

static SINK: OnceLock<Arc<dyn LogSink>> = OnceLock::new();

struct Bridge;

impl log::Log for Bridge {
    /// ICE down to its pings, which say which pairs were checked and how each ended; TURN, STUN and the core's own
    /// records (the NAT and its punching) down to info, as TURN's debug records come for every relayed packet, one
    /// of them the whole packet in decimal.
    fn enabled(&self, metadata: &log::Metadata) -> bool {
        let target = metadata.target();
        if target.starts_with("webrtc_ice") {
            return true;
        }
        metadata.level() <= log::Level::Info
            && ["turn", "stun", "pinnace_core"].iter().any(|prefix| target.starts_with(prefix))
    }

    fn log(&self, record: &log::Record) {
        if !self.enabled(record.metadata()) {
            return;
        }
        if let Some(sink) = SINK.get() {
            sink.record(record.level().to_string(), record.target().to_owned(), record.args().to_string());
        }
    }

    fn flush(&self) {}
}

/// Sends the ICE and TURN libraries' log records to `sink`, from now on. Only the first call takes effect.
#[uniffi::export]
pub fn set_log_sink(sink: Arc<dyn LogSink>) {
    if SINK.set(sink).is_err() {
        return;
    }
    if log::set_logger(&Bridge).is_ok() {
        log::set_max_level(log::LevelFilter::Trace);
    }
}

/// The `ufrag` and `pwd` that identify one side's ICE agent (section 11).
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct IceCredentials {
    pub ufrag: String,
    pub pwd: String,
}

/// How an answered attempt ends: `wait` gives the selected pair once the client's connection is handed on, or the error
/// that ended the attempt.
#[derive(uniffi::Object)]
pub struct AnswerOutcome {
    outcome: Mutex<Option<oneshot::Receiver<Result<String, transport::Error>>>>,
}

#[uniffi::export]
impl AnswerOutcome {
    /// Waits for the attempt to finish: the selected pair as `type address:port to type address:port`, or the error.
    /// Call once.
    pub async fn wait(&self) -> Result<String, PinnaceError> {
        on_runtime(async {
            let outcome = self
                .outcome
                .lock()
                .await
                .take()
                .ok_or_else(|| PinnaceError::Network("the answer was already awaited".into()))?;
            let pair = outcome.await.map_err(|_| PinnaceError::Closed)??;
            Ok(pair)
        })
        .await
    }
}

/// One side's ICE agent for one attempt: gather, exchange candidates and credentials, then `dial` or hand it to a
/// `Listener`'s `answer`. Either takes the agent; any call after that fails.
#[derive(uniffi::Object)]
pub struct IceAgent {
    agent: Mutex<Option<transport::IceAgent>>,
}

fn used_agent() -> PinnaceError {
    PinnaceError::Network("the ICE agent was already used".into())
}

#[uniffi::export]
impl IceAgent {
    /// Starts gathering host and relay candidates, and maps the NAT with the STUN servers in `servers`.
    #[uniffi::constructor]
    pub async fn gather(servers: Vec<IceServer>) -> Result<Arc<Self>, PinnaceError> {
        let agent = on_runtime(transport::IceAgent::gather(&servers, false)).await?;
        Ok(Arc::new(IceAgent { agent: Mutex::new(Some(agent)) }))
    }

    /// The candidates gathered, in section 11's SDP form, once gathering finishes or its timeout passes.
    pub async fn candidates(&self) -> Result<Vec<String>, PinnaceError> {
        on_runtime(async {
            let mut agent = self.agent.lock().await;
            Ok(agent.as_mut().ok_or_else(used_agent)?.candidates().await)
        })
        .await
    }

    pub async fn credentials(&self) -> Result<IceCredentials, PinnaceError> {
        on_runtime(async {
            let agent = self.agent.lock().await;
            let (ufrag, pwd) = agent.as_ref().ok_or_else(used_agent)?.credentials().await;
            Ok(IceCredentials { ufrag, pwd })
        })
        .await
    }

    /// This side's NAT mapping, for the signal.
    pub async fn mapping(&self) -> Result<Mapping, PinnaceError> {
        let agent = self.agent.lock().await;
        Ok(agent.as_ref().ok_or_else(used_agent)?.mapping())
    }

    /// Adds the other side's candidates, as `candidates` returned them, and its mapping, as `mapping` did.
    pub async fn add_remote(&self, candidates: Vec<String>, mapping: Mapping) -> Result<(), PinnaceError> {
        on_runtime(async {
            let agent = self.agent.lock().await;
            Ok(agent.as_ref().ok_or_else(used_agent)?.add_remote(&candidates, mapping).await?)
        })
        .await
    }

    /// The phone's side: checks until a path is selected, then runs QUIC over it to the host whose key is `host_key`.
    pub async fn dial(
        &self,
        identity: Arc<Identity>,
        remote_ufrag: String,
        remote_pwd: String,
        host_key: String,
    ) -> Result<Arc<Connection>, PinnaceError> {
        let config = Arc::new(
            tls::client_config(&identity.0, AcceptedKeys::only([host_key]))
                .map_err(|error| PinnaceError::Identity(error.to_string()))?,
        );
        on_runtime(async {
            let agent = self.agent.lock().await.take().ok_or_else(used_agent)?;
            Ok(Connection::new(agent.dial(remote_ufrag, remote_pwd, config).await?))
        })
        .await
    }
}

impl Drop for IceAgent {
    fn drop(&mut self) {
        // The agent closes its checks on the runtime it runs on, and the app's thread that lets go of it is not one.
        let _entered = RUNTIME.enter();
        drop(self.agent.get_mut().take());
    }
}

/// A host's port: TCP and UDP, every address, both handed to the same admission.
#[derive(uniffi::Object)]
pub struct Listener {
    port: u16,
    answerer: transport::Answerer,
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
            answerer: listener.answerer(),
            listener: Mutex::new(Some(listener)),
            closed: watch::Sender::new(false),
        }))
    }

    pub fn port(&self) -> u16 {
        self.port
    }

    /// The host's side of ICE: checks the path with the client that sent `remote_ufrag` and `remote_pwd`, then the
    /// client comes out of `accept` past the same admission as any other. The attempt runs in the background; `wait`
    /// on the outcome says how it ended.
    pub async fn answer(
        &self,
        agent: Arc<IceAgent>,
        remote_ufrag: String,
        remote_pwd: String,
    ) -> Result<Arc<AnswerOutcome>, PinnaceError> {
        on_runtime(async {
            let agent = agent.agent.lock().await.take().ok_or_else(used_agent)?;
            let outcome = self.answerer.answer(agent, remote_ufrag, remote_pwd);
            Ok(Arc::new(AnswerOutcome { outcome: Mutex::new(Some(outcome)) }))
        })
        .await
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

/// Connects to `host_key` over the ICE path cached from an earlier connection, evicting it if it no longer answers.
#[uniffi::export]
pub async fn connect_cached(identity: Arc<Identity>, host_key: String) -> Result<Arc<Connection>, PinnaceError> {
    let config = Arc::new(
        tls::client_config(&identity.0, AcceptedKeys::only([host_key.as_str()]))
            .map_err(|error| PinnaceError::Identity(error.to_string()))?,
    );
    on_runtime(async move {
        transport::connect_cached(&host_key, config)
            .await
            .map(Connection::new)
            .map_err(|error| match error {
                transport::Error::Closed => PinnaceError::Network("没有可连接的地址".into()),
                other => other.into(),
            })
    })
    .await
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
