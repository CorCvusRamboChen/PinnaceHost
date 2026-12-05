//! Embedded pure-Rust userspace Tailscale subset (`ts2021` + `DERP` v2 + `Disco` + `WireGuard` + thin IP/UDP).
//!
//! Runs completely inside the app process without `NEPacketTunnelProvider`, TUN devices, root privileges, or Go FFI,
//! while remaining wire-compatible with both embedded Pinnace peers and official `tailscaled` installations.

mod control;
mod derp;
mod ip_udp;
mod keys;
mod noise;
mod probe;
mod tls_http;
mod wireguard;

use std::collections::HashMap;
use std::fmt::{self, Debug, Formatter};
use std::io::{self, IoSliceMut};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::pin::Pin;
use std::sync::{Arc, Mutex, PoisonError};
use std::task::{Context, Poll};
use std::time::{Duration, Instant};

use bytes::Bytes;
use quinn::udp::{RecvMeta, Transmit};
use quinn::{AsyncUdpSocket, UdpPoller};
use rand::RngCore;
use tokio::net::UdpSocket;
use tokio::sync::{Notify, mpsc, watch};
use tokio::task::{JoinHandle, JoinSet};

use crate::identity::Identity;
use crate::tls::{self, AcceptedKeys};
use crate::transport::{self, Answerer, Connection, PORT, PathKind};

use control::{ControlSession, NetMapSnapshot, PeerInfo, RELAY_CAPABLE_VERSION};
use derp::{DerpEvent, DerpHandle, DerpMap};
use ip_udp::{DecodedIpPacket, decode_ip_packet, udp_packet_len, write_udp_packet};
pub use keys::generate_machine_key;
use keys::{PrivateKey, TailnetState};
use probe::{
    GENEVE_PROTO_DISCO, GENEVE_PROTO_WG, GenevePacket, ProbeMessage, RelayBindCommon, RelayEndpoint,
    build_stun_request, decode_geneve, encode_geneve_header, local_lan_endpoints, parse_stun_reply,
    source_probe_key, wrap_geneve,
};
use wireguard::{WgInputOutcome, WgPeerSession, initiation_sender_key, receiver_index_of_packet};

const DIRECT_PATH_TTL: Duration = Duration::from_secs(40);
/// The least time between two probe rounds to one peer. While a peer is reached only through DERP, the gap doubles
/// after each round up to `PROBE_BACKOFF_MAX`, and falls back to this once its path changes or a dial asks for it: a
/// whole stream over DERP used to ping every endpoint and send a CallMeMaybe every 1.2 s on both ends.
const PROBE_COOLDOWN: Duration = Duration::from_millis(1200);
const PROBE_BACKOFF_MAX: Duration = Duration::from_secs(15);
/// Probes refresh a direct path this often, and a peer relay path this often, while traffic flows over them.
const DIRECT_REFRESH: Duration = Duration::from_secs(25);
const RELAY_REFRESH: Duration = Duration::from_secs(10);
/// At most this many of our own endpoints are advertised, and this many of a peer's pinged: newest first, so stale
/// mappings from earlier networks don't pile up for every probe round to ping.
const MAX_OWN_ENDPOINTS: usize = 8;
const MAX_PEER_ENDPOINTS: usize = 12;
const RELAY_ALLOC_COOLDOWN: Duration = Duration::from_secs(5);
const MAX_RELAY_CANDIDATES_PER_PROBE: usize = 2;
const DIRECT_WAIT_WINDOW: Duration = Duration::from_millis(1200);
const DIRECT_DIAL_TIMEOUT: Duration = Duration::from_millis(3500);
const RELAY_DIAL_TIMEOUT: Duration = Duration::from_secs(8);
const NETMAP_READY_WAIT: Duration = Duration::from_secs(6);
const LOGIN_POLL_INTERVAL: Duration = Duration::from_millis(800);
const LOGIN_WAIT_TIMEOUT: Duration = Duration::from_secs(600);
const SOCKET_QUEUE: usize = 256;
const CLIENT_PORT: u16 = 41_588;

#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error(transparent)]
    Io(#[from] io::Error),
    #[error("TLS error: {0}")]
    Tls(String),
    #[error("Tailscale protocol error: {0}")]
    Protocol(String),
    #[error("Tailscale crypto error: {0}")]
    Crypto(String),
    #[error("{0}")]
    Auth(String),
    #[error("Tailscale state error: {0}")]
    State(String),
    #[error(transparent)]
    Transport(#[from] transport::Error),
    #[error("closed")]
    Closed,
}

impl From<rustls::Error> for Error {
    fn from(err: rustls::Error) -> Self {
        Self::Tls(err.to_string())
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct TailnetStatus {
    pub connected: bool,
    pub account: String,
    pub ipv4: String,
    pub preferred_derp: u16,
    pub peer_count: u32,
    pub error: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TailnetPeer {
    pub ip: String,
    pub name: String,
    pub os: String,
    pub online: bool,
    pub same_user: bool,
    pub is_pinnace: bool,
}

/// Interactive browser OAuth registration handle: gives `auth_url` right away, then `wait_authorized` blocks on H2
/// until the user approves in the browser and returns the serialized `TailnetState` JSON.
pub struct LoginSession {
    auth_url: String,
    authorized_immediately: bool,
    control: ControlSession,
    state: TailnetState,
    node_pub: [u8; 32],
}

impl LoginSession {
    pub async fn start(
        control_url: Option<&str>,
        hostname: &str,
        machine_key_hex: Option<&str>,
    ) -> Result<Self, Error> {
        let mut state = TailnetState::new(control_url, hostname, machine_key_hex);
        let machine_key = state.machine_key()?;
        let node_pub = state.node_key()?.public_bytes();
        let control = ControlSession::connect(&state.control_url, &machine_key).await?;
        let resp = control.register(&state, &node_pub, None, "", false).await?;
        if !resp.login.login_name.is_empty() {
            state.login_name = resp.login.login_name;
        }
        let authorized_immediately = resp.machine_authorized && resp.auth_url.is_empty();
        if !authorized_immediately && resp.auth_url.is_empty() {
            return Err(Error::Auth("Tailscale 服务器未返回登录链接".into()));
        }
        Ok(Self {
            auth_url: resp.auth_url,
            authorized_immediately,
            control,
            state,
            node_pub,
        })
    }

    pub fn auth_url(&self) -> &str {
        &self.auth_url
    }

    pub async fn wait_authorized(self) -> Result<String, Error> {
        self.wait_authorized_inner(LOGIN_POLL_INTERVAL, LOGIN_WAIT_TIMEOUT).await
    }

    async fn wait_authorized_inner(mut self, poll_interval: Duration, timeout: Duration) -> Result<String, Error> {
        if self.authorized_immediately {
            return self.state.to_json();
        }

        // 1. Try Followup long-poll first (completes immediately on single-instance Headscale or matching shard).
        match self
            .control
            .register(&self.state, &self.node_pub, None, &self.auth_url, false)
            .await
        {
            Ok(resp) if resp.machine_authorized || resp.auth_url.is_empty() => {
                if !resp.login.login_name.is_empty() {
                    self.state.login_name = resp.login.login_name;
                }
                return self.state.to_json();
            }
            Ok(_) => {}
            Err(err @ (Error::Auth(_) | Error::State(_) | Error::Crypto(_))) => return Err(err),
            Err(err) => {
                // On multi-shard controlplane, Followup before NodeKey is bound to a tailnet
                // can route to a different shard and return `HTTP 410: auth path not found`.
                log::info!("Tailscale register followup fell back to read-only map poll: {err}");
            }
        }

        // 2. Poll read-only `/machine/map` without mutating or invalidating `self.auth_url`.
        let machine_key = self.state.machine_key()?;
        let disco_pub = PrivateKey::generate().public_bytes();
        let deadline = Instant::now() + timeout;

        loop {
            match tokio::time::timeout(
                Duration::from_secs(10),
                self.control.probe_authorized(&self.state, &self.node_pub, &disco_pub),
            )
            .await
            {
                Ok(Ok(Some(snap))) => {
                    if let Some(v4) = snap.ipv4 {
                        self.state.ipv4 = Some(v4);
                    }
                    if let Some(v6) = snap.ipv6 {
                        self.state.ipv6 = Some(v6);
                    }
                    if !snap.login_name.is_empty() {
                        self.state.login_name = snap.login_name;
                    }
                    if !snap.domain.is_empty() {
                        self.state.tailnet_name = snap.domain;
                    }
                    return self.state.to_json();
                }
                Ok(Ok(None)) => {}
                Ok(Err(err @ Error::Auth(_))) => return Err(err),
                Ok(Err(_)) | Err(_) => {
                    if let Ok(Ok(reconnected)) = tokio::time::timeout(
                        Duration::from_secs(10),
                        ControlSession::connect(&self.state.control_url, &machine_key),
                    )
                    .await
                    {
                        self.control = reconnected;
                    }
                }
            }
            if Instant::now() >= deadline {
                return Err(Error::Auth("Tailscale 登录等待超时，请重试".into()));
            }
            tokio::time::sleep(poll_interval).await;
        }
    }
}

/// Registers headlessly using a pre-generated Tailscale / Headscale Auth Key (`tskey-auth-...`) and returns state JSON.
pub async fn login_with_auth_key(
    control_url: Option<&str>,
    hostname: &str,
    auth_key: &str,
    machine_key_hex: Option<&str>,
) -> Result<String, Error> {
    let mut state = TailnetState::new(control_url, hostname, machine_key_hex);
    let machine_key = state.machine_key()?;
    let node_pub = state.node_key()?.public_bytes();
    let control = ControlSession::connect(&state.control_url, &machine_key).await?;
    let resp = control
        .register(&state, &node_pub, Some(auth_key.trim()), "", false)
        .await?;
    if !resp.login.login_name.is_empty() {
        state.login_name = resp.login.login_name;
    }
    state.to_json()
}

#[derive(Clone, Copy)]
struct ActiveRelay {
    server_disco: [u8; 32],
    addr: SocketAddr,
    vni: u32,
    lamport_id: u64,
    steady_ttl: Duration,
    last_seen: Instant,
}

struct PendingRelayBind {
    endpoint: RelayEndpoint,
    generation: u32,
    started_at: Instant,
    bound_addr: Option<SocketAddr>,
}

impl PendingRelayBind {
    fn is_fresh(&self) -> bool {
        self.started_at.elapsed() < Duration::from_nanos(self.endpoint.bind_lifetime_ns)
    }
}

#[derive(Clone, Copy)]
enum OutboundPath {
    Direct(SocketAddr),
    Relay { addr: SocketAddr, vni: u32 },
    Derp(u16),
}

#[derive(Clone, Copy)]
enum InboundPath {
    DirectUdp(SocketAddr),
    RelayUdp { addr: SocketAddr, vni: u32 },
    Derp { region_id: u16, src_key: [u8; 32] },
}

struct PeerSlot {
    info: PeerInfo,
    wg: WgPeerSession,
    best_udp: Option<(SocketAddr, Instant)>,
    best_relay: Option<ActiveRelay>,
    pending_binds: Vec<PendingRelayBind>,
    alloc_gen: u32,
    last_relay_alloc: Option<Instant>,
    last_probe: Option<Instant>,
    /// The time to the next probe round allowed, `PROBE_COOLDOWN` and up (see `PROBE_BACKOFF_MAX`).
    probe_gap: Duration,
    cached_path: PathKind,
    path_watchers: Vec<transport::PathUpdater>,
    direct_notify: Arc<Notify>,
}

impl PeerSlot {
    fn new(our_node_key: PrivateKey, info: PeerInfo) -> Self {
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

    fn active_direct_addr(&self) -> Option<SocketAddr> {
        self.best_udp
            .and_then(|(addr, at)| (at.elapsed() < DIRECT_PATH_TTL).then_some(addr))
    }

    fn active_relay(&self) -> Option<ActiveRelay> {
        self.best_relay.filter(|r| r.last_seen.elapsed() < r.steady_ttl)
    }

    fn current_path_kind(&self) -> PathKind {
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

    fn set_direct_addr(&mut self, addr: SocketAddr) {
        self.best_udp = Some((addr, Instant::now()));
        self.direct_notify.notify_waiters();
        self.sync_path();
    }

    fn outbound_path(&mut self, derp_override: Option<u16>) -> OutboundPath {
        self.sync_path();
        if let Some(addr) = self.active_direct_addr() {
            OutboundPath::Direct(addr)
        } else if let Some(relay) = self.active_relay() {
            OutboundPath::Relay { addr: relay.addr, vni: relay.vni }
        } else {
            OutboundPath::Derp(derp_override.unwrap_or(self.info.home_derp))
        }
    }

    fn activate_relay(&mut self, addr: SocketAddr, vni: u32) {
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
fn remember_endpoint(list: &mut Vec<SocketAddr>, addr: SocketAddr, cap: usize) -> bool {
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

#[derive(Clone)]
struct OverlayDatagram {
    src: SocketAddr,
    dst_ip: IpAddr,
    payload: Bytes,
}

struct OverlayState {
    persisted: TailnetState,
    self_user_id: i64,
    preferred_derp: u16,
    derp_map: DerpMap,
    our_endpoints: Vec<SocketAddr>,
    relay_candidates: Vec<[u8; 32]>,
    peers: HashMap<[u8; 32], PeerSlot>,
    by_disco: HashMap<[u8; 32], [u8; 32]>,
    by_ip: HashMap<IpAddr, [u8; 32]>,
    derp_clients: HashMap<u16, DerpHandle>,
    client_socket: Option<mpsc::Sender<OverlayDatagram>>,
    host_socket: Option<mpsc::Sender<OverlayDatagram>>,
}

/// Live embedded Tailnet node shared across Host listener and/or Client `AfarChannel` dials.
pub struct TailnetNode {
    node_key: PrivateKey,
    disco_key: PrivateKey,
    udp4: Option<Arc<UdpSocket>>,
    udp6: Option<Arc<UdpSocket>>,
    overlay: Mutex<OverlayState>,
    client_endpoint: Mutex<Option<quinn::Endpoint>>,
    derp_ev_tx: mpsc::Sender<DerpEvent>,
    map_update_notify: Notify,
    netmap_ready: Notify,
    status_tx: watch::Sender<TailnetStatus>,
    tasks: Mutex<Vec<JoinHandle<()>>>,
    listener_task: Mutex<Option<JoinHandle<()>>>,
    closed: watch::Sender<bool>,
}

impl TailnetNode {
    pub async fn resume(state_json: &str) -> Result<Arc<Self>, Error> {
        let persisted = TailnetState::from_json(state_json)?;
        let node_key = persisted.node_key()?;
        let _ = persisted.machine_key()?;
        let _ = persisted.nl_public()?;
        let disco_key = PrivateKey::generate();

        let udp4 = UdpSocket::bind(SocketAddr::new(IpAddr::V4(Ipv4Addr::UNSPECIFIED), 0))
            .await
            .ok()
            .map(Arc::new);
        let udp6 = UdpSocket::bind(SocketAddr::new(IpAddr::V6(Ipv6Addr::UNSPECIFIED), 0))
            .await
            .ok()
            .map(Arc::new);
        let our_endpoints = udp4
            .as_ref()
            .and_then(|s| s.local_addr().ok())
            .or_else(|| udp6.as_ref().and_then(|s| s.local_addr().ok()))
            .map_or_else(Vec::new, |a| local_lan_endpoints(a.port()));

        let initial_status = TailnetStatus {
            connected: false,
            account: persisted.account_display(),
            ipv4: persisted.ipv4.map_or_else(String::new, |ip| ip.to_string()),
            preferred_derp: 0,
            peer_count: 0,
            error: String::new(),
        };
        let (status_tx, _) = watch::channel(initial_status);
        let (derp_ev_tx, derp_ev_rx) = mpsc::channel(256);
        let (closed, _) = watch::channel(false);

        let overlay = OverlayState {
            persisted,
            self_user_id: 0,
            preferred_derp: 0,
            derp_map: DerpMap::default(),
            our_endpoints,
            relay_candidates: Vec::new(),
            peers: HashMap::new(),
            by_disco: HashMap::new(),
            by_ip: HashMap::new(),
            derp_clients: HashMap::new(),
            client_socket: None,
            host_socket: None,
        };

        let node = Arc::new(Self {
            node_key,
            disco_key,
            udp4,
            udp6,
            overlay: Mutex::new(overlay),
            client_endpoint: Mutex::new(None),
            derp_ev_tx,
            map_update_notify: Notify::new(),
            netmap_ready: Notify::new(),
            status_tx,
            tasks: Mutex::new(Vec::new()),
            listener_task: Mutex::new(None),
            closed,
        });

        let c_node = Arc::clone(&node);
        let d_node = Arc::clone(&node);
        let mut tasks = node.lock_tasks();
        tasks.push(tokio::spawn(async move { c_node.run_control_loop().await }));
        tasks.push(tokio::spawn(async move { d_node.run_dataplane_loop(derp_ev_rx).await }));
        drop(tasks);

        Ok(node)
    }

    pub fn status(&self) -> TailnetStatus {
        self.status_tx.borrow().clone()
    }

    pub fn subscribe_status(&self) -> watch::Receiver<TailnetStatus> {
        self.status_tx.subscribe()
    }

    pub fn subscribe_closed(&self) -> watch::Receiver<bool> {
        self.closed.subscribe()
    }

    pub fn state_json(&self) -> String {
        self.lock_overlay().persisted.to_json().unwrap_or_default()
    }

    /// Candidate desktop peers currently online in the Tailnet (excluding mobile clients).
    pub fn peers(&self) -> Vec<TailnetPeer> {
        let st = self.lock_overlay();
        peers_from_overlay(&st)
    }

    /// Whether `ip` belongs to a known peer in the current Tailnet NetMap.
    pub fn has_peer_ip(&self, ip: &str) -> bool {
        ip.trim()
            .parse::<IpAddr>()
            .is_ok_and(|addr| self.lock_overlay().by_ip.contains_key(&addr))
    }

    /// Attaches a Host `Listener`'s `Answerer` so any Tailnet peer dialing `<this-mac-tailscale-ip>:5988`
    /// is decrypted in userspace and handed directly into `Listener::accept()`.
    pub fn attach_listener(self: &Arc<Self>, answerer: &Answerer) -> Result<(), Error> {
        let (tx, rx) = mpsc::channel(SOCKET_QUEUE);
        self.lock_overlay().host_socket = Some(tx);
        let socket = Arc::new(OverlaySocket { node: Arc::clone(self), port: PORT, inbound: Mutex::new(rx) });
        let node_for_kind = Arc::clone(self);
        let handle = answerer.serve_overlay(socket, move |conn| node_for_kind.bind_connection(conn))?;
        let mut slot = self.listener_task.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(prev) = slot.replace(handle) {
            prev.abort();
        }
        Ok(())
    }

    /// Dials a host over Tailnet by `host_key` and/or explicit `ip`.
    /// - Reuses one shared client `quinn::Endpoint` across all checks, discovery probes, and sessions.
    /// - When `allow_derp == false`: probes direct UDP via Disco for up to `1.2s` and returns `Ok(None)` if no direct
    ///   UDP path exists (letting CloudKit run before falling back to DERP).
    /// - When `allow_derp == true`: allows DERP relay immediately while Disco upgrades in parallel.
    pub async fn dial(
        self: &Arc<Self>,
        identity: &Identity,
        host_key: Option<&str>,
        ip: Option<&str>,
        allow_derp: bool,
    ) -> Result<Option<Connection>, Error> {
        let explicit_ip = match ip {
            Some(s) if !s.trim().is_empty() => match s.trim().parse::<IpAddr>() {
                Ok(parsed) => Some(parsed),
                Err(_) if host_key.is_none() => return Ok(None),
                Err(_) => None,
            },
            _ => None,
        };
        if host_key.is_none() && explicit_ip.is_none() {
            return Ok(None);
        }

        self.wait_for_netmap().await;
        let accepted = host_key.map_or(AcceptedKeys::Any, |k| AcceptedKeys::only([k]));
        let tls_config = tls::client_config(identity, accepted)?;

        if let Some(peer_ip) = explicit_ip
            && let Some(conn) = self.try_dial_peer_ip(peer_ip, allow_derp, tls_config.clone()).await
        {
            self.remember_host_peer(conn.peer_key().to_owned(), peer_ip);
            return Ok(Some(conn));
        }

        let Some(host_key) = host_key else {
            return Ok(None);
        };

        let cached_ip = self
            .lock_overlay()
            .persisted
            .host_peers
            .get(host_key)
            .copied()
            .filter(|&cached| Some(cached) != explicit_ip);
        if let Some(peer_ip) = cached_ip {
            if let Some(conn) = self.try_dial_peer_ip(peer_ip, allow_derp, tls_config.clone()).await {
                return Ok(Some(conn));
            }
            if allow_derp {
                self.lock_overlay().persisted.host_peers.remove(host_key);
            }
        }

        let candidates = self.candidate_host_ips(explicit_ip, cached_ip);
        if candidates.is_empty() {
            return Ok(None);
        }

        let mut attempts = JoinSet::new();
        for peer_ip in candidates {
            let node = Arc::clone(self);
            let cfg = tls_config.clone();
            attempts.spawn(async move { node.try_dial_peer_ip(peer_ip, allow_derp, cfg).await.map(|c| (peer_ip, c)) });
        }

        while let Some(joined) = attempts.join_next().await {
            if let Ok(Some((winner_ip, conn))) = joined {
                attempts.abort_all();
                self.remember_host_peer(host_key.to_owned(), winner_ip);
                return Ok(Some(conn));
            }
        }
        Ok(None)
    }

    fn remember_host_peer(&self, host_key: String, peer_ip: IpAddr) {
        let changed = self
            .lock_overlay()
            .persisted
            .host_peers
            .insert(host_key, peer_ip)
            != Some(peer_ip);
        if changed {
            self.status_tx.send_modify(|_| {});
        }
    }

    pub async fn logout(&self) {
        let (persisted, node_pub) = {
            let st = self.lock_overlay();
            (st.persisted.clone(), self.node_key.public_bytes())
        };
        self.close();
        if let Ok(machine_key) = persisted.machine_key()
            && let Ok(Ok(ctrl)) =
                tokio::time::timeout(Duration::from_secs(5), ControlSession::connect(&persisted.control_url, &machine_key))
                    .await
        {
            let _ = tokio::time::timeout(
                Duration::from_secs(5),
                ctrl.register(&persisted, &node_pub, None, "", true),
            )
            .await;
        }
    }

    pub fn close(&self) {
        self.closed.send_replace(true);
        if let Some(ep) = self.client_endpoint.lock().unwrap_or_else(PoisonError::into_inner).take() {
            ep.close(quinn::VarInt::from_u32(0), b"tailnet closed");
        }
        if let Some(h) = self.listener_task.lock().unwrap_or_else(PoisonError::into_inner).take() {
            h.abort();
        }
        for handle in self.lock_tasks().drain(..) {
            handle.abort();
        }
        let mut st = self.lock_overlay();
        st.derp_clients.clear();
        st.client_socket = None;
        st.host_socket = None;
    }

    async fn wait_for_netmap(&self) {
        if self.status_tx.borrow().connected {
            return;
        }
        let notified = self.netmap_ready.notified();
        if self.status_tx.borrow().connected {
            return;
        }
        let _ = tokio::time::timeout(NETMAP_READY_WAIT, notified).await;
    }

    fn shared_client_endpoint(self: &Arc<Self>) -> Option<quinn::Endpoint> {
        let mut guard = self.client_endpoint.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(existing) = guard.as_ref() {
            return Some(existing.clone());
        }
        let (tx, rx) = mpsc::channel(SOCKET_QUEUE);
        self.lock_overlay().client_socket = Some(tx);
        let socket = Arc::new(OverlaySocket {
            node: Arc::clone(self),
            port: CLIENT_PORT,
            inbound: Mutex::new(rx),
        });
        let runtime = quinn::default_runtime()?;
        let cfg = transport::overlay_endpoint_config();
        let ep = quinn::Endpoint::new_with_abstract_socket(cfg, None, socket, runtime).ok()?;
        *guard = Some(ep.clone());
        Some(ep)
    }

    fn candidate_host_ips(&self, skip_a: Option<IpAddr>, skip_b: Option<IpAddr>) -> Vec<IpAddr> {
        let st = self.lock_overlay();
        let mut peers: Vec<(bool, bool, bool, IpAddr)> = st
            .peers
            .values()
            .filter(|slot| {
                slot.info.online != Some(false)
                    && !slot.info.os.eq_ignore_ascii_case("ios")
                    && !slot.info.os.eq_ignore_ascii_case("android")
            })
            .filter_map(|slot| {
                let ip = slot.info.primary_ip()?;
                if Some(ip) == skip_a || Some(ip) == skip_b {
                    return None;
                }
                let is_pinnace = is_pinnace_peer(&slot.info);
                let is_macos = slot.info.os.eq_ignore_ascii_case("macos");
                let is_online = slot.info.online == Some(true);
                Some((!is_pinnace, !is_macos, !is_online, ip))
            })
            .collect();
        peers.sort();
        peers.truncate(12);
        peers.into_iter().map(|(_, _, _, ip)| ip).collect()
    }

    async fn try_dial_peer_ip(
        self: &Arc<Self>,
        peer_ip: IpAddr,
        allow_derp: bool,
        tls_config: Arc<rustls::ClientConfig>,
    ) -> Option<Connection> {
        let (peer_node_key, direct_notify, already_direct) = {
            let st = self.lock_overlay();
            let has_self_ip = match peer_ip {
                IpAddr::V4(_) => st.persisted.ipv4.is_some(),
                IpAddr::V6(_) => st.persisted.ipv6.is_some(),
            };
            if !has_self_ip {
                return None;
            }
            let nk = *st.by_ip.get(&peer_ip)?;
            let slot = st.peers.get(&nk)?;
            (nk, Arc::clone(&slot.direct_notify), slot.active_direct_addr().is_some())
        };

        self.trigger_probe(peer_node_key, true);

        if !allow_derp && !already_direct {
            let notified = direct_notify.notified();
            let now_direct = self
                .lock_overlay()
                .peers
                .get(&peer_node_key)
                .is_some_and(|s| s.active_direct_addr().is_some());
            if !now_direct && tokio::time::timeout(DIRECT_WAIT_WINDOW, notified).await.is_err() {
                return None;
            }
        }

        let ep = self.shared_client_endpoint()?;
        let timeout = if allow_derp { RELAY_DIAL_TIMEOUT } else { DIRECT_DIAL_TIMEOUT };
        let target = SocketAddr::new(peer_ip, PORT);
        let mut conn = tokio::time::timeout(timeout, transport::connect_overlay(ep, target, tls_config))
            .await
            .ok()?
            .ok()?;
        self.bind_connection(&mut conn);
        if !allow_derp && matches!(conn.path_kind(), PathKind::Relayed | PathKind::PeerRelay) {
            return None;
        }
        Some(conn)
    }

    fn bind_connection(&self, conn: &mut Connection) {
        let peer_ip = unmap_ip(conn.address().ip());
        let mut st = self.lock_overlay();
        let self_uid = st.self_user_id;
        let Some(&nk) = st.by_ip.get(&peer_ip) else {
            conn.set_path_kind(PathKind::Relayed);
            return;
        };
        let Some(slot) = st.peers.get_mut(&nk) else {
            conn.set_path_kind(PathKind::Relayed);
            return;
        };
        let kind = slot.current_path_kind();
        slot.cached_path = kind;
        slot.path_watchers.retain(|w| w.set(kind));
        slot.path_watchers.push(conn.path_updater());
        conn.set_path_kind(kind);
        conn.set_same_tailnet_user(self_uid != 0 && slot.info.user_id == self_uid);
    }

    async fn run_control_loop(self: Arc<Self>) {
        let mut closed = self.closed.subscribe();
        let mut backoff = Duration::from_secs(1);

        while !*closed.borrow() {
            let session_res = self.run_single_control_session(&mut closed).await;
            if *closed.borrow() {
                return;
            }
            if let Err(err) = session_res {
                log::warn!("Tailnet control session ended: {err}");
                self.status_tx.send_modify(|s| {
                    s.connected = false;
                    s.error = err.to_string();
                });
                if matches!(err, Error::Auth(_)) {
                    return;
                }
            }
            tokio::select! {
                () = tokio::time::sleep(backoff) => {}
                _ = closed.changed() => if *closed.borrow() { return },
            }
            backoff = (backoff * 2).min(Duration::from_secs(15));
        }
    }

    async fn run_single_control_session(
        self: &Arc<Self>,
        closed: &mut watch::Receiver<bool>,
    ) -> Result<(), Error> {
        let (persisted, machine_key, node_pub, disco_pub) = {
            let st = self.lock_overlay();
            (
                st.persisted.clone(),
                st.persisted.machine_key()?,
                self.node_key.public_bytes(),
                self.disco_key.public_bytes(),
            )
        };

        let control = ControlSession::connect(&persisted.control_url, &machine_key).await?;
        let mut stream = control.open_map_stream(&persisted, &node_pub, &disco_pub).await?;
        let mut netmap = NetMapSnapshot::default();
        let mut first = true;

        loop {
            tokio::select! {
                _ = closed.changed() => if *closed.borrow() { return Ok(()) },
                () = self.map_update_notify.notified(), if !first => {
                    let (state_snap, eps, pref) = {
                        let st = self.lock_overlay();
                        (st.persisted.clone(), st.our_endpoints.clone(), st.preferred_derp)
                    };
                    let _ = control.send_map_update(&state_snap, &node_pub, &disco_pub, &eps, pref).await;
                }
                next_msg = stream.next() => {
                    let msg = next_msg?;
                    if msg.node.as_ref().is_some_and(|n| n.expired) {
                        return Err(Error::Auth("Tailscale 设备授权已过期，请重新登录".into()));
                    }
                    let is_keep_alive = msg.keep_alive;
                    netmap.apply(msg);
                    if is_keep_alive && !first {
                        continue;
                    }
                    let need_update = self.apply_netmap_snapshot(&netmap);
                    if first || need_update {
                        first = false;
                        self.probe_derp_stun();
                        let (state_snap, eps, pref) = {
                            let st = self.lock_overlay();
                            (st.persisted.clone(), st.our_endpoints.clone(), st.preferred_derp)
                        };
                        let _ = control.send_map_update(&state_snap, &node_pub, &disco_pub, &eps, pref).await;
                        self.netmap_ready.notify_waiters();
                    }
                }
            }
        }
    }

    fn apply_netmap_snapshot(&self, snap: &NetMapSnapshot) -> bool {
        let pref = snap.pick_preferred_derp();
        let relay_candidates = snap.candidate_relay_keys();
        let mut st = self.lock_overlay();
        let prev_pref = st.preferred_derp;
        let prev_peers = peers_from_overlay(&st);
        let mut state_changed = false;

        if snap.self_user_id != 0 && st.self_user_id != snap.self_user_id {
            st.self_user_id = snap.self_user_id;
        }
        if let Some(v4) = snap.ipv4
            && st.persisted.ipv4 != Some(v4)
        {
            st.persisted.ipv4 = Some(v4);
            state_changed = true;
        }
        if let Some(v6) = snap.ipv6
            && st.persisted.ipv6 != Some(v6)
        {
            st.persisted.ipv6 = Some(v6);
            state_changed = true;
        }
        if !snap.login_name.is_empty() && st.persisted.login_name != snap.login_name {
            st.persisted.login_name = snap.login_name.clone();
            state_changed = true;
        }
        if !snap.domain.is_empty() && st.persisted.tailnet_name != snap.domain {
            st.persisted.tailnet_name = snap.domain.clone();
            state_changed = true;
        }
        if !snap.derp_map.regions.is_empty() {
            st.derp_map = snap.derp_map.clone();
        }
        if pref != 0 {
            st.preferred_derp = pref;
        }
        st.relay_candidates = relay_candidates;

        // Sync peers preserving active WireGuard sessions & verified Disco/Relay UDP paths.
        let mut active_keys = std::collections::HashSet::with_capacity(snap.peers.len());
        st.by_disco.clear();
        st.by_ip.clear();

        for info in snap.peers.values() {
            active_keys.insert(info.node_key);
            if info.disco_key != [0u8; 32] {
                st.by_disco.insert(info.disco_key, info.node_key);
            }
            if let Some(v4) = info.ipv4 {
                st.by_ip.insert(IpAddr::V4(v4), info.node_key);
            }
            if let Some(v6) = info.ipv6 {
                st.by_ip.insert(IpAddr::V6(v6), info.node_key);
            }
            if let Some(existing) = st.peers.get_mut(&info.node_key) {
                // The control server's list first, then those the peer's CallMeMaybe gave, up to the cap.
                let mut merged = info.clone();
                for ep in &existing.info.endpoints {
                    if !merged.endpoints.contains(ep) {
                        merged.endpoints.push(*ep);
                    }
                }
                merged.endpoints.truncate(MAX_PEER_ENDPOINTS);
                if merged.endpoints != existing.info.endpoints || merged.home_derp != existing.info.home_derp {
                    existing.probe_gap = PROBE_COOLDOWN;
                }
                existing.info = merged;
            } else {
                st.peers
                    .insert(info.node_key, PeerSlot::new(self.node_key.clone(), info.clone()));
            }
        }
        st.peers.retain(|k, _| active_keys.contains(k));

        let peers_changed = peers_from_overlay(&st) != prev_peers;
        let status = TailnetStatus {
            connected: true,
            account: st.persisted.account_display(),
            ipv4: st.persisted.ipv4.map_or_else(String::new, |ip| ip.to_string()),
            preferred_derp: st.preferred_derp,
            peer_count: st.peers.len() as u32,
            error: String::new(),
        };
        let home_derp = st.preferred_derp;
        drop(st);

        self.status_tx.send_if_modified(|cur| {
            let changed = state_changed || peers_changed || *cur != status;
            *cur = status;
            changed
        });
        if home_derp != 0 {
            let _ = self.derp_client(home_derp, true);
        }
        prev_pref != pref && pref != 0
    }

    fn probe_derp_stun(&self) {
        let regions: Vec<(String, String, u16)> = {
            let st = self.lock_overlay();
            let pref = st.preferred_derp;
            let mut list: Vec<_> = st.derp_map.regions.values().filter(|r| !r.avoid).collect();
            list.sort_by_key(|r| (r.region_id != pref, r.region_id));
            list.into_iter()
                .flat_map(|r| &r.nodes)
                .filter(|n| n.stun_port >= 0)
                .take(2)
                .map(|n| {
                    let port = if n.stun_port > 0 { n.stun_port as u16 } else { 3478 };
                    (n.ipv4.clone(), n.host_name.clone(), port)
                })
                .collect()
        };
        let Some(req) = build_stun_request() else { return };
        let Some(udp4) = self.udp4.as_ref().map(Arc::clone) else { return };
        tokio::spawn(async move {
            for (ipv4, host, port) in regions {
                let addr = if let Ok(ip) = ipv4.parse::<IpAddr>() {
                    Some(SocketAddr::new(ip, port))
                } else if !host.is_empty() {
                    tokio::net::lookup_host((host.as_str(), port))
                        .await
                        .ok()
                        .and_then(|mut it| it.find(SocketAddr::is_ipv4))
                } else {
                    None
                };
                if let Some(target) = addr {
                    let _ = udp4.send_to(&req, target).await;
                }
            }
        });
    }

    fn derp_client(&self, region_id: u16, preferred: bool) -> Option<DerpHandle> {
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

    fn send_via_derp(&self, region_id: u16, dst_key: [u8; 32], data: Bytes) {
        if let Some(handle) = self.derp_client(region_id, false) {
            let _ = handle.try_send_packet(dst_key, data);
        }
    }

    /// Pings the peer's endpoints, asks it through DERP to ping ours, and asks peer relays for an allocation when
    /// neither path is up. `urgent`, as for a dial, starts over from the shortest gap between rounds.
    fn trigger_probe(&self, peer_node_key: [u8; 32], urgent: bool) {
        let our_nk = self.node_key.public_bytes();
        let (disco_pub, endpoints, home_derp, our_eps, active_relay, alloc_round) = {
            let mut st = self.lock_overlay();
            let (disco_pub, endpoints, home_derp, active_relay, should_alloc, now) = {
                let Some(slot) = st.peers.get_mut(&peer_node_key) else { return };
                if urgent {
                    slot.probe_gap = PROBE_COOLDOWN;
                }
                if slot.info.disco_key == [0u8; 32] || slot.last_probe.is_some_and(|t| t.elapsed() < slot.probe_gap) {
                    return;
                }
                let now = Instant::now();
                slot.last_probe = Some(now);
                let active_relay = slot.active_relay();
                if slot.active_direct_addr().is_none() && active_relay.is_none() {
                    slot.probe_gap = (slot.probe_gap * 2).min(PROBE_BACKOFF_MAX);
                }
                let should_alloc = slot.active_direct_addr().is_none()
                    && active_relay.is_none()
                    && slot.info.cap >= RELAY_CAPABLE_VERSION
                    && slot.last_relay_alloc.is_none_or(|t| t.elapsed() >= RELAY_ALLOC_COOLDOWN);
                (
                    slot.info.disco_key,
                    slot.info.endpoints.clone(),
                    slot.info.home_derp,
                    active_relay,
                    should_alloc,
                    now,
                )
            };

            let alloc_round = if should_alloc {
                let targets: Vec<(u16, [u8; 32], [u8; 32])> = st
                    .relay_candidates
                    .iter()
                    .copied()
                    .filter(|&rk| rk != peer_node_key && rk != our_nk)
                    .filter_map(|rk| {
                        let rs = st.peers.get(&rk)?;
                        (rs.info.cap >= RELAY_CAPABLE_VERSION
                            && rs.info.disco_key != [0u8; 32]
                            && rs.info.home_derp != 0
                            && rs.info.online != Some(false))
                            .then_some((rs.info.home_derp, rk, rs.info.disco_key))
                    })
                    .take(MAX_RELAY_CANDIDATES_PER_PROBE)
                    .collect();
                if targets.is_empty() {
                    None
                } else {
                    let s = st.peers.get_mut(&peer_node_key).expect("peer exists");
                    s.last_relay_alloc = Some(now);
                    s.alloc_gen = s.alloc_gen.wrapping_add(1).max(1);
                    Some((s.alloc_gen, targets))
                }
            } else {
                None
            };
            (disco_pub, endpoints, home_derp, st.our_endpoints.clone(), active_relay, alloc_round)
        };

        let mut tx_id = [0u8; 12];
        rand::rng().fill_bytes(&mut tx_id);
        let ping_msg = ProbeMessage::Ping { tx_id, node_key: our_nk };
        if let Ok(ping_pkt) = probe::seal(&self.disco_key, &disco_pub, &ping_msg) {
            let ping_bytes = Bytes::from(ping_pkt);
            for ep in endpoints {
                self.send_udp_nowait(ep, ping_bytes.clone());
            }
        }
        let call_msg = ProbeMessage::Call { endpoints: our_eps };
        if let Ok(call_pkt) = probe::seal(&self.disco_key, &disco_pub, &call_msg) {
            self.send_via_derp(home_derp, peer_node_key, Bytes::from(call_pkt));
        }
        if let Some(relay) = active_relay {
            self.send_relayed_disco_ping(relay.addr, relay.vni, disco_pub);
        }
        if let Some((generation, targets)) = alloc_round {
            let req = ProbeMessage::AllocRelayReq {
                client_disco: [self.disco_key.public_bytes(), disco_pub],
                generation,
            };
            for (relay_derp, relay_nk, relay_disco) in targets {
                if let Ok(wire) = probe::seal(&self.disco_key, &relay_disco, &req) {
                    self.send_via_derp(relay_derp, relay_nk, Bytes::from(wire));
                }
            }
        }
    }

    fn begin_relay_bind(&self, peer_nk: [u8; 32], peer_disco: [u8; 32], endpoint: RelayEndpoint) {
        if endpoint.vni == 0
            || endpoint.bind_lifetime_ns == 0
            || endpoint.steady_lifetime_ns == 0
            || endpoint.addr_ports.is_empty()
        {
            return;
        }
        let (generation, server_disco, vni, addr_ports, already_bound) = {
            let mut st = self.lock_overlay();
            let Some(slot) = st.peers.get_mut(&peer_nk) else { return };
            if let Some(cur) = slot.active_relay()
                && cur.server_disco == endpoint.server_disco
                && cur.vni == endpoint.vni
            {
                (0, cur.server_disco, cur.vni, Vec::new(), Some(cur.addr))
            } else {
                slot.pending_binds.retain(PendingRelayBind::is_fresh);
                if let Some(existing) = slot
                    .pending_binds
                    .iter_mut()
                    .find(|b| b.endpoint.server_disco == endpoint.server_disco && b.endpoint.vni == endpoint.vni)
                {
                    for addr in &endpoint.addr_ports {
                        if !existing.endpoint.addr_ports.contains(addr) {
                            existing.endpoint.addr_ports.push(*addr);
                        }
                    }
                    (
                        existing.generation,
                        existing.endpoint.server_disco,
                        existing.endpoint.vni,
                        existing.endpoint.addr_ports.clone(),
                        existing.bound_addr,
                    )
                } else {
                    let generation = rand::rng().next_u32().max(1);
                    let server_disco = endpoint.server_disco;
                    let vni = endpoint.vni;
                    let addr_ports = endpoint.addr_ports.clone();
                    if slot.pending_binds.len() >= 4 {
                        slot.pending_binds.remove(0);
                    }
                    slot.pending_binds.push(PendingRelayBind {
                        endpoint,
                        generation,
                        started_at: Instant::now(),
                        bound_addr: None,
                    });
                    (generation, server_disco, vni, addr_ports, None)
                }
            }
        };

        if let Some(bound_addr) = already_bound {
            self.send_relayed_disco_ping(bound_addr, vni, peer_disco);
            return;
        }

        let bind_msg = ProbeMessage::BindRelay(RelayBindCommon {
            vni,
            generation,
            remote_key: peer_disco,
            challenge: [0u8; 32],
        });
        if let Ok(inner) = probe::seal(&self.disco_key, &server_disco, &bind_msg) {
            let wire = Bytes::from(wrap_geneve(true, GENEVE_PROTO_DISCO, vni, &inner));
            for addr in addr_ports {
                self.send_udp_nowait(addr, wire.clone());
            }
        }
    }

    fn send_relayed_disco_ping(&self, relay_addr: SocketAddr, vni: u32, peer_disco: [u8; 32]) {
        let mut tx_id = [0u8; 12];
        rand::rng().fill_bytes(&mut tx_id);
        let ping = ProbeMessage::Ping { tx_id, node_key: self.node_key.public_bytes() };
        if let Ok(inner) = probe::seal(&self.disco_key, &peer_disco, &ping) {
            let wire = Bytes::from(wrap_geneve(false, GENEVE_PROTO_DISCO, vni, &inner));
            self.send_udp_nowait(relay_addr, wire);
        }
    }

    fn send_udp_nowait(&self, dst: SocketAddr, bytes: Bytes) {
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
                // Rate-limited by `probe_gap` in `trigger_probe`.
                OutboundPath::Derp(_) => true,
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

    async fn run_dataplane_loop(self: Arc<Self>, mut derp_ev_rx: mpsc::Receiver<DerpEvent>) {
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
            if let Some(mapped) = parse_stun_reply(pkt) {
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

    fn handle_inbound_geneve(self: &Arc<Self>, gp: GenevePacket<'_>, relay_addr: SocketAddr) {
        match gp.protocol {
            GENEVE_PROTO_DISCO => {
                let Some(sender_disco) = source_probe_key(gp.payload) else { return };
                let Ok(msg) = probe::open(&self.disco_key, &sender_disco, gp.payload) else { return };
                if gp.control {
                    let ProbeMessage::BindRelayChallenge(common) = msg else { return };
                    if common.vni != gp.vni {
                        return;
                    }
                    let peer_nk = {
                        let mut st = self.lock_overlay();
                        let Some(&peer_nk) = st.by_disco.get(&common.remote_key) else { return };
                        let Some(slot) = st.peers.get_mut(&peer_nk) else { return };
                        slot.pending_binds.retain(PendingRelayBind::is_fresh);
                        let Some(bind) = slot.pending_binds.iter_mut().find(|b| {
                            b.endpoint.server_disco == sender_disco
                                && b.endpoint.vni == gp.vni
                                && b.generation == common.generation
                        }) else {
                            return;
                        };
                        bind.bound_addr = Some(relay_addr);
                        peer_nk
                    };
                    let answer = ProbeMessage::BindRelayAnswer(common.clone());
                    if let Ok(inner) = probe::seal(&self.disco_key, &sender_disco, &answer) {
                        let wire = Bytes::from(wrap_geneve(true, GENEVE_PROTO_DISCO, gp.vni, &inner));
                        self.send_udp_nowait(relay_addr, wire);
                    }
                    self.send_relayed_disco_ping(relay_addr, gp.vni, common.remote_key);
                    let node = Arc::clone(self);
                    let vni = gp.vni;
                    let peer_disco = common.remote_key;
                    tokio::spawn(async move {
                        tokio::time::sleep(Duration::from_millis(30)).await;
                        if *node.closed.borrow() {
                            return;
                        }
                        let needs_ping = {
                            let st = node.lock_overlay();
                            st.peers
                                .get(&peer_nk)
                                .is_some_and(|s| s.active_direct_addr().is_none() && s.active_relay().is_none())
                        };
                        if needs_ping {
                            node.send_relayed_disco_ping(relay_addr, vni, peer_disco);
                        }
                    });
                } else {
                    let peer_nk = {
                        let st = self.lock_overlay();
                        st.by_disco.get(&sender_disco).copied().or_else(|| match &msg {
                            ProbeMessage::Ping { node_key, .. } if *node_key != [0u8; 32] => Some(*node_key),
                            _ => None,
                        })
                    };
                    let Some(nk) = peer_nk else { return };
                    match msg {
                        ProbeMessage::Ping { tx_id, .. } => {
                            {
                                let mut st = self.lock_overlay();
                                st.by_disco.insert(sender_disco, nk);
                                if let Some(slot) = st.peers.get_mut(&nk) {
                                    slot.info.disco_key = sender_disco;
                                    slot.activate_relay(relay_addr, gp.vni);
                                }
                            }
                            let pong = ProbeMessage::Pong { tx_id, src: relay_addr };
                            if let Ok(inner) = probe::seal(&self.disco_key, &sender_disco, &pong) {
                                let wire = Bytes::from(wrap_geneve(false, GENEVE_PROTO_DISCO, gp.vni, &inner));
                                self.send_udp_nowait(relay_addr, wire);
                            }
                        }
                        ProbeMessage::Pong { .. } => {
                            let mut st = self.lock_overlay();
                            if let Some(slot) = st.peers.get_mut(&nk) {
                                slot.activate_relay(relay_addr, gp.vni);
                            }
                        }
                        _ => {}
                    }
                }
            }
            GENEVE_PROTO_WG if !gp.control => {
                self.handle_inbound_wireguard(gp.payload, InboundPath::RelayUdp { addr: relay_addr, vni: gp.vni });
            }
            _ => {}
        }
    }

    fn handle_inbound_probe(
        &self,
        sender_disco: [u8; 32],
        pkt: &[u8],
        udp_src: Option<SocketAddr>,
        derp_src: Option<(u16, [u8; 32])>,
    ) {
        let Ok(msg) = probe::open(&self.disco_key, &sender_disco, pkt) else { return };
        let peer_nk = {
            let st = self.lock_overlay();
            derp_src
                .map(|(_, nk)| nk)
                .or_else(|| st.by_disco.get(&sender_disco).copied())
                .or_else(|| match &msg {
                    ProbeMessage::Ping { node_key, .. } if *node_key != [0u8; 32] => Some(*node_key),
                    _ => None,
                })
        };
        let Some(nk) = peer_nk else { return };

        match msg {
            ProbeMessage::Ping { tx_id, .. } => {
                if let Some(remote_addr) = udp_src {
                    {
                        let mut st = self.lock_overlay();
                        st.by_disco.insert(sender_disco, nk);
                        if let Some(slot) = st.peers.get_mut(&nk) {
                            slot.info.disco_key = sender_disco;
                            slot.set_direct_addr(remote_addr);
                        }
                    }
                    let pong = ProbeMessage::Pong { tx_id, src: remote_addr };
                    if let Ok(wire) = probe::seal(&self.disco_key, &sender_disco, &pong) {
                        self.send_udp_nowait(remote_addr, Bytes::from(wire));
                    }
                } else if let Some((region_id, _)) = derp_src {
                    let zero_src = SocketAddr::new(IpAddr::V4(Ipv4Addr::UNSPECIFIED), 0);
                    let pong = ProbeMessage::Pong { tx_id, src: zero_src };
                    if let Ok(wire) = probe::seal(&self.disco_key, &sender_disco, &pong) {
                        self.send_via_derp(region_id, nk, Bytes::from(wire));
                    }
                }
            }
            ProbeMessage::Pong { src, .. } => {
                if let Some(remote_addr) = udp_src {
                    let mut learned_self_ep = false;
                    {
                        let mut st = self.lock_overlay();
                        if let Some(slot) = st.peers.get_mut(&nk) {
                            slot.set_direct_addr(remote_addr);
                        }
                        if !src.ip().is_unspecified() {
                            learned_self_ep = remember_endpoint(&mut st.our_endpoints, src, MAX_OWN_ENDPOINTS);
                        }
                    }
                    if learned_self_ep {
                        self.map_update_notify.notify_one();
                    }
                }
            }
            ProbeMessage::Call { endpoints } => {
                let targets = {
                    let mut st = self.lock_overlay();
                    st.by_disco.insert(sender_disco, nk);
                    let Some(slot) = st.peers.get_mut(&nk) else { return };
                    slot.info.disco_key = sender_disco;
                    for ep in endpoints.into_iter().rev() {
                        remember_endpoint(&mut slot.info.endpoints, ep, MAX_PEER_ENDPOINTS);
                    }
                    slot.info.endpoints.clone()
                };
                let mut tx_id = [0u8; 12];
                rand::rng().fill_bytes(&mut tx_id);
                let ping = ProbeMessage::Ping { tx_id, node_key: self.node_key.public_bytes() };
                if let Ok(wire) = probe::seal(&self.disco_key, &sender_disco, &ping) {
                    let wire_bytes = Bytes::from(wire);
                    for ep in targets {
                        self.send_udp_nowait(ep, wire_bytes.clone());
                    }
                }
            }
            ProbeMessage::AllocRelayResp { generation, endpoint } => {
                if derp_src.is_none() || endpoint.server_disco != sender_disco {
                    return;
                }
                let our_disco = self.disco_key.public_bytes();
                let Some(peer_disco) = endpoint.peer_disco_for(&our_disco) else { return };
                let target = {
                    let st = self.lock_overlay();
                    let Some(&target_nk) = st.by_disco.get(&peer_disco) else { return };
                    let Some(slot) = st.peers.get(&target_nk) else { return };
                    (slot.alloc_gen == generation).then_some((target_nk, slot.info.home_derp))
                };
                let Some((target_nk, target_derp)) = target else { return };
                let call_via = ProbeMessage::CallVia(endpoint.clone());
                if let Ok(wire) = probe::seal(&self.disco_key, &peer_disco, &call_via) {
                    self.send_via_derp(target_derp, target_nk, Bytes::from(wire));
                }
                self.begin_relay_bind(target_nk, peer_disco, endpoint);
            }
            ProbeMessage::CallVia(endpoint) => {
                if derp_src.is_none() || !endpoint.has_clients(&self.disco_key.public_bytes(), &sender_disco) {
                    return;
                }
                let known = {
                    let mut st = self.lock_overlay();
                    if let Some(slot) = st.peers.get_mut(&nk) {
                        slot.info.disco_key = sender_disco;
                        st.by_disco.insert(sender_disco, nk);
                        true
                    } else {
                        false
                    }
                };
                if known {
                    self.begin_relay_bind(nk, sender_disco, endpoint);
                }
            }
            ProbeMessage::AllocRelayReq { .. }
            | ProbeMessage::BindRelay(_)
            | ProbeMessage::BindRelayChallenge(_)
            | ProbeMessage::BindRelayAnswer(_) => {}
        }
    }

    fn handle_inbound_wireguard(&self, pkt: &[u8], path: InboundPath) {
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
                                delivery = Some((tx, OverlayDatagram { src, dst_ip: dst.ip(), payload }));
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

    fn lock_overlay(&self) -> std::sync::MutexGuard<'_, OverlayState> {
        self.overlay.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn lock_tasks(&self) -> std::sync::MutexGuard<'_, Vec<JoinHandle<()>>> {
        self.tasks.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

impl Drop for TailnetNode {
    fn drop(&mut self) {
        self.close();
    }
}

async fn recv_optional(sock: &Option<Arc<UdpSocket>>, buf: &mut [u8]) -> io::Result<(usize, SocketAddr)> {
    match sock {
        Some(s) => s.recv_from(buf).await,
        None => std::future::pending().await,
    }
}

fn peers_from_overlay(st: &OverlayState) -> Vec<TailnetPeer> {
    let mut list: Vec<TailnetPeer> = st
        .peers
        .values()
        .filter(|slot| {
            slot.info.online != Some(false)
                && !slot.info.os.eq_ignore_ascii_case("ios")
                && !slot.info.os.eq_ignore_ascii_case("android")
        })
        .filter_map(|slot| {
            let ip = slot.info.primary_ip()?.to_string();
            let raw = if !slot.info.hostname.is_empty() {
                slot.info.hostname.as_str()
            } else {
                slot.info.name.as_str()
            };
            let name = raw.strip_suffix("-pinnace").unwrap_or(raw).to_owned();
            Some(TailnetPeer {
                ip,
                name,
                os: slot.info.os.clone(),
                online: true,
                same_user: st.self_user_id != 0 && slot.info.user_id == st.self_user_id,
                is_pinnace: is_pinnace_peer(&slot.info),
            })
        })
        .collect();
    list.sort_by(|a, b| {
        (!a.is_pinnace, !a.same_user, !a.os.eq_ignore_ascii_case("macos"), &a.ip).cmp(&(
            !b.is_pinnace,
            !b.same_user,
            !b.os.eq_ignore_ascii_case("macos"),
            &b.ip,
        ))
    });
    list
}

fn is_pinnace_peer(info: &PeerInfo) -> bool {
    let name = info.name.trim_end_matches('.');
    info.hostname.ends_with("-pinnace")
        || name.ends_with("-pinnace")
        || name.split('.').next().is_some_and(|first| first.ends_with("-pinnace"))
}

fn is_private_lan_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => v4.is_private() || v4.is_link_local(),
        IpAddr::V6(v6) => (v6.segments()[0] & 0xfe00) == 0xfc00 || (v6.segments()[0] & 0xffc0) == 0xfe80,
    }
}

fn unmap_ip(ip: IpAddr) -> IpAddr {
    match ip {
        IpAddr::V6(v6) => v6.to_ipv4_mapped().map_or(IpAddr::V6(v6), IpAddr::V4),
        IpAddr::V4(v4) => IpAddr::V4(v4),
    }
}

/// Userspace `quinn::AsyncUdpSocket` backed by `TailnetNode` (`CLIENT_PORT` for outgoing dials, `PORT` for listener).
struct OverlaySocket {
    node: Arc<TailnetNode>,
    port: u16,
    inbound: Mutex<mpsc::Receiver<OverlayDatagram>>,
}

impl Debug for OverlaySocket {
    fn fmt(&self, f: &mut Formatter<'_>) -> fmt::Result {
        f.debug_struct("OverlaySocket").field("port", &self.port).finish()
    }
}

impl AsyncUdpSocket for OverlaySocket {
    fn create_io_poller(self: Arc<Self>) -> Pin<Box<dyn UdpPoller>> {
        Box::pin(AlwaysWritable)
    }

    fn try_send(&self, transmit: &Transmit) -> io::Result<()> {
        let dst = SocketAddr::new(unmap_ip(transmit.destination.ip()), transmit.destination.port());
        let src_ip = match transmit.src_ip.map(unmap_ip) {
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
        let mut rx = self.inbound.lock().unwrap_or_else(PoisonError::into_inner);
        match rx.poll_recv(cx) {
            Poll::Ready(Some(dgram)) => {
                let len = dgram.payload.len().min(bufs[0].len());
                bufs[0][..len].copy_from_slice(&dgram.payload[..len]);
                let to_dual = |ip: IpAddr| match ip {
                    IpAddr::V4(v4) => IpAddr::V6(v4.to_ipv6_mapped()),
                    IpAddr::V6(v6) => IpAddr::V6(v6),
                };
                meta[0] = RecvMeta {
                    addr: SocketAddr::new(to_dual(dgram.src.ip()), dgram.src.port()),
                    len,
                    stride: len,
                    ecn: None,
                    dst_ip: Some(to_dual(dgram.dst_ip)),
                };
                Poll::Ready(Ok(1))
            }
            Poll::Ready(None) | Poll::Pending => Poll::Pending,
        }
    }

    fn local_addr(&self) -> io::Result<SocketAddr> {
        Ok(SocketAddr::new(IpAddr::V6(Ipv6Addr::UNSPECIFIED), self.port))
    }
}

#[derive(Debug)]
struct AlwaysWritable;

impl UdpPoller for AlwaysWritable {
    fn poll_writable(self: Pin<&mut Self>, _: &mut Context) -> Poll<io::Result<()>> {
        Poll::Ready(Ok(()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tailnet::keys::nacl_box_open;
    use crate::wire::{Channel, Frame};
    use bytes::{Buf, BytesMut};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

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

    fn synthetic_node(state_json: &str) -> Arc<TailnetNode> {
        let persisted = TailnetState::from_json(state_json).unwrap();
        let node_key = persisted.node_key().unwrap();
        let disco_key = PrivateKey::generate();
        let (status_tx, _) = watch::channel(TailnetStatus { connected: true, ..Default::default() });
        let (derp_ev_tx, derp_ev_rx) = mpsc::channel(64);
        let (closed, _) = watch::channel(false);

        let overlay = OverlayState {
            persisted,
            self_user_id: 0,
            preferred_derp: 900,
            derp_map: DerpMap::default(),
            our_endpoints: Vec::new(),
            relay_candidates: Vec::new(),
            peers: HashMap::new(),
            by_disco: HashMap::new(),
            by_ip: HashMap::new(),
            derp_clients: HashMap::new(),
            client_socket: None,
            host_socket: None,
        };

        let node = Arc::new(TailnetNode {
            node_key,
            disco_key,
            udp4: None,
            udp6: None,
            overlay: Mutex::new(overlay),
            client_endpoint: Mutex::new(None),
            derp_ev_tx,
            map_update_notify: Notify::new(),
            netmap_ready: Notify::new(),
            status_tx,
            tasks: Mutex::new(Vec::new()),
            listener_task: Mutex::new(None),
            closed,
        });
        let d_node = Arc::clone(&node);
        node.lock_tasks().push(tokio::spawn(async move { d_node.run_dataplane_loop(derp_ev_rx).await }));
        node
    }

    async fn attach_mock_derp_pair(node_a: &Arc<TailnetNode>, node_b: &Arc<TailnetNode>) {
        let derp_server_key = PrivateKey::generate();
        let (ca, mut sa) = tokio::io::duplex(128 * 1024);
        let (cb, mut sb) = tokio::io::duplex(128 * 1024);

        let srv_key = derp_server_key.clone();
        let pub_a = node_a.node_key.public_bytes();
        let pub_b = node_b.node_key.public_bytes();

        tokio::spawn(async move {
            async fn greet(s: &mut tokio::io::DuplexStream, srv: &PrivateKey, expected_client: &[u8; 32]) {
                let mut g = Vec::with_capacity(45);
                g.push(0x01);
                g.extend_from_slice(&40u32.to_be_bytes());
                g.extend_from_slice(b"DERP\xf0\x9f\x94\x91");
                g.extend_from_slice(&srv.public_bytes());
                s.write_all(&g).await.unwrap();
                let mut hdr = [0u8; 5];
                s.read_exact(&mut hdr).await.unwrap();
                assert_eq!(hdr[0], 0x02);
                let len = u32::from_be_bytes([hdr[1], hdr[2], hdr[3], hdr[4]]) as usize;
                let mut ci = vec![0u8; len];
                s.read_exact(&mut ci).await.unwrap();
                assert_eq!(&ci[0..32], expected_client);
                let nonce: [u8; 24] = ci[32..56].try_into().unwrap();
                let _ = nacl_box_open(srv, expected_client, &nonce, &ci[56..]).unwrap();
                s.write_all(&[0x03, 0, 0, 0, 0]).await.unwrap();
                s.flush().await.unwrap();
            }
            greet(&mut sa, &srv_key, &pub_a).await;
            greet(&mut sb, &srv_key, &pub_b).await;

            let (mut ra, mut wa) = tokio::io::split(sa);
            let (mut rb, mut wb) = tokio::io::split(sb);
            let fwd_ab = tokio::spawn(async move {
                let mut buf = BytesMut::new();
                loop {
                    while buf.len() < 5 {
                        if ra.read_buf(&mut buf).await.unwrap_or(0) == 0 { return; }
                    }
                    let ft = buf[0];
                    let len = u32::from_be_bytes([buf[1], buf[2], buf[3], buf[4]]) as usize;
                    buf.advance(5);
                    while buf.len() < len {
                        if ra.read_buf(&mut buf).await.unwrap_or(0) == 0 { return; }
                    }
                    let payload = buf.split_to(len);
                    if ft == 0x04 && payload.len() >= 32 && payload[0..32] == pub_b {
                        let pkt = &payload[32..];
                        let rlen = (32 + pkt.len()) as u32;
                        let _ = wb.write_all(&[0x05]).await;
                        let _ = wb.write_all(&rlen.to_be_bytes()).await;
                        let _ = wb.write_all(&pub_a).await;
                        let _ = wb.write_all(pkt).await;
                        let _ = wb.flush().await;
                    }
                }
            });
            let fwd_ba = tokio::spawn(async move {
                let mut buf = BytesMut::new();
                loop {
                    while buf.len() < 5 {
                        if rb.read_buf(&mut buf).await.unwrap_or(0) == 0 { return; }
                    }
                    let ft = buf[0];
                    let len = u32::from_be_bytes([buf[1], buf[2], buf[3], buf[4]]) as usize;
                    buf.advance(5);
                    while buf.len() < len {
                        if rb.read_buf(&mut buf).await.unwrap_or(0) == 0 { return; }
                    }
                    let payload = buf.split_to(len);
                    if ft == 0x04 && payload.len() >= 32 && payload[0..32] == pub_a {
                        let pkt = &payload[32..];
                        let rlen = (32 + pkt.len()) as u32;
                        let _ = wa.write_all(&[0x05]).await;
                        let _ = wa.write_all(&rlen.to_be_bytes()).await;
                        let _ = wa.write_all(&pub_b).await;
                        let _ = wa.write_all(pkt).await;
                        let _ = wa.flush().await;
                    }
                }
            });
            let _ = tokio::join!(fwd_ab, fwd_ba);
        });

        let ha = derp::handshake_and_spawn(ca, Vec::new(), 900, &node_a.node_key, true, node_a.derp_ev_tx.clone())
            .await
            .unwrap();
        let hb = derp::handshake_and_spawn(cb, Vec::new(), 900, &node_b.node_key, true, node_b.derp_ev_tx.clone())
            .await
            .unwrap();
        node_a.lock_overlay().derp_clients.insert(900, ha);
        node_b.lock_overlay().derp_clients.insert(900, hb);
    }

    #[tokio::test]
    async fn quic_session_runs_over_tailnet_derp_and_wireguard_and_reuses_client_endpoint() {
        let mut mac_state = TailnetState::new(None, "mac-host", None);
        mac_state.ipv4 = Some(Ipv4Addr::new(100, 64, 0, 10));
        let mut phone_state = TailnetState::new(None, "iphone-client", None);
        phone_state.ipv4 = Some(Ipv4Addr::new(100, 64, 0, 20));

        let mac_node = synthetic_node(&mac_state.to_json().unwrap());
        let phone_node = synthetic_node(&phone_state.to_json().unwrap());
        attach_mock_derp_pair(&mac_node, &phone_node).await;

        let mut mac_snap = NetMapSnapshot {
            self_user_id: 7,
            ipv4: mac_state.ipv4,
            home_derp: 900,
            ..Default::default()
        };
        mac_snap.peers.insert(
            2,
            PeerInfo {
                id: 2,
                user_id: 7,
                cap: control::CAPABILITY_VERSION,
                name: "iphone-client-pinnace.ts.net.".into(),
                hostname: "iphone-client-pinnace".into(),
                os: "iOS".into(),
                node_key: phone_node.node_key.public_bytes(),
                disco_key: phone_node.disco_key.public_bytes(),
                ipv4: phone_state.ipv4,
                ipv6: None,
                endpoints: Vec::new(),
                home_derp: 900,
                online: Some(true),
            },
        );
        mac_node.apply_netmap_snapshot(&mac_snap);
        assert!(mac_node.peers().is_empty());

        let mut phone_snap = NetMapSnapshot {
            self_user_id: 7,
            ipv4: phone_state.ipv4,
            home_derp: 900,
            ..Default::default()
        };
        phone_snap.peers.insert(
            1,
            PeerInfo {
                id: 1,
                user_id: 7,
                cap: control::CAPABILITY_VERSION,
                name: "mac-host-pinnace.ts.net.".into(),
                hostname: "mac-host-pinnace".into(),
                os: "macOS".into(),
                node_key: mac_node.node_key.public_bytes(),
                disco_key: mac_node.disco_key.public_bytes(),
                ipv4: mac_state.ipv4,
                ipv6: None,
                endpoints: Vec::new(),
                home_derp: 900,
                online: Some(true),
            },
        );
        phone_node.apply_netmap_snapshot(&phone_snap);
        assert_eq!(
            phone_node.peers(),
            vec![TailnetPeer {
                ip: "100.64.0.10".into(),
                name: "mac-host".into(),
                os: "macOS".into(),
                online: true,
                same_user: true,
                is_pinnace: true,
            }]
        );
        assert!(phone_node.has_peer_ip("100.64.0.10"));
        assert!(!phone_node.has_peer_ip("192.168.1.20"));

        let host_identity = Identity::generate().unwrap();
        let client_identity = Identity::generate().unwrap();
        let host_key = host_identity.key().to_owned();
        let client_key = client_identity.key().to_owned();

        let server_cfg = tls::server_config(&host_identity, AcceptedKeys::Any).unwrap();
        let mut listener = transport::Listener::virtual_only(Arc::new(server_cfg)).unwrap();
        mac_node.attach_listener(&listener.answerer()).unwrap();

        let ck = client_key.clone();
        let accept_task = tokio::spawn(async move {
            let mut held = Vec::new();
            for round in 0..2 {
                let mut incoming = listener.accept().await.unwrap();
                assert_eq!(incoming.peer_key(), ck, "round {round}");
                assert_eq!(incoming.address().ip(), IpAddr::V4(Ipv4Addr::new(100, 64, 0, 20)));
                assert_eq!(incoming.path_kind(), PathKind::Relayed);
                assert!(incoming.is_post_quantum());
                assert!(incoming.is_same_tailnet_user());
                incoming.admit();
                let req = incoming.recv().await.unwrap();
                assert_eq!(req.channel, Channel::Control);
                assert_eq!(&req.payload[..], b"hello-over-tailnet");
                incoming.send(Frame::new(Channel::Control, b"welcome-from-mac".to_vec()).unwrap()).await.unwrap();
                held.push(incoming);
            }
            (listener, held)
        });

        let status_rx = phone_node.subscribe_status();
        // Round 1: discovery dial by IP (`host_key == None`) learns `host_peers[host_key] = 100.64.0.10`.
        let mut client_conn = phone_node
            .dial(&client_identity, None, Some("100.64.0.10"), true)
            .await
            .unwrap()
            .expect("Tailnet DERP dial by IP should succeed");
        assert_eq!(
            phone_node.lock_overlay().persisted.host_peers.get(&host_key).copied(),
            Some(IpAddr::V4(Ipv4Addr::new(100, 64, 0, 10)))
        );
        assert!(status_rx.has_changed().unwrap());
        assert_eq!(client_conn.peer_key(), host_key);
        assert_eq!(client_conn.path_kind(), PathKind::Relayed);
        assert!(client_conn.is_post_quantum());

        let bottle = client_conn.recv().await.unwrap();
        assert_eq!(bottle.channel, Channel::Bottle);
        client_conn
            .send(Frame::new(Channel::Control, b"hello-over-tailnet".to_vec()).unwrap())
            .await
            .unwrap();
        let reply = client_conn.recv().await.unwrap();
        assert_eq!(&reply.payload[..], b"welcome-from-mac");
        drop(client_conn);

        // Round 2: reconnect by `host_key` reuses the shared client `quinn::Endpoint`, WireGuard session, and TLS ticket.
        let mut reused_conn = phone_node
            .dial(&client_identity, Some(&host_key), None, true)
            .await
            .unwrap()
            .expect("Tailnet DERP dial by host_key should reuse endpoint and cached VIP");
        assert_eq!(reused_conn.peer_key(), host_key);
        assert!(reused_conn.is_post_quantum());
        let bottle2 = reused_conn.recv().await.unwrap();
        assert_eq!(bottle2.channel, Channel::Bottle);
        reused_conn
            .send(Frame::new(Channel::Control, b"hello-over-tailnet".to_vec()).unwrap())
            .await
            .unwrap();
        let reply2 = reused_conn.recv().await.unwrap();
        assert_eq!(&reply2.payload[..], b"welcome-from-mac");
        drop(reused_conn);

        let _held = accept_task.await.unwrap();
        mac_node.close();
        phone_node.close();
    }

    #[tokio::test]
    async fn login_session_recovers_when_followup_returns_410_auth_path_not_found() {
        let (client_io, server_io) = tokio::io::duplex(64 * 1024);

        let server_task = tokio::spawn(async move {
            let mut h2_srv = h2::server::handshake(server_io).await.unwrap();
            let mut map_calls = 0usize;
            while let Some(Ok((req, mut respond))) = h2_srv.accept().await {
                let path = req.uri().path().to_owned();
                let mut body = req.into_body();
                let mut raw = Vec::new();
                while let Some(Ok(chunk)) = body.data().await {
                    let _ = body.flow_control().release_capacity(chunk.len());
                    raw.extend_from_slice(&chunk);
                }
                match path.as_str() {
                    "/machine/register" => {
                        let val: serde_json::Value = serde_json::from_slice(&raw).unwrap();
                        assert_eq!(val["Expiry"], "0001-01-01T00:00:00Z");
                        assert_eq!(val["Followup"], "/a/mock123");
                        assert_eq!(val["Hostinfo"]["Package"], "tsnet");
                        assert_eq!(val["Hostinfo"]["NoLogsNoSupport"], true);
                        assert_eq!(val["Hostinfo"]["Hostname"], "test-iphone-pinnace");
                        let resp = http::Response::builder().status(410).body(()).unwrap();
                        let mut tx = respond.send_response(resp, false).unwrap();
                        tx.send_data(Bytes::from_static(b"auth path not found"), true).unwrap();
                    }
                    "/machine/map" => {
                        let val: serde_json::Value = serde_json::from_slice(&raw).unwrap();
                        assert_eq!(val["ReadOnly"], true);
                        assert_eq!(val["OmitPeers"], true);
                        assert_eq!(val["Stream"], false);
                        map_calls += 1;
                        if map_calls == 1 {
                            let resp = http::Response::builder().status(401).body(()).unwrap();
                            let mut tx = respond.send_response(resp, false).unwrap();
                            tx.send_data(Bytes::from_static(b"unauthorized"), true).unwrap();
                        } else {
                            let map_json = serde_json::json!({
                                "Domain": "example.ts.net",
                                "UserProfiles": [{
                                    "ID": 7,
                                    "LoginName": "user@example.com",
                                    "DisplayName": "Test User"
                                }],
                                "Node": {
                                    "ID": 42,
                                    "User": 7,
                                    "Name": "iphone.example.ts.net.",
                                    "Addresses": ["100.88.1.2/32", "fd7a:115c:a1e0::2/128"],
                                    "MachineAuthorized": true,
                                    "Expired": false
                                }
                            });
                            let encoded = serde_json::to_vec(&map_json).unwrap();
                            let mut framed = Vec::with_capacity(4 + encoded.len());
                            framed.extend_from_slice(&(encoded.len() as u32).to_le_bytes());
                            framed.extend_from_slice(&encoded);
                            let resp = http::Response::builder().status(200).body(()).unwrap();
                            let mut tx = respond.send_response(resp, false).unwrap();
                            tx.send_data(Bytes::from(framed), true).unwrap();
                        }
                    }
                    other => panic!("unexpected path: {other}"),
                }
            }
        });

        let state = TailnetState::new(None, "test-iphone", None);
        let node_pub = state.node_key().unwrap().public_bytes();
        let control = ControlSession::from_h2_io("control.test".into(), client_io).await.unwrap();
        let session = LoginSession {
            auth_url: "/a/mock123".into(),
            authorized_immediately: false,
            control,
            state,
            node_pub,
        };

        let saved_json = session
            .wait_authorized_inner(Duration::from_millis(10), Duration::from_secs(5))
            .await
            .unwrap();
        let restored = TailnetState::from_json(&saved_json).unwrap();
        assert_eq!(restored.ipv4, Some(Ipv4Addr::new(100, 88, 1, 2)));
        assert_eq!(restored.login_name, "user@example.com");
        assert_eq!(restored.tailnet_name, "example.ts.net");
        server_task.abort();
    }

    #[tokio::test]
    async fn quic_session_auto_discovers_and_switches_to_vps_peer_relay() {
        use crate::tailnet::control::WireMapResponse;
        use crate::tailnet::keys::format_prefixed_key;
        use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

        async fn synthetic_udp_node(state_json: &str) -> Arc<TailnetNode> {
            let persisted = TailnetState::from_json(state_json).unwrap();
            let node_key = persisted.node_key().unwrap();
            let disco_key = PrivateKey::generate();
            let udp4 = Arc::new(UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap());
            let (status_tx, _) = watch::channel(TailnetStatus { connected: true, ..Default::default() });
            let (derp_ev_tx, derp_ev_rx) = mpsc::channel(128);
            let (closed, _) = watch::channel(false);
            let overlay = OverlayState {
                persisted,
                self_user_id: 0,
                preferred_derp: 900,
                derp_map: DerpMap::default(),
                our_endpoints: Vec::new(),
                relay_candidates: Vec::new(),
                peers: HashMap::new(),
                by_disco: HashMap::new(),
                by_ip: HashMap::new(),
                derp_clients: HashMap::new(),
                client_socket: None,
                host_socket: None,
            };
            let node = Arc::new(TailnetNode {
                node_key,
                disco_key,
                udp4: Some(udp4),
                udp6: None,
                overlay: Mutex::new(overlay),
                client_endpoint: Mutex::new(None),
                derp_ev_tx,
                map_update_notify: Notify::new(),
                netmap_ready: Notify::new(),
                status_tx,
                tasks: Mutex::new(Vec::new()),
                listener_task: Mutex::new(None),
                closed,
            });
            let d_node = Arc::clone(&node);
            node.lock_tasks().push(tokio::spawn(async move { d_node.run_dataplane_loop(derp_ev_rx).await }));
            node
        }

        let mut mac_state = TailnetState::new(None, "mac-host", None);
        mac_state.ipv4 = Some(Ipv4Addr::new(100, 64, 0, 10));
        let mut phone_state = TailnetState::new(None, "iphone-client", None);
        phone_state.ipv4 = Some(Ipv4Addr::new(100, 64, 0, 20));

        let mac_node = synthetic_udp_node(&mac_state.to_json().unwrap()).await;
        let phone_node = synthetic_udp_node(&phone_state.to_json().unwrap()).await;
        let vps_node_key = PrivateKey::generate();
        let vps_disco_key = PrivateKey::generate();
        let vps_udp = Arc::new(UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap());
        let vps_addr = vps_udp.local_addr().unwrap();

        // 3-way mock DERP hub (mac <-> phone <-> vps) with an atomic kill-switch to sever DERP mid-session.
        let derp_enabled = Arc::new(AtomicBool::new(true));
        let (vps_derp_ev_tx, mut vps_derp_ev_rx) = mpsc::channel(128);
        let derp_srv_key = PrivateKey::generate();
        let mut client_ios = Vec::new();
        let mut server_ios = Vec::new();
        let participant_pubs = [
            mac_node.node_key.public_bytes(),
            phone_node.node_key.public_bytes(),
            vps_node_key.public_bytes(),
        ];
        for pub_k in participant_pubs {
            let (c_io, s_io) = tokio::io::duplex(256 * 1024);
            client_ios.push(c_io);
            server_ios.push((pub_k, s_io));
        }

        let derp_flag = Arc::clone(&derp_enabled);
        let hub_task = tokio::spawn(async move {
            let mut writers = HashMap::new();
            let mut readers = Vec::new();
            for (expected_pub, mut s) in server_ios {
                let mut g = Vec::with_capacity(45);
                g.push(0x01);
                g.extend_from_slice(&40u32.to_be_bytes());
                g.extend_from_slice(b"DERP\xf0\x9f\x94\x91");
                g.extend_from_slice(&derp_srv_key.public_bytes());
                s.write_all(&g).await.unwrap();
                let mut hdr = [0u8; 5];
                s.read_exact(&mut hdr).await.unwrap();
                let len = u32::from_be_bytes([hdr[1], hdr[2], hdr[3], hdr[4]]) as usize;
                let mut ci = vec![0u8; len];
                s.read_exact(&mut ci).await.unwrap();
                let nonce: [u8; 24] = ci[32..56].try_into().unwrap();
                let _ = nacl_box_open(&derp_srv_key, &expected_pub, &nonce, &ci[56..]).unwrap();
                s.write_all(&[0x03, 0, 0, 0, 0]).await.unwrap();
                s.flush().await.unwrap();
                let (r, w) = tokio::io::split(s);
                let (w_tx, mut w_rx) = mpsc::unbounded_channel::<Vec<u8>>();
                tokio::spawn(async move {
                    let mut w = w;
                    while let Some(frame) = w_rx.recv().await {
                        if w.write_all(&frame).await.is_err() || w.flush().await.is_err() {
                            break;
                        }
                    }
                });
                writers.insert(expected_pub, w_tx);
                readers.push((expected_pub, r));
            }
            let writers = Arc::new(writers);
            let mut tasks = JoinSet::new();
            for (src_pub, mut r) in readers {
                let writers = Arc::clone(&writers);
                let flag = Arc::clone(&derp_flag);
                tasks.spawn(async move {
                    let mut buf = BytesMut::new();
                    loop {
                        while buf.len() < 5 {
                            if r.read_buf(&mut buf).await.unwrap_or(0) == 0 {
                                return;
                            }
                        }
                        let ft = buf[0];
                        let len = u32::from_be_bytes([buf[1], buf[2], buf[3], buf[4]]) as usize;
                        buf.advance(5);
                        while buf.len() < len {
                            if r.read_buf(&mut buf).await.unwrap_or(0) == 0 {
                                return;
                            }
                        }
                        let payload = buf.split_to(len);
                        if ft == 0x04
                            && payload.len() >= 32
                            && flag.load(Ordering::SeqCst)
                        {
                            let dst_pub: [u8; 32] = payload[0..32].try_into().unwrap();
                            if let Some(tx) = writers.get(&dst_pub) {
                                let pkt = &payload[32..];
                                let rlen = (32 + pkt.len()) as u32;
                                let mut frame = Vec::with_capacity(5 + 32 + pkt.len());
                                frame.push(0x05);
                                frame.extend_from_slice(&rlen.to_be_bytes());
                                frame.extend_from_slice(&src_pub);
                                frame.extend_from_slice(pkt);
                                let _ = tx.send(frame);
                            }
                        }
                    }
                });
            }
            while tasks.join_next().await.is_some() {}
        });

        let mut c_iter = client_ios.into_iter();
        let h_mac = derp::handshake_and_spawn(
            c_iter.next().unwrap(),
            Vec::new(),
            900,
            &mac_node.node_key,
            true,
            mac_node.derp_ev_tx.clone(),
        )
        .await
        .unwrap();
        let h_phone = derp::handshake_and_spawn(
            c_iter.next().unwrap(),
            Vec::new(),
            900,
            &phone_node.node_key,
            true,
            phone_node.derp_ev_tx.clone(),
        )
        .await
        .unwrap();
        let h_vps = derp::handshake_and_spawn(
            c_iter.next().unwrap(),
            Vec::new(),
            900,
            &vps_node_key,
            true,
            vps_derp_ev_tx,
        )
        .await
        .unwrap();
        mac_node.lock_overlay().derp_clients.insert(900, h_mac);
        phone_node.lock_overlay().derp_clients.insert(900, h_phone);

        // Mock VPS `tailscaled` udprelay Server: handles DERP 0x08/0x09 + Geneve 0x04/0x05/0x06 + raw VNI forwarding.
        let relayed_wg_pkts = Arc::new(AtomicUsize::new(0));
        let max_udp_datagram = Arc::new(AtomicUsize::new(0));
        let wg_counter = Arc::clone(&relayed_wg_pkts);
        let max_len_tracker = Arc::clone(&max_udp_datagram);
        let vps_disco_for_task = vps_disco_key.clone();
        let vps_udp_for_task = Arc::clone(&vps_udp);
        let vps_task = tokio::spawn(async move {
            const RELAY_VNI: u32 = 619;
            let mut allocated_pair: Option<[[u8; 32]; 2]> = None;
            let mut challenges: HashMap<[u8; 32], (u32, SocketAddr, [u8; 32])> = HashMap::new();
            let mut bound: HashMap<[u8; 32], SocketAddr> = HashMap::new();
            let mut buf = vec![0u8; 65_536];

            loop {
                tokio::select! {
                    Some(ev) = vps_derp_ev_rx.recv() => {
                        if let DerpEvent::Packet { src_key, data, .. } = ev
                            && let Some(sender_disco) = source_probe_key(&data)
                            && let Ok(ProbeMessage::AllocRelayReq { client_disco, generation }) =
                                probe::open(&vps_disco_for_task, &sender_disco, &data)
                        {
                            let pair = *allocated_pair.get_or_insert(client_disco);
                            let ep = RelayEndpoint {
                                server_disco: vps_disco_for_task.public_bytes(),
                                client_disco: pair,
                                lamport_id: 1,
                                vni: RELAY_VNI,
                                bind_lifetime_ns: 10_000_000_000,
                                steady_lifetime_ns: 30_000_000_000,
                                addr_ports: vec![vps_addr],
                            };
                            let resp = ProbeMessage::AllocRelayResp { generation, endpoint: ep };
                            let wire = probe::seal(&vps_disco_for_task, &sender_disco, &resp).unwrap();
                            let _ = h_vps.try_send_packet(src_key, Bytes::from(wire));
                        }
                    }
                    Ok((len, client_addr)) = vps_udp_for_task.recv_from(&mut buf) => {
                        max_len_tracker.fetch_max(len, Ordering::Relaxed);
                        let Some(gp) = decode_geneve(&buf[..len]) else { continue };
                        if gp.vni != RELAY_VNI {
                            continue;
                        }
                        if gp.control && gp.protocol == GENEVE_PROTO_DISCO {
                            let Some(sender_disco) = source_probe_key(gp.payload) else { continue };
                            let Ok(msg) = probe::open(&vps_disco_for_task, &sender_disco, gp.payload) else { continue };
                            let Some(pair) = allocated_pair else { continue };
                            let expected_remote = if pair[0] == sender_disco {
                                pair[1]
                            } else if pair[1] == sender_disco {
                                pair[0]
                            } else {
                                continue;
                            };
                            match msg {
                                ProbeMessage::BindRelay(c) if c.vni == RELAY_VNI && c.remote_key == expected_remote => {
                                    let mut ch = [0u8; 32];
                                    rand::rng().fill_bytes(&mut ch);
                                    challenges.insert(sender_disco, (c.generation, client_addr, ch));
                                    let reply = ProbeMessage::BindRelayChallenge(RelayBindCommon {
                                        vni: RELAY_VNI,
                                        generation: c.generation,
                                        remote_key: c.remote_key,
                                        challenge: ch,
                                    });
                                    let inner = probe::seal(&vps_disco_for_task, &sender_disco, &reply).unwrap();
                                    let framed = wrap_geneve(true, GENEVE_PROTO_DISCO, RELAY_VNI, &inner);
                                    let _ = vps_udp_for_task.send_to(&framed, client_addr).await;
                                }
                                ProbeMessage::BindRelayAnswer(c) => {
                                    if let Some(&(gen_expected, addr_expected, ch_expected)) = challenges.get(&sender_disco)
                                        && c.vni == RELAY_VNI
                                        && c.generation == gen_expected
                                        && client_addr == addr_expected
                                        && c.challenge == ch_expected
                                    {
                                        bound.insert(sender_disco, client_addr);
                                    }
                                }
                                _ => {}
                            }
                        } else if let Some(pair) = allocated_pair
                            && let (Some(&addr0), Some(&addr1)) = (bound.get(&pair[0]), bound.get(&pair[1]))
                        {
                            let dst = if client_addr == addr0 {
                                addr1
                            } else if client_addr == addr1 {
                                addr0
                            } else {
                                continue;
                            };
                            if gp.protocol == GENEVE_PROTO_WG {
                                wg_counter.fetch_add(1, Ordering::Relaxed);
                            }
                            let _ = vps_udp_for_task.send_to(&buf[..len], dst).await;
                        }
                    }
                }
            }
        });

        // Feed realistic MapResponse JSON (including PacketFilter `/cap/relay-target` grant) into both peers.
        let vps_peer_json = serde_json::json!({
            "ID": 99,
            "User": 7,
            "Cap": 121,
            "Name": "vps-relay",
            "Key": format_prefixed_key("nodekey", &vps_node_key.public_bytes()),
            "DiscoKey": format_prefixed_key("discokey", &vps_disco_key.public_bytes()),
            "Addresses": ["100.64.0.99/32"],
            "HomeDERP": 900,
            "Online": true,
            "Hostinfo": { "Hostname": "vps-relay", "OS": "linux" }
        });
        let filter_json = serde_json::json!([{
            "SrcIPs": ["100.64.0.99/32"],
            "CapGrant": [{
                "Dsts": ["*"],
                "CapMap": { "peer/cap/relay-target": [] }
            }]
        }]);

        let mac_map_wire: WireMapResponse = serde_json::from_value(serde_json::json!({
            "Node": { "ID": 1, "User": 7, "Addresses": ["100.64.0.10/32"], "HomeDERP": 900 },
            "Peers": [
                {
                    "ID": 2,
                    "User": 7,
                    "Cap": 121,
                    "Name": "iphone-client-pinnace",
                    "Key": format_prefixed_key("nodekey", &phone_node.node_key.public_bytes()),
                    "DiscoKey": format_prefixed_key("discokey", &phone_node.disco_key.public_bytes()),
                    "Addresses": ["100.64.0.20/32"],
                    "HomeDERP": 900,
                    "Online": true,
                    "Hostinfo": { "Hostname": "iphone-client-pinnace", "OS": "iOS" }
                },
                vps_peer_json.clone()
            ],
            "PacketFilter": filter_json.clone()
        }))
        .unwrap();
        let mut mac_snap = NetMapSnapshot::default();
        mac_snap.apply(mac_map_wire);
        mac_node.apply_netmap_snapshot(&mac_snap);
        assert_eq!(mac_node.lock_overlay().relay_candidates, vec![vps_node_key.public_bytes()]);

        let phone_map_wire: WireMapResponse = serde_json::from_value(serde_json::json!({
            "Node": { "ID": 2, "User": 7, "Addresses": ["100.64.0.20/32"], "HomeDERP": 900 },
            "Peers": [
                {
                    "ID": 1,
                    "User": 7,
                    "Cap": 121,
                    "Name": "mac-host-pinnace",
                    "Key": format_prefixed_key("nodekey", &mac_node.node_key.public_bytes()),
                    "DiscoKey": format_prefixed_key("discokey", &mac_node.disco_key.public_bytes()),
                    "Addresses": ["100.64.0.10/32"],
                    "HomeDERP": 900,
                    "Online": true,
                    "Hostinfo": { "Hostname": "mac-host-pinnace", "OS": "macOS" }
                },
                vps_peer_json
            ],
            "PacketFilter": filter_json
        }))
        .unwrap();
        let mut phone_snap = NetMapSnapshot::default();
        phone_snap.apply(phone_map_wire);
        phone_node.apply_netmap_snapshot(&phone_snap);
        assert_eq!(phone_node.lock_overlay().relay_candidates, vec![vps_node_key.public_bytes()]);

        let host_identity = Identity::generate().unwrap();
        let client_identity = Identity::generate().unwrap();
        let host_key = host_identity.key().to_owned();
        let client_key = client_identity.key().to_owned();

        let server_cfg = tls::server_config(&host_identity, AcceptedKeys::Any).unwrap();
        let mut listener = transport::Listener::virtual_only(Arc::new(server_cfg)).unwrap();
        mac_node.attach_listener(&listener.answerer()).unwrap();

        // Random, so deflate (control payloads of `wire::DEFLATE_THRESHOLD` and more) can't shrink them to a few packets.
        let mut large_req = vec![0u8; 32 * 1024];
        let mut large_resp = vec![0u8; 32 * 1024];
        rand::rng().fill_bytes(&mut large_req);
        rand::rng().fill_bytes(&mut large_resp);
        let expected_req = large_req.clone();
        let send_resp = large_resp.clone();

        let accept_task = tokio::spawn(async move {
            let mut held = Vec::new();
            for _ in 0..2 {
                let mut incoming = listener.accept().await.unwrap();
                assert_eq!(incoming.peer_key(), client_key);
                incoming.admit();
                let req = incoming.recv().await.unwrap();
                assert_eq!(incoming.path_kind(), PathKind::PeerRelay);
                assert_eq!(req.channel, Channel::Control);
                assert_eq!(&req.payload[..], expected_req.as_slice());
                incoming.send(Frame::new(Channel::Control, send_resp.clone()).unwrap()).await.unwrap();
                held.push(incoming);
            }
            (listener, held)
        });

        let mut conn = phone_node
            .dial(&client_identity, None, Some("100.64.0.10"), true)
            .await
            .unwrap()
            .expect("dial should succeed");
        let _ = conn.recv().await.unwrap();

        // Wait until both endpoints finish the 3-way Geneve challenge-response & end-to-end Disco Ping/Pong.
        let deadline = Instant::now() + Duration::from_secs(3);
        loop {
            let phone_ready = phone_node
                .lock_overlay()
                .peers
                .get(&mac_node.node_key.public_bytes())
                .and_then(PeerSlot::active_relay)
                .is_some();
            let mac_ready = mac_node
                .lock_overlay()
                .peers
                .get(&phone_node.node_key.public_bytes())
                .and_then(PeerSlot::active_relay)
                .is_some();
            if phone_ready && mac_ready {
                break;
            }
            assert!(Instant::now() < deadline, "timed out waiting for Peer Relay activation");
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        // Existing connection's PathKind atomically upgraded in place without reconnecting.
        assert_eq!(conn.path_kind(), PathKind::PeerRelay);

        // Sever DERP completely: all subsequent 32 KiB transfers and reconnects must run 100% over VPS Peer Relay UDP.
        derp_enabled.store(false, Ordering::SeqCst);
        relayed_wg_pkts.store(0, Ordering::SeqCst);

        conn.send(Frame::new(Channel::Control, large_req.clone()).unwrap()).await.unwrap();
        let reply = conn.recv().await.unwrap();
        assert_eq!(&reply.payload[..], large_resp.as_slice());
        drop(conn);

        // Second QUIC session with DERP completely severed.
        let mut conn2 = phone_node
            .dial(&client_identity, Some(&host_key), None, true)
            .await
            .unwrap()
            .expect("reconnect over active VPS Peer Relay without DERP should succeed");
        assert_eq!(conn2.path_kind(), PathKind::PeerRelay);
        let _ = conn2.recv().await.unwrap();
        conn2.send(Frame::new(Channel::Control, large_req).unwrap()).await.unwrap();
        let reply2 = conn2.recv().await.unwrap();
        assert_eq!(&reply2.payload[..], large_resp.as_slice());
        drop(conn2);

        let _held = accept_task.await.unwrap();

        let relayed_count = relayed_wg_pkts.load(Ordering::SeqCst);
        let max_dgram = max_udp_datagram.load(Ordering::SeqCst);
        assert!(relayed_count >= 40, "expected >= 40 relayed WG packets, got {relayed_count}");
        // 1340 QUIC + 28 IPv4/UDP -> 1376 padded + 32 WG + 8 Geneve = 1416 bytes max UDP payload.
        assert!((1200..=1416).contains(&max_dgram), "unexpected relayed UDP size {max_dgram}");

        // Verify relayed traffic never polluted direct UDP paths or self endpoints.
        {
            let st_phone = phone_node.lock_overlay();
            assert!(st_phone.our_endpoints.is_empty());
            let slot = st_phone.peers.get(&mac_node.node_key.public_bytes()).unwrap();
            assert!(slot.best_udp.is_none());
            assert_eq!(slot.active_relay().unwrap().addr, vps_addr);
            assert_eq!(slot.active_relay().unwrap().vni, 619);
        }
        {
            let st_mac = mac_node.lock_overlay();
            assert!(st_mac.our_endpoints.is_empty());
            let slot = st_mac.peers.get(&phone_node.node_key.public_bytes()).unwrap();
            assert!(slot.best_udp.is_none());
            assert_eq!(slot.active_relay().unwrap().addr, vps_addr);
            assert_eq!(slot.active_relay().unwrap().vni, 619);
        }

        mac_node.close();
        phone_node.close();
        vps_task.abort();
        hub_task.abort();
    }
}
