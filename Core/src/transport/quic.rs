//! Section 9: the QUIC carrier. The client's bidirectional control stream carries the preambles and every frame
//! except video, audio and pointer moves; each video packet takes a unidirectional stream; audio and pointer moves
//! that hold the same buttons go as datagrams.

use std::collections::HashMap;
use std::net::{Ipv4Addr, Ipv6Addr, SocketAddr};
use std::sync::Arc;
use std::sync::atomic::{AtomicU16, AtomicU32, Ordering};

use quinn::crypto::rustls::{HandshakeData, QuicClientConfig, QuicServerConfig};
use quinn::{IdleTimeout, ReadToEndError, RecvStream, SendStream, TransportConfig, VarInt};
use rustls::pki_types::CertificateDer;
use tokio::sync::{Mutex, mpsc, watch};
use tokio::task::JoinSet;

use super::{
    Carrier, Connection, Error, QUEUE, Sender, Stamp, Tasks, admit, client_preamble, host_preamble, read_frames,
};
use crate::input::pointer_buttons;
use crate::tls::{SERVER_NAME, check_alpn, peer_key};
use crate::wire::{self, Channel, DEAD_AFTER, Datagram, Frame, HEADER_LEN, MAX_DATAGRAM, MAX_PAYLOAD, is_newer};

const PROTOCOL_ERROR: u32 = 1;
const CONTROL_PRIORITY: i32 = 1;
const VIDEO_PRIORITY: i32 = 0;
const AUDIO: usize = 0;
const INPUT: usize = 1;
const NO_BUTTONS: u16 = u16::MAX;

/// Connects to a host over QUIC only.
pub async fn connect_quic(address: SocketAddr, config: Arc<rustls::ClientConfig>) -> Result<Connection, Error> {
    handshake(address, config).await?.finish().await
}

/// A QUIC connection whose handshake finished, before the control stream is opened.
pub(super) struct Handshake {
    endpoint: quinn::Endpoint,
    connection: quinn::Connection,
    key: String,
}

impl Handshake {
    pub(super) async fn finish(self) -> Result<Connection, Error> {
        let (mut send, mut recv) = self.connection.open_bi().await?;
        client_preamble(&mut recv, &mut send).await?;
        Ok(start(self.connection, self.endpoint, send, recv, self.key))
    }
}

pub(super) async fn handshake(address: SocketAddr, config: Arc<rustls::ClientConfig>) -> Result<Handshake, Error> {
    let local: SocketAddr = match address {
        SocketAddr::V4(_) => (Ipv4Addr::UNSPECIFIED, 0).into(),
        SocketAddr::V6(_) => (Ipv6Addr::UNSPECIFIED, 0).into(),
    };
    let mut endpoint = quinn::Endpoint::client(local)?;
    let crypto = QuicClientConfig::try_from(config).map_err(|error| Error::QuicConfig(error.to_string()))?;
    let mut client = quinn::ClientConfig::new(Arc::new(crypto));
    client.transport_config(transport());
    endpoint.set_default_client_config(client);
    let connection = endpoint.connect(address, SERVER_NAME)?.await?;
    let key = verified_key(&connection)?;
    Ok(Handshake { endpoint, connection, key })
}

pub(super) fn server_config(config: Arc<rustls::ServerConfig>) -> Result<quinn::ServerConfig, Error> {
    let crypto = QuicServerConfig::try_from(config).map_err(|error| Error::QuicConfig(error.to_string()))?;
    let mut server = quinn::ServerConfig::with_crypto(Arc::new(crypto));
    server.transport_config(transport());
    Ok(server)
}

fn transport() -> Arc<TransportConfig> {
    let mut transport = TransportConfig::default();
    transport.max_idle_timeout(Some(IdleTimeout::from(VarInt::from_u32(DEAD_AFTER.as_millis() as u32))));
    Arc::new(transport)
}

fn verified_key(connection: &quinn::Connection) -> Result<String, Error> {
    let protocol = connection
        .handshake_data()
        .and_then(|data| data.downcast::<HandshakeData>().ok())
        .and_then(|data| data.protocol);
    check_alpn(protocol.as_deref())?;
    let certificates = connection
        .peer_identity()
        .and_then(|identity| identity.downcast::<Vec<CertificateDer<'static>>>().ok());
    Ok(peer_key(certificates.as_deref().map(Vec::as_slice))?)
}

/// Serves QUIC clients until the endpoint closes.
pub(super) async fn serve(endpoint: quinn::Endpoint, connections: mpsc::Sender<Connection>) {
    while let Some(incoming) = endpoint.accept().await {
        tokio::spawn(admit(accept(incoming, endpoint.clone()), connections.clone()));
    }
}

async fn accept(incoming: quinn::Incoming, endpoint: quinn::Endpoint) -> Result<Connection, Error> {
    let connection = incoming.await?;
    let key = verified_key(&connection)?;
    let (mut send, mut recv) = connection.accept_bi().await?;
    host_preamble(&mut recv, &mut send).await?;
    Ok(start(connection, endpoint, send, recv, key))
}

fn start(connection: quinn::Connection, endpoint: quinn::Endpoint, control: SendStream, recv: RecvStream, key: String) -> Connection {
    let _ = control.set_priority(CONTROL_PRIORITY);
    let route = Route {
        connection: connection.clone(),
        control: Mutex::new(control),
        sequences: [AtomicU32::new(0), AtomicU32::new(0)],
        buttons: AtomicU16::new(NO_BUTTONS),
        keyframes: watch::Sender::new(0),
    };
    let sender = Sender::new(super::Route::Quic(route));
    let (frames, frames_receiver) = mpsc::channel(QUEUE);
    let received = Stamp::new();
    let handles = vec![
        tokio::spawn(read_control(recv, sender.clone(), frames.clone(), received.clone(), connection.clone())),
        tokio::spawn(read_videos(connection.clone(), frames.clone(), received.clone())),
        tokio::spawn(read_datagrams(connection.clone(), frames, received.clone())),
    ];
    let tasks = Tasks { handles, quic: Some((connection, endpoint)) };
    super::connection(Carrier::Quic, key, sender, frames_receiver, received, tasks)
}

pub(super) struct Route {
    connection: quinn::Connection,
    control: Mutex<SendStream>,
    sequences: [AtomicU32; 2],
    /// The buttons of the last pointer event sent, `NO_BUTTONS` before the first.
    buttons: AtomicU16,
    /// Counts keyframes sent; a video stream still open when it moves on is reset.
    keyframes: watch::Sender<u64>,
}

impl Route {
    pub(super) async fn send(&self, frame: Frame) -> Result<(), Error> {
        match frame.channel {
            Channel::Video => self.send_video(frame).await,
            Channel::Audio => self.send_datagram(frame, AUDIO),
            Channel::Input if self.holds_buttons(&frame.payload) && self.fits(frame.payload.len()) => {
                self.send_datagram(frame, INPUT)
            }
            _ => self.send_control(frame).await,
        }
    }

    async fn send_control(&self, frame: Frame) -> Result<(), Error> {
        self.control.lock().await.write_all(&frame.encode()).await?;
        Ok(())
    }

    /// Whether `payload` is a pointer event with the same buttons as the pointer event before it. A button press or
    /// release must not be lost, so it goes on the control stream.
    fn holds_buttons(&self, payload: &[u8]) -> bool {
        let Some(buttons) = pointer_buttons(payload) else {
            return false;
        };
        self.buttons.swap(u16::from(buttons), Ordering::Relaxed) == u16::from(buttons)
    }

    fn datagram_limit(&self) -> usize {
        self.connection.max_datagram_size().unwrap_or(0).min(MAX_DATAGRAM)
    }

    fn fits(&self, payload_len: usize) -> bool {
        wire::DATAGRAM_HEADER_LEN + payload_len <= self.datagram_limit()
    }

    fn send_datagram(&self, frame: Frame, slot: usize) -> Result<(), Error> {
        let sequence = self.sequences[slot].fetch_add(1, Ordering::Relaxed);
        let bytes = Datagram { channel: frame.channel, sequence, payload: frame.payload }.encode();
        if bytes.len() > self.datagram_limit() {
            return Err(Error::DatagramTooLarge(bytes.len()));
        }
        self.connection.send_datagram(bytes.into())?;
        Ok(())
    }

    /// Opens the packet's stream and returns; the packet is written in the background, so a large picture never
    /// holds up the next. A keyframe resets the streams of every picture before it still being sent.
    async fn send_video(&self, frame: Frame) -> Result<(), Error> {
        if frame.payload.first().is_some_and(|flags| flags & 1 != 0) {
            self.keyframes.send_modify(|count| *count += 1);
        }
        let mut stream = self.connection.open_uni().await?;
        let _ = stream.set_priority(VIDEO_PRIORITY);
        let mut replaced = self.keyframes.subscribe();
        tokio::spawn(async move {
            let bytes = frame.encode();
            let delivered = stream.stopped();
            let deliver = async {
                stream.write_all(&bytes).await.ok()?;
                stream.finish().ok()?;
                delivered.await.ok()
            };
            let reset = tokio::select! {
                _ = deliver => false,
                changed = replaced.changed() => changed.is_ok(),
            };
            if reset {
                let _ = stream.reset(VarInt::from_u32(0));
            }
        });
        Ok(())
    }
}

async fn read_control(
    recv: RecvStream,
    sender: Sender,
    frames: mpsc::Sender<Result<Frame, Error>>,
    received: Arc<Stamp>,
    connection: quinn::Connection,
) {
    let error = read_frames(recv, &sender, &frames, &received).await;
    fail(&connection, &frames, error).await;
}

/// Reports `error` and, for a protocol error, closes the connection: the reader closes (section 4).
async fn fail(connection: &quinn::Connection, frames: &mpsc::Sender<Result<Frame, Error>>, error: Error) {
    if error.is_protocol_error() {
        connection.close(VarInt::from_u32(PROTOCOL_ERROR), b"protocol error");
    }
    let _ = frames.send(Err(error)).await;
}

async fn read_videos(connection: quinn::Connection, frames: mpsc::Sender<Result<Frame, Error>>, received: Arc<Stamp>) {
    let mut readers = JoinSet::new();
    while let Ok(stream) = connection.accept_uni().await {
        readers.spawn(read_video(stream, connection.clone(), frames.clone(), received.clone()));
        while readers.try_join_next().is_some() {}
    }
}

async fn read_video(
    mut stream: RecvStream,
    connection: quinn::Connection,
    frames: mpsc::Sender<Result<Frame, Error>>,
    received: Arc<Stamp>,
) {
    let frame = match stream.read_to_end(HEADER_LEN + MAX_PAYLOAD).await {
        Ok(bytes) => video_frame(&bytes),
        Err(ReadToEndError::TooLong) => {
            Err(Error::Wire(wire::Error::Oversize { channel: Channel::Video, length: HEADER_LEN + MAX_PAYLOAD + 1 }))
        }
        // The host reset a picture it no longer wants delivered, or the connection went away.
        Err(ReadToEndError::Read(_)) => return,
    };
    match frame {
        Ok(frame) => {
            received.touch();
            let _ = frames.send(Ok(frame)).await;
        }
        Err(error) => fail(&connection, &frames, error).await,
    }
}

fn video_frame(bytes: &[u8]) -> Result<Frame, Error> {
    let frame = Frame::decode_exact(bytes)?;
    if frame.channel != Channel::Video {
        return Err(Error::UnexpectedChannel(frame.channel));
    }
    Ok(frame)
}

/// Passes datagrams on in order per channel, dropping any older than one already passed on.
async fn read_datagrams(connection: quinn::Connection, frames: mpsc::Sender<Result<Frame, Error>>, received: Arc<Stamp>) {
    let mut last: HashMap<Channel, u32> = HashMap::new();
    while let Ok(bytes) = connection.read_datagram().await {
        let datagram = match Datagram::decode(bytes) {
            Ok(datagram) => datagram,
            Err(error) => return fail(&connection, &frames, Error::Wire(error)).await,
        };
        received.touch();
        if last.get(&datagram.channel).is_some_and(|previous| !is_newer(datagram.sequence, *previous)) {
            continue;
        }
        last.insert(datagram.channel, datagram.sequence);
        if frames.send(Ok(datagram.into_frame())).await.is_err() {
            return;
        }
    }
}
