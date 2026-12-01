//! ICE between two agents on loopback, then QUIC over the path they select.

use std::sync::Arc;

use pinnace_core::identity::Identity;
use pinnace_core::tls::{AcceptedKeys, client_config, server_config};
use pinnace_core::transport::{Carrier, Connection, IceAgent, Listener, PathKind};
use pinnace_core::wire::{Channel, Frame};

fn control(payload: &[u8]) -> Frame {
    Frame::new(Channel::Control, payload.to_vec()).unwrap()
}

/// A host and a client, each with a gathered agent over loopback, the candidates exchanged both ways.
async fn gathered_pair() -> (Identity, Identity, IceAgent, IceAgent, (String, String), (String, String)) {
    let (host, client) = (Identity::generate().unwrap(), Identity::generate().unwrap());
    let mut host_agent = IceAgent::gather(&[], true).await.unwrap();
    let mut client_agent = IceAgent::gather(&[], true).await.unwrap();
    let host_candidates = host_agent.candidates().await;
    let client_candidates = client_agent.candidates().await;
    assert!(!host_candidates.is_empty() && !client_candidates.is_empty());
    host_agent.add_remote(&client_candidates).unwrap();
    client_agent.add_remote(&host_candidates).unwrap();
    let host_credentials = host_agent.credentials().await;
    let client_credentials = client_agent.credentials().await;
    (host, client, host_agent, client_agent, host_credentials, client_credentials)
}

#[tokio::test]
async fn ice_selects_a_loopback_pair_and_quic_runs_over_it() {
    let (host, client, host_agent, client_agent, host_credentials, client_credentials) = gathered_pair().await;
    let mut listener = Listener::bind(
        "127.0.0.1:0".parse().unwrap(),
        Arc::new(server_config(&host, AcceptedKeys::only([client.key()])).unwrap()),
    )
    .await
    .unwrap();
    let client_side = Arc::new(client_config(&client, AcceptedKeys::only([host.key()])).unwrap());

    listener.answerer().answer(host_agent, client_credentials.0, client_credentials.1);
    let (accepted, connected) = tokio::join!(
        listener.accept(),
        client_agent.dial(host_credentials.0, host_credentials.1, client_side)
    );
    let (mut accepted, mut connected) = (accepted.unwrap(), connected.unwrap());

    assert_eq!((accepted.carrier(), connected.carrier()), (Carrier::Quic, Carrier::Quic));
    assert_eq!((accepted.path_kind(), connected.path_kind()), (PathKind::Lan, PathKind::Lan));
    assert!(accepted.rtt().is_some() && connected.rtt().is_some());
    assert_eq!(accepted.peer_key(), client.key());
    assert_eq!(connected.peer_key(), host.key());

    connected.send(control(b"over ice")).await.unwrap();
    assert_eq!(accepted.recv().await.unwrap(), control(b"over ice"));
    accepted.send(control(b"back")).await.unwrap();
    assert_eq!(after_bottle(&mut connected).await, control(b"back"));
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
