//! Pure-Rust WireGuard peer session supporting both post-quantum hybrid
//! `Noise_IKhfspsk2_25519_MLKEM768_ChaChaPoly_BLAKE2s` (`Type 5` / `Type 6`) and classic
//! `Noise_IKpsk2_25519_ChaChaPoly_BLAKE2s` (`Type 1` / `Type 2`, whitepaper §5.4).
//!
//! Handles Initiator and Responder roles, MAC1 DoS verification, TAI64N replay-safe timestamps,
//! Type 4 transport AEAD framing (with 16-byte block padding), and automatic fallback when talking
//! to external `tailscaled` nodes that have not negotiated hybrid `ML-KEM-768`.

use std::collections::VecDeque;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use bytes::Bytes;
use rand::Rng;
use zeroize::Zeroize;

use crate::mlkem768::{self, CT_LEN as PQ_CT_LEN, DecapsulationKey, EK_LEN as PQ_EK_LEN};

use super::Error;
use super::keys::{PrivateKey, aead_open, aead_seal, hash_blake2s, hkdf1, hkdf2, hkdf3, mac_blake2s_128};

const CONSTRUCTION_CLASSIC: &[u8] = b"Noise_IKpsk2_25519_ChaChaPoly_BLAKE2s";
const CONSTRUCTION_PQ: &[u8] = b"Noise_IKhfspsk2_25519_MLKEM768_ChaChaPoly_BLAKE2s";
const IDENTIFIER: &[u8] = b"WireGuard v1 zx2c4 Jason@zx2c4.com";
const LABEL_MAC1: &[u8] = b"mac1----";

pub const MSG_INITIATION: u8 = 1;
pub const MSG_RESPONSE: u8 = 2;
pub const MSG_DATA: u8 = 4;
pub const MSG_PQ_INITIATION: u8 = 5;
pub const MSG_PQ_RESPONSE: u8 = 6;

pub const INITIATION_LEN: usize = 148;
pub const RESPONSE_LEN: usize = 92;
/// `4 + 4 + 32 (e_i) + 1184 (mlkem768_ek) + 48 (enc_static) + 28 (enc_ts) + 16 (mac1) + 16 (mac2) = 1332` bytes.
pub const PQ_INITIATION_LEN: usize = 1332;
/// `4 + 4 + 4 + 32 (e_r) + 1088 (mlkem768_ct) + 16 (enc_empty) + 16 (mac1) + 16 (mac2) = 1180` bytes.
pub const PQ_RESPONSE_LEN: usize = 1180;
const DATA_HEADER_LEN: usize = 16;

const PQ_FALLBACK_RETRY: Duration = Duration::from_millis(1500);
const HANDSHAKE_RETRY: Duration = Duration::from_secs(5);
const REKEY_AFTER: Duration = Duration::from_secs(120);
const MAX_QUEUED_PACKETS: usize = 64;

struct PendingInitiation {
    local_idx: u32,
    ephemeral: PrivateKey,
    pq_dk: Option<Box<DecapsulationKey>>,
    ck: [u8; 32],
    h: [u8; 32],
    sent_at: Instant,
}

struct TransportKeys {
    local_idx: u32,
    peer_idx: u32,
    tx_key: [u8; 32],
    rx_key: [u8; 32],
    tx_counter: u64,
    rx_window: ReplayWindow,
    confirmed: bool,
    #[cfg(test)]
    post_quantum: bool,
    established_at: Instant,
}

#[derive(Default)]
struct ReplayWindow {
    top: u64,
    bitmap: u128,
}

impl ReplayWindow {
    fn check_and_accept(&mut self, counter: u64) -> bool {
        if counter > self.top {
            let shift = counter - self.top;
            self.bitmap = if shift >= 128 { 1 } else { (self.bitmap << shift) | 1 };
            self.top = counter;
            return true;
        }
        let diff = self.top - counter;
        if diff >= 128 {
            return false;
        }
        let mask = 1u128 << diff;
        if (self.bitmap & mask) != 0 {
            return false;
        }
        self.bitmap |= mask;
        true
    }
}

pub enum WgInputOutcome {
    /// Decrypted inner IP packet (empty `Bytes` indicates a WireGuard keepalive).
    IpPacket { packet: Bytes, to_send: Vec<Vec<u8>> },
    /// Handshake message processed; send `to_send` wire packets back to the peer.
    Control { to_send: Vec<Vec<u8>> },
}

pub struct WgPeerSession {
    our_static: PrivateKey,
    peer_static: [u8; 32],
    our_mac1_key: [u8; 32],
    peer_mac1_key: [u8; 32],
    prefers_pq: bool,
    pq_unanswered: bool,
    last_peer_tai64n: [u8; 12],
    last_local_tai64n: [u8; 12],
    pending: Option<PendingInitiation>,
    current: Option<TransportKeys>,
    previous: Option<TransportKeys>,
    queued_ip: VecDeque<Vec<u8>>,
}

impl WgPeerSession {
    pub fn new(our_static: PrivateKey, peer_static: [u8; 32], prefers_pq: bool) -> Self {
        let our_mac1_key = hash_blake2s(&[LABEL_MAC1, &our_static.public_bytes()]);
        let peer_mac1_key = hash_blake2s(&[LABEL_MAC1, &peer_static]);
        Self {
            our_static,
            peer_static,
            our_mac1_key,
            peer_mac1_key,
            prefers_pq,
            pq_unanswered: false,
            last_peer_tai64n: [0u8; 12],
            last_local_tai64n: [0u8; 12],
            pending: None,
            current: None,
            previous: None,
            queued_ip: VecDeque::new(),
        }
    }

    pub fn set_prefers_pq(&mut self, prefers_pq: bool) {
        self.prefers_pq = prefers_pq;
    }

    #[cfg(test)]
    pub fn is_post_quantum(&self) -> bool {
        self.current.as_ref().is_some_and(|s| s.post_quantum)
    }

    #[cfg(test)]
    fn has_confirmed_session(&self) -> bool {
        self.current.as_ref().is_some_and(|s| s.confirmed)
    }

    pub fn owns_local_index(&self, local_idx: u32) -> bool {
        self.pending.as_ref().is_some_and(|p| p.local_idx == local_idx)
            || self.current.as_ref().is_some_and(|c| c.local_idx == local_idx)
            || self.previous.as_ref().is_some_and(|p| p.local_idx == local_idx)
    }

    /// Encrypts `ip_pkt` immediately if an active confirmed session exists; otherwise queues it and returns
    /// a Handshake Initiation (`MSG_PQ_INITIATION` when `prefers_pq`, falling back to `MSG_INITIATION` if unanswered).
    pub fn encapsulate(&mut self, ip_pkt: Vec<u8>) -> Result<Vec<Vec<u8>>, Error> {
        let mut out = Vec::new();
        let needs_rekey = self
            .current
            .as_ref()
            .is_some_and(|s| s.confirmed && s.established_at.elapsed() >= REKEY_AFTER);

        if let Some(sess) = self.current.as_mut().filter(|s| s.confirmed) {
            out.push(encrypt_data(sess, &ip_pkt)?);
            if needs_rekey && self.should_initiate() {
                out.push(self.next_initiation()?);
            }
            return Ok(out);
        }

        if self.queued_ip.len() >= MAX_QUEUED_PACKETS {
            self.queued_ip.pop_front();
        }
        self.queued_ip.push_back(ip_pkt);

        if self.should_initiate() {
            out.push(self.next_initiation()?);
        }
        Ok(out)
    }

    /// Processes an incoming WireGuard UDP/DERP packet (Type 1, Type 2, Type 4, Type 5, or Type 6).
    pub fn decapsulate(&mut self, pkt: &[u8]) -> Result<WgInputOutcome, Error> {
        if pkt.len() < 4 {
            return Err(Error::Protocol("short WireGuard packet".into()));
        }
        match pkt[0] {
            MSG_INITIATION | MSG_PQ_INITIATION => {
                let resp = self.handle_initiation(pkt, pkt[0] == MSG_PQ_INITIATION)?;
                Ok(WgInputOutcome::Control { to_send: vec![resp] })
            }
            MSG_RESPONSE | MSG_PQ_RESPONSE => {
                let to_send = self.handle_response(pkt, pkt[0] == MSG_PQ_RESPONSE)?;
                Ok(WgInputOutcome::Control { to_send })
            }
            MSG_DATA => self.handle_data(pkt),
            other => Err(Error::Protocol(format!("unsupported WireGuard packet type {other}"))),
        }
    }

    fn should_initiate(&self) -> bool {
        let Some(p) = &self.pending else { return true };
        let retry = if p.pq_dk.is_some() && !self.pq_unanswered {
            PQ_FALLBACK_RETRY
        } else {
            HANDSHAKE_RETRY
        };
        p.sent_at.elapsed() >= retry
    }

    fn next_initiation(&mut self) -> Result<Vec<u8>, Error> {
        if self.pending.as_ref().is_some_and(|p| p.pq_dk.is_some()) {
            self.pq_unanswered = true;
        }
        self.build_initiation(self.prefers_pq && !self.pq_unanswered)
    }

    fn install_transport(
        &mut self,
        local_idx: u32,
        peer_idx: u32,
        tx_key: [u8; 32],
        rx_key: [u8; 32],
        confirmed: bool,
        _is_pq: bool,
    ) {
        if let Some(prev) = self.current.take() {
            self.previous = Some(prev);
        }
        self.current = Some(TransportKeys {
            local_idx,
            peer_idx,
            tx_key,
            rx_key,
            tx_counter: 0,
            rx_window: ReplayWindow::default(),
            confirmed,
            #[cfg(test)]
            post_quantum: _is_pq,
            established_at: Instant::now(),
        });
    }

    fn next_tai64n(&mut self) -> [u8; 12] {
        let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
        let secs = 0x4000_0000_0000_000au64.saturating_add(now.as_secs());
        let nanos = now.subsec_nanos() & 0xffff_ff00;
        let mut ts = [0u8; 12];
        ts[0..8].copy_from_slice(&secs.to_be_bytes());
        ts[8..12].copy_from_slice(&nanos.to_be_bytes());
        if ts <= self.last_local_tai64n {
            let prev_ns = u32::from_be_bytes(self.last_local_tai64n[8..12].try_into().expect("4B"));
            if prev_ns < 999_999_000 {
                ts = self.last_local_tai64n;
                ts[8..12].copy_from_slice(&(prev_ns + 256).to_be_bytes());
            } else {
                let prev_s = u64::from_be_bytes(self.last_local_tai64n[0..8].try_into().expect("8B"));
                ts[0..8].copy_from_slice(&(prev_s + 1).to_be_bytes());
                ts[8..12].copy_from_slice(&0u32.to_be_bytes());
            }
        }
        self.last_local_tai64n = ts;
        ts
    }

    fn build_initiation(&mut self, use_pq: bool) -> Result<Vec<u8>, Error> {
        let (mut ck, mut h) = init_transcript(use_pq, &self.peer_static);

        let e_i = PrivateKey::generate();
        let e_pub = e_i.public_bytes();
        h = hash_blake2s(&[&h, &e_pub]);
        ck = hkdf1(&ck, &e_pub);

        let pq_dk = if use_pq {
            let dk = Box::new(DecapsulationKey::generate());
            let ek = dk.encapsulation_key();
            h = hash_blake2s(&[&h, ek]);
            ck = hkdf1(&ck, &mlkem768::sha3_256(&[ek]));
            Some(dk)
        } else {
            None
        };

        let dh_es = e_i.diffie_hellman(&self.peer_static)?;
        let (ck_next, k_es) = hkdf2(&ck, &dh_es);
        ck = ck_next;
        let enc_static = aead_seal(&k_es, [0u8; 12], &h, &self.our_static.public_bytes())?;
        h = hash_blake2s(&[&h, &enc_static]);

        let dh_ss = self.our_static.diffie_hellman(&self.peer_static)?;
        let (ck_next, k_ss) = hkdf2(&ck, &dh_ss);
        ck = ck_next;

        let ts = self.next_tai64n();
        let enc_ts = aead_seal(&k_ss, [0u8; 12], &h, &ts)?;
        h = hash_blake2s(&[&h, &enc_ts]);

        let local_idx = random_index();
        let (msg_type, total_len) = if use_pq {
            (MSG_PQ_INITIATION, PQ_INITIATION_LEN)
        } else {
            (MSG_INITIATION, INITIATION_LEN)
        };
        let mut msg = Vec::with_capacity(total_len);
        msg.extend_from_slice(&[msg_type, 0, 0, 0]);
        msg.extend_from_slice(&local_idx.to_le_bytes());
        msg.extend_from_slice(&e_pub);
        if let Some(dk) = &pq_dk {
            msg.extend_from_slice(dk.encapsulation_key());
        }
        msg.extend_from_slice(&enc_static);
        msg.extend_from_slice(&enc_ts);
        append_macs(&self.peer_mac1_key, &mut msg);

        self.pending = Some(PendingInitiation {
            local_idx,
            ephemeral: e_i,
            pq_dk,
            ck,
            h,
            sent_at: Instant::now(),
        });
        Ok(msg)
    }

    fn handle_initiation(&mut self, pkt: &[u8], is_pq: bool) -> Result<Vec<u8>, Error> {
        let expected_len = if is_pq { PQ_INITIATION_LEN } else { INITIATION_LEN };
        verify_handshake_mac1(&self.our_mac1_key, pkt, expected_len)?;

        let peer_idx = u32::from_le_bytes(pkt[4..8].try_into().expect("4B"));
        let e_i_pub: [u8; 32] = pkt[8..40].try_into().expect("32B");

        let (mut ck, mut h) = init_transcript(is_pq, &self.our_static.public_bytes());
        h = hash_blake2s(&[&h, &e_i_pub]);
        ck = hkdf1(&ck, &e_i_pub);

        let (pq_ek, static_off) = if is_pq {
            let ek: &[u8; PQ_EK_LEN] = pkt[40..40 + PQ_EK_LEN].try_into().expect("PQ_EK_LEN");
            h = hash_blake2s(&[&h, ek]);
            ck = hkdf1(&ck, &mlkem768::sha3_256(&[ek]));
            (Some(ek), 40 + PQ_EK_LEN)
        } else {
            (None, 40)
        };

        let dh_es = self.our_static.diffie_hellman(&e_i_pub)?;
        let (ck_next, k_es) = hkdf2(&ck, &dh_es);
        ck = ck_next;

        let enc_static = &pkt[static_off..static_off + 48];
        let s_i_pub = aead_open(&k_es, [0u8; 12], &h, enc_static)?;
        if s_i_pub.as_slice() != self.peer_static {
            return Err(Error::Crypto("WireGuard initiation static key mismatch".into()));
        }
        h = hash_blake2s(&[&h, enc_static]);

        let dh_ss = self.our_static.diffie_hellman(&self.peer_static)?;
        let (ck_next, k_ss) = hkdf2(&ck, &dh_ss);
        ck = ck_next;

        let enc_ts = &pkt[static_off + 48..static_off + 76];
        let ts_vec = aead_open(&k_ss, [0u8; 12], &h, enc_ts)?;
        let ts: [u8; 12] = ts_vec.try_into().map_err(|_| Error::Protocol("bad TAI64N length".into()))?;
        if ts <= self.last_peer_tai64n {
            return Err(Error::Protocol("replayed WireGuard initiation timestamp".into()));
        }
        self.last_peer_tai64n = ts;
        h = hash_blake2s(&[&h, enc_ts]);

        let e_r = PrivateKey::generate();
        let e_r_pub = e_r.public_bytes();
        h = hash_blake2s(&[&h, &e_r_pub]);
        ck = hkdf1(&ck, &e_r_pub);
        ck = hkdf1(&ck, &e_r.diffie_hellman(&e_i_pub)?);
        ck = hkdf1(&ck, &e_r.diffie_hellman(&self.peer_static)?);

        let pq_ct = if let Some(ek) = pq_ek {
            let (ct, mut pq_ss) = mlkem768::encapsulate(ek)
                .ok_or_else(|| Error::Crypto("invalid ML-KEM-768 encapsulation key".into()))?;
            h = hash_blake2s(&[&h, &ct]);
            ck = hkdf1(&ck, &pq_ss);
            pq_ss.zeroize();
            self.prefers_pq = true;
            self.pq_unanswered = false;
            Some(ct)
        } else {
            None
        };

        let (ck_next, tau, k_psk) = hkdf3(&ck, &[0u8; 32]);
        ck = ck_next;
        h = hash_blake2s(&[&h, &tau]);

        let enc_empty = aead_seal(&k_psk, [0u8; 12], &h, &[])?;
        let (rx_key, tx_key) = hkdf2(&ck, &[]);
        let local_idx = random_index();

        let (resp_type, resp_len) = if is_pq {
            (MSG_PQ_RESPONSE, PQ_RESPONSE_LEN)
        } else {
            (MSG_RESPONSE, RESPONSE_LEN)
        };
        let mut resp = Vec::with_capacity(resp_len);
        resp.extend_from_slice(&[resp_type, 0, 0, 0]);
        resp.extend_from_slice(&local_idx.to_le_bytes());
        resp.extend_from_slice(&peer_idx.to_le_bytes());
        resp.extend_from_slice(&e_r_pub);
        if let Some(ct) = &pq_ct {
            resp.extend_from_slice(ct);
        }
        resp.extend_from_slice(&enc_empty);
        append_macs(&self.peer_mac1_key, &mut resp);

        self.install_transport(local_idx, peer_idx, tx_key, rx_key, false, is_pq);
        Ok(resp)
    }

    fn handle_response(&mut self, pkt: &[u8], is_pq: bool) -> Result<Vec<Vec<u8>>, Error> {
        let expected_len = if is_pq { PQ_RESPONSE_LEN } else { RESPONSE_LEN };
        verify_handshake_mac1(&self.our_mac1_key, pkt, expected_len)?;

        let peer_idx = u32::from_le_bytes(pkt[4..8].try_into().expect("4B"));
        let receiver_idx = u32::from_le_bytes(pkt[8..12].try_into().expect("4B"));
        let pending = self
            .pending
            .as_ref()
            .filter(|p| p.local_idx == receiver_idx && p.pq_dk.is_some() == is_pq)
            .ok_or_else(|| Error::Protocol("WireGuard response receiver index unknown".into()))?;

        let e_r_pub: [u8; 32] = pkt[12..44].try_into().expect("32B");
        let mut h = hash_blake2s(&[&pending.h, &e_r_pub]);
        let mut ck = hkdf1(&pending.ck, &e_r_pub);
        ck = hkdf1(&ck, &pending.ephemeral.diffie_hellman(&e_r_pub)?);
        ck = hkdf1(&ck, &self.our_static.diffie_hellman(&e_r_pub)?);

        let empty_off = if is_pq {
            let ct: &[u8; PQ_CT_LEN] = pkt[44..44 + PQ_CT_LEN].try_into().expect("PQ_CT_LEN");
            let mut pq_ss = pending.pq_dk.as_ref().expect("checked is_pq").decapsulate(ct);
            h = hash_blake2s(&[&h, ct]);
            ck = hkdf1(&ck, &pq_ss);
            pq_ss.zeroize();
            44 + PQ_CT_LEN
        } else {
            44
        };

        let (ck_next, tau, k_psk) = hkdf3(&ck, &[0u8; 32]);
        ck = ck_next;
        h = hash_blake2s(&[&h, &tau]);

        let _ = aead_open(&k_psk, [0u8; 12], &h, &pkt[empty_off..empty_off + 16])?;
        let (tx_key, rx_key) = hkdf2(&ck, &[]);
        let local_idx = pending.local_idx;
        self.pending = None;
        if is_pq {
            self.pq_unanswered = false;
        }

        self.install_transport(local_idx, peer_idx, tx_key, rx_key, true, is_pq);

        let mut to_send = Vec::new();
        let sess = self.current.as_mut().expect("just set");
        if self.queued_ip.is_empty() {
            to_send.push(encrypt_data(sess, &[])?);
        } else {
            while let Some(ip_pkt) = self.queued_ip.pop_front() {
                to_send.push(encrypt_data(sess, &ip_pkt)?);
            }
        }
        Ok(to_send)
    }

    fn handle_data(&mut self, pkt: &[u8]) -> Result<WgInputOutcome, Error> {
        if pkt.len() < DATA_HEADER_LEN + 16 || pkt[1..4] != [0, 0, 0] {
            return Err(Error::Protocol("malformed WireGuard data packet".into()));
        }
        let receiver_idx = u32::from_le_bytes(pkt[4..8].try_into().expect("4B"));
        let counter = u64::from_le_bytes(pkt[8..16].try_into().expect("8B"));

        let (plain, became_confirmed) = if let Some(cur) = self.current.as_mut().filter(|s| s.local_idx == receiver_idx)
        {
            let pt = decrypt_data(cur, counter, &pkt[16..])?;
            let was_unconfirmed = !std::mem::replace(&mut cur.confirmed, true);
            (pt, was_unconfirmed)
        } else if let Some(prev) = self.previous.as_mut().filter(|s| s.local_idx == receiver_idx && s.confirmed) {
            (decrypt_data(prev, counter, &pkt[16..])?, false)
        } else {
            return Err(Error::Protocol("unknown WireGuard receiver index".into()));
        };

        let mut to_send = Vec::new();
        if became_confirmed
            && let Some(cur) = self.current.as_mut()
        {
            while let Some(ip_pkt) = self.queued_ip.pop_front() {
                to_send.push(encrypt_data(cur, &ip_pkt)?);
            }
        }

        Ok(WgInputOutcome::IpPacket { packet: Bytes::from(plain), to_send })
    }
}

fn init_transcript(is_pq: bool, responder_static: &[u8; 32]) -> ([u8; 32], [u8; 32]) {
    let construction = if is_pq { CONSTRUCTION_PQ } else { CONSTRUCTION_CLASSIC };
    let ck = hash_blake2s(&[construction]);
    let h0 = hash_blake2s(&[&ck, IDENTIFIER]);
    let h = hash_blake2s(&[&h0, responder_static]);
    (ck, h)
}

fn append_macs(mac1_key: &[u8; 32], msg: &mut Vec<u8>) {
    let mac1 = mac_blake2s_128(mac1_key, msg);
    msg.extend_from_slice(&mac1);
    msg.extend_from_slice(&[0u8; 16]);
}

fn verify_handshake_mac1(our_mac1_key: &[u8; 32], pkt: &[u8], expected_len: usize) -> Result<(), Error> {
    if pkt.len() != expected_len || pkt[1..4] != [0, 0, 0] {
        return Err(Error::Protocol("malformed WireGuard handshake packet".into()));
    }
    let mac1_off = expected_len - 32;
    if pkt[mac1_off..mac1_off + 16] != mac_blake2s_128(our_mac1_key, &pkt[0..mac1_off]) {
        return Err(Error::Crypto("WireGuard MAC1 mismatch".into()));
    }
    Ok(())
}

fn data_nonce(counter: u64) -> [u8; 12] {
    let mut nonce = [0u8; 12];
    nonce[4..12].copy_from_slice(&counter.to_le_bytes());
    nonce
}

fn decrypt_data(sess: &mut TransportKeys, counter: u64, ciphertext: &[u8]) -> Result<Vec<u8>, Error> {
    let pt = aead_open(&sess.rx_key, data_nonce(counter), &[], ciphertext)?;
    if !sess.rx_window.check_and_accept(counter) {
        return Err(Error::Protocol("replayed WireGuard data packet".into()));
    }
    Ok(pt)
}

fn encrypt_data(sess: &mut TransportKeys, ip_pkt: &[u8]) -> Result<Vec<u8>, Error> {
    let counter = sess.tx_counter;
    sess.tx_counter = sess
        .tx_counter
        .checked_add(1)
        .ok_or_else(|| Error::Crypto("WireGuard tx counter exhausted".into()))?;
    let nonce = data_nonce(counter);

    let padded_len = if ip_pkt.is_empty() { 0 } else { (ip_pkt.len() + 15) & !15 };
    let mut padded = Vec::with_capacity(padded_len);
    padded.extend_from_slice(ip_pkt);
    padded.resize(padded_len, 0);

    let ct = aead_seal(&sess.tx_key, nonce, &[], &padded)?;
    let mut out = Vec::with_capacity(DATA_HEADER_LEN + ct.len());
    out.extend_from_slice(&[MSG_DATA, 0, 0, 0]);
    out.extend_from_slice(&sess.peer_idx.to_le_bytes());
    out.extend_from_slice(&counter.to_le_bytes());
    out.extend_from_slice(&ct);
    Ok(out)
}

fn random_index() -> u32 {
    loop {
        let idx: u32 = rand::rng().random();
        if idx != 0 {
            return idx;
        }
    }
}

/// Inspects a raw WireGuard packet and returns its target `receiver_index` (for Type 2, Type 6 & Type 4) if present.
pub fn receiver_index_of_packet(pkt: &[u8]) -> Option<u32> {
    match *pkt.first()? {
        MSG_RESPONSE if pkt.len() == RESPONSE_LEN => Some(u32::from_le_bytes(pkt[8..12].try_into().ok()?)),
        MSG_PQ_RESPONSE if pkt.len() == PQ_RESPONSE_LEN => Some(u32::from_le_bytes(pkt[8..12].try_into().ok()?)),
        MSG_DATA if pkt.len() >= DATA_HEADER_LEN + 16 => Some(u32::from_le_bytes(pkt[4..8].try_into().ok()?)),
        _ => None,
    }
}

/// Verifies MAC1 on a Type 1 (`148B`) or Type 5 PQ (`1332B`) Handshake Initiation addressed to `our_static`
/// and decrypts the initiator's 32-byte static WireGuard public key (`node_key`) in a single X25519 operation.
pub fn initiation_sender_key(our_static: &PrivateKey, pkt: &[u8]) -> Option<[u8; 32]> {
    let is_pq = match *pkt.first()? {
        MSG_INITIATION => false,
        MSG_PQ_INITIATION => true,
        _ => return None,
    };
    let expected_len = if is_pq { PQ_INITIATION_LEN } else { INITIATION_LEN };
    let our_pub = our_static.public_bytes();
    let our_mac1_key = hash_blake2s(&[LABEL_MAC1, &our_pub]);
    verify_handshake_mac1(&our_mac1_key, pkt, expected_len).ok()?;

    let e_i_pub: [u8; 32] = pkt[8..40].try_into().ok()?;
    let (mut ck, mut h) = init_transcript(is_pq, &our_pub);
    h = hash_blake2s(&[&h, &e_i_pub]);
    ck = hkdf1(&ck, &e_i_pub);
    let static_off = if is_pq {
        let ek = &pkt[40..40 + PQ_EK_LEN];
        h = hash_blake2s(&[&h, ek]);
        ck = hkdf1(&ck, &mlkem768::sha3_256(&[ek]));
        40 + PQ_EK_LEN
    } else {
        40
    };
    let dh_es = our_static.diffie_hellman(&e_i_pub).ok()?;
    let (_, k_es) = hkdf2(&ck, &dh_es);
    let plain = aead_open(&k_es, [0u8; 12], &h, &pkt[static_off..static_off + 48]).ok()?;
    plain.try_into().ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn run_roundtrip(prefers_pq: bool, expected_init_len: usize, expected_resp_len: usize) {
        let k_a = PrivateKey::generate();
        let k_b = PrivateKey::generate();
        let mut peer_a = WgPeerSession::new(k_a.clone(), k_b.public_bytes(), prefers_pq);
        let mut peer_b = WgPeerSession::new(k_b.clone(), k_a.public_bytes(), prefers_pq);

        let init_pkts = peer_a.encapsulate(b"ip-packet-1".to_vec()).unwrap();
        assert_eq!(init_pkts.len(), 1);
        assert_eq!(init_pkts[0].len(), expected_init_len);
        assert_eq!(initiation_sender_key(&k_b, &init_pkts[0]), Some(k_a.public_bytes()));

        let resp_pkt = match peer_b.decapsulate(&init_pkts[0]).unwrap() {
            WgInputOutcome::Control { mut to_send } => to_send.pop().unwrap(),
            _ => panic!("expected control"),
        };
        assert_eq!(resp_pkt.len(), expected_resp_len);

        let flushed = match peer_a.decapsulate(&resp_pkt).unwrap() {
            WgInputOutcome::Control { to_send } => to_send,
            _ => panic!("expected flushed packets"),
        };
        assert_eq!(flushed.len(), 1);
        assert!(peer_a.has_confirmed_session());
        assert_eq!(peer_a.is_post_quantum(), prefers_pq);
        assert_eq!(peer_b.is_post_quantum(), prefers_pq);

        match peer_b.decapsulate(&flushed[0]).unwrap() {
            WgInputOutcome::IpPacket { packet, .. } => {
                assert_eq!(&packet[..11], b"ip-packet-1");
            }
            _ => panic!("expected IP packet"),
        }
        assert!(peer_b.has_confirmed_session());
        assert!(peer_b.decapsulate(&flushed[0]).is_err());

        for expected in [b"ip-packet-2".as_slice(), b"ip-packet-3".as_slice()] {
            let reply_pkts = peer_b.encapsulate(expected.to_vec()).unwrap();
            match peer_a.decapsulate(&reply_pkts[0]).unwrap() {
                WgInputOutcome::IpPacket { packet, .. } => {
                    assert_eq!(&packet[..expected.len()], expected);
                }
                _ => panic!("expected IP packet"),
            }
        }
    }

    #[test]
    fn wireguard_classic_and_pq_initiator_responder_roundtrips() {
        run_roundtrip(false, INITIATION_LEN, RESPONSE_LEN);
        run_roundtrip(true, PQ_INITIATION_LEN, PQ_RESPONSE_LEN);
    }
}
