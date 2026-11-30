//! Section 2: the carriers. Either carrier gives the same `Connection`: send frames by channel, receive frames. The
//! connection answers pings itself, sends one after 15 idle seconds, and reports the peer dead after 45 seconds
//! without a frame.

mod quic;
mod stream;

use std::io;
use std::net::SocketAddr;
use std::pin::pin;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio::sync::mpsc;
use tokio::task::JoinHandle;

use crate::wire::{self, BOTTLE, Channel, DEAD_AFTER, Frame, FrameDecoder, PING_AFTER, PREAMBLE};

pub use quic::connect_quic;
pub use stream::{accept_stream, connect_stream, connect_tcp};

pub const PORT: u16 = 5988;
/// How long a client waits for QUIC before it settles for the stream carrier.
pub const QUIC_HEAD_START: Duration = Duration::from_millis(300);
const QUEUE: usize = 64;
const READ_CHUNK: usize = 16 * 1024;

#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error(transparent)]
    Io(#[from] io::Error),
    #[error(transparent)]
    Wire(#[from] wire::Error),
    #[error(transparent)]
    Tls(#[from] rustls::Error),
    #[error(transparent)]
    QuicConnect(#[from] quinn::ConnectError),
    #[error(transparent)]
    QuicConnection(#[from] quinn::ConnectionError),
    #[error(transparent)]
    QuicWrite(#[from] quinn::WriteError),
    #[error(transparent)]
    QuicDatagram(#[from] quinn::SendDatagramError),
    #[error("QUIC configuration: {0}")]
    QuicConfig(String),
    #[error("a {0}-byte datagram is over the limit")]
    DatagramTooLarge(usize),
    #[error("a video stream carried a {0:?} frame")]
    UnexpectedChannel(Channel),
    #[error("no frame from the peer for {} seconds", DEAD_AFTER.as_secs())]
    Dead,
    #[error("the connection is closed")]
    Closed,
    #[error("neither carrier connected; quic: {quic}; stream: {stream}")]
    Unreachable { quic: Box<Error>, stream: Box<Error> },
}

impl Error {
    /// Whether the peer broke the protocol, as opposed to the path or the connection going away.
    pub fn is_protocol_error(&self) -> bool {
        matches!(self, Error::Wire(_) | Error::UnexpectedChannel(_))
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Carrier {
    Stream,
    Quic,
}

/// One session with a peer, over either carrier. Dropping it closes the connection.
pub struct Connection {
    carrier: Carrier,
    peer_key: String,
    sender: Sender,
    frames: mpsc::Receiver<Result<Frame, Error>>,
    received: Arc<Stamp>,
    _tasks: Tasks,
}

impl Connection {
    pub fn carrier(&self) -> Carrier {
        self.carrier
    }

    /// The key the peer's certificate holds (section 1). A host decides admission by it.
    pub fn peer_key(&self) -> &str {
        &self.peer_key
    }

    /// A handle other tasks can send with while this one receives.
    pub fn sender(&self) -> Sender {
        self.sender.clone()
    }

    pub async fn send(&self, frame: Frame) -> Result<(), Error> {
        self.sender.send(frame).await
    }

    /// The next frame from the peer, whichever stream or datagram it came by. Pings are answered and not returned;
    /// pongs are. After an error the connection is done.
    pub async fn recv(&mut self) -> Result<Frame, Error> {
        loop {
            let deadline = self.received.last() + DEAD_AFTER;
            tokio::select! {
                frame = self.frames.recv() => return frame.unwrap_or(Err(Error::Closed)),
                () = tokio::time::sleep_until(deadline.into()) => {
                    if self.received.last().elapsed() >= DEAD_AFTER {
                        return Err(Error::Dead);
                    }
                }
            }
        }
    }
}

#[derive(Clone)]
pub struct Sender {
    inner: Arc<SenderInner>,
}

struct SenderInner {
    route: Route,
    sent: Arc<Stamp>,
}

enum Route {
    Stream(stream::Queues),
    Quic(quic::Route),
}

impl Sender {
    fn new(route: Route) -> Self {
        Sender { inner: Arc::new(SenderInner { route, sent: Stamp::new() }) }
    }

    /// Sends `frame` the way its channel goes on this carrier. On QUIC, video takes a stream of its own, audio a
    /// datagram, and a pointer event that holds the buttons of the one before it a datagram.
    pub async fn send(&self, frame: Frame) -> Result<(), Error> {
        self.inner.sent.touch();
        match &self.inner.route {
            Route::Stream(queues) => queues.send(frame).await,
            Route::Quic(route) => route.send(frame).await,
        }
    }
}

/// When something last happened, readable from any task.
struct Stamp {
    base: Instant,
    millis: AtomicU64,
}

impl Stamp {
    fn new() -> Arc<Self> {
        Arc::new(Stamp { base: Instant::now(), millis: AtomicU64::new(0) })
    }

    fn touch(&self) {
        self.millis.store(self.base.elapsed().as_millis() as u64, Ordering::Relaxed);
    }

    fn last(&self) -> Instant {
        self.base + Duration::from_millis(self.millis.load(Ordering::Relaxed))
    }
}

/// The tasks behind a connection or listener, stopped when it is dropped.
struct Tasks {
    handles: Vec<JoinHandle<()>>,
    quic: Option<(quinn::Connection, quinn::Endpoint)>,
}

impl Drop for Tasks {
    fn drop(&mut self) {
        for handle in &self.handles {
            handle.abort();
        }
        if let Some((connection, _)) = &self.quic {
            connection.close(quinn::VarInt::from_u32(0), b"");
        }
    }
}

fn connection(
    carrier: Carrier,
    peer_key: String,
    sender: Sender,
    frames: mpsc::Receiver<Result<Frame, Error>>,
    received: Arc<Stamp>,
    mut tasks: Tasks,
) -> Connection {
    tasks.handles.push(tokio::spawn(keepalive(sender.clone())));
    Connection { carrier, peer_key, sender, frames, received, _tasks: tasks }
}

async fn keepalive(sender: Sender) {
    let mut count = 0u64;
    loop {
        tokio::time::sleep_until((sender.inner.sent.last() + PING_AFTER).into()).await;
        if sender.inner.sent.last().elapsed() < PING_AFTER {
            continue;
        }
        count += 1;
        if sender.send(Frame::ping(count.to_be_bytes())).await.is_err() {
            return;
        }
    }
}

/// Reads frames off a control stream until it fails, answering pings. Returns why it stopped.
async fn read_frames<R: AsyncRead + Unpin>(
    mut reader: R,
    sender: &Sender,
    frames: &mpsc::Sender<Result<Frame, Error>>,
    received: &Stamp,
) -> Error {
    let mut decoder = FrameDecoder::default();
    let mut chunk = vec![0u8; READ_CHUNK];
    loop {
        let count = match reader.read(&mut chunk).await {
            Ok(0) => return Error::Closed,
            Ok(count) => count,
            Err(error) => return Error::Io(error),
        };
        decoder.push(&chunk[..count]);
        loop {
            let frame = match decoder.next_frame() {
                Ok(Some(frame)) => frame,
                Ok(None) => break,
                Err(error) => return Error::Wire(error),
            };
            received.touch();
            if frame.channel == Channel::Ping {
                if let Err(error) = sender.send(Frame::pong(&frame)).await {
                    return error;
                }
                continue;
            }
            if frames.send(Ok(frame)).await.is_err() {
                return Error::Closed;
            }
        }
    }
}

/// The client's side of section 3: it speaks first.
async fn client_preamble<R, W>(reader: &mut R, writer: &mut W) -> Result<(), Error>
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    writer.write_all(&PREAMBLE).await?;
    writer.flush().await?;
    let mut peer = [0u8; 4];
    reader.read_exact(&mut peer).await?;
    wire::check_preamble(peer)?;
    Ok(())
}

/// The host's side of section 3, the same for both carriers: a client of another version gets the host's preamble
/// so it can tell its user which end needs updating, then the connection closes. A client of this version gets the
/// preamble and the host's bottle.
async fn host_preamble<R, W>(reader: &mut R, writer: &mut W) -> Result<(), Error>
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    let mut peer = [0u8; 4];
    reader.read_exact(&mut peer).await?;
    let checked = wire::check_preamble(peer);
    if let Err(wire::Error::UnsupportedVersion(_)) = checked {
        writer.write_all(&PREAMBLE).await?;
        writer.shutdown().await?;
    }
    checked?;
    writer.write_all(&PREAMBLE).await?;
    writer.write_all(&Frame::bottle(BOTTLE)?.encode()).await?;
    writer.flush().await?;
    Ok(())
}

/// Connects to a host by both carriers at once, on the same address and port: QUIC gets `QUIC_HEAD_START`, then the
/// first carrier whose TLS handshake finished is kept, QUIC if both have.
pub async fn connect(address: SocketAddr, config: Arc<rustls::ClientConfig>) -> Result<Connection, Error> {
    let mut quic = pin!(quic::handshake(address, config.clone()));
    let mut stream = pin!(stream::tcp_handshake(address, config));
    let mut head_start = pin!(tokio::time::sleep(QUIC_HEAD_START));
    let mut head_started = false;
    let mut quic_result = None;
    let mut stream_result = None;
    loop {
        tokio::select! {
            biased;
            result = &mut quic, if quic_result.is_none() => quic_result = Some(result),
            result = &mut stream, if stream_result.is_none() => stream_result = Some(result),
            () = &mut head_start, if !head_started => head_started = true,
        }
        match (quic_result.take(), stream_result.take()) {
            (Some(Ok(handshake)), _) => return handshake.finish().await,
            (failed_quic, Some(Ok(handshake))) if head_started || failed_quic.is_some() => {
                return handshake.finish().await;
            }
            (Some(Err(quic)), Some(Err(stream))) => {
                return Err(Error::Unreachable { quic: Box::new(quic), stream: Box::new(stream) });
            }
            (quic, stream) => {
                quic_result = quic;
                stream_result = stream;
            }
        }
    }
}

/// A host's port: TCP and UDP on the same port number, both handed to the same admission.
pub struct Listener {
    address: SocketAddr,
    connections: mpsc::Receiver<Connection>,
    _tasks: Tasks,
}

impl Listener {
    /// Binds TCP to `address`, then UDP to the same address and port (the one TCP got, if `address` asked for 0).
    pub async fn bind(address: SocketAddr, config: Arc<rustls::ServerConfig>) -> Result<Self, Error> {
        let tcp = TcpListener::bind(address).await?;
        let address = tcp.local_addr()?;
        let endpoint = quinn::Endpoint::server(quic::server_config(config.clone())?, address)?;
        let (sender, connections) = mpsc::channel(QUEUE);
        let handles = vec![
            tokio::spawn(stream::serve(tcp, config, sender.clone())),
            tokio::spawn(quic::serve(endpoint, sender)),
        ];
        Ok(Listener { address, connections, _tasks: Tasks { handles, quic: None } })
    }

    pub fn local_addr(&self) -> SocketAddr {
        self.address
    }

    /// The next client past TLS and the preamble, by either carrier. Clients that fail either are dropped.
    pub async fn accept(&mut self) -> Option<Connection> {
        self.connections.recv().await
    }
}

/// Runs a host's handshake for one client, giving up after `DEAD_AFTER`, and hands the connection on.
async fn admit<F>(handshake: F, connections: mpsc::Sender<Connection>)
where
    F: Future<Output = Result<Connection, Error>>,
{
    if let Ok(Ok(connection)) = tokio::time::timeout(DEAD_AFTER, handshake).await {
        let _ = connections.send(connection).await;
    }
}
