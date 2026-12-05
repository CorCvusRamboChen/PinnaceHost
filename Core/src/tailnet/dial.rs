//! Dialing a host over the Tailnet: picking the peer, waiting for a direct path, and the shared client endpoint.

use std::net::{IpAddr, SocketAddr};
use std::sync::{Arc, PoisonError};
use std::time::Duration;

use tokio::sync::mpsc;
use tokio::task::JoinSet;

use crate::identity::Identity;
use crate::tls::{self, AcceptedKeys};
use crate::transport::{self, Connection, InboundQueue, PORT, PathKind};

use super::overlay::OverlaySocket;
use super::{CLIENT_PORT, Error, SOCKET_QUEUE, TailnetNode, is_pinnace_peer, may_host};

const DIRECT_WAIT_WINDOW: Duration = Duration::from_millis(1200);
const DIRECT_DIAL_TIMEOUT: Duration = Duration::from_millis(3500);
const RELAY_DIAL_TIMEOUT: Duration = Duration::from_secs(8);
const NETMAP_READY_WAIT: Duration = Duration::from_secs(6);

impl TailnetNode {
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
        let socket = Arc::new(OverlaySocket { node: Arc::clone(self), port: CLIENT_PORT, inbound: InboundQueue::new(rx) });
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
            .filter(|slot| may_host(&slot.info))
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

    pub(super) fn bind_connection(&self, conn: &mut Connection) {
        let peer_ip = conn.address().ip();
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
}
