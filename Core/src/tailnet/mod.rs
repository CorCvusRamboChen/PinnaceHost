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
use std::sync::atomic::{AtomicU16, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::task::{Context, Poll};
use std::time::{Duration, Instant};

use bytes::Bytes;
use quinn::udp::{RecvMeta, Transmit};
use quinn::{AsyncUdpSocket, EndpointConfig, UdpPoller};
use rand::RngCore;
use tokio::net::UdpSocket;
use tokio::sync::{Notify, mpsc, watch};
use tokio::task::{JoinHandle, JoinSet};

use crate::identity::Identity;
use crate::tls::{self, AcceptedKeys};
use crate::transport::{self, Answerer, Connection, PORT, PathKind};

use control::{ControlSession, NetMapSnapshot, PeerInfo};
use derp::{DerpEvent, DerpHandle, DerpMap};
use ip_udp::{DecodedIpPacket, decode_ip_packet, udp_packet_len, write_udp_packet};
pub use keys::generate_machine_key;
use keys::{PrivateKey, TailnetState};
use probe::{ProbeMessage, build_stun_request, local_lan_endpoints, parse_stun_reply, source_probe_key};
use wireguard::{WgInputOutcome, WgPeerSession, initiation_sender_key, receiver_index_of_packet};

const DIRECT_PATH_TTL: Duration = Duration::from_secs(40);
const PROBE_COOLDOWN: Duration = Duration::from_millis(1200);
const DIRECT_WAIT_WINDOW: Duration = Duration::from_millis(2500);
const DIRECT_DIAL_TIMEOUT: Duration = Duration::from_millis(3500);
const RELAY_DIAL_TIMEOUT: Duration = Duration::from_secs(8);
const NETMAP_READY_WAIT: Duration = Duration::from_secs(6);
const LOGIN_POLL_INTERVAL: Duration = Duration::from_millis(800);
const LOGIN_WAIT_TIMEOUT: Duration = Duration::from_secs(600);
const SOCKET_QUEUE: usize = 256;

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

struct PeerSlot {
    info: PeerInfo,
    wg: WgPeerSession,
    best_udp: Option<(SocketAddr, Instant)>,
    last_probe: Option<Instant>,
    direct_notify: Arc<Notify>,
}

impl PeerSlot {
    fn active_direct_addr(&self) -> Option<SocketAddr> {
        self.best_udp
            .and_then(|(addr, at)| (at.elapsed() < DIRECT_PATH_TTL).then_some(addr))
    }
}

#[derive(Clone)]
struct OverlayDatagram {
    src: SocketAddr,
    dst_ip: IpAddr,
    payload: Bytes,
}

struct OverlayState {
    persisted: TailnetState,
    preferred_derp: u16,
    derp_map: DerpMap,
    our_endpoints: Vec<SocketAddr>,
    peers: HashMap<[u8; 32], PeerSlot>,
    by_disco: HashMap<[u8; 32], [u8; 32]>,
    by_ip: HashMap<IpAddr, [u8; 32]>,
    derp_clients: HashMap<u16, DerpHandle>,
    client_sockets: HashMap<u16, mpsc::Sender<OverlayDatagram>>,
    host_socket: Option<mpsc::Sender<OverlayDatagram>>,
}

/// Live embedded Tailnet node shared across Host listener and/or Client `AfarChannel` dials.
pub struct TailnetNode {
    node_key: PrivateKey,
    disco_key: PrivateKey,
    udp4: Option<Arc<UdpSocket>>,
    udp6: Option<Arc<UdpSocket>>,
    overlay: Mutex<OverlayState>,
    derp_ev_tx: mpsc::Sender<DerpEvent>,
    map_update_notify: Notify,
    netmap_ready: Notify,
    status_tx: watch::Sender<TailnetStatus>,
    next_ephemeral_port: AtomicU16,
    tasks: Mutex<Vec<JoinHandle<()>>>,
    listener_task: Mutex<Option<JoinHandle<()>>>,
    closed: watch::Sender<bool>,
}

impl TailnetNode {
    pub async fn resume(state_json: &str) -> Result<Arc<Self>, Error> {
        let mut persisted = TailnetState::from_json(state_json)?;
        persisted.hostname = keys::pinnace_hostname(&persisted.hostname);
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
            preferred_derp: 0,
            derp_map: DerpMap::default(),
            our_endpoints,
            peers: HashMap::new(),
            by_disco: HashMap::new(),
            by_ip: HashMap::new(),
            derp_clients: HashMap::new(),
            client_sockets: HashMap::new(),
            host_socket: None,
        };

        let node = Arc::new(Self {
            node_key,
            disco_key,
            udp4,
            udp6,
            overlay: Mutex::new(overlay),
            derp_ev_tx,
            map_update_notify: Notify::new(),
            netmap_ready: Notify::new(),
            status_tx,
            next_ephemeral_port: AtomicU16::new(41_000),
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

    /// Attaches a Host `Listener`'s `Answerer` so any Tailnet peer dialing `<this-mac-tailscale-ip>:5988`
    /// is decrypted in userspace and handed directly into `Listener::accept()`.
    pub fn attach_listener(self: &Arc<Self>, answerer: &Answerer) -> Result<(), Error> {
        let (tx, rx) = mpsc::channel(SOCKET_QUEUE);
        self.lock_overlay().host_socket = Some(tx);
        let socket = Arc::new(OverlaySocket { node: Arc::clone(self), client: None, inbound: Mutex::new(rx) });
        let node_for_kind = Arc::clone(self);
        let handle = answerer.serve_overlay(socket, move |addr| node_for_kind.path_kind_for_ip(addr.ip()))?;
        let mut slot = self.listener_task.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(prev) = slot.replace(handle) {
            prev.abort();
        }
        Ok(())
    }

    /// Dials `host_key` over Tailnet.
    /// - When `allow_derp == false`: probes direct UDP via Disco for up to `2.5s` and returns `Ok(None)` if no direct
    ///   UDP path exists (letting CloudKit run before falling back to DERP).
    /// - When `allow_derp == true`: allows DERP relay immediately while Disco upgrades in parallel.
    pub async fn dial(
        self: &Arc<Self>,
        identity: &Identity,
        host_key: &str,
        allow_derp: bool,
    ) -> Result<Option<Connection>, Error> {
        self.wait_for_netmap().await;
        let tls_config = Arc::new(tls::client_config(identity, AcceptedKeys::only([host_key]))?);

        // 1. Try cached peer VIP for `host_key` first if known.
        let cached_ip = self.lock_overlay().persisted.host_peers.get(host_key).copied();
        if let Some(ip) = cached_ip {
            if let Some(conn) = self.try_dial_peer_ip(ip, allow_derp, tls_config.clone()).await {
                return Ok(Some(conn));
            }
            if allow_derp {
                self.lock_overlay().persisted.host_peers.remove(host_key);
            }
        }

        // 2. Race candidate peers in the tailnet (PinnedKeys ensures only `host_key` can complete TLS).
        let candidates = self.candidate_host_ips(cached_ip);
        if candidates.is_empty() {
            return Ok(None);
        }

        let mut attempts = JoinSet::new();
        for ip in candidates {
            let node = Arc::clone(self);
            let cfg = tls_config.clone();
            attempts.spawn(async move { node.try_dial_peer_ip(ip, allow_derp, cfg).await.map(|c| (ip, c)) });
        }

        while let Some(joined) = attempts.join_next().await {
            if let Ok(Some((winner_ip, conn))) = joined {
                attempts.abort_all();
                let changed = self
                    .lock_overlay()
                    .persisted
                    .host_peers
                    .insert(host_key.to_owned(), winner_ip)
                    != Some(winner_ip);
                if changed {
                    self.status_tx.send_modify(|_| {});
                }
                return Ok(Some(conn));
            }
        }
        Ok(None)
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
        if let Some(h) = self.listener_task.lock().unwrap_or_else(PoisonError::into_inner).take() {
            h.abort();
        }
        for handle in self.lock_tasks().drain(..) {
            handle.abort();
        }
        let mut st = self.lock_overlay();
        st.derp_clients.clear();
        st.client_sockets.clear();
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

    fn candidate_host_ips(&self, skip: Option<IpAddr>) -> Vec<IpAddr> {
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
                if Some(ip) == skip {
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
            let nk = *st.by_ip.get(&peer_ip)?;
            let slot = st.peers.get(&nk)?;
            (nk, Arc::clone(&slot.direct_notify), slot.active_direct_addr().is_some())
        };

        self.trigger_probe(peer_node_key);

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

        let self_ip = {
            let st = self.lock_overlay();
            match peer_ip {
                IpAddr::V4(_) => IpAddr::V4(st.persisted.ipv4?),
                IpAddr::V6(_) => IpAddr::V6(st.persisted.ipv6?),
            }
        };

        let local_port = self.alloc_client_port();
        let (tx, rx) = mpsc::channel(SOCKET_QUEUE);
        self.lock_overlay().client_sockets.insert(local_port, tx);

        let socket = Arc::new(OverlaySocket {
            node: Arc::clone(self),
            client: Some((SocketAddr::new(self_ip, local_port), allow_derp)),
            inbound: Mutex::new(rx),
        });
        let runtime = quinn::default_runtime()?;
        let ep = quinn::Endpoint::new_with_abstract_socket(EndpointConfig::default(), None, socket, runtime).ok()?;

        let timeout = if allow_derp { RELAY_DIAL_TIMEOUT } else { DIRECT_DIAL_TIMEOUT };
        let target = SocketAddr::new(peer_ip, PORT);
        match tokio::time::timeout(timeout, transport::connect_overlay(ep.clone(), target, tls_config)).await {
            Ok(Ok(mut conn)) => {
                let detected = self.path_kind_for_ip(peer_ip);
                conn.set_path_kind(if !allow_derp && detected == PathKind::Relayed {
                    PathKind::Punched
                } else {
                    detected
                });
                Some(conn)
            }
            _ => {
                ep.close(quinn::VarInt::from_u32(0), b"dial failed");
                None
            }
        }
    }

    fn path_kind_for_ip(&self, peer_ip: IpAddr) -> PathKind {
        let st = self.lock_overlay();
        let Some(&nk) = st.by_ip.get(&peer_ip) else { return PathKind::Relayed };
        let Some(slot) = st.peers.get(&nk) else { return PathKind::Relayed };
        match slot.active_direct_addr() {
            Some(addr) if is_private_lan_ip(addr.ip()) => PathKind::Lan,
            Some(_) => PathKind::Punched,
            None => PathKind::Relayed,
        }
    }

    fn alloc_client_port(&self) -> u16 {
        let st = self.lock_overlay();
        for _ in 0..1024 {
            let p = self.next_ephemeral_port.fetch_add(1, Ordering::Relaxed);
            let port = if p < 40_000 { 40_000 + (p % 20_000) } else { p };
            if port != PORT && !st.client_sockets.contains_key(&port) {
                return port;
            }
        }
        49_152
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
                    netmap.apply(msg);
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
        let mut st = self.lock_overlay();
        let prev_pref = st.preferred_derp;
        let mut state_changed = false;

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

        // Sync peers preserving active WireGuard sessions & verified Disco UDP paths.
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
                let mut merged = info.clone();
                for ep in &existing.info.endpoints {
                    if !merged.endpoints.contains(ep) {
                        merged.endpoints.push(*ep);
                    }
                }
                existing.info = merged;
            } else {
                st.peers.insert(
                    info.node_key,
                    PeerSlot {
                        info: info.clone(),
                        wg: WgPeerSession::new(self.node_key.clone(), info.node_key),
                        best_udp: None,
                        last_probe: None,
                        direct_notify: Arc::new(Notify::new()),
                    },
                );
            }
        }
        st.peers.retain(|k, _| active_keys.contains(k));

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
            let changed = state_changed || *cur != status;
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

    fn trigger_probe(&self, peer_node_key: [u8; 32]) {
        let (disco_pub, endpoints, home_derp, our_eps) = {
            let mut st = self.lock_overlay();
            let Some(slot) = st.peers.get_mut(&peer_node_key) else { return };
            if slot.info.disco_key == [0u8; 32] {
                return;
            }
            if slot.last_probe.is_some_and(|t| t.elapsed() < PROBE_COOLDOWN) {
                return;
            }
            slot.last_probe = Some(Instant::now());
            (
                slot.info.disco_key,
                slot.info.endpoints.clone(),
                slot.info.home_derp,
                st.our_endpoints.clone(),
            )
        };

        let mut tx_id = [0u8; 12];
        rand::rng().fill_bytes(&mut tx_id);
        let ping_msg = ProbeMessage::Ping { tx_id, node_key: self.node_key.public_bytes() };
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

    fn send_overlay_udp(&self, src: SocketAddr, dst: SocketAddr, payload: &[u8], allow_derp: bool) -> io::Result<()> {
        let ip_len = udp_packet_len(src, dst, payload.len())
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "IP family mismatch or packet too large"))?;

        let (peer_nk, direct_addr, home_derp, wg_pkts, refresh_probe) = {
            let mut st = self.lock_overlay();
            let Some(&nk) = st.by_ip.get(&dst.ip()) else {
                return Err(io::Error::new(io::ErrorKind::AddrNotAvailable, "unknown Tailnet peer IP"));
            };
            let Some(slot) = st.peers.get_mut(&nk) else {
                return Err(io::Error::new(io::ErrorKind::AddrNotAvailable, "missing Tailnet peer slot"));
            };
            let direct = slot.active_direct_addr();
            if direct.is_none() && !allow_derp {
                return Err(io::Error::new(io::ErrorKind::WouldBlock, "direct Tailnet path not ready"));
            }
            let wg_pkts = slot
                .wg
                .encapsulate_with(ip_len, |buf| write_udp_packet(buf, src, dst, payload))
                .map_err(|e| io::Error::other(e.to_string()))?;
            let refresh = direct.is_none() || slot.last_probe.is_none_or(|t| t.elapsed() >= Duration::from_secs(10));
            (nk, direct, slot.info.home_derp, wg_pkts, refresh)
        };

        for pkt in wg_pkts {
            if let Some(addr) = direct_addr {
                self.send_udp_nowait(addr, pkt);
            } else {
                self.send_via_derp(home_derp, peer_nk, pkt);
            }
        }
        if refresh_probe {
            self.trigger_probe(peer_nk);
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
        &self,
        pkt: &[u8],
        udp_src: Option<SocketAddr>,
        derp_src: Option<(u16, [u8; 32])>,
    ) {
        if udp_src.is_some()
            && let Some(mapped) = parse_stun_reply(pkt)
        {
            let added = {
                let mut st = self.lock_overlay();
                if !st.our_endpoints.contains(&mapped) {
                    st.our_endpoints.push(mapped);
                    true
                } else {
                    false
                }
            };
            if added {
                self.map_update_notify.notify_one();
            }
            return;
        }

        if let Some(sender_disco) = source_probe_key(pkt) {
            self.handle_inbound_probe(sender_disco, pkt, udp_src, derp_src);
            return;
        }

        self.handle_inbound_wireguard(pkt, udp_src, derp_src);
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
                            slot.best_udp = Some((remote_addr, Instant::now()));
                            slot.direct_notify.notify_waiters();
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
                            slot.best_udp = Some((remote_addr, Instant::now()));
                            slot.direct_notify.notify_waiters();
                        }
                        if !src.ip().is_unspecified() && !st.our_endpoints.contains(&src) {
                            st.our_endpoints.push(src);
                            learned_self_ep = true;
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
                    for ep in endpoints {
                        if !slot.info.endpoints.contains(&ep) {
                            slot.info.endpoints.push(ep);
                        }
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
        }
    }

    fn handle_inbound_wireguard(
        &self,
        pkt: &[u8],
        udp_src: Option<SocketAddr>,
        derp_src: Option<(u16, [u8; 32])>,
    ) {
        let peer_nk = if let Some((_, nk)) = derp_src {
            Some(nk)
        } else if let Some(local_idx) = receiver_index_of_packet(pkt) {
            let st = self.lock_overlay();
            st.peers
                .iter()
                .find(|(_, slot)| slot.wg.owns_local_index(local_idx))
                .map(|(nk, _)| *nk)
        } else {
            initiation_sender_key(&self.node_key, pkt)
        };
        let Some(nk) = peer_nk else { return };

        let (outcome, direct_addr, home_derp, route_target) = {
            let mut st = self.lock_overlay();
            let Some(slot) = st.peers.get_mut(&nk) else { return };
            let Ok(outcome) = slot.wg.decapsulate(pkt) else { return };
            if let Some(addr) = udp_src {
                slot.best_udp = Some((addr, Instant::now()));
                slot.direct_notify.notify_waiters();
            }
            let direct = slot.active_direct_addr();
            let hd = derp_src.map_or(slot.info.home_derp, |(r, _)| r);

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
                            let target_tx = st
                                .client_sockets
                                .get(&dst.port())
                                .cloned()
                                .or_else(|| (dst.port() == PORT).then(|| st.host_socket.clone()).flatten());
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
            (sends, direct, hd, delivery)
        };

        for wire_pkt in outcome {
            if let Some(addr) = direct_addr {
                self.send_udp_nowait(addr, wire_pkt);
            } else {
                self.send_via_derp(home_derp, nk, wire_pkt);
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

/// Userspace `quinn::AsyncUdpSocket` backed by `TailnetNode`:
/// - `client == Some((local, allow_derp))` for an outgoing client dial
/// - `client == None` for the Host `:5988` listener
struct OverlaySocket {
    node: Arc<TailnetNode>,
    client: Option<(SocketAddr, bool)>,
    inbound: Mutex<mpsc::Receiver<OverlayDatagram>>,
}

impl Drop for OverlaySocket {
    fn drop(&mut self) {
        if let Some((local, _)) = self.client {
            self.node.lock_overlay().client_sockets.remove(&local.port());
        }
    }
}

impl Debug for OverlaySocket {
    fn fmt(&self, f: &mut Formatter<'_>) -> fmt::Result {
        f.debug_struct("OverlaySocket").field("client", &self.client).finish()
    }
}

impl AsyncUdpSocket for OverlaySocket {
    fn create_io_poller(self: Arc<Self>) -> Pin<Box<dyn UdpPoller>> {
        Box::pin(AlwaysWritable)
    }

    fn try_send(&self, transmit: &Transmit) -> io::Result<()> {
        let (src, allow_derp) = match self.client {
            Some((local, allow_derp)) => (local, allow_derp),
            None => {
                let src_ip = match transmit.src_ip {
                    Some(ip) => ip,
                    None => {
                        let st = self.node.lock_overlay();
                        match transmit.destination {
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
                (SocketAddr::new(src_ip, PORT), true)
            }
        };
        self.node.send_overlay_udp(src, transmit.destination, transmit.contents, allow_derp)
    }

    fn poll_recv(&self, cx: &mut Context, bufs: &mut [IoSliceMut<'_>], meta: &mut [RecvMeta]) -> Poll<io::Result<usize>> {
        let mut rx = self.inbound.lock().unwrap_or_else(PoisonError::into_inner);
        match rx.poll_recv(cx) {
            Poll::Ready(Some(dgram)) => {
                let len = dgram.payload.len().min(bufs[0].len());
                bufs[0][..len].copy_from_slice(&dgram.payload[..len]);
                meta[0] = RecvMeta {
                    addr: dgram.src,
                    len,
                    stride: len,
                    ecn: None,
                    dst_ip: Some(dgram.dst_ip),
                };
                Poll::Ready(Ok(1))
            }
            Poll::Ready(None) | Poll::Pending => Poll::Pending,
        }
    }

    fn local_addr(&self) -> io::Result<SocketAddr> {
        Ok(self.client.map_or_else(
            || SocketAddr::new(IpAddr::V6(Ipv6Addr::UNSPECIFIED), PORT),
            |(local, _)| local,
        ))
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

    fn synthetic_node(state_json: &str) -> Arc<TailnetNode> {
        let persisted = TailnetState::from_json(state_json).unwrap();
        let node_key = persisted.node_key().unwrap();
        let disco_key = PrivateKey::generate();
        let (status_tx, _) = watch::channel(TailnetStatus { connected: true, ..Default::default() });
        let (derp_ev_tx, derp_ev_rx) = mpsc::channel(64);
        let (closed, _) = watch::channel(false);

        let overlay = OverlayState {
            persisted,
            preferred_derp: 900,
            derp_map: DerpMap::default(),
            our_endpoints: Vec::new(),
            peers: HashMap::new(),
            by_disco: HashMap::new(),
            by_ip: HashMap::new(),
            derp_clients: HashMap::new(),
            client_sockets: HashMap::new(),
            host_socket: None,
        };

        let node = Arc::new(TailnetNode {
            node_key,
            disco_key,
            udp4: None,
            udp6: None,
            overlay: Mutex::new(overlay),
            derp_ev_tx,
            map_update_notify: Notify::new(),
            netmap_ready: Notify::new(),
            status_tx,
            next_ephemeral_port: AtomicU16::new(41_000),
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
    async fn quic_session_runs_over_tailnet_derp_and_wireguard() {
        let mut mac_state = TailnetState::new(None, "mac-host", None);
        mac_state.ipv4 = Some(Ipv4Addr::new(100, 64, 0, 10));
        let mut phone_state = TailnetState::new(None, "iphone-client", None);
        phone_state.ipv4 = Some(Ipv4Addr::new(100, 64, 0, 20));

        let mac_node = synthetic_node(&mac_state.to_json().unwrap());
        let phone_node = synthetic_node(&phone_state.to_json().unwrap());
        attach_mock_derp_pair(&mac_node, &phone_node).await;

        let mut mac_snap = NetMapSnapshot { ipv4: mac_state.ipv4, home_derp: 900, ..Default::default() };
        mac_snap.peers.insert(
            2,
            PeerInfo {
                id: 2,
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

        let mut phone_snap = NetMapSnapshot { ipv4: phone_state.ipv4, home_derp: 900, ..Default::default() };
        phone_snap.peers.insert(
            1,
            PeerInfo {
                id: 1,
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

        let host_identity = Identity::generate().unwrap();
        let client_identity = Identity::generate().unwrap();
        let host_key = host_identity.key().to_owned();
        let client_key = client_identity.key().to_owned();

        let server_cfg = tls::server_config(&host_identity, AcceptedKeys::Any).unwrap();
        let mut listener = transport::Listener::virtual_only(Arc::new(server_cfg)).unwrap();
        mac_node.attach_listener(&listener.answerer()).unwrap();

        let accept_task = tokio::spawn(async move {
            let mut incoming = listener.accept().await.unwrap();
            assert_eq!(incoming.peer_key(), client_key);
            assert_eq!(incoming.address().ip(), IpAddr::V4(Ipv4Addr::new(100, 64, 0, 20)));
            assert_eq!(incoming.path_kind(), PathKind::Relayed);
            assert!(incoming.is_post_quantum());
            incoming.admit();
            let req = incoming.recv().await.unwrap();
            assert_eq!(req.channel, Channel::Control);
            assert_eq!(&req.payload[..], b"hello-over-tailnet");
            incoming.send(Frame::new(Channel::Control, b"welcome-from-mac".to_vec()).unwrap()).await.unwrap();
            (incoming, listener)
        });

        let status_rx = phone_node.subscribe_status();
        let mut client_conn = phone_node
            .dial(&client_identity, &host_key, true)
            .await
            .unwrap()
            .expect("Tailnet DERP dial should succeed");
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
}
