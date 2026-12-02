//! Section 11: the path ICE finds, and QUIC over it. webrtc-ice gathers candidates and checks pairs; the selected pair
//! becomes a socket that quinn runs on, with the same TLS, ALPN and preambles as on a listening port, kept open across
//! sessions while ICE consent holds so checks and reconnects reuse the punched tunnel.

use std::collections::HashMap;
use std::fmt::{self, Debug, Formatter};
use std::io::{self, IoSliceMut};
use std::net::{IpAddr, SocketAddr};
use std::pin::Pin;
use std::sync::{Arc, LazyLock, Mutex, PoisonError, Weak};
use std::task::{Context, Poll};
use std::time::Duration;

use bytes::Bytes;
use quinn::udp::{RecvMeta, Transmit};
use quinn::{AsyncUdpSocket, EndpointConfig, UdpPoller};
use stun::agent::TransactionId;
use stun::message::{BINDING_REQUEST, Getter, Message};
use stun::xoraddr::XorMappedAddress;
use tokio::net::UdpSocket;
use tokio::sync::mpsc;
use tokio::task::JoinSet;
use tokio::time::Instant;
use webrtc_ice::agent::Agent;
use webrtc_ice::agent::agent_config::AgentConfig;
use webrtc_ice::candidate::candidate_base::{CandidateBaseConfig, unmarshal_candidate};
use webrtc_ice::candidate::candidate_peer_reflexive::CandidatePeerReflexiveConfig;
use webrtc_ice::candidate::candidate_server_reflexive::CandidateServerReflexiveConfig;
use webrtc_ice::candidate::{Candidate, CandidateType};
use webrtc_ice::mdns::MulticastDnsMode;
use webrtc_ice::network_type::NetworkType;
use webrtc_ice::state::ConnectionState;
use webrtc_ice::url::Url;
use webrtc_util::Conn;

use super::quic;
use super::{Connection, Error, PathKind, QUEUE};

const ICE_TIMEOUT: Duration = Duration::from_secs(30);
const GATHER_TIMEOUT: Duration = Duration::from_millis(1500);
const CACHED_HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(2);
/// Binding requests to a STUN server that hasn't answered go out again at these offsets from the first.
const STUN_RESENDS: [Duration; 3] = [Duration::ZERO, Duration::from_millis(250), Duration::from_millis(600)];
/// Two answers classify the NAT at once; with one answer, wait at most `STUN_SETTLE` for a second.
const STUN_SETTLE: Duration = Duration::from_millis(400);
const STUN_DEADLINE: Duration = Duration::from_millis(1200);
/// The sockets sprayed toward a peer's server-reflexive candidate: one file descriptor each. Against M = 128 mapped
/// ports among N = 64512, a round of K = 512 random probes hits with 1 - e^(-MK/N), about 64%; four rounds about 98%.
const SPRAY_SOCKETS: usize = 128;
/// Probes from a server-reflexive candidate: rounds of distinct random ports, `PROBE_BATCH` every `PROBE_INTERVAL`, so a
/// round takes about a second, paced below gateways' flood protection.
const PROBE_ROUND: usize = 512;
const PROBE_ROUNDS: usize = 8;
const PROBE_BATCH: usize = 4;
const PROBE_INTERVAL: Duration = Duration::from_millis(8);
/// Every unprivileged port: a carrier NAT that allocates port blocks may map a subscriber anywhere. 4500 (IPsec NAT
/// traversal) is left out.
const PROBE_PORTS: std::ops::RangeInclusive<u16> = 1024..=65_535;
/// While punching, the peer's relay candidates wait this long: selection is final, and webrtc-ice would nominate a
/// relayed pair 2 s into the checks, before the probes have had their rounds.
const RELAY_DELAY: Duration = Duration::from_secs(4);
/// The RTP component: QUIC runs over the one component ICE checks here.
const COMPONENT: u16 = 1;
/// Larger than any datagram, so none is cut short on its way from the agent.
const DATAGRAM: usize = 65_536;

struct CachedPath {
    agent: Weak<Agent>,
    endpoint: quinn::Endpoint,
    remote: SocketAddr,
    kind: PathKind,
}

static CACHED_PATHS: LazyLock<Mutex<HashMap<String, CachedPath>>> = LazyLock::new(|| Mutex::new(HashMap::new()));

/// Opens a new QUIC session over the ICE tunnel cached for `host_key`, evicting it if it no longer answers.
pub async fn connect_cached(host_key: &str, config: Arc<rustls::ClientConfig>) -> Result<Connection, Error> {
    let (agent, ep, remote, kind) = {
        let paths = CACHED_PATHS.lock().unwrap_or_else(PoisonError::into_inner);
        let cached = paths.get(host_key).ok_or(Error::Closed)?;
        (cached.agent.clone(), cached.endpoint.clone(), cached.remote, cached.kind)
    };
    let attempt = async {
        let handshake = tokio::time::timeout(CACHED_HANDSHAKE_TIMEOUT, quic::handshake_on(ep, remote, config))
            .await
            .map_err(|_| Error::HandshakeTimeout(CACHED_HANDSHAKE_TIMEOUT))??;
        let mut connection = handshake.finish().await?;
        connection.path = kind;
        Ok(connection)
    }
    .await;
    if attempt.is_err() {
        let mut paths = CACHED_PATHS.lock().unwrap_or_else(PoisonError::into_inner);
        if paths.get(host_key).is_some_and(|cached| Weak::ptr_eq(&cached.agent, &agent))
            && let Some(removed) = paths.remove(host_key)
        {
            removed.endpoint.close(quinn::VarInt::from_u32(0), b"unreachable");
        }
    }
    attempt
}

/// A STUN or TURN server from an `iceServers` list, one URL each. Empty `username` and `credential` mean none.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IceServer {
    pub url: String,
    pub username: String,
    pub credential: String,
}

/// How a side's NAT maps its sockets, from the mappings STUN servers saw: `Independent` when they all saw the same one,
/// `Dependent` when they saw different ones, `Unknown` with fewer than two answers.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Mapping {
    Independent,
    Dependent,
    Unknown,
}

/// One side's agent for one attempt: gather candidates, exchange them and the credentials, then `dial` or accept.
pub struct IceAgent {
    agent: Closing,
    gathered: mpsc::UnboundedReceiver<Option<String>>,
    mapping: Mapping,
    /// This side's server-reflexive candidate, on the socket its mapping was found with.
    reflexive: Option<String>,
}

impl IceAgent {
    /// Starts gathering host and relay candidates, then maps the NAT with the STUN servers: the socket that asked them
    /// becomes this side's server-reflexive candidate. Loopback addresses are candidates only for tests.
    pub async fn gather(servers: &[IceServer], include_loopback: bool) -> Result<Self, Error> {
        let (stun, turn): (Vec<&IceServer>, Vec<&IceServer>) = servers.iter().partition(|server| server.url.starts_with("stun:"));
        let urls = turn.into_iter().map(server_url).collect::<Result<Vec<_>, _>>()?;
        let candidate_types = if urls.is_empty() {
            vec![CandidateType::Host]
        } else {
            vec![CandidateType::Host, CandidateType::Relay]
        };
        let agent = Closing(Arc::new(
            Agent::new(AgentConfig {
                urls,
                candidate_types,
                network_types: vec![NetworkType::Udp4, NetworkType::Udp6],
                multicast_dns_mode: MulticastDnsMode::Disabled,
                include_loopback,
                check_interval: Duration::from_millis(50),
                srflx_acceptance_min_wait: Some(Duration::from_millis(100)),
                prflx_acceptance_min_wait: Some(Duration::from_millis(200)),
                ..Default::default()
            })
            .await?,
        ));
        let (sender, gathered) = mpsc::unbounded_channel();
        agent.0.on_candidate(Box::new(move |candidate| {
            // Only host and relay lines go out: the server-reflexive candidates are made here, from their own socket.
            if candidate.as_ref().is_none_or(|candidate| matches!(candidate.candidate_type(), CandidateType::Host | CandidateType::Relay)) {
                let _ = sender.send(candidate.map(|candidate| format!("candidate:{}", candidate.marshal())));
            }
            Box::pin(std::future::ready(()))
        }));
        agent.0.gather_candidates()?;
        let (mapping, reflexive) = map_nat(&agent.0, &stun).await?;
        Ok(IceAgent { agent, gathered, mapping, reflexive })
    }

    /// The candidates gathered, each once, until gathering finishes or `GATHER_TIMEOUT` passes. Lines are in the SDP
    /// form of section 11, `candidate:` included.
    pub async fn candidates(&mut self) -> Vec<String> {
        let mut found: Vec<String> = self.reflexive.iter().cloned().collect();
        let _ = tokio::time::timeout(GATHER_TIMEOUT, async {
            while let Some(Some(candidate)) = self.gathered.recv().await {
                found.push(candidate);
            }
        })
        .await;
        found
    }

    pub fn mapping(&self) -> Mapping {
        self.mapping
    }

    pub async fn credentials(&self) -> (String, String) {
        self.agent.0.get_local_user_credentials().await
    }

    /// Adds the other side's candidates and mapping. Where one side's NAT is symmetric and the other's is not, they
    /// punch by birthday collision: the symmetric side sprays sockets toward the other's server-reflexive candidate,
    /// and the other side probes random ports (see `spray` and `probe_peer`); the relay candidates wait meanwhile.
    pub async fn add_remote(&self, candidates: &[String], peer: Mapping) -> Result<(), Error> {
        let remotes = candidates
            .iter()
            .map(|candidate| {
                let raw = candidate.strip_prefix("candidate:").unwrap_or(candidate);
                Ok::<_, Error>(Arc::new(unmarshal_candidate(raw)?) as Arc<dyn Candidate + Send + Sync>)
            })
            .collect::<Result<Vec<_>, _>>()?;
        let punching = matches!(
            (self.mapping, peer),
            (Mapping::Dependent, Mapping::Independent) | (Mapping::Independent, Mapping::Dependent)
        );
        let (relays, direct): (Vec<_>, Vec<_>) =
            remotes.into_iter().partition(|remote| punching && remote.candidate_type() == CandidateType::Relay);
        direct.iter().try_for_each(|remote| self.agent.0.add_remote_candidate(remote))?;
        match (self.mapping, peer) {
            (Mapping::Dependent, Mapping::Independent) => self.spray().await?,
            (Mapping::Independent, Mapping::Dependent) => self.probe_peer(&direct),
            (ours, theirs) => log::info!("NAT {ours:?} with {theirs:?}: no birthday punching"),
        }
        if !relays.is_empty() {
            let agent = Arc::downgrade(&self.agent.0);
            tokio::spawn(async move {
                tokio::time::sleep(RELAY_DELAY).await;
                let Some(agent) = agent.upgrade().filter(|agent| agent.get_selected_candidate_pair().is_none()) else { return };
                log::info!("no punched pair after {RELAY_DELAY:?}: adding the peer's {} relay candidates", relays.len());
                relays.iter().for_each(|relay| {
                    let _ = agent.add_remote_candidate(relay);
                });
            });
        }
        Ok(())
    }

    /// The controlling side: checks until a pair is selected, then runs QUIC over it as the client and caches the tunnel.
    pub async fn dial(self, remote_ufrag: String, remote_pwd: String, config: Arc<rustls::ClientConfig>) -> Result<Connection, Error> {
        let (_cancel, cancel) = mpsc::channel(1);
        let conn = tokio::time::timeout(ICE_TIMEOUT, self.agent.0.dial(cancel, remote_ufrag, remote_pwd))
            .await
            .map_err(|_| Error::IceTimeout(ICE_TIMEOUT))??;
        IcePath::new(self.agent, conn)?.connect(config).await
    }

    /// The controlled side: waits for the pair the controlling side selects.
    pub(super) async fn accept(self, remote_ufrag: String, remote_pwd: String) -> Result<IcePath, Error> {
        let (_cancel, cancel) = mpsc::channel(1);
        let conn = tokio::time::timeout(ICE_TIMEOUT, self.agent.0.accept(cancel, remote_ufrag, remote_pwd))
            .await
            .map_err(|_| Error::IceTimeout(ICE_TIMEOUT))??;
        IcePath::new(self.agent, conn)
    }

    /// Opens a socket per port the symmetric NAT may map: each is a local peer-reflexive candidate, whose checks toward
    /// the peer's server-reflexive candidate open this NAT's mappings toward it. The peer's probes then reach one.
    async fn spray(&self) -> Result<(), Error> {
        raise_open_files();
        for _ in 0..SPRAY_SOCKETS {
            let socket = UdpSocket::bind("0.0.0.0:0").await?;
            let port = socket.local_addr()?.port();
            let candidate: Arc<dyn Candidate + Send + Sync> = Arc::new(
                CandidatePeerReflexiveConfig {
                    base_config: CandidateBaseConfig {
                        candidate_id: String::new(),
                        network: "udp".to_owned(),
                        address: "0.0.0.0".to_owned(),
                        port,
                        component: COMPONENT,
                        priority: 0,
                        foundation: String::new(),
                        conn: Some(Arc::new(socket)),
                        initialized_ch: None,
                    },
                    rel_addr: "0.0.0.0".to_owned(),
                    rel_port: 0,
                }
                .new_candidate_peer_reflexive()?,
            );
            self.agent.0.add_local_candidate(&candidate).await?;
        }
        log::info!("sprayed {SPRAY_SOCKETS} sockets toward the peer's server-reflexive candidate");
        Ok(())
    }

    /// Probes the symmetric peer's ports from this side's server-reflexive candidate, once the checks start.
    fn probe_peer(&self, remotes: &[Arc<dyn Candidate + Send + Sync>]) {
        let peer = remotes
            .iter()
            .find(|candidate| candidate.candidate_type() == CandidateType::ServerReflexive)
            .and_then(|candidate| candidate.address().parse::<IpAddr>().ok());
        let Some(ip) = peer else {
            log::info!("NAT Independent with Dependent: the peer has no server-reflexive candidate to probe");
            return;
        };
        log::info!("probing {PROBE_ROUNDS} rounds of {PROBE_ROUND} random ports at {ip}");
        self.agent.0.probe(probe_targets(ip), PROBE_BATCH, PROBE_INTERVAL);
    }
}

fn server_url(server: &IceServer) -> Result<Url, webrtc_ice::Error> {
    let mut url = Url::parse_url(&server.url)?;
    url.username = server.username.clone();
    url.password = server.credential.clone();
    Ok(url)
}

/// Maps the NAT with `servers`, and makes the socket that asked them this side's server-reflexive candidate on the first
/// answer's mapping. Nil when none answered: then there is no candidate, and nothing to punch with.
async fn map_nat(agent: &Agent, servers: &[&IceServer]) -> Result<(Mapping, Option<String>), Error> {
    let addresses = stun_addresses(servers).await;
    let (socket, mapped) = map_ports(&addresses).await?;
    let mapping = classify(&mapped);
    log::info!("NAT {mapping:?}: {mapped:?} from {} of {} STUN servers", mapped.len(), addresses.len());
    let Some((socket, first)) = socket.zip(mapped.first().copied()) else {
        return Ok((mapping, None));
    };
    let local = socket.local_addr()?;
    let conn: Arc<dyn Conn + Send + Sync> = Arc::new(socket);
    let candidate: Arc<dyn Candidate + Send + Sync> = Arc::new(
        CandidateServerReflexiveConfig {
            base_config: CandidateBaseConfig {
                candidate_id: String::new(),
                network: "udp".to_owned(),
                address: first.ip().to_string(),
                port: first.port(),
                component: COMPONENT,
                priority: 0,
                foundation: String::new(),
                conn: Some(conn),
                initialized_ch: None,
            },
            rel_addr: local.ip().to_string(),
            rel_port: local.port(),
        }
        .new_candidate_server_reflexive()?,
    );
    agent.add_local_candidate(&candidate).await?;
    Ok((mapping, Some(format!("candidate:{}", candidate.marshal()))))
}

/// The IPv4 address of each STUN server, resolved concurrently; one that doesn't resolve is left out.
async fn stun_addresses(servers: &[&IceServer]) -> Vec<SocketAddr> {
    let mut lookups = JoinSet::new();
    for (index, server) in servers.iter().enumerate() {
        let Ok(url) = Url::parse_url(&server.url) else { continue };
        lookups.spawn(async move {
            tokio::net::lookup_host((url.host.as_str(), url.port))
                .await
                .ok()?
                .find(SocketAddr::is_ipv4)
                .map(|addr| (index, addr))
        });
    }
    let mut resolved = Vec::new();
    while let Some(Ok(Some(item))) = lookups.join_next().await {
        resolved.push(item);
    }
    resolved.sort_unstable_by_key(|(index, _)| *index);
    resolved.into_iter().map(|(_, addr)| addr).collect()
}

/// One socket sends a binding request to each address and reads the mapping each answer saw, in the order of the
/// addresses. Stops as soon as two servers have answered, enough to classify the NAT.
async fn map_ports(addresses: &[SocketAddr]) -> Result<(Option<UdpSocket>, Vec<SocketAddr>), Error> {
    if addresses.is_empty() {
        return Ok((None, Vec::new()));
    }
    let socket = UdpSocket::bind("0.0.0.0:0").await?;
    let requests = addresses.iter().map(|_| binding_request()).collect::<Result<Vec<_>, _>>()?;
    let mut mapped: Vec<Option<SocketAddr>> = vec![None; addresses.len()];
    let enough = 2.min(addresses.len());
    let start = Instant::now();
    let mut round = 0;
    let mut first_answer: Option<Instant> = None;
    let mut buffer = vec![0; DATAGRAM];
    loop {
        let now = Instant::now();
        let deadline = first_answer.map_or(start + STUN_DEADLINE, |at| (at + STUN_SETTLE).min(start + STUN_DEADLINE));
        if now >= deadline || mapped.iter().filter(|a| a.is_some()).count() >= enough {
            break;
        }
        if STUN_RESENDS.get(round).is_some_and(|offset| now >= start + *offset) {
            for ((address, (_, raw)), _) in addresses.iter().zip(&requests).zip(&mapped).filter(|(_, answer)| answer.is_none()) {
                let _ = socket.send_to(raw, address).await;
            }
            round += 1;
            continue;
        }
        let next = STUN_RESENDS.get(round).map_or(deadline, |offset| (start + *offset).min(deadline));
        let received = tokio::select! {
            received = socket.recv_from(&mut buffer) => received,
            () = tokio::time::sleep_until(next) => continue,
        };
        let Ok((length, _)) = received else { break };
        let mut reply = Message::new();
        let Ok(()) = reply.unmarshal_binary(&buffer[..length]) else { continue };
        let Some(index) = requests.iter().position(|(id, _)| *id == reply.transaction_id) else { continue };
        let mut xor = XorMappedAddress::default();
        let Ok(()) = xor.get_from(&reply) else { continue };
        mapped[index] = Some(SocketAddr::new(xor.ip, xor.port));
        first_answer.get_or_insert_with(Instant::now);
    }
    let found: Vec<SocketAddr> = mapped.into_iter().flatten().collect();
    let socket = (!found.is_empty()).then_some(socket);
    Ok((socket, found))
}

fn binding_request() -> Result<(TransactionId, Vec<u8>), Error> {
    let mut message = Message::new();
    message.build(&[Box::new(BINDING_REQUEST), Box::new(TransactionId::new())]).map_err(webrtc_ice::Error::from)?;
    Ok((message.transaction_id, message.raw))
}

/// Independent when every answer saw the same mapping, dependent when they differ; unknown with fewer than two answers.
fn classify(mapped: &[SocketAddr]) -> Mapping {
    let [first, rest @ ..] = mapped else { return Mapping::Unknown };
    if rest.is_empty() {
        return Mapping::Unknown;
    }
    if rest.iter().all(|address| address == first) { Mapping::Independent } else { Mapping::Dependent }
}

/// Rounds of distinct random ports in `PROBE_PORTS`, `PROBE_ROUND` each. Sequential prediction is not tried: NATs
/// randomize (RFC 6056), and a carrier's is shared by many subscribers whose mappings interleave.
fn probe_targets(ip: IpAddr) -> Vec<SocketAddr> {
    let span = usize::from(PROBE_PORTS.end() - PROBE_PORTS.start()) + 1;
    (0..PROBE_ROUNDS)
        .flat_map(|_| rand::seq::index::sample(&mut rand::rng(), span, PROBE_ROUND).into_iter())
        .map(|offset| PROBE_PORTS.start() + offset as u16)
        .filter(|port| *port != 4500)
        .map(|port| SocketAddr::new(ip, port))
        .collect()
}

/// Raises the soft open-file limit to the hard one, up to 4096: a spray is a socket per port. Apple's start at 256.
fn raise_open_files() {
    use nix::sys::resource::{Resource, getrlimit, setrlimit};
    let Ok((soft, hard)) = getrlimit(Resource::RLIMIT_NOFILE) else { return };
    let wanted = hard.min(4096);
    if wanted > soft {
        let _ = setrlimit(Resource::RLIMIT_NOFILE, wanted, hard);
    }
}

/// Closes the agent when its last holder lets go, so its checks and gathering stop.
struct Closing(Arc<Agent>);

impl Drop for Closing {
    fn drop(&mut self) {
        let agent = Arc::clone(&self.0);
        // Dropped off the runtime (say, from the app's own thread), there is nothing to close it on.
        if let Ok(runtime) = tokio::runtime::Handle::try_current() {
            runtime.spawn(async move {
                let _ = agent.close().await;
            });
        }
    }
}

/// A selected pair as a socket for quinn. Two pumps move datagrams between it and the agent's connection.
pub(super) struct IcePath {
    agent: Closing,
    kind: PathKind,
    /// The selected pair as `type address:port to type address:port`, for logs.
    pair: String,
    local: SocketAddr,
    remote: SocketAddr,
    outbound: mpsc::UnboundedSender<Bytes>,
    inbound: Mutex<mpsc::Receiver<Bytes>>,
}

impl IcePath {
    fn new(agent: Closing, conn: Arc<dyn Conn + Send + Sync>) -> Result<Self, Error> {
        let local = conn.local_addr()?;
        let remote = conn.remote_addr().ok_or(Error::Closed)?;
        // The agent stores the pair before `dial` or `accept` returns, and the controlling side nominates only once.
        let selected = agent.0.get_selected_candidate_pair();
        let kind = selected.as_ref().map_or(PathKind::Unknown, |pair| {
            path_kind(pair.local.candidate_type(), pair.remote.candidate_type())
        });
        let pair = selected.map_or_else(
            || "no selected pair".to_owned(),
            |pair| {
                format!(
                    "{} {}:{} to {} {}:{}",
                    pair.local.candidate_type(),
                    pair.local.address(),
                    pair.local.port(),
                    pair.remote.candidate_type(),
                    pair.remote.address(),
                    pair.remote.port()
                )
            },
        );
        let (outbound, mut sending) = mpsc::unbounded_channel::<Bytes>();
        let (inbound_sender, inbound) = mpsc::channel(QUEUE);
        let receiving = Arc::clone(&conn);
        tokio::spawn(async move {
            let mut buffer = vec![0; DATAGRAM];
            while let Ok(length) = receiving.recv(&mut buffer).await {
                if inbound_sender.send(Bytes::copy_from_slice(&buffer[..length])).await.is_err() {
                    break;
                }
            }
        });
        tokio::spawn(async move {
            while let Some(packet) = sending.recv().await {
                let _ = conn.send(&packet).await;
            }
        });
        Ok(IcePath { agent, kind, pair, local, remote, outbound, inbound: Mutex::new(inbound) })
    }

    pub(super) fn pair(&self) -> &str {
        &self.pair
    }

    async fn connect(self, config: Arc<rustls::ClientConfig>) -> Result<Connection, Error> {
        let (address, kind) = (self.remote, self.kind);
        let (ep, agent) = endpoint(self, None)?;
        let mut connection = quic::handshake_on(ep.clone(), address, config).await?.finish().await?;
        connection.path = kind;
        if let Some(previous) = CACHED_PATHS
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(connection.peer_key().to_owned(), CachedPath { agent, endpoint: ep, remote: address, kind })
        {
            previous.endpoint.close(quinn::VarInt::from_u32(0), b"replaced");
        }
        Ok(connection)
    }

    pub(super) async fn answer(self, server: quinn::ServerConfig, handoff: mpsc::Sender<Connection>) -> Result<(), Error> {
        let kind = self.kind;
        let (ep, _) = endpoint(self, Some(server))?;
        let first = tokio::time::timeout(super::HANDSHAKE_TIMEOUT, async {
            let incoming = ep.accept().await.ok_or(Error::Closed)?;
            let mut conn = quic::accept(incoming, ep.clone()).await?;
            conn.path = kind;
            Ok::<_, Error>(conn)
        })
        .await
        .map_err(|_| Error::HandshakeTimeout(super::HANDSHAKE_TIMEOUT))??;
        handoff.send(first).await.map_err(|_| Error::Closed)?;
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    incoming = ep.accept() => {
                        let Some(incoming) = incoming else { break };
                        let (ep, tx) = (ep.clone(), handoff.clone());
                        tokio::spawn(super::take_in(
                            async move {
                                let mut conn = quic::accept(incoming, ep).await?;
                                conn.path = kind;
                                Ok(conn)
                            },
                            tx,
                        ));
                    }
                    () = handoff.closed() => {
                        ep.close(quinn::VarInt::from_u32(0), b"closed");
                        break;
                    }
                }
            }
        });
        Ok(())
    }
}

fn path_kind(local: CandidateType, remote: CandidateType) -> PathKind {
    use CandidateType::{Host, PeerReflexive, Relay, ServerReflexive};
    match (local, remote) {
        (Relay, _) | (_, Relay) => PathKind::Relayed,
        (ServerReflexive | PeerReflexive, _) | (_, ServerReflexive | PeerReflexive) => PathKind::Punched,
        (Host, Host) => PathKind::Lan,
        _ => PathKind::Unknown,
    }
}

fn endpoint(path: IcePath, server: Option<quinn::ServerConfig>) -> Result<(quinn::Endpoint, Weak<Agent>), Error> {
    let runtime = quinn::default_runtime().ok_or_else(|| Error::QuicConfig("no async runtime".into()))?;
    let weak_agent = Arc::downgrade(&path.agent.0);
    let arc_path = Arc::new(path);
    let ep = quinn::Endpoint::new_with_abstract_socket(EndpointConfig::default(), server, arc_path.clone(), runtime)?;
    let ep_on_close = ep.clone();
    let agent_on_close = weak_agent.clone();
    arc_path.agent.0.on_connection_state_change(Box::new(move |state| {
        if matches!(state, ConnectionState::Failed | ConnectionState::Closed) {
            CACHED_PATHS
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .retain(|_, cached| !Weak::ptr_eq(&cached.agent, &agent_on_close));
            ep_on_close.close(quinn::VarInt::from_u32(0), b"ice closed");
            let weak = agent_on_close.clone();
            tokio::spawn(async move {
                if let Some(agent) = weak.upgrade() {
                    let _ = agent.close().await;
                }
            });
        }
        Box::pin(std::future::ready(()))
    }));
    Ok((ep, weak_agent))
}

impl Debug for IcePath {
    fn fmt(&self, f: &mut Formatter<'_>) -> fmt::Result {
        f.debug_struct("IcePath").field("remote", &self.remote).finish_non_exhaustive()
    }
}

impl AsyncUdpSocket for IcePath {
    fn create_io_poller(self: Arc<Self>) -> Pin<Box<dyn UdpPoller>> {
        Box::pin(Writable)
    }

    fn try_send(&self, transmit: &Transmit) -> io::Result<()> {
        self.outbound
            .send(Bytes::copy_from_slice(transmit.contents))
            .map_err(|_| io::ErrorKind::BrokenPipe.into())
    }

    fn poll_recv(&self, cx: &mut Context, bufs: &mut [IoSliceMut<'_>], meta: &mut [RecvMeta]) -> Poll<io::Result<usize>> {
        let mut inbound = self.inbound.lock().unwrap_or_else(PoisonError::into_inner);
        match inbound.poll_recv(cx) {
            Poll::Ready(Some(packet)) => {
                let length = packet.len().min(bufs[0].len());
                bufs[0][..length].copy_from_slice(&packet[..length]);
                meta[0] = RecvMeta { addr: self.remote, len: length, stride: length, ecn: None, dst_ip: None };
                Poll::Ready(Ok(1))
            }
            Poll::Ready(None) | Poll::Pending => Poll::Pending,
        }
    }

    fn local_addr(&self) -> io::Result<SocketAddr> {
        Ok(self.local)
    }
}

/// The channel is unbounded, so a send never has to wait for the pump.
#[derive(Debug)]
struct Writable;

impl UdpPoller for Writable {
    fn poll_writable(self: Pin<&mut Self>, _: &mut Context) -> Poll<io::Result<()>> {
        Poll::Ready(Ok(()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn classifies_mappings() {
        let (a, b) = ("1.2.3.4:5000".parse().unwrap(), "1.2.3.4:5004".parse().unwrap());
        assert_eq!(classify(&[]), Mapping::Unknown);
        assert_eq!(classify(&[a]), Mapping::Unknown);
        assert_eq!(classify(&[a, a]), Mapping::Independent);
        assert_eq!(classify(&[a, b]), Mapping::Dependent);
    }

    #[test]
    fn probes_rounds_of_distinct_unprivileged_ports() {
        let ip = "1.2.3.4".parse().unwrap();
        let targets = probe_targets(ip);
        assert!(targets.len() >= (PROBE_ROUND - 1) * PROBE_ROUNDS);
        assert!(targets.iter().all(|target| target.ip() == ip && target.port() >= 1024 && target.port() != 4500));
        let mut round: Vec<u16> = targets[..PROBE_ROUND - 1].iter().map(SocketAddr::port).collect();
        round.sort_unstable();
        round.dedup();
        assert_eq!(round.len(), PROBE_ROUND - 1);
    }
}
