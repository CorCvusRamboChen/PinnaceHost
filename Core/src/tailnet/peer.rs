//! What the node knows of one peer: its WireGuard session and its direct, relay and DERP paths.

use std::net::SocketAddr;
use std::sync::Arc;
use std::time::{Duration, Instant};

use tokio::sync::Notify;

use crate::transport::{self, PathKind};

use super::control::PeerInfo;
use super::keys::PrivateKey;
use super::probe::RelayEndpoint;
use super::wireguard::WgPeerSession;
use super::{PROBE_COOLDOWN, is_private_lan_ip};

const DIRECT_PATH_TTL: Duration = Duration::from_secs(40);

#[derive(Clone, Copy)]
pub(super) struct ActiveRelay {
    pub(super) server_disco: [u8; 32],
    pub(super) addr: SocketAddr,
    pub(super) vni: u32,
    pub(super) lamport_id: u64,
    pub(super) steady_ttl: Duration,
    pub(super) last_seen: Instant,
}

pub(super) struct PendingRelayBind {
    pub(super) endpoint: RelayEndpoint,
    pub(super) generation: u32,
    pub(super) started_at: Instant,
    pub(super) bound_addr: Option<SocketAddr>,
}

impl PendingRelayBind {
    pub(super) fn is_fresh(&self) -> bool {
        self.started_at.elapsed() < Duration::from_nanos(self.endpoint.bind_lifetime_ns)
    }
}

#[derive(Clone, Copy)]
pub(super) enum OutboundPath {
    Direct(SocketAddr),
    Relay { addr: SocketAddr, vni: u32 },
    Derp(u16),
}

#[derive(Clone, Copy)]
pub(super) enum InboundPath {
    DirectUdp(SocketAddr),
    RelayUdp { addr: SocketAddr, vni: u32 },
    Derp { region_id: u16, src_key: [u8; 32] },
}

pub(super) struct PeerSlot {
    pub(super) info: PeerInfo,
    pub(super) wg: WgPeerSession,
    pub(super) best_udp: Option<(SocketAddr, Instant)>,
    pub(super) best_relay: Option<ActiveRelay>,
    pub(super) pending_binds: Vec<PendingRelayBind>,
    pub(super) alloc_gen: u32,
    pub(super) last_relay_alloc: Option<Instant>,
    pub(super) last_probe: Option<Instant>,
    /// The time to the next probe round allowed, `PROBE_COOLDOWN` and up (see `PROBE_BACKOFF_MAX`).
    pub(super) probe_gap: Duration,
    pub(super) cached_path: PathKind,
    pub(super) path_watchers: Vec<transport::PathUpdater>,
    pub(super) direct_notify: Arc<Notify>,
}

impl PeerSlot {
    pub(super) fn new(our_node_key: PrivateKey, info: PeerInfo) -> Self {
        Self {
            wg: WgPeerSession::new(our_node_key, info.node_key),
            info,
            best_udp: None,
            best_relay: None,
            pending_binds: Vec::new(),
            alloc_gen: 0,
            last_relay_alloc: None,
            last_probe: None,
            probe_gap: PROBE_COOLDOWN,
            cached_path: PathKind::Relayed,
            path_watchers: Vec::new(),
            direct_notify: Arc::new(Notify::new()),
        }
    }

    pub(super) fn active_direct_addr(&self) -> Option<SocketAddr> {
        self.best_udp
            .and_then(|(addr, at)| (at.elapsed() < DIRECT_PATH_TTL).then_some(addr))
    }

    pub(super) fn active_relay(&self) -> Option<ActiveRelay> {
        self.best_relay.filter(|r| r.last_seen.elapsed() < r.steady_ttl)
    }

    pub(super) fn current_path_kind(&self) -> PathKind {
        match self.active_direct_addr() {
            Some(addr) if is_private_lan_ip(addr.ip()) => PathKind::Lan,
            Some(_) => PathKind::Punched,
            None if self.active_relay().is_some() => PathKind::PeerRelay,
            None => PathKind::Relayed,
        }
    }

    fn sync_path(&mut self) {
        let next = self.current_path_kind();
        if next != self.cached_path {
            self.cached_path = next;
            self.probe_gap = PROBE_COOLDOWN;
            self.path_watchers.retain(|w| w.set(next));
        }
    }

    pub(super) fn set_direct_addr(&mut self, addr: SocketAddr) {
        self.best_udp = Some((addr, Instant::now()));
        self.direct_notify.notify_waiters();
        self.sync_path();
    }

    pub(super) fn outbound_path(&mut self, derp_override: Option<u16>) -> OutboundPath {
        self.sync_path();
        if let Some(addr) = self.active_direct_addr() {
            OutboundPath::Direct(addr)
        } else if let Some(relay) = self.active_relay() {
            OutboundPath::Relay { addr: relay.addr, vni: relay.vni }
        } else {
            OutboundPath::Derp(derp_override.unwrap_or(self.info.home_derp))
        }
    }

    pub(super) fn activate_relay(&mut self, addr: SocketAddr, vni: u32) {
        let now = Instant::now();
        if let Some(cur) = self.best_relay.as_mut()
            && cur.vni == vni
        {
            cur.addr = addr;
            cur.last_seen = now;
            self.sync_path();
            return;
        }
        self.pending_binds.retain(PendingRelayBind::is_fresh);
        let Some(idx) = self.pending_binds.iter().position(|b| b.endpoint.vni == vni) else {
            return;
        };
        let b = &self.pending_binds[idx];
        let candidate = ActiveRelay {
            server_disco: b.endpoint.server_disco,
            addr,
            vni,
            lamport_id: b.endpoint.lamport_id,
            steady_ttl: Duration::from_nanos(b.endpoint.steady_lifetime_ns),
            last_seen: now,
        };
        let replace = match self.active_relay() {
            None => true,
            Some(cur) if cur.server_disco == candidate.server_disco => candidate.lamport_id >= cur.lamport_id,
            Some(_) => true,
        };
        if replace {
            self.best_relay = Some(candidate);
        }
        self.pending_binds.swap_remove(idx);
        self.sync_path();
    }
}

/// Adds `addr` to the front of `list` unless it is there already, keeping at most `cap`: the oldest public endpoint
/// goes first, as a mapping from an earlier network rarely works again, and LAN endpoints, which a NAT doesn't churn,
/// go only when nothing else is left to drop. True when it was added.
pub(super) fn remember_endpoint(list: &mut Vec<SocketAddr>, addr: SocketAddr, cap: usize) -> bool {
    if list.contains(&addr) {
        return false;
    }
    list.insert(0, addr);
    while list.len() > cap {
        let drop = list[1..].iter().rposition(|ep| !is_private_lan_ip(ep.ip())).map_or(list.len() - 1, |at| at + 1);
        list.remove(drop);
    }
    true
}

#[cfg(test)]
mod tests {
    use std::net::{IpAddr, Ipv4Addr};

    use super::*;

    #[test]
    fn remembered_endpoints_stay_bounded_newest_first_lan_last_to_go() {
        let lan: SocketAddr = "192.168.1.5:41641".parse().unwrap();
        let mut list = vec![lan];
        for port in 0..20u16 {
            let public = SocketAddr::new(IpAddr::V4(Ipv4Addr::new(203, 0, 113, 7)), 40_000 + port);
            assert!(remember_endpoint(&mut list, public, 4));
            assert!(!remember_endpoint(&mut list, public, 4));
        }
        assert_eq!(list.len(), 4);
        assert_eq!(list[0].port(), 40_019);
        assert!(list.contains(&lan), "a LAN endpoint outlives public mappings: {list:?}");
    }
}
