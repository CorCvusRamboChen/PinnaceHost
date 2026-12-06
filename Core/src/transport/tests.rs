//! Both carriers over loopback sockets, with real TLS 1.3 and pinned keys.

use std::net::{Ipv4Addr, SocketAddr};
use std::sync::Arc;
use std::time::{Duration, Instant};

use tokio::io::{AsyncRead, AsyncWrite};
use tokio::net::TcpListener;

use super::stream::accept_stream;
use super::{Carrier, Connection, Error, Listener, PathKind, connect, quic, stream};
use crate::identity::Identity;
use crate::tls::{AcceptedKeys, client_config, server_config};
use crate::wire::{self, BOTTLE, Channel, Frame, MAX_ADMISSION_CONTROL, Peer, SESSION_PING_AFTER, VIDEO_PART};

/// Connects to a host over QUIC only.
async fn connect_quic(address: SocketAddr, config: Arc<rustls::ClientConfig>) -> Result<Connection, Error> {
    quic::handshake(address, config).await?.finish().await
}

/// Connects to a host over TCP only.
async fn connect_tcp(address: SocketAddr, config: Arc<rustls::ClientConfig>) -> Result<Connection, Error> {
    stream::tcp_handshake(address, config).await?.finish().await
}

/// Connects to a host over `io`, any byte stream to it.
async fn connect_stream<S>(io: S, address: SocketAddr, config: Arc<rustls::ClientConfig>) -> Result<Connection, Error>
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    stream::tls_handshake(io, address, config).await?.finish().await
}

fn loopback() -> SocketAddr {
    "127.0.0.1:0".parse().unwrap()
}

fn host_and_client() -> (Identity, Identity) {
    (Identity::generate().unwrap(), Identity::generate().unwrap())
}

fn host_config(host: &Identity, accepts: AcceptedKeys) -> Arc<rustls::ServerConfig> {
    Arc::new(server_config(host, accepts).unwrap())
}

fn client_side(client: &Identity, host: &Identity) -> Arc<rustls::ClientConfig> {
    client_config(client, AcceptedKeys::only([host.key()])).unwrap()
}

fn control(payload: &[u8]) -> Frame {
    Frame::new(Channel::Control, payload.to_vec()).unwrap()
}

/// A video packet (section 7): flags, sequence, send time, then one NAL unit after its length.
fn picture(keyframe: bool, sequence: u32, length: usize) -> Frame {
    let mut payload = vec![u8::from(keyframe)];
    payload.extend_from_slice(&sequence.to_be_bytes());
    payload.extend_from_slice(&42u64.to_be_bytes());
    payload.extend_from_slice(&(length as u32).to_be_bytes());
    payload.extend((0..length).map(|index| (index as u32).wrapping_mul(2_654_435_761).to_be_bytes()[0]));
    Frame::new(Channel::Video, payload).unwrap()
}

/// A video packet's sequence.
fn sequence(frame: &Frame) -> u32 {
    u32::from_be_bytes(frame.payload[1..5].try_into().unwrap())
}

/// An input event (section 8): a key, or a pointer as kind, x, y and buttons.
fn key(keysym: u32, down: bool) -> Vec<u8> {
    [&[0x04][..], &keysym.to_be_bytes(), &[u8::from(down)]].concat()
}

fn pointer(x: f32, y: f32, buttons: u8) -> Vec<u8> {
    [&[0x01][..], &x.to_be_bytes(), &y.to_be_bytes(), &[buttons]].concat()
}

/// A host's connection and a client's, over a byte stream that holds `buffer` bytes each way.
async fn stream_pair(buffer: usize) -> (Connection, Connection) {
    let (host, client) = host_and_client();
    let (host_io, client_io) = tokio::io::duplex(buffer);
    let (accepted, connected) = tokio::join!(
        accept_stream(host_io, loopback(), host_config(&host, AcceptedKeys::only([client.key()]))),
        connect_stream(client_io, loopback(), client_side(&client, &host))
    );
    (accepted.unwrap(), connected.unwrap())
}

/// A host's connection and a client's, over QUIC on loopback. The listener has to outlive them.
async fn quic_pair() -> (Listener, Connection, Connection) {
    let (host, client) = host_and_client();
    let mut listener = Listener::bind(loopback(), host_config(&host, AcceptedKeys::only([client.key()]))).await.unwrap();
    let address = listener.local_addr();
    let (accepted, connected) = tokio::join!(listener.accept(), connect_quic(address, client_side(&client, &host)));
    (listener, accepted.unwrap(), connected.unwrap())
}

/// The client's next frame after the bottle a host sends first.
async fn after_bottle(connected: &mut Connection) -> Frame {
    loop {
        let frame = connected.recv().await.unwrap();
        if frame.channel != Channel::Bottle {
            return frame;
        }
    }
}

/// A host listens on every IPv6 address, as the apps' `Listener` does; phones on the local network mostly come by
/// IPv4, which on Windows an IPv6 socket refuses unless it was made dual-stack.
#[tokio::test]
async fn a_host_on_every_ipv6_address_takes_ipv4_clients_by_both_carriers() {
    let (host, client) = host_and_client();
    let any: SocketAddr = (std::net::Ipv6Addr::UNSPECIFIED, 0).into();
    let mut listener = Listener::bind(any, host_config(&host, AcceptedKeys::only([client.key()]))).await.unwrap();
    let address = SocketAddr::from((Ipv4Addr::LOCALHOST, listener.local_addr().port()));
    for carrier in [Carrier::Stream, Carrier::Quic] {
        let connecting = async {
            match carrier {
                Carrier::Stream => connect_tcp(address, client_side(&client, &host)).await,
                Carrier::Quic => connect_quic(address, client_side(&client, &host)).await,
            }
        };
        let (accepted, connected) =
            tokio::time::timeout(Duration::from_secs(5), async { tokio::join!(listener.accept(), connecting) })
                .await
                .unwrap_or_else(|_| panic!("an IPv4 client gets through by {carrier:?}"));
        assert_eq!(accepted.unwrap().carrier(), carrier);
        assert_eq!(connected.unwrap().carrier(), carrier);
    }
}

#[tokio::test]
async fn stream_carrier_pins_both_keys_and_exchanges_frames() {
    let (host, client) = host_and_client();
    let mut listener = Listener::bind(loopback(), host_config(&host, AcceptedKeys::only([client.key()]))).await.unwrap();
    let address = listener.local_addr();

    let (accepted, connected) = tokio::join!(listener.accept(), connect_tcp(address, client_side(&client, &host)));
    let (mut accepted, mut connected) = (accepted.unwrap(), connected.unwrap());

    assert_eq!(accepted.carrier(), Carrier::Stream);
    assert_eq!((accepted.path_kind(), accepted.rtt()), (PathKind::Direct, None));
    assert_eq!(accepted.peer_key(), client.key());
    assert_eq!(connected.peer_key(), host.key());
    assert_eq!(accepted.link.peer, Peer::Client);
    assert_eq!(connected.link.peer, Peer::Host);

    let bottle = connected.recv().await.unwrap();
    assert_eq!(bottle.channel, Channel::Bottle);
    assert_eq!(bottle.bottle_text(), Some(BOTTLE));

    connected.send(control(b"from client")).await.unwrap();
    assert_eq!(accepted.recv().await.unwrap(), control(b"from client"));

    accepted.send(control(b"from host")).await.unwrap();
    assert_eq!(connected.recv().await.unwrap(), control(b"from host"));
}

#[tokio::test]
async fn host_turns_away_a_client_by_key_and_admits_the_next() {
    let (host, client) = host_and_client();
    let stranger = Identity::generate().unwrap();
    let mut listener = Listener::bind(loopback(), host_config(&host, AcceptedKeys::only([stranger.key()]))).await.unwrap();
    let address = listener.local_addr();

    let rejected = connect_tcp(address, client_side(&client, &host)).await;
    assert!(rejected.is_err());

    let (accepted, connected) = tokio::join!(listener.accept(), connect_tcp(address, client_side(&stranger, &host)));
    assert!(connected.is_ok());
    assert_eq!(accepted.unwrap().peer_key(), stranger.key());
}

#[tokio::test]
async fn stream_carrier_runs_over_any_byte_stream() {
    let (host, client) = host_and_client();
    let (host_io, client_io) = tokio::io::duplex(64 * 1024);
    let server = host_config(&host, AcceptedKeys::only([client.key()]));

    let (accepted, connected) = tokio::join!(
        accept_stream(host_io, loopback(), server),
        connect_stream(client_io, loopback(), client_side(&client, &host))
    );
    let (mut accepted, connected) = (accepted.unwrap(), connected.unwrap());
    connected.send(control(b"tunnel")).await.unwrap();
    assert_eq!(accepted.recv().await.unwrap(), control(b"tunnel"));
}

#[tokio::test]
async fn stream_carrier_sends_video_in_parts_with_replies_between_them() {
    // A stream that holds less than a part, so the writer is still inside the picture when the reply is sent.
    let (accepted, mut connected) = stream_pair(VIDEO_PART / 2).await;
    let video = picture(true, 0, VIDEO_PART * 40 + 123);
    let sender = accepted.sender();

    sender.send(video.clone()).await.unwrap();
    assert_eq!(sender.video_backlog(), video.payload.len());
    // Lets the writer start on the picture.
    tokio::task::yield_now().await;
    accepted.send(control(b"reply")).await.unwrap();

    // Sent after the picture, the reply arrives before it: it waited behind a part, not behind the picture.
    assert_eq!(after_bottle(&mut connected).await, control(b"reply"));
    assert_eq!(connected.recv().await.unwrap(), video);

    // Every part is out once the client has the picture, give or take the writer's last step.
    for _ in 0..100 {
        if sender.video_backlog() == 0 {
            break;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    assert_eq!(sender.video_backlog(), 0);
}

#[tokio::test]
async fn stream_carrier_takes_the_client_s_camera_video_in_parts() {
    let (mut accepted, connected) = stream_pair(64 * 1024).await;
    accepted.admit();
    let long = picture(true, 0, 200_000);
    connected.send(long.clone()).await.unwrap();
    assert_eq!(accepted.recv().await.unwrap(), long);
}

#[tokio::test]
async fn a_client_is_held_to_short_control_messages_until_it_is_let_in() {
    let long = control(&vec![7u8; MAX_ADMISSION_CONTROL + 1]);

    let (mut accepted, connected) = stream_pair(64 * 1024).await;
    connected.send(long.clone()).await.unwrap();
    let refused = accepted.recv().await.unwrap_err();
    assert!(refused.is_protocol_error(), "{refused}");
    assert!(matches!(refused, Error::Wire(wire::Error::Oversize { channel: Channel::Control, .. })), "{refused}");

    let (mut accepted, connected) = stream_pair(64 * 1024).await;
    accepted.admit();
    connected.send(long.clone()).await.unwrap();
    assert_eq!(accepted.recv().await.unwrap(), long);

    // What a host may send is longer from the start.
    let (accepted, mut connected) = stream_pair(64 * 1024).await;
    accepted.send(long.clone()).await.unwrap();
    assert_eq!(after_bottle(&mut connected).await, long);
}

#[tokio::test]
async fn a_frame_on_a_channel_its_sender_never_uses_ends_the_connection() {
    let (mut accepted, connected) = stream_pair(64 * 1024).await;
    connected.send(Frame::new(Channel::Audio, vec![7u8; 32]).unwrap()).await.unwrap();
    let refused = accepted.recv().await.unwrap_err();
    assert!(matches!(refused, Error::Wire(wire::Error::UnexpectedChannel(Channel::Audio))), "{refused}");

    let (accepted, mut connected) = stream_pair(64 * 1024).await;
    let key = key(0xFF0D, true);
    accepted.send(Frame::new(Channel::Input, key).unwrap()).await.unwrap();
    let refused = loop {
        match connected.recv().await {
            Ok(_) => continue,
            Err(error) => break error,
        }
    };
    assert!(matches!(refused, Error::Wire(wire::Error::UnexpectedChannel(Channel::Input))), "{refused}");
}

#[tokio::test]
async fn pings_are_answered_on_both_carriers() {
    let (_accepted, mut connected) = stream_pair(64 * 1024).await;
    connected.send(Frame::ping(*b"stream!!")).await.unwrap();
    let pong = after_bottle(&mut connected).await;
    assert_eq!((pong.channel, &pong.payload[..]), (Channel::Pong, &b"stream!!"[..]));

    let (_listener, _accepted, mut connected) = quic_pair().await;
    connected.send(Frame::ping(*b"quic!!!!")).await.unwrap();
    let pong = after_bottle(&mut connected).await;
    assert_eq!((pong.channel, &pong.payload[..]), (Channel::Pong, &b"quic!!!!"[..]));
}

#[tokio::test]
async fn a_session_pings_after_two_idle_seconds() {
    let (accepted, mut connected) = stream_pair(64 * 1024).await;
    accepted.enter_session();
    connected.enter_session();
    let entered = Instant::now();
    // Neither end sends anything, so each pings. A pong counts as sending, so when the host's ping arrives first the
    // client's own ping waits a full period more: its pong can take up to two periods.
    let pong = tokio::time::timeout(SESSION_PING_AFTER * 3, after_bottle(&mut connected)).await.expect("a pong in time");
    assert_eq!(pong.channel, Channel::Pong);
    assert!(entered.elapsed() >= SESSION_PING_AFTER - Duration::from_millis(100), "{:?}", entered.elapsed());
}

#[tokio::test]
async fn quic_carrier_moves_control_video_audio_and_pointer_events() {
    let (_listener, mut accepted, mut connected) = quic_pair().await;
    assert_eq!(connected.carrier(), Carrier::Quic);
    assert_eq!(accepted.carrier(), Carrier::Quic);
    assert_eq!((accepted.path_kind(), connected.path_kind()), (PathKind::Direct, PathKind::Direct));
    assert!(connected.rtt().is_some());
    assert_eq!((accepted.link.peer, connected.link.peer), (Peer::Client, Peer::Host));

    let pointer = Frame::new(Channel::Input, pointer(0.5, 0.25, 0)).unwrap();
    // The client's video is its camera's.
    let from_client = [control(b"quic control"), pointer.clone(), pointer.clone(), picture(true, 0, 3000)];
    for frame in &from_client {
        connected.send(frame.clone()).await.unwrap();
    }
    let mut received = Vec::new();
    for _ in &from_client {
        received.push(accepted.recv().await.unwrap());
    }
    assert_eq!(received.iter().filter(|frame| **frame == pointer).count(), 2);
    assert!(received.contains(&from_client[0]));
    assert!(received.contains(&from_client[3]));

    let from_host = [picture(true, 0, 3000), Frame::new(Channel::Audio, vec![7u8; 32]).unwrap(), control(b"reply")];
    for frame in &from_host {
        accepted.send(frame.clone()).await.unwrap();
    }
    let mut received = Vec::new();
    for _ in &from_host {
        received.push(after_bottle(&mut connected).await);
    }
    for frame in &from_host {
        assert!(received.contains(frame), "missing a {:?} frame", frame.channel);
    }
}

#[tokio::test]
async fn quic_carrier_hands_video_on_in_sequence_order() {
    let (_listener, accepted, mut connected) = quic_pair().await;
    // A long keyframe, then short pictures whose streams finish before its own does.
    let pictures = [picture(true, 0, 3 << 20), picture(false, 1, 200), picture(false, 2, 200), picture(false, 3, 200)];
    for frame in &pictures {
        accepted.send(frame.clone()).await.unwrap();
    }
    for expected in &pictures {
        let frame = after_bottle(&mut connected).await;
        assert_eq!(sequence(&frame), sequence(expected));
        assert_eq!(&frame, expected);
    }
    let sender = accepted.sender();
    for _ in 0..100 {
        if sender.video_backlog() == 0 {
            break;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    assert_eq!(sender.video_backlog(), 0);
}

#[tokio::test]
async fn quic_carrier_takes_each_end_s_datagrams_only() {
    // Audio is the host's to send: from a client it ends the connection.
    let (_listener, mut accepted, connected) = quic_pair().await;
    connected.send(Frame::new(Channel::Audio, vec![7u8; 32]).unwrap()).await.unwrap();
    let refused = accepted.recv().await.unwrap_err();
    assert!(refused.is_protocol_error(), "{refused}");
    assert!(matches!(refused, Error::Wire(wire::Error::UnexpectedChannel(Channel::Audio))), "{refused}");
}

#[tokio::test]
async fn connect_prefers_quic_when_both_carriers_answer() {
    let (host, client) = host_and_client();
    let mut listener = Listener::bind(loopback(), host_config(&host, AcceptedKeys::only([client.key()]))).await.unwrap();
    let address = listener.local_addr();

    let (accepted, connected) = tokio::join!(listener.accept(), connect(address, client_side(&client, &host)));
    assert_eq!(connected.unwrap().carrier(), Carrier::Quic);
    assert!(accepted.is_some());
}

#[tokio::test]
async fn connect_falls_back_to_the_stream_carrier_when_only_tcp_answers() {
    let (host, client) = host_and_client();
    let server = host_config(&host, AcceptedKeys::only([client.key()]));
    let raw = TcpListener::bind(loopback()).await.unwrap();
    let address = raw.local_addr().unwrap();

    let serve = async {
        let (tcp, peer) = raw.accept().await.unwrap();
        accept_stream(tcp, peer, server).await
    };
    let (accepted, connected) = tokio::join!(serve, connect(address, client_side(&client, &host)));
    let connected = connected.unwrap();
    assert_eq!(connected.carrier(), Carrier::Stream);
    assert_eq!(connected.address(), address);
    assert_eq!(accepted.unwrap().peer_key(), client.key());
}

#[tokio::test]
async fn stream_carrier_negotiates_x25519_mlkem768_end_to_end() {
    let host_id = Identity::generate().unwrap();
    let client_id = Identity::generate().unwrap();
    let server_cfg = Arc::new(server_config(&host_id, AcceptedKeys::Any).unwrap());
    let client_cfg = client_config(&client_id, AcceptedKeys::only([host_id.key()])).unwrap();
    assert!(Arc::ptr_eq(&client_cfg, &client_config(&client_id, AcceptedKeys::only([host_id.key()])).unwrap()));
    let addr = SocketAddr::from((Ipv4Addr::LOCALHOST, 5988));
    let (c_io, s_io) = tokio::io::duplex(64 * 1024);

    let (c_res, s_res) = tokio::join!(connect_stream(c_io, addr, client_cfg), accept_stream(s_io, addr, server_cfg));
    // Both ends offer only X25519MLKEM768, so a handshake that finishes negotiated it.
    c_res.unwrap();
    s_res.unwrap();
}
