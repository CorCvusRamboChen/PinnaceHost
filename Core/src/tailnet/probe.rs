//! Tailscale active path discovery (`Ping` / `Pong` / `Call` over UDP & DERP).

use std::net::{IpAddr, Ipv6Addr, SocketAddr};

use rand::RngCore;

use super::Error;
use super::keys::{PrivateKey, nacl_box_open, nacl_box_seal};

pub const PROBE_MAGIC: [u8; 6] = [0x54, 0x53, 0xf0, 0x9f, 0x92, 0xac];
const HEADER_LEN: usize = 6 + 32 + 24;

const TYPE_PING: u8 = 0x01;
const TYPE_PONG: u8 = 0x02;
const TYPE_CALL: u8 = 0x03;
const VERSION_0: u8 = 0x00;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ProbeMessage {
    Ping { tx_id: [u8; 12], node_key: [u8; 32] },
    Pong { tx_id: [u8; 12], src: SocketAddr },
    Call { endpoints: Vec<SocketAddr> },
}

pub fn source_probe_key(pkt: &[u8]) -> Option<[u8; 32]> {
    if pkt.len() < HEADER_LEN + 16 || pkt[0..6] != PROBE_MAGIC {
        return None;
    }
    pkt[6..38].try_into().ok()
}

pub fn seal(our_key: &PrivateKey, peer_pub: &[u8; 32], msg: &ProbeMessage) -> Result<Vec<u8>, Error> {
    let inner = encode_inner(msg);
    let mut nonce = [0u8; 24];
    rand::rng().fill_bytes(&mut nonce);
    let boxed = nacl_box_seal(our_key, peer_pub, &nonce, &inner)?;

    let mut out = Vec::with_capacity(HEADER_LEN + boxed.len());
    out.extend_from_slice(&PROBE_MAGIC);
    out.extend_from_slice(&our_key.public_bytes());
    out.extend_from_slice(&nonce);
    out.extend_from_slice(&boxed);
    Ok(out)
}

pub fn open(our_key: &PrivateKey, peer_pub: &[u8; 32], pkt: &[u8]) -> Result<ProbeMessage, Error> {
    if pkt.len() < HEADER_LEN + 16 || pkt[0..6] != PROBE_MAGIC {
        return Err(Error::Protocol("not a probe packet".into()));
    }
    let nonce: [u8; 24] = pkt[38..62].try_into().expect("24-byte nonce");
    let plain = nacl_box_open(our_key, peer_pub, &nonce, &pkt[62..])?;
    decode_inner(&plain)
}

fn encode_inner(msg: &ProbeMessage) -> Vec<u8> {
    match msg {
        ProbeMessage::Ping { tx_id, node_key } => {
            let mut out = Vec::with_capacity(2 + 12 + 32);
            out.push(TYPE_PING);
            out.push(VERSION_0);
            out.extend_from_slice(tx_id);
            if node_key != &[0u8; 32] {
                out.extend_from_slice(node_key);
            }
            out
        }
        ProbeMessage::Pong { tx_id, src } => {
            let mut out = Vec::with_capacity(2 + 12 + 18);
            out.push(TYPE_PONG);
            out.push(VERSION_0);
            out.extend_from_slice(tx_id);
            let (ip16, port) = encode_addr_port(*src);
            out.extend_from_slice(&ip16);
            out.extend_from_slice(&port.to_be_bytes());
            out
        }
        ProbeMessage::Call { endpoints } => {
            let mut out = Vec::with_capacity(2 + 18 * endpoints.len());
            out.push(TYPE_CALL);
            out.push(VERSION_0);
            for addr in endpoints {
                let (ip16, port) = encode_addr_port(*addr);
                out.extend_from_slice(&ip16);
                out.extend_from_slice(&port.to_be_bytes());
            }
            out
        }
    }
}

fn decode_inner(plain: &[u8]) -> Result<ProbeMessage, Error> {
    if plain.len() < 2 {
        return Err(Error::Protocol("short probe payload".into()));
    }
    let msg_type = plain[0];
    let ver = plain[1];
    let body = &plain[2..];
    match msg_type {
        TYPE_PING => {
            if body.len() < 12 {
                return Err(Error::Protocol("short probe Ping".into()));
            }
            let tx_id: [u8; 12] = body[0..12].try_into().expect("12-byte tx_id");
            let mut node_key = [0u8; 32];
            if body.len() >= 44 {
                node_key.copy_from_slice(&body[12..44]);
            }
            Ok(ProbeMessage::Ping { tx_id, node_key })
        }
        TYPE_PONG => {
            if body.len() < 30 {
                return Err(Error::Protocol("short probe Pong".into()));
            }
            let tx_id: [u8; 12] = body[0..12].try_into().expect("12-byte tx_id");
            let ip16: [u8; 16] = body[12..28].try_into().expect("16-byte ip");
            let port = u16::from_be_bytes([body[28], body[29]]);
            Ok(ProbeMessage::Pong { tx_id, src: decode_addr_port(ip16, port) })
        }
        TYPE_CALL => {
            if ver != VERSION_0 || !body.len().is_multiple_of(18) {
                return Ok(ProbeMessage::Call { endpoints: Vec::new() });
            }
            let mut endpoints = Vec::with_capacity(body.len() / 18);
            for chunk in body.as_chunks::<18>().0 {
                let ip16: [u8; 16] = chunk[0..16].try_into().expect("16-byte ip");
                let port = u16::from_be_bytes([chunk[16], chunk[17]]);
                endpoints.push(decode_addr_port(ip16, port));
            }
            Ok(ProbeMessage::Call { endpoints })
        }
        other => Err(Error::Protocol(format!("unsupported probe message type 0x{other:02x}"))),
    }
}

fn encode_addr_port(addr: SocketAddr) -> ([u8; 16], u16) {
    match addr {
        SocketAddr::V4(v4) => (v4.ip().to_ipv6_mapped().octets(), v4.port()),
        SocketAddr::V6(v6) => (v6.ip().octets(), v6.port()),
    }
}

fn decode_addr_port(ip16: [u8; 16], port: u16) -> SocketAddr {
    let v6 = Ipv6Addr::from(ip16);
    if let Some(v4) = v6.to_ipv4_mapped() {
        SocketAddr::new(IpAddr::V4(v4), port)
    } else {
        SocketAddr::new(IpAddr::V6(v6), port)
    }
}

/// Discovers primary local LAN UDP addresses without `unsafe` FFI by querying the OS routing table.
pub fn local_lan_endpoints(local_port: u16) -> Vec<SocketAddr> {
    use std::net::Ipv4Addr;
    let mut out = Vec::new();
    let targets = [
        SocketAddr::new(IpAddr::V4(Ipv4Addr::new(100, 64, 0, 1)), 80),
        SocketAddr::new(IpAddr::V6(Ipv6Addr::new(0xfd7a, 0x115c, 0xa1e0, 0, 0, 0, 0, 1)), 80),
    ];
    for target in targets {
        let bind_addr = if target.is_ipv6() {
            SocketAddr::new(IpAddr::V6(Ipv6Addr::UNSPECIFIED), 0)
        } else {
            SocketAddr::new(IpAddr::V4(Ipv4Addr::UNSPECIFIED), 0)
        };
        let Ok(sock) = std::net::UdpSocket::bind(bind_addr) else { continue };
        if sock.connect(target).is_ok()
            && let Ok(local) = sock.local_addr()
            && !local.ip().is_unspecified()
            && !local.ip().is_loopback()
        {
            let candidate = SocketAddr::new(local.ip(), local_port);
            if !out.contains(&candidate) {
                out.push(candidate);
            }
        }
    }
    out
}

/// Builds a STUN Binding Request to discover our UDP socket's reflexive address on a DERP STUN port.
pub fn build_stun_request() -> Option<Vec<u8>> {
    use stun::agent::TransactionId;
    use stun::message::{BINDING_REQUEST, Message};
    let mut msg = Message::new();
    msg.build(&[Box::new(BINDING_REQUEST), Box::new(TransactionId::new())]).ok()?;
    Some(msg.raw)
}

pub fn parse_stun_reply(pkt: &[u8]) -> Option<SocketAddr> {
    use stun::message::{Getter, Message};
    use stun::xoraddr::XorMappedAddress;
    if pkt.len() < 20 || pkt[4..8] != [0x21, 0x12, 0xa4, 0x42] {
        return None;
    }
    let mut msg = Message::new();
    msg.unmarshal_binary(pkt).ok()?;
    let mut xor = XorMappedAddress::default();
    xor.get_from(&msg).ok()?;
    Some(SocketAddr::new(xor.ip, xor.port))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::Ipv4Addr;

    #[test]
    fn probe_messages_roundtrip() {
        let a = PrivateKey::generate();
        let b = PrivateKey::generate();
        let node = PrivateKey::generate();

        let ping = ProbeMessage::Ping { tx_id: [9u8; 12], node_key: node.public_bytes() };
        let wire = seal(&a, &b.public_bytes(), &ping).unwrap();
        assert_eq!(source_probe_key(&wire), Some(a.public_bytes()));
        assert_eq!(open(&b, &a.public_bytes(), &wire).unwrap(), ping);

        let src_v4 = SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 41641);
        let pong = ProbeMessage::Pong { tx_id: [9u8; 12], src: src_v4 };
        let wire = seal(&b, &a.public_bytes(), &pong).unwrap();
        assert_eq!(open(&a, &b.public_bytes(), &wire).unwrap(), pong);

        let addr_v6 = SocketAddr::new(IpAddr::V6(Ipv6Addr::LOCALHOST), 51234);
        let call = ProbeMessage::Call { endpoints: vec![src_v4, addr_v6] };
        let wire = seal(&a, &b.public_bytes(), &call).unwrap();
        assert_eq!(open(&b, &a.public_bytes(), &wire).unwrap(), call);
    }
}
