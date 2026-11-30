//! Section 6: the six-digit code and the passkey commitments that prove both ends see it without sending it.

use ring::digest::{SHA256, digest};
use ring::hmac;
use ring::rand::{SecureRandom, SystemRandom};

pub const ROUNDS: u8 = 20;
/// A commitment's nonce, new for every commitment.
pub const NONCE_LEN: usize = 16;
pub const COMMITMENT_LEN: usize = 32;
/// The most a `deviceName` may be, in bytes of UTF-8.
pub const MAX_DEVICE_NAME: usize = 48;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum Role {
    Client = 1,
    Host = 2,
}

/// `tag`, then each part after its u32 length, so no two different sets of parts read the same.
pub fn framed(tag: &str, parts: &[&[u8]]) -> Vec<u8> {
    let mut input = tag.as_bytes().to_vec();
    for part in parts {
        // Parts are a counter, keys, a round and a nonce: far below 4 GiB.
        input.extend_from_slice(&(part.len() as u32).to_be_bytes());
        input.extend_from_slice(part);
    }
    input
}

/// The code a pairing window shows `index`-th, six digits such as `042917`.
pub fn code(secret: &[u8], index: u64) -> String {
    let key = hmac::Key::new(hmac::HMAC_SHA256, secret);
    let tag = hmac::sign(&key, &framed("pinnace-code-v1", &[&index.to_be_bytes()]));
    let mut first = [0u8; 8];
    first.copy_from_slice(&tag.as_ref()[..8]);
    format!("{:06}", u64::from_be_bytes(first) % 1_000_000)
}

/// Bit `round` of `code`, lowest first; `None` for anything but six digits, or a round past the last.
pub fn bit(round: u8, code: &str) -> Option<u8> {
    if code.len() != 6 || !code.bytes().all(|byte| byte.is_ascii_digit()) || round >= ROUNDS {
        return None;
    }
    let value: u32 = code.parse().ok()?;
    Some(((value >> round) & 1) as u8)
}

/// One end's commitment to its bit for `round`, with `own_key` and `peer_key` as that end sees them.
pub fn commitment(role: Role, own_key: &str, peer_key: &str, round: u8, nonce: &[u8], bit: u8) -> [u8; 32] {
    let input = framed(
        "pinnace-passkey-v1",
        &[&[role as u8], own_key.as_bytes(), peer_key.as_bytes(), &[round, bit], nonce],
    );
    let mut output = [0u8; 32];
    output.copy_from_slice(digest(&SHA256, &input).as_ref());
    output
}

/// Whether the other end's `nonce` opens its `commitment` to `bit`. `own_key` and `peer_key` are as this end sees
/// them; `by` is the other end's role. A commitment that isn't `COMMITMENT_LEN` bytes, or a nonce that isn't
/// `NONCE_LEN`, opens nothing.
pub fn opens(commitment_bytes: &[u8], by: Role, own_key: &str, peer_key: &str, round: u8, nonce: &[u8], bit: u8) -> bool {
    if commitment_bytes.len() != COMMITMENT_LEN || nonce.len() != NONCE_LEN {
        return false;
    }
    // The committer's own key is this end's peer.
    let expected = commitment(by, peer_key, own_key, round, nonce, bit);
    expected.iter().zip(commitment_bytes).fold(0u8, |difference, (a, b)| difference | (a ^ b)) == 0
}

/// `name` as a client sends it for its `deviceName`: without control characters, and shortened to
/// `MAX_DEVICE_NAME` bytes of UTF-8, never inside a character. A host takes only a name this leaves as it is; any
/// other is a protocol violation (section 6).
pub fn device_name(name: &str) -> String {
    let mut shortened = String::new();
    for character in name.chars().filter(|character| !character.is_control()) {
        if shortened.len() + character.len_utf8() > MAX_DEVICE_NAME {
            break;
        }
        shortened.push(character);
    }
    shortened
}

/// Fresh random bytes from the system, for a nonce or a pairing window's secret.
pub fn random<const N: usize>() -> Result<[u8; N], ring::error::Unspecified> {
    let mut bytes = [0u8; N];
    SystemRandom::new().fill(&mut bytes)?;
    Ok(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn framing() {
        assert_eq!(framed("t", &[b"ab", b""]), vec![b't', 0, 0, 0, 2, b'a', b'b', 0, 0, 0, 0]);
    }

    #[test]
    fn code_matches_hmac_definition() {
        let secret = [7u8; 32];
        let index = 3u64;
        let input = [&b"pinnace-code-v1"[..], &[0, 0, 0, 8], &index.to_be_bytes()].concat();
        let tag = hmac::sign(&hmac::Key::new(hmac::HMAC_SHA256, &secret), &input);
        let value = tag.as_ref()[..8].iter().fold(0u64, |value, byte| value << 8 | u64::from(*byte)) % 1_000_000;
        assert_eq!(code(&secret, index), format!("{value:06}"));
        assert_eq!(code(&secret, index).len(), 6);
        assert_ne!(code(&secret, 0), code(&secret, 1));
    }

    #[test]
    fn bits_lowest_first() {
        let code = "000005";
        assert_eq!(bit(0, code), Some(1));
        assert_eq!(bit(1, code), Some(0));
        assert_eq!(bit(2, code), Some(1));
        assert_eq!(bit(19, "999999"), Some(1));
        assert_eq!(bit(20, code), None);
        assert_eq!(bit(0, "12345"), None);
        assert_eq!(bit(0, "12345a"), None);
        assert_eq!(bit(0, "+12345"), None);
    }

    #[test]
    fn commitments_open_only_with_their_bit_and_nonce() {
        let client = "aa".repeat(32);
        let host = "bb".repeat(32);
        let nonce = [9u8; NONCE_LEN];
        let committed = commitment(Role::Client, &client, &host, 4, &nonce, 1);
        assert!(opens(&committed, Role::Client, &host, &client, 4, &nonce, 1));
        assert!(!opens(&committed, Role::Client, &host, &client, 4, &nonce, 0));
        assert!(!opens(&committed, Role::Host, &host, &client, 4, &nonce, 1));
        assert!(!opens(&committed, Role::Client, &host, &client, 5, &nonce, 1));
        assert!(!opens(&committed, Role::Client, &host, &client, 4, &[8u8; NONCE_LEN], 1));
        assert!(!opens(&committed[..31], Role::Client, &host, &client, 4, &nonce, 1));
    }

    #[test]
    fn nonces_of_another_length_open_nothing() {
        let client = "aa".repeat(32);
        let host = "bb".repeat(32);
        for length in [0, 15, 17, 32] {
            let nonce = vec![9u8; length];
            let committed = commitment(Role::Client, &client, &host, 4, &nonce, 1);
            assert!(!opens(&committed, Role::Client, &host, &client, 4, &nonce, 1), "a {length}-byte nonce");
        }
        assert_eq!(NONCE_LEN, 16);
    }

    #[test]
    fn device_names_fit_48_bytes_without_control_characters() {
        assert_eq!(device_name("iPhone"), "iPhone");
        assert_eq!(device_name("a\u{0}b\nc\u{7f}\u{85}d"), "abcd");
        // Sixteen three-byte characters fit; the seventeenth doesn't, and isn't cut in half.
        assert_eq!(device_name(&"时".repeat(20)), "时".repeat(16));
        assert_eq!(device_name(&format!("ab{}", "时".repeat(20))), format!("ab{}", "时".repeat(15)));
        assert_eq!(device_name(&"a".repeat(60)).len(), MAX_DEVICE_NAME);
        assert_eq!(device_name(""), "");
    }

    #[test]
    fn commitment_matches_framing() {
        let input = framed("pinnace-passkey-v1", &[&[2], b"own", b"peer", &[7, 1], b"nonce"]);
        assert_eq!(commitment(Role::Host, "own", "peer", 7, b"nonce", 1).as_slice(), digest(&SHA256, &input).as_ref());
    }

    #[test]
    fn random_differs() {
        assert_ne!(random::<32>().unwrap(), random::<32>().unwrap());
    }
}
