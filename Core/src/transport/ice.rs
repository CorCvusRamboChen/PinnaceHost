//! Section 11: the path ICE finds, and QUIC over it. webrtc-ice gathers candidates and checks pairs; the selected pair
//! becomes a socket that quinn runs on, with the same TLS, ALPN and preambles as on a listening port.

use std::fmt::{self, Debug, Formatter};
use std::io::{self, IoSliceMut};
use std::net::SocketAddr;
use std::pin::Pin;
use std::sync::{Arc, Mutex, PoisonError};
use std::task::{Context, Poll};
use std::time::Duration;

use bytes::Bytes;
use quinn::udp::{RecvMeta, Transmit};
use quinn::{AsyncUdpSocket, EndpointConfig, UdpPoller};
use tokio::sync::mpsc;
use webrtc_ice::agent::Agent;
use webrtc_ice::agent::agent_config::AgentConfig;
use webrtc_ice::candidate::candidate_base::unmarshal_candidate;
use webrtc_ice::candidate::{Candidate, CandidateType};
use webrtc_ice::mdns::MulticastDnsMode;
use webrtc_ice::network_type::NetworkType;
use webrtc_ice::url::Url;
use webrtc_util::Conn;

use super::quic;
use super::{Connection, Error, PathKind, QUEUE};

const ICE_TIMEOUT: Duration = Duration::from_secs(30);
const GATHER_TIMEOUT: Duration = Duration::from_secs(10);
/// Larger than any datagram, so none is cut short on its way from the agent.
const DATAGRAM: usize = 65_536;

/// A STUN or TURN server from an `iceServers` list, one URL each. Empty `username` and `credential` mean none.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IceServer {
    pub url: String,
    pub username: String,
    pub credential: String,
}

/// One side's agent for one attempt: gather candidates, exchange them and the credentials, then `dial` or accept.
pub struct IceAgent {
    agent: Closing,
    gathered: mpsc::UnboundedReceiver<Option<String>>,
}

impl IceAgent {
    /// Starts gathering host and server-reflexive candidates. Loopback addresses are candidates only for tests.
    pub async fn gather(servers: &[IceServer], include_loopback: bool) -> Result<Self, Error> {
        let urls = servers.iter().map(server_url).collect::<Result<Vec<_>, _>>()?;
        let agent = Closing(Arc::new(
            Agent::new(AgentConfig {
                urls,
                network_types: vec![NetworkType::Udp4, NetworkType::Udp6],
                multicast_dns_mode: MulticastDnsMode::Disabled,
                include_loopback,
                ..Default::default()
            })
            .await?,
        ));
        let (sender, gathered) = mpsc::unbounded_channel();
        agent.0.on_candidate(Box::new(move |candidate| {
            let _ = sender.send(candidate.map(|candidate| format!("candidate:{}", candidate.marshal())));
            Box::pin(std::future::ready(()))
        }));
        agent.0.gather_candidates()?;
        Ok(IceAgent { agent, gathered })
    }

    /// The candidates gathered, each once, until gathering finishes or `GATHER_TIMEOUT` passes. Lines are in the SDP
    /// form of section 11, `candidate:` included.
    pub async fn candidates(&mut self) -> Vec<String> {
        let mut found = Vec::new();
        let _ = tokio::time::timeout(GATHER_TIMEOUT, async {
            while let Some(Some(candidate)) = self.gathered.recv().await {
                found.push(candidate);
            }
        })
        .await;
        found
    }

    pub async fn credentials(&self) -> (String, String) {
        self.agent.0.get_local_user_credentials().await
    }

    pub fn add_remote(&self, candidates: &[String]) -> Result<(), Error> {
        candidates.iter().try_for_each(|candidate| -> Result<(), Error> {
            let raw = candidate.strip_prefix("candidate:").unwrap_or(candidate);
            let remote: Arc<dyn Candidate + Send + Sync> = Arc::new(unmarshal_candidate(raw)?);
            self.agent.0.add_remote_candidate(&remote)?;
            Ok(())
        })
    }

    /// The controlling side: checks until a pair is selected, then runs QUIC over it as the client.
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
}

fn server_url(server: &IceServer) -> Result<Url, webrtc_ice::Error> {
    let mut url = Url::parse_url(&server.url)?;
    url.username = server.username.clone();
    url.password = server.credential.clone();
    Ok(url)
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
    _agent: Closing,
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
        Ok(IcePath { _agent: agent, kind, pair, local, remote, outbound, inbound: Mutex::new(inbound) })
    }

    pub(super) fn pair(&self) -> &str {
        &self.pair
    }

    async fn connect(self, config: Arc<rustls::ClientConfig>) -> Result<Connection, Error> {
        let (address, kind) = (self.remote, self.kind);
        let mut connection = quic::handshake_on(endpoint(self, None)?, address, config).await?.finish().await?;
        connection.path = kind;
        Ok(connection)
    }

    pub(super) async fn answer(self, server: quinn::ServerConfig) -> Result<Connection, Error> {
        let kind = self.kind;
        let endpoint = endpoint(self, Some(server))?;
        let incoming = endpoint.accept().await.ok_or(Error::Closed)?;
        let mut connection = quic::accept(incoming, endpoint).await?;
        connection.path = kind;
        Ok(connection)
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

fn endpoint(path: IcePath, server: Option<quinn::ServerConfig>) -> Result<quinn::Endpoint, Error> {
    let runtime = quinn::default_runtime().ok_or_else(|| Error::QuicConfig("no async runtime".into()))?;
    Ok(quinn::Endpoint::new_with_abstract_socket(EndpointConfig::default(), server, Arc::new(path), runtime)?)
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
            Poll::Ready(None) => Poll::Ready(Err(io::ErrorKind::ConnectionAborted.into())),
            Poll::Pending => Poll::Pending,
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
