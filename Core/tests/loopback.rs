//! Both carriers over loopback sockets, with real TLS 1.3 and pinned keys.

use std::net::SocketAddr;
use std::sync::Arc;

use pinnace_core::identity::Identity;
use pinnace_core::input::InputEvent;
use pinnace_core::tls::{AcceptedKeys, client_config, server_config};
use pinnace_core::transport::{Carrier, Listener, accept_stream, connect, connect_quic, connect_stream, connect_tcp};
use pinnace_core::video::VideoPacket;
use pinnace_core::wire::{BOTTLE, Channel, Frame};
use tokio::net::TcpListener;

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
    Arc::new(client_config(client, AcceptedKeys::only([host.key()])).unwrap())
}

fn control(payload: &[u8]) -> Frame {
    Frame::new(Channel::Control, payload.to_vec()).unwrap()
}

#[tokio::test]
async fn stream_carrier_pins_both_keys_and_exchanges_frames() {
    let (host, client) = host_and_client();
    let mut listener = Listener::bind(loopback(), host_config(&host, AcceptedKeys::only([client.key()]))).await.unwrap();
    let address = listener.local_addr();

    let (accepted, connected) = tokio::join!(listener.accept(), connect_tcp(address, client_side(&client, &host)));
    let (mut accepted, mut connected) = (accepted.unwrap(), connected.unwrap());

    assert_eq!(accepted.carrier(), Carrier::Stream);
    assert_eq!(accepted.peer_key(), client.key());
    assert_eq!(connected.peer_key(), host.key());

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
        accept_stream(host_io, server),
        connect_stream(client_io, client_side(&client, &host))
    );
    let (mut accepted, connected) = (accepted.unwrap(), connected.unwrap());
    connected.send(control(b"tunnel")).await.unwrap();
    assert_eq!(accepted.recv().await.unwrap(), control(b"tunnel"));
}

#[tokio::test]
async fn quic_carrier_moves_control_video_audio_and_pointer_events() {
    let (host, client) = host_and_client();
    let mut listener = Listener::bind(loopback(), host_config(&host, AcceptedKeys::only([client.key()]))).await.unwrap();
    let address = listener.local_addr();

    let (accepted, connected) = tokio::join!(listener.accept(), connect_quic(address, client_side(&client, &host)));
    let (mut accepted, connected) = (accepted.unwrap(), connected.unwrap());
    assert_eq!(connected.carrier(), Carrier::Quic);
    assert_eq!(accepted.carrier(), Carrier::Quic);
    assert_eq!(accepted.peer_key(), client.key());

    let video = VideoPacket::new(true, 42, &[b"nal-unit".as_slice()]).unwrap().encode();
    let audio = vec![7u8; 32];
    let pointer = InputEvent::Pointer { x: 0.5, y: 0.25, buttons: 0 }.encode();
    let expected = [
        control(b"quic control"),
        Frame::new(Channel::Video, video.clone()).unwrap(),
        Frame::new(Channel::Audio, audio.clone()).unwrap(),
        Frame::new(Channel::Input, pointer.clone()).unwrap(),
        Frame::new(Channel::Input, pointer.clone()).unwrap(),
    ];

    connected.send(control(b"quic control")).await.unwrap();
    connected.send(Frame::new(Channel::Video, video).unwrap()).await.unwrap();
    connected.send(Frame::new(Channel::Audio, audio).unwrap()).await.unwrap();
    connected.send(Frame::new(Channel::Input, pointer.clone()).unwrap()).await.unwrap();
    connected.send(Frame::new(Channel::Input, pointer).unwrap()).await.unwrap();

    let mut received = Vec::new();
    for _ in &expected {
        received.push(accepted.recv().await.unwrap());
    }
    for frame in &expected {
        assert!(received.contains(frame), "missing {frame:?}");
    }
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
        let (tcp, _) = raw.accept().await.unwrap();
        accept_stream(tcp, server).await
    };
    let (accepted, connected) = tokio::join!(serve, connect(address, client_side(&client, &host)));
    assert_eq!(connected.unwrap().carrier(), Carrier::Stream);
    assert_eq!(accepted.unwrap().peer_key(), client.key());
}
