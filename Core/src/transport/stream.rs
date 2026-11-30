//! The stream carrier: TLS over TCP or any tunnel's byte stream, the preamble, then frames, all on one stream.

use std::net::SocketAddr;
use std::sync::Arc;

use rustls::pki_types::ServerName;
use tokio::io::{AsyncRead, AsyncWrite, AsyncWriteExt, ReadHalf, WriteHalf};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::mpsc;
use tokio_rustls::{TlsAcceptor, TlsConnector, client};

use super::{
    Carrier, Connection, Error, QUEUE, Route, Sender, Stamp, Tasks, admit, client_preamble, connection, host_preamble,
    read_frames,
};
use crate::tls::{SERVER_NAME, check_alpn, peer_key};
use crate::wire::{Channel, Frame};

/// The send queues, most urgent first. A host sends control, blob, pong and bottle frames before audio, and audio
/// before video, so a reply or a picture never waits behind the video backlog.
pub(super) struct Queues {
    urgent: mpsc::Sender<Frame>,
    audio: mpsc::Sender<Frame>,
    bulk: mpsc::Sender<Frame>,
}

impl Queues {
    pub(super) async fn send(&self, frame: Frame) -> Result<(), Error> {
        let queue = match frame.channel {
            Channel::Audio => &self.audio,
            Channel::Video => &self.bulk,
            _ => &self.urgent,
        };
        queue.send(frame).await.map_err(|_| Error::Closed)
    }
}

struct QueueReceivers {
    urgent: mpsc::Receiver<Frame>,
    audio: mpsc::Receiver<Frame>,
    bulk: mpsc::Receiver<Frame>,
}

/// Connects to a host over TCP.
pub async fn connect_tcp(address: SocketAddr, config: Arc<rustls::ClientConfig>) -> Result<Connection, Error> {
    tcp_handshake(address, config).await?.finish().await
}

/// Connects to a host over `io`, any byte stream to it (a tunnel's, for example).
pub async fn connect_stream<S>(io: S, config: Arc<rustls::ClientConfig>) -> Result<Connection, Error>
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    tls_handshake(io, config).await?.finish().await
}

/// Takes a client in over `io`, any byte stream from it.
pub async fn accept_stream<S>(io: S, config: Arc<rustls::ServerConfig>) -> Result<Connection, Error>
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    let tls = TlsAcceptor::from(config).accept(io).await?;
    let (_, session) = tls.get_ref();
    check_alpn(session.alpn_protocol())?;
    let key = peer_key(session.peer_certificates())?;
    let (mut reader, mut writer) = tokio::io::split(tls);
    host_preamble(&mut reader, &mut writer).await?;
    Ok(start(reader, writer, key))
}

/// A client's TLS session that has finished its handshake but not yet exchanged preambles.
pub(super) struct Handshake<S> {
    tls: client::TlsStream<S>,
    key: String,
}

impl<S: AsyncRead + AsyncWrite + Unpin + Send + 'static> Handshake<S> {
    pub(super) async fn finish(self) -> Result<Connection, Error> {
        let (mut reader, mut writer) = tokio::io::split(self.tls);
        client_preamble(&mut reader, &mut writer).await?;
        Ok(start(reader, writer, self.key))
    }
}

pub(super) async fn tcp_handshake(
    address: SocketAddr,
    config: Arc<rustls::ClientConfig>,
) -> Result<Handshake<TcpStream>, Error> {
    let tcp = TcpStream::connect(address).await?;
    tcp.set_nodelay(true)?;
    tls_handshake(tcp, config).await
}

async fn tls_handshake<S>(io: S, config: Arc<rustls::ClientConfig>) -> Result<Handshake<S>, Error>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    let name = ServerName::try_from(SERVER_NAME).map_err(|error| rustls::Error::General(error.to_string()))?;
    let tls = TlsConnector::from(config).connect(name, io).await?;
    let (_, session) = tls.get_ref();
    check_alpn(session.alpn_protocol())?;
    let key = peer_key(session.peer_certificates())?;
    Ok(Handshake { tls, key })
}

/// Serves TCP clients until the socket fails.
pub(super) async fn serve(listener: TcpListener, config: Arc<rustls::ServerConfig>, connections: mpsc::Sender<Connection>) {
    loop {
        let Ok((tcp, _)) = listener.accept().await else {
            continue;
        };
        if tcp.set_nodelay(true).is_err() {
            continue;
        }
        tokio::spawn(admit(accept_stream(tcp, config.clone()), connections.clone()));
    }
}

fn start<S>(reader: ReadHalf<S>, writer: WriteHalf<S>, key: String) -> Connection
where
    S: AsyncRead + AsyncWrite + Send + 'static,
{
    let (urgent, urgent_receiver) = mpsc::channel(QUEUE);
    let (audio, audio_receiver) = mpsc::channel(QUEUE);
    let (bulk, bulk_receiver) = mpsc::channel(QUEUE);
    let sender = Sender::new(Route::Stream(Queues { urgent, audio, bulk }));
    let queues = QueueReceivers { urgent: urgent_receiver, audio: audio_receiver, bulk: bulk_receiver };
    let (frames, frames_receiver) = mpsc::channel(QUEUE);
    let received = Stamp::new();
    let task = tokio::spawn(run(reader, writer, queues, sender.clone(), frames, received.clone()));
    connection(Carrier::Stream, key, sender, frames_receiver, received, Tasks { handles: vec![task], quic: None })
}

/// Reads and writes in one task, so that when either side fails both halves drop and the stream closes.
async fn run<S>(
    reader: ReadHalf<S>,
    writer: WriteHalf<S>,
    queues: QueueReceivers,
    sender: Sender,
    frames: mpsc::Sender<Result<Frame, Error>>,
    received: Arc<Stamp>,
) where
    S: AsyncRead + AsyncWrite + Send + 'static,
{
    let error = tokio::select! {
        error = read_frames(reader, &sender, &frames, &received) => error,
        error = write_frames(writer, queues) => error,
    };
    let _ = frames.send(Err(error)).await;
}

async fn write_frames<W: AsyncWrite + Unpin>(mut writer: W, mut queues: QueueReceivers) -> Error {
    loop {
        let frame = tokio::select! {
            biased;
            Some(frame) = queues.urgent.recv() => frame,
            Some(frame) = queues.audio.recv() => frame,
            Some(frame) = queues.bulk.recv() => frame,
            else => return Error::Closed,
        };
        if let Err(error) = writer.write_all(&frame.encode()).await {
            return Error::Io(error);
        }
        let idle = queues.urgent.is_empty() && queues.audio.is_empty() && queues.bulk.is_empty();
        if idle && let Err(error) = writer.flush().await {
            return Error::Io(error);
        }
    }
}
