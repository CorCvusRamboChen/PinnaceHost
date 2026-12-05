//! The data plane: packets over DERP and UDP, WireGuard, and the overlay socket QUIC runs on.

use std::fmt::{self, Debug, Formatter};
use std::io::{self, IoSliceMut};
use std::net::{IpAddr, Ipv6Addr, SocketAddr};
use std::pin::Pin;
use std::sync::Arc;
use std::task::{Context, Poll};
use std::time::Duration;

use bytes::Bytes;
use quinn::udp::{RecvMeta, Transmit};
use quinn::{AsyncUdpSocket, UdpPoller};
use tokio::net::UdpSocket;
use tokio::sync::mpsc;

use crate::transport::{Inbound, InboundQueue, PORT, Writable, binding_response};

use super::derp::{self, DerpEvent, DerpHandle};
use super::ip_udp::{DecodedIpPacket, decode_ip_packet, udp_packet_len, write_udp_packet};
use super::peer::{InboundPath, OutboundPath, remember_endpoint};
use super::probe::{GENEVE_PROTO_WG, decode_geneve, encode_geneve_header, source_probe_key, wrap_geneve};
use super::wireguard::{self, WgInputOutcome, initiation_sender_key, receiver_index_of_packet};
use super::{CLIENT_PORT, MAX_OWN_ENDPOINTS, TailnetNode};

/// Probes refresh a direct path this often, and a peer relay path this often, while traffic flows over them.
const DIRECT_REFRESH: Duration = Duration::from_secs(25);
const RELAY_REFRESH: Duration = Duration::from_secs(10);

impl TailnetNode {
    pub(super) fn derp_client(&self, region_id: u16, preferred: bool) -> Option<DerpHandle> {
        let mut st = self.lock_overlay();
        let target = if region_id != 0 { region_id } else { st.preferred_derp };
        if target == 0 {
            return None;
        }
        if let Some(existing) = st.derp_clients.get(&target) {
            if !existing.is_closed() {
                if preferred {
                    existing.set_preferred(true);
                }
                return Some(existing.clone());
            }
            st.derp_clients.remove(&target);
        }
        let region = st.derp_map.regions.get(&target)?.clone();
        let is_pref = preferred || st.preferred_derp == target;
        let handle = derp::spawn_region(region, self.node_key.clone(), is_pref, self.derp_ev_tx.clone());
        st.derp_clients.insert(target, handle.clone());
        Some(handle)
    }

    pub(super) fn send_via_derp(&self, region_id: u16, dst_key: [u8; 32], data: Bytes) {
        if let Some(handle) = self.derp_client(region_id, false) {
            let _ = handle.try_send_packet(dst_key, data);
        }
    }

    pub(super) fn send_udp_nowait(&self, dst: SocketAddr, bytes: Bytes) {
        let sock = match dst {
            SocketAddr::V4(_) => self.udp4.as_ref(),
            SocketAddr::V6(_) => self.udp6.as_ref(),
        };
        let Some(sock) = sock else { return };
        match sock.try_send_to(&bytes, dst) {
            Ok(_) => {}
            Err(err) if err.kind() == io::ErrorKind::WouldBlock => {
                let sock = Arc::clone(sock);
                tokio::spawn(async move {
                    let _ = sock.send_to(&bytes, dst).await;
                });
            }
            Err(_) => {}
        }
    }

    fn send_overlay_udp(&self, src: SocketAddr, dst: SocketAddr, payload: &[u8]) -> io::Result<()> {
        let ip_len = udp_packet_len(src, dst, payload.len())
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "IP family mismatch or packet too large"))?;

        let (peer_nk, outbound, wg_pkts, refresh_probe) = {
            let mut st = self.lock_overlay();
            let Some(&nk) = st.by_ip.get(&dst.ip()) else {
                return Err(io::Error::new(io::ErrorKind::AddrNotAvailable, "unknown Tailnet peer IP"));
            };
            let Some(slot) = st.peers.get_mut(&nk) else {
                return Err(io::Error::new(io::ErrorKind::AddrNotAvailable, "missing Tailnet peer slot"));
            };
            let outbound = slot.outbound_path(None);
            let relay_hdr;
            let prefix: &[u8] = match outbound {
                OutboundPath::Relay { vni, .. } => {
                    relay_hdr = encode_geneve_header(false, GENEVE_PROTO_WG, vni);
                    &relay_hdr
                }
                OutboundPath::Direct(_) | OutboundPath::Derp(_) => &[],
            };
            let wg_pkts = slot
                .wg
                .encapsulate_with(prefix, ip_len, |buf| write_udp_packet(buf, src, dst, payload))
                .map_err(|e| io::Error::other(e.to_string()))?;
            let refresh = match outbound {
                OutboundPath::Direct(_) => slot.last_probe.is_none_or(|t| t.elapsed() >= DIRECT_REFRESH),
                OutboundPath::Relay { .. } => slot.last_probe.is_none_or(|t| t.elapsed() >= RELAY_REFRESH),
                // As `trigger_probe` would decide, without it locking the overlay again for every packet on DERP.
                OutboundPath::Derp(_) => slot.last_probe.is_none_or(|t| t.elapsed() >= slot.probe_gap),
            };
            (nk, outbound, wg_pkts, refresh)
        };

        for pkt in wg_pkts {
            match outbound {
                OutboundPath::Direct(addr) | OutboundPath::Relay { addr, .. } => self.send_udp_nowait(addr, pkt),
                OutboundPath::Derp(home_derp) => self.send_via_derp(home_derp, peer_nk, pkt),
            }
        }
        if refresh_probe {
            self.trigger_probe(peer_nk, false);
        }
        Ok(())
    }

    pub(super) async fn run_dataplane_loop(self: Arc<Self>, mut derp_ev_rx: mpsc::Receiver<DerpEvent>) {
        let mut closed = self.closed.subscribe();
        let mut buf4 = vec![0u8; 65_536];
        let mut buf6 = vec![0u8; 65_536];

        loop {
            tokio::select! {
                _ = closed.changed() => if *closed.borrow() { return },
                res4 = recv_optional(&self.udp4, &mut buf4), if self.udp4.is_some() => {
                    if let Ok((len, src)) = res4 {
                        self.handle_inbound_raw(&buf4[..len], Some(src), None);
                    }
                }
                res6 = recv_optional(&self.udp6, &mut buf6), if self.udp6.is_some() => {
                    if let Ok((len, src)) = res6 {
                        self.handle_inbound_raw(&buf6[..len], Some(src), None);
                    }
                }
                Some(ev) = derp_ev_rx.recv() => {
                    match ev {
                        DerpEvent::Packet { region_id, src_key, data } => {
                            self.handle_inbound_raw(&data, None, Some((region_id, src_key)));
                        }
                        DerpEvent::Disconnected { region_id } => {
                            let reconnect_home = {
                                let mut st = self.lock_overlay();
                                if st.derp_clients.get(&region_id).is_some_and(DerpHandle::is_closed) {
                                    st.derp_clients.remove(&region_id);
                                }
                                st.preferred_derp == region_id && !st.derp_clients.contains_key(&region_id)
                            };
                            if reconnect_home {
                                let node = Arc::clone(&self);
                                tokio::spawn(async move {
                                    tokio::time::sleep(Duration::from_secs(2)).await;
                                    let _ = node.derp_client(region_id, true);
                                });
                            }
                        }
                    }
                }
            }
        }
    }

    fn handle_inbound_raw(
        self: &Arc<Self>,
        pkt: &[u8],
        udp_src: Option<SocketAddr>,
        derp_src: Option<(u16, [u8; 32])>,
    ) {
        if let Some(src_addr) = udp_src {
            if let Some((_, mapped)) = binding_response(pkt) {
                let added = remember_endpoint(&mut self.lock_overlay().our_endpoints, mapped, MAX_OWN_ENDPOINTS);
                if added {
                    self.map_update_notify.notify_one();
                }
                return;
            }
            if let Some(gp) = decode_geneve(pkt) {
                self.handle_inbound_geneve(gp, src_addr);
                return;
            }
        }

        if let Some(sender_disco) = source_probe_key(pkt) {
            self.handle_inbound_probe(sender_disco, pkt, udp_src, derp_src);
            return;
        }

        let path = match (udp_src, derp_src) {
            (Some(addr), _) => InboundPath::DirectUdp(addr),
            (None, Some((region_id, src_key))) => InboundPath::Derp { region_id, src_key },
            (None, None) => return,
        };
        self.handle_inbound_wireguard(pkt, path);
    }

    pub(super) fn handle_inbound_wireguard(&self, pkt: &[u8], path: InboundPath) {
        let peer_nk = match path {
            InboundPath::Derp { src_key, .. } => Some(src_key),
            InboundPath::DirectUdp(_) | InboundPath::RelayUdp { .. } => {
                if let Some(local_idx) = receiver_index_of_packet(pkt) {
                    let st = self.lock_overlay();
                    st.peers
                        .iter()
                        .find(|(_, slot)| slot.wg.owns_local_index(local_idx))
                        .map(|(nk, _)| *nk)
                } else {
                    initiation_sender_key(&self.node_key, pkt)
                }
            }
        };
        let Some(nk) = peer_nk else { return };

        let (outcome, outbound, route_target) = {
            let mut st = self.lock_overlay();
            let Some(slot) = st.peers.get_mut(&nk) else { return };
            let Ok(outcome) = slot.wg.decapsulate(pkt) else { return };
            let derp_override = match path {
                InboundPath::DirectUdp(addr) => {
                    slot.set_direct_addr(addr);
                    None
                }
                InboundPath::RelayUdp { addr, vni } => {
                    slot.activate_relay(addr, vni);
                    None
                }
                InboundPath::Derp { region_id, .. } => Some(region_id),
            };
            let outbound = slot.outbound_path(derp_override);

            let mut extra_replies = wireguard::WgOutbound::default();
            let mut delivery = None;
            if let WgInputOutcome::IpPacket { ref packet, .. } = outcome
                && !packet.is_empty()
            {
                match decode_ip_packet(packet) {
                    DecodedIpPacket::ReplyPacket(icmp_reply) => {
                        if let Ok(enc) = slot.wg.encapsulate(&icmp_reply) {
                            extra_replies = enc;
                        }
                    }
                    DecodedIpPacket::Udp { src, dst, payload } => {
                        let valid_src = match src.ip() {
                            IpAddr::V4(v4) => slot.info.ipv4 == Some(v4),
                            IpAddr::V6(v6) => slot.info.ipv6 == Some(v6),
                        };
                        if valid_src {
                            let target_tx = match dst.port() {
                                CLIENT_PORT => st.client_socket.clone(),
                                PORT => st.host_socket.clone(),
                                _ => None,
                            };
                            if let Some(tx) = target_tx {
                                // The overlay socket is dual-stack, so quinn sees IPv4 as mapped IPv6.
                                let from = SocketAddr::new(to_dual(src.ip()), src.port());
                                delivery = Some((tx, Inbound { payload, from, to: Some(to_dual(dst.ip())) }));
                            }
                        }
                    }
                    DecodedIpPacket::Ignored => {}
                }
            }
            let mut sends = match outcome {
                WgInputOutcome::IpPacket { to_send, .. } | WgInputOutcome::Control { to_send } => to_send,
            };
            sends.extend(extra_replies);
            (sends, outbound, delivery)
        };

        for wire_pkt in outcome {
            match outbound {
                OutboundPath::Direct(addr) => self.send_udp_nowait(addr, wire_pkt),
                OutboundPath::Relay { addr, vni } => {
                    let wrapped = Bytes::from(wrap_geneve(false, GENEVE_PROTO_WG, vni, &wire_pkt));
                    self.send_udp_nowait(addr, wrapped);
                }
                OutboundPath::Derp(region) => self.send_via_derp(region, nk, wire_pkt),
            }
        }
        if let Some((tx, dgram)) = route_target {
            let _ = tx.try_send(dgram);
        }
    }
}

async fn recv_optional(sock: &Option<Arc<UdpSocket>>, buf: &mut [u8]) -> io::Result<(usize, SocketAddr)> {
    match sock {
        Some(s) => s.recv_from(buf).await,
        None => std::future::pending().await,
    }
}

fn to_dual(ip: IpAddr) -> IpAddr {
    match ip {
        IpAddr::V4(v4) => IpAddr::V6(v4.to_ipv6_mapped()),
        IpAddr::V6(v6) => IpAddr::V6(v6),
    }
}

/// Userspace `quinn::AsyncUdpSocket` backed by `TailnetNode` (`CLIENT_PORT` for outgoing dials, `PORT` for listener).
pub(super) struct OverlaySocket {
    pub(super) node: Arc<TailnetNode>,
    pub(super) port: u16,
    pub(super) inbound: InboundQueue,
}

impl Debug for OverlaySocket {
    fn fmt(&self, f: &mut Formatter<'_>) -> fmt::Result {
        f.debug_struct("OverlaySocket").field("port", &self.port).finish()
    }
}

impl AsyncUdpSocket for OverlaySocket {
    fn create_io_poller(self: Arc<Self>) -> Pin<Box<dyn UdpPoller>> {
        Box::pin(Writable)
    }

    fn try_send(&self, transmit: &Transmit) -> io::Result<()> {
        let dst = SocketAddr::new(transmit.destination.ip().to_canonical(), transmit.destination.port());
        let src_ip = match transmit.src_ip.map(|ip| ip.to_canonical()) {
            Some(ip) => ip,
            None => {
                let st = self.node.lock_overlay();
                match dst {
                    SocketAddr::V4(_) => IpAddr::V4(
                        st.persisted
                            .ipv4
                            .ok_or_else(|| io::Error::new(io::ErrorKind::AddrNotAvailable, "no Tailnet IPv4"))?,
                    ),
                    SocketAddr::V6(_) => IpAddr::V6(
                        st.persisted
                            .ipv6
                            .ok_or_else(|| io::Error::new(io::ErrorKind::AddrNotAvailable, "no Tailnet IPv6"))?,
                    ),
                }
            }
        };
        self.node
            .send_overlay_udp(SocketAddr::new(src_ip, self.port), dst, transmit.contents)
    }

    fn poll_recv(&self, cx: &mut Context, bufs: &mut [IoSliceMut<'_>], meta: &mut [RecvMeta]) -> Poll<io::Result<usize>> {
        self.inbound.poll_recv(cx, bufs, meta)
    }

    fn local_addr(&self) -> io::Result<SocketAddr> {
        Ok(SocketAddr::new(IpAddr::V6(Ipv6Addr::UNSPECIFIED), self.port))
    }
}
