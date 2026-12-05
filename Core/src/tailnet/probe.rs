//! Tailscale active path discovery (`Ping` / `Pong` / `Call` + Peer Relay `0x04..0x09` & RFC 8926 Geneve framing).

use std::net::{IpAddr, Ipv6Addr, SocketAddr};

use rand::RngCore;

use super::Error;
use super::keys::{PrivateKey, nacl_box_open, nacl_box_seal};

pub const PROBE_MAGIC: [u8; 6] = [0x54, 0x53, 0xf0, 0x9f, 0x92, 0xac];
const HEADER_LEN: usize = 6 + 32 + 24;

pub const GENEVE_HEADER_LEN: usize = 8;
pub const GENEVE_PROTO_DISCO: u16 = 0x7a11;
pub const GENEVE_PROTO_WG: u16 = 0x7a12;

const TYPE_PING: u8 = 0x01;
const TYPE_PONG: u8 = 0x02;
const TYPE_CALL: u8 = 0x03;
const TYPE_BIND_RELAY: u8 = 0x04;
const TYPE_BIND_RELAY_CHALLENGE: u8 = 0x05;
const TYPE_BIND_RELAY_ANSWER: u8 = 0x06;
const TYPE_CALL_VIA: u8 = 0x07;
const TYPE_ALLOC_RELAY_REQ: u8 = 0x08;
const TYPE_ALLOC_RELAY_RESP: u8 = 0x09;
const VERSION_0: u8 = 0x00;

const BIND_COMMON_LEN: usize = 4 + 4 + 32 + 32;
const RELAY_EP_FIXED_LEN: usize = 32 + 64 + 8 + 4 + 8 + 8;
const ALLOC_REQ_LEN: usize = 64 + 4;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct GenevePacket<'a> {
    pub control: bool,
    pub protocol: u16,
    pub vni: u32,
    pub payload: &'a [u8],
}

pub const fn encode_geneve_header(control: bool, protocol: u16, vni: u32) -> [u8; GENEVE_HEADER_LEN] {
    [
        0x00,
        if control { 0x80 } else { 0x00 },
        (protocol >> 8) as u8,
        protocol as u8,
        ((vni >> 16) & 0xff) as u8,
        ((vni >> 8) & 0xff) as u8,
        (vni & 0xff) as u8,
        0x00,
    ]
}

pub fn wrap_geneve(control: bool, protocol: u16, vni: u32, inner: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(GENEVE_HEADER_LEN + inner.len());
    out.extend_from_slice(&encode_geneve_header(control, protocol, vni));
    out.extend_from_slice(inner);
    out
}

/// Classifies and strips a fixed 8-byte Geneve header carrying Tailscale Disco (`0x7A11`) or WireGuard (`0x7A12`).
pub fn decode_geneve(pkt: &[u8]) -> Option<GenevePacket<'_>> {
    if pkt.len() < GENEVE_HEADER_LEN || pkt[0] != 0 {
        return None;
    }
    let protocol = u16::from_be_bytes([pkt[2], pkt[3]]);
    if protocol != GENEVE_PROTO_DISCO && protocol != GENEVE_PROTO_WG {
        return None;
    }
    let vni = (u32::from(pkt[4]) << 16) | (u32::from(pkt[5]) << 8) | u32::from(pkt[6]);
    if vni == 0 {
        return None;
    }
    Some(GenevePacket {
        control: (pkt[1] & 0x80) != 0,
        protocol,
        vni,
        payload: &pkt[GENEVE_HEADER_LEN..],
    })
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RelayBindCommon {
    pub vni: u32,
    pub generation: u32,
    pub remote_key: [u8; 32],
    pub challenge: [u8; 32],
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RelayEndpoint {
    pub server_disco: [u8; 32],
    pub client_disco: [[u8; 32]; 2],
    pub lamport_id: u64,
    pub vni: u32,
    pub bind_lifetime_ns: u64,
    pub steady_lifetime_ns: u64,
    pub addr_ports: Vec<SocketAddr>,
}

impl RelayEndpoint {
    pub fn peer_disco_for(&self, our_disco: &[u8; 32]) -> Option<[u8; 32]> {
        if &self.client_disco[0] == our_disco {
            Some(self.client_disco[1])
        } else if &self.client_disco[1] == our_disco {
            Some(self.client_disco[0])
        } else {
            None
        }
    }

    pub fn has_clients(&self, a: &[u8; 32], b: &[u8; 32]) -> bool {
        (&self.client_disco[0] == a && &self.client_disco[1] == b)
            || (&self.client_disco[0] == b && &self.client_disco[1] == a)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ProbeMessage {
    Ping { tx_id: [u8; 12], node_key: [u8; 32] },
    Pong { tx_id: [u8; 12], src: SocketAddr },
    Call { endpoints: Vec<SocketAddr> },
    BindRelay(RelayBindCommon),
    BindRelayChallenge(RelayBindCommon),
    BindRelayAnswer(RelayBindCommon),
    CallVia(RelayEndpoint),
    AllocRelayReq { client_disco: [[u8; 32]; 2], generation: u32 },
    AllocRelayResp { generation: u32, endpoint: RelayEndpoint },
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
        ProbeMessage::BindRelay(c) => encode_bind_common(TYPE_BIND_RELAY, c),
        ProbeMessage::BindRelayChallenge(c) => encode_bind_common(TYPE_BIND_RELAY_CHALLENGE, c),
        ProbeMessage::BindRelayAnswer(c) => encode_bind_common(TYPE_BIND_RELAY_ANSWER, c),
        ProbeMessage::CallVia(ep) => {
            let mut out = Vec::with_capacity(2 + RELAY_EP_FIXED_LEN + 18 * ep.addr_ports.len());
            out.push(TYPE_CALL_VIA);
            out.push(VERSION_0);
            encode_relay_endpoint(&mut out, ep);
            out
        }
        ProbeMessage::AllocRelayReq { client_disco, generation } => {
            let mut out = Vec::with_capacity(2 + ALLOC_REQ_LEN);
            out.push(TYPE_ALLOC_RELAY_REQ);
            out.push(VERSION_0);
            out.extend_from_slice(&client_disco[0]);
            out.extend_from_slice(&client_disco[1]);
            out.extend_from_slice(&generation.to_be_bytes());
            out
        }
        ProbeMessage::AllocRelayResp { generation, endpoint } => {
            let mut out = Vec::with_capacity(2 + 4 + RELAY_EP_FIXED_LEN + 18 * endpoint.addr_ports.len());
            out.push(TYPE_ALLOC_RELAY_RESP);
            out.push(VERSION_0);
            out.extend_from_slice(&generation.to_be_bytes());
            encode_relay_endpoint(&mut out, endpoint);
            out
        }
    }
}

fn encode_bind_common(msg_type: u8, c: &RelayBindCommon) -> Vec<u8> {
    let mut out = Vec::with_capacity(2 + BIND_COMMON_LEN);
    out.push(msg_type);
    out.push(VERSION_0);
    out.extend_from_slice(&c.vni.to_be_bytes());
    out.extend_from_slice(&c.generation.to_be_bytes());
    out.extend_from_slice(&c.remote_key);
    out.extend_from_slice(&c.challenge);
    out
}

fn decode_bind_common(ver: u8, body: &[u8]) -> Result<RelayBindCommon, Error> {
    if ver != VERSION_0 || body.len() < BIND_COMMON_LEN {
        return Err(Error::Protocol("short or unsupported relay bind message".into()));
    }
    Ok(RelayBindCommon {
        vni: u32::from_be_bytes(body[0..4].try_into().expect("4B")),
        generation: u32::from_be_bytes(body[4..8].try_into().expect("4B")),
        remote_key: body[8..40].try_into().expect("32B"),
        challenge: body[40..72].try_into().expect("32B"),
    })
}

fn encode_relay_endpoint(out: &mut Vec<u8>, ep: &RelayEndpoint) {
    out.extend_from_slice(&ep.server_disco);
    out.extend_from_slice(&ep.client_disco[0]);
    out.extend_from_slice(&ep.client_disco[1]);
    out.extend_from_slice(&ep.lamport_id.to_be_bytes());
    out.extend_from_slice(&ep.vni.to_be_bytes());
    out.extend_from_slice(&ep.bind_lifetime_ns.to_be_bytes());
    out.extend_from_slice(&ep.steady_lifetime_ns.to_be_bytes());
    for addr in &ep.addr_ports {
        let (ip16, port) = encode_addr_port(*addr);
        out.extend_from_slice(&ip16);
        out.extend_from_slice(&port.to_be_bytes());
    }
}

fn decode_relay_endpoint(ver: u8, body: &[u8]) -> Result<RelayEndpoint, Error> {
    if ver != VERSION_0 || body.len() < RELAY_EP_FIXED_LEN {
        return Err(Error::Protocol("short or unsupported relay endpoint".into()));
    }
    let rest = &body[RELAY_EP_FIXED_LEN..];
    let mut addr_ports = Vec::with_capacity(rest.len() / 18);
    for chunk in rest.as_chunks::<18>().0 {
        let ip16: [u8; 16] = chunk[0..16].try_into().expect("16B");
        let port = u16::from_be_bytes([chunk[16], chunk[17]]);
        addr_ports.push(decode_addr_port(ip16, port));
    }
    Ok(RelayEndpoint {
        server_disco: body[0..32].try_into().expect("32B"),
        client_disco: [
            body[32..64].try_into().expect("32B"),
            body[64..96].try_into().expect("32B"),
        ],
        lamport_id: u64::from_be_bytes(body[96..104].try_into().expect("8B")),
        vni: u32::from_be_bytes(body[104..108].try_into().expect("4B")),
        bind_lifetime_ns: u64::from_be_bytes(body[108..116].try_into().expect("8B")),
        steady_lifetime_ns: u64::from_be_bytes(body[116..124].try_into().expect("8B")),
        addr_ports,
    })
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
        TYPE_BIND_RELAY => decode_bind_common(ver, body).map(ProbeMessage::BindRelay),
        TYPE_BIND_RELAY_CHALLENGE => decode_bind_common(ver, body).map(ProbeMessage::BindRelayChallenge),
        TYPE_BIND_RELAY_ANSWER => decode_bind_common(ver, body).map(ProbeMessage::BindRelayAnswer),
        TYPE_CALL_VIA => decode_relay_endpoint(ver, body).map(ProbeMessage::CallVia),
        TYPE_ALLOC_RELAY_REQ => {
            if ver != VERSION_0 || body.len() < ALLOC_REQ_LEN {
                return Err(Error::Protocol("short relay alloc request".into()));
            }
            Ok(ProbeMessage::AllocRelayReq {
                client_disco: [
                    body[0..32].try_into().expect("32B"),
                    body[32..64].try_into().expect("32B"),
                ],
                generation: u32::from_be_bytes(body[64..68].try_into().expect("4B")),
            })
        }
        TYPE_ALLOC_RELAY_RESP => {
            if ver != VERSION_0 || body.len() < 4 + RELAY_EP_FIXED_LEN {
                return Err(Error::Protocol("short relay alloc response".into()));
            }
            let generation = u32::from_be_bytes(body[0..4].try_into().expect("4B"));
            let endpoint = decode_relay_endpoint(ver, &body[4..])?;
            Ok(ProbeMessage::AllocRelayResp { generation, endpoint })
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
    fn probe_messages_and_geneve_roundtrip() {
        let a = PrivateKey::generate();
        let b = PrivateKey::generate();
        let r = PrivateKey::generate();
        let node = PrivateKey::generate();

        let ping = ProbeMessage::Ping { tx_id: [9u8; 12], node_key: node.public_bytes() };
        let wire = seal(&a, &b.public_bytes(), &ping).unwrap();
        assert_eq!(source_probe_key(&wire), Some(a.public_bytes()));
        assert_eq!(open(&b, &a.public_bytes(), &wire).unwrap(), ping);
        assert!(decode_geneve(&wire).is_none());

        let wrapped = wrap_geneve(false, GENEVE_PROTO_DISCO, 0x0002_6b, &wire);
        let gp = decode_geneve(&wrapped).unwrap();
        assert!(!gp.control);
        assert_eq!(gp.protocol, GENEVE_PROTO_DISCO);
        assert_eq!(gp.vni, 0x0002_6b);
        assert_eq!(gp.payload, wire.as_slice());

        let src_v4 = SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 41641);
        let addr_v6 = SocketAddr::new(IpAddr::V6(Ipv6Addr::LOCALHOST), 51234);
        let ep = RelayEndpoint {
            server_disco: r.public_bytes(),
            client_disco: [a.public_bytes(), b.public_bytes()],
            lamport_id: 42,
            vni: 619,
            bind_lifetime_ns: 10_000_000_000,
            steady_lifetime_ns: 30_000_000_000,
            addr_ports: vec![src_v4, addr_v6],
        };
        assert_eq!(ep.peer_disco_for(&a.public_bytes()), Some(b.public_bytes()));
        assert!(ep.has_clients(&b.public_bytes(), &a.public_bytes()));

        for msg in [
            ProbeMessage::Call { endpoints: vec![src_v4, addr_v6] },
            ProbeMessage::AllocRelayReq {
                client_disco: [a.public_bytes(), b.public_bytes()],
                generation: 7,
            },
            ProbeMessage::AllocRelayResp { generation: 7, endpoint: ep.clone() },
            ProbeMessage::CallVia(ep),
            ProbeMessage::BindRelay(RelayBindCommon {
                vni: 619,
                generation: 99,
                remote_key: b.public_bytes(),
                challenge: [0u8; 32],
            }),
            ProbeMessage::BindRelayChallenge(RelayBindCommon {
                vni: 619,
                generation: 99,
                remote_key: b.public_bytes(),
                challenge: [0xabu8; 32],
            }),
            ProbeMessage::BindRelayAnswer(RelayBindCommon {
                vni: 619,
                generation: 99,
                remote_key: b.public_bytes(),
                challenge: [0xabu8; 32],
            }),
        ] {
            let sealed = seal(&a, &r.public_bytes(), &msg).unwrap();
            assert_eq!(open(&r, &a.public_bytes(), &sealed).unwrap(), msg);
        }
    }
}
