//! Thin userspace IPv4/IPv6 + UDP packet framing and ICMP Echo reply for WireGuard Type 4 payloads.
//!
//! Avoids TUN devices or full TCP/IP stacks (`smoltcp`), adding zero overhead beyond the 28-byte IPv4
//! (or 48-byte IPv6) header around Pinnace's QUIC UDP datagrams.

use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};

use bytes::Bytes;

const PROTO_ICMPV4: u8 = 1;
const PROTO_UDP: u8 = 17;
const PROTO_ICMPV6: u8 = 58;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DecodedIpPacket {
    Udp { src: SocketAddr, dst: SocketAddr, payload: Bytes },
    /// An already-formatted IP packet (such as an ICMP Echo Reply) to send straight back into the WireGuard tunnel.
    ReplyPacket(Vec<u8>),
    Ignored,
}

pub fn encode_udp_packet(src: SocketAddr, dst: SocketAddr, payload: &[u8]) -> Option<Vec<u8>> {
    match (src, dst) {
        (SocketAddr::V4(s), SocketAddr::V4(d)) => Some(encode_ipv4_udp(*s.ip(), s.port(), *d.ip(), d.port(), payload)),
        (SocketAddr::V6(s), SocketAddr::V6(d)) => Some(encode_ipv6_udp(*s.ip(), s.port(), *d.ip(), d.port(), payload)),
        _ => None,
    }
}

fn encode_ipv4_udp(src_ip: Ipv4Addr, src_port: u16, dst_ip: Ipv4Addr, dst_port: u16, payload: &[u8]) -> Vec<u8> {
    let udp_len = (8 + payload.len()) as u16;
    let total_len = (20 + 8 + payload.len()) as u16;
    let mut pkt = Vec::with_capacity(usize::from(total_len));

    pkt.extend_from_slice(&[0x45, 0x00]); // Version 4, IHL 5 (20 bytes)
    pkt.extend_from_slice(&total_len.to_be_bytes());
    pkt.extend_from_slice(&[0x00, 0x00, 0x40, 0x00, 64, PROTO_UDP, 0x00, 0x00]);
    pkt.extend_from_slice(&src_ip.octets());
    pkt.extend_from_slice(&dst_ip.octets());

    let hdr_csum = checksum(&[&pkt[0..20]]);
    pkt[10..12].copy_from_slice(&hdr_csum.to_be_bytes());

    let udp_len_be = udp_len.to_be_bytes();
    pkt.extend_from_slice(&src_port.to_be_bytes());
    pkt.extend_from_slice(&dst_port.to_be_bytes());
    pkt.extend_from_slice(&udp_len_be);
    let udp_csum = udp_checksum(&[
        &src_ip.octets(),
        &dst_ip.octets(),
        &[0, PROTO_UDP],
        &udp_len_be,
        &pkt[20..26],
        payload,
    ]);
    pkt.extend_from_slice(&udp_csum.to_be_bytes());
    pkt.extend_from_slice(payload);
    pkt
}

fn encode_ipv6_udp(src_ip: Ipv6Addr, src_port: u16, dst_ip: Ipv6Addr, dst_port: u16, payload: &[u8]) -> Vec<u8> {
    let udp_len = (8 + payload.len()) as u16;
    let mut pkt = Vec::with_capacity(40 + usize::from(udp_len));

    pkt.extend_from_slice(&[0x60, 0x00, 0x00, 0x00]);
    pkt.extend_from_slice(&udp_len.to_be_bytes());
    pkt.extend_from_slice(&[PROTO_UDP, 64]);
    pkt.extend_from_slice(&src_ip.octets());
    pkt.extend_from_slice(&dst_ip.octets());

    pkt.extend_from_slice(&src_port.to_be_bytes());
    pkt.extend_from_slice(&dst_port.to_be_bytes());
    pkt.extend_from_slice(&udp_len.to_be_bytes());
    let upper_len_be = u32::from(udp_len).to_be_bytes();
    let csum = udp_checksum(&[
        &src_ip.octets(),
        &dst_ip.octets(),
        &upper_len_be,
        &[0, 0, 0, PROTO_UDP],
        &pkt[40..46],
        payload,
    ]);
    pkt.extend_from_slice(&csum.to_be_bytes());
    pkt.extend_from_slice(payload);
    pkt
}

pub fn decode_ip_packet(raw: &[u8]) -> DecodedIpPacket {
    let Some(&first) = raw.first() else { return DecodedIpPacket::Ignored };
    match first >> 4 {
        4 => decode_ipv4(raw),
        6 => decode_ipv6(raw),
        _ => DecodedIpPacket::Ignored,
    }
}

fn decode_ipv4(raw: &[u8]) -> DecodedIpPacket {
    if raw.len() < 20 {
        return DecodedIpPacket::Ignored;
    }
    let ihl = usize::from(raw[0] & 0x0f) * 4;
    let total_len = usize::from(u16::from_be_bytes([raw[2], raw[3]]));
    if ihl < 20 || total_len < ihl || raw.len() < total_len {
        return DecodedIpPacket::Ignored;
    }
    if (u16::from_be_bytes([raw[6], raw[7]]) & 0x3fff) != 0 {
        return DecodedIpPacket::Ignored;
    }
    let proto = raw[9];
    let src_ip = Ipv4Addr::new(raw[12], raw[13], raw[14], raw[15]);
    let dst_ip = Ipv4Addr::new(raw[16], raw[17], raw[18], raw[19]);
    let body = &raw[ihl..total_len];

    match proto {
        PROTO_UDP if body.len() >= 8 => {
            let src_port = u16::from_be_bytes([body[0], body[1]]);
            let dst_port = u16::from_be_bytes([body[2], body[3]]);
            let udp_len = usize::from(u16::from_be_bytes([body[4], body[5]]));
            if udp_len < 8 || body.len() < udp_len {
                return DecodedIpPacket::Ignored;
            }
            DecodedIpPacket::Udp {
                src: SocketAddr::new(IpAddr::V4(src_ip), src_port),
                dst: SocketAddr::new(IpAddr::V4(dst_ip), dst_port),
                payload: Bytes::copy_from_slice(&body[8..udp_len]),
            }
        }
        PROTO_ICMPV4 if body.len() >= 8 && body[0] == 8 && body[1] == 0 => {
            let mut reply = Vec::with_capacity(20 + body.len());
            let reply_len = (20 + body.len()) as u16;
            reply.extend_from_slice(&[0x45, 0x00]);
            reply.extend_from_slice(&reply_len.to_be_bytes());
            reply.extend_from_slice(&[0x00, 0x00, 0x40, 0x00, 64, PROTO_ICMPV4, 0x00, 0x00]);
            reply.extend_from_slice(&dst_ip.octets());
            reply.extend_from_slice(&src_ip.octets());
            let ip_csum = checksum(&[&reply[0..20]]);
            reply[10..12].copy_from_slice(&ip_csum.to_be_bytes());

            reply.extend_from_slice(&[0, 0, 0, 0]); // Echo Reply
            reply.extend_from_slice(&body[4..]);
            let icmp_csum = checksum(&[&reply[20..]]);
            reply[22..24].copy_from_slice(&icmp_csum.to_be_bytes());
            DecodedIpPacket::ReplyPacket(reply)
        }
        _ => DecodedIpPacket::Ignored,
    }
}

fn decode_ipv6(raw: &[u8]) -> DecodedIpPacket {
    if raw.len() < 40 {
        return DecodedIpPacket::Ignored;
    }
    let payload_len = usize::from(u16::from_be_bytes([raw[4], raw[5]]));
    if raw.len() < 40 + payload_len {
        return DecodedIpPacket::Ignored;
    }
    let next_hdr = raw[6];
    let src_ip = Ipv6Addr::from(<[u8; 16]>::try_from(&raw[8..24]).expect("16B"));
    let dst_ip = Ipv6Addr::from(<[u8; 16]>::try_from(&raw[24..40]).expect("16B"));
    let body = &raw[40..40 + payload_len];

    match next_hdr {
        PROTO_UDP if body.len() >= 8 => {
            let src_port = u16::from_be_bytes([body[0], body[1]]);
            let dst_port = u16::from_be_bytes([body[2], body[3]]);
            let udp_len = usize::from(u16::from_be_bytes([body[4], body[5]]));
            if udp_len < 8 || body.len() < udp_len {
                return DecodedIpPacket::Ignored;
            }
            DecodedIpPacket::Udp {
                src: SocketAddr::new(IpAddr::V6(src_ip), src_port),
                dst: SocketAddr::new(IpAddr::V6(dst_ip), dst_port),
                payload: Bytes::copy_from_slice(&body[8..udp_len]),
            }
        }
        PROTO_ICMPV6 if body.len() >= 8 && body[0] == 128 && body[1] == 0 => {
            let mut reply = Vec::with_capacity(40 + body.len());
            reply.extend_from_slice(&[0x60, 0x00, 0x00, 0x00]);
            reply.extend_from_slice(&(body.len() as u16).to_be_bytes());
            reply.extend_from_slice(&[PROTO_ICMPV6, 64]);
            reply.extend_from_slice(&dst_ip.octets());
            reply.extend_from_slice(&src_ip.octets());

            let mut icmp = Vec::with_capacity(body.len());
            icmp.extend_from_slice(&[129, 0, 0, 0]); // Echo Reply
            icmp.extend_from_slice(&body[4..]);
            let upper_len_be = (icmp.len() as u32).to_be_bytes();
            let csum = checksum(&[
                &dst_ip.octets(),
                &src_ip.octets(),
                &upper_len_be,
                &[0, 0, 0, PROTO_ICMPV6],
                &icmp,
            ]);
            icmp[2..4].copy_from_slice(&csum.to_be_bytes());
            reply.extend_from_slice(&icmp);
            DecodedIpPacket::ReplyPacket(reply)
        }
        _ => DecodedIpPacket::Ignored,
    }
}

/// RFC 1071 16-bit ones' complement checksum across contiguous even-aligned header slices followed by payload.
fn checksum(parts: &[&[u8]]) -> u16 {
    let mut sum = 0u32;
    for part in parts {
        let (chunks, remainder) = part.as_chunks::<2>();
        for &chunk in chunks {
            sum += u32::from(u16::from_be_bytes(chunk));
        }
        if let &[odd] = remainder {
            sum += u32::from(odd) << 8;
        }
    }
    while (sum >> 16) != 0 {
        sum = (sum & 0xffff) + (sum >> 16);
    }
    !(sum as u16)
}

fn udp_checksum(parts: &[&[u8]]) -> u16 {
    match checksum(parts) {
        0 => 0xffff,
        csum => csum,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ipv4_and_ipv6_udp_roundtrip_with_wireguard_padding() {
        let s4 = SocketAddr::new(IpAddr::V4(Ipv4Addr::new(100, 64, 0, 1)), 51234);
        let d4 = SocketAddr::new(IpAddr::V4(Ipv4Addr::new(100, 64, 0, 2)), 5988);
        let mut pkt = encode_udp_packet(s4, d4, b"quic-datagram").unwrap();
        assert_eq!(checksum(&[&pkt[0..20]]), 0);
        pkt.resize((pkt.len() + 15) & !15, 0);
        assert_eq!(
            decode_ip_packet(&pkt),
            DecodedIpPacket::Udp { src: s4, dst: d4, payload: Bytes::from_static(b"quic-datagram") }
        );

        let s6 = SocketAddr::new(IpAddr::V6(Ipv6Addr::new(0xfd7a, 0x115c, 0xa1e0, 0, 0, 0, 0, 1)), 51234);
        let d6 = SocketAddr::new(IpAddr::V6(Ipv6Addr::new(0xfd7a, 0x115c, 0xa1e0, 0, 0, 0, 0, 2)), 5988);
        let mut pkt6 = encode_udp_packet(s6, d6, b"quic-v6").unwrap();
        pkt6.resize((pkt6.len() + 15) & !15, 0);
        assert_eq!(
            decode_ip_packet(&pkt6),
            DecodedIpPacket::Udp { src: s6, dst: d6, payload: Bytes::from_static(b"quic-v6") }
        );
    }
}
