//! Checks this crate against the shared vectors in `Protocol/vectors/v1.json`. The file is required: a missing file
//! fails the test rather than skipping it.

use bytes::Bytes;
use pinnace_core::blob::Blob;
use pinnace_core::identity::key_for_point;
use pinnace_core::input::InputEvent;
use pinnace_core::messages::{Request, Response};
use pinnace_core::pairing::{Role, code, commitment};
use pinnace_core::video::VideoPacket;
use pinnace_core::wire::{self, Channel, Frame};
use serde_json::Value;

const VECTORS: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/../Protocol/vectors/v1.json");

fn load() -> Value {
    let text = std::fs::read_to_string(VECTORS)
        .unwrap_or_else(|error| panic!("vectors file {VECTORS} is required: {error}"));
    serde_json::from_str(&text).unwrap_or_else(|error| panic!("vectors file is not JSON: {error}"))
}

fn field<'a>(value: &'a Value, name: &str) -> &'a Value {
    value.get(name).unwrap_or_else(|| panic!("vectors: missing field `{name}`"))
}

fn entries<'a>(value: &'a Value, name: &str) -> &'a [Value] {
    field(value, name)
        .as_array()
        .unwrap_or_else(|| panic!("vectors: `{name}` is not an array"))
}

fn text<'a>(value: &'a Value, name: &str) -> &'a str {
    field(value, name)
        .as_str()
        .unwrap_or_else(|| panic!("vectors: `{name}` is not a string"))
}

fn hex_field(value: &Value, name: &str) -> Vec<u8> {
    hex::decode(text(value, name)).unwrap_or_else(|error| panic!("vectors: `{name}` is not hex: {error}"))
}

fn number(value: &Value, name: &str) -> u64 {
    field(value, name)
        .as_u64()
        .unwrap_or_else(|| panic!("vectors: `{name}` is not an unsigned integer"))
}

fn channel(name: &str) -> Channel {
    match name {
        "control" => Channel::Control,
        "video" => Channel::Video,
        "audio" => Channel::Audio,
        "input" => Channel::Input,
        "blob" => Channel::Blob,
        "ping" => Channel::Ping,
        "pong" => Channel::Pong,
        "bottle" => Channel::Bottle,
        other => panic!("vectors: unknown channel `{other}`"),
    }
}

/// Compares JSON with numbers by value, so that `10` and `10.0` are the same.
fn same_json(left: &Value, right: &Value) -> bool {
    match (left, right) {
        (Value::Number(a), Value::Number(b)) => a.as_f64() == b.as_f64(),
        (Value::Array(a), Value::Array(b)) => {
            a.len() == b.len() && a.iter().zip(b).all(|(a, b)| same_json(a, b))
        }
        (Value::Object(a), Value::Object(b)) => {
            a.len() == b.len() && a.iter().all(|(key, value)| b.get(key).is_some_and(|other| same_json(value, other)))
        }
        _ => left == right,
    }
}

#[test]
fn preamble_and_version() {
    let vectors = load();
    assert_eq!(hex_field(&vectors, "preamble"), wire::PREAMBLE.to_vec(), "vectors: `preamble` differs");
    assert_eq!(number(&vectors, "version"), u64::from(wire::VERSION), "vectors: `version` differs");
    let preamble: [u8; 4] = hex_field(&vectors, "preamble").try_into().expect("vectors: `preamble` is 4 bytes");
    wire::check_preamble(preamble).expect("vectors: `preamble` is accepted");
}

#[test]
fn frames_decode_and_encode_to_their_wire_bytes() {
    let vectors = load();
    for entry in entries(&vectors, "frames") {
        let wire_bytes = hex_field(entry, "frame");
        let frame = Frame::decode_exact(&wire_bytes).unwrap_or_else(|error| panic!("vectors: frame does not decode: {error}"));
        assert_eq!(frame.channel, channel(text(entry, "channel")), "vectors: channel of {}", text(entry, "channel"));
        assert_eq!(frame.encode(), wire_bytes, "vectors: frame on `{}` re-encodes differently", text(entry, "channel"));
    }
}

#[test]
fn inputs_round_trip() {
    let vectors = load();
    for entry in entries(&vectors, "inputs") {
        let payload = hex_field(entry, "payload");
        let event = InputEvent::decode(&payload).unwrap_or_else(|error| panic!("vectors: input does not decode: {error}"));
        assert_eq!(event.encode(), payload, "vectors: input {event:?} re-encodes differently");
    }
}

#[test]
fn blobs_round_trip() {
    let vectors = load();
    for entry in entries(&vectors, "blobs") {
        let payload = hex_field(entry, "payload");
        let blob = Blob::decode(Bytes::from(payload.clone())).unwrap_or_else(|error| panic!("vectors: blob does not decode: {error}"));
        assert_eq!(blob.encode().unwrap(), payload, "vectors: blob {:?} re-encodes differently", blob.key);
    }
}

#[test]
fn video_packets_round_trip() {
    let vectors = load();
    for entry in entries(&vectors, "videoPackets") {
        let payload = hex_field(entry, "payload");
        let packet = VideoPacket::decode(Bytes::from(payload.clone())).unwrap_or_else(|error| panic!("vectors: video packet does not decode: {error}"));
        assert_eq!(packet.encode(), payload, "vectors: video packet re-encodes differently");
    }
}

#[test]
fn messages_match_as_json_values() {
    let vectors = load();
    for entry in entries(&vectors, "messages") {
        let original_text = text(entry, "json");
        let original: Value = serde_json::from_str(original_text).unwrap_or_else(|error| panic!("vectors: message is not JSON: {error}"));
        let encoded = match text(entry, "direction") {
            "request" => Request::decode(original_text.as_bytes()).and_then(|message| message.encode()),
            "response" => Response::decode(original_text.as_bytes()).and_then(|message| message.encode()),
            other => panic!("vectors: unknown direction `{other}`"),
        }
        .unwrap_or_else(|error| panic!("vectors: message {original_text} does not round-trip: {error}"));
        let reencoded: Value = serde_json::from_slice(&encoded).expect("encoded message is JSON");
        assert!(same_json(&original, &reencoded), "vectors: {original_text} re-encodes as {reencoded}");
    }
}

#[test]
fn identities_derive_their_keys() {
    let vectors = load();
    for entry in entries(&vectors, "identities") {
        let point = hex_field(entry, "point");
        let key = key_for_point(&point).unwrap_or_else(|error| {
            panic!(
                "vectors: identity `point` is {} bytes; section 1 defines the key over the 65-byte point ({error}). \
                 The recorded key is SHA-256 of all {} bytes, so the vector and the spec disagree",
                point.len(),
                point.len()
            )
        });
        assert_eq!(key, text(entry, "key"), "vectors: key of point");
    }
}

fn pairing(vectors: &Value) -> &Value {
    field(vectors, "pairing")
}

fn secret(vectors: &Value) -> Vec<u8> {
    hex_field(pairing(vectors), "secret")
}

#[test]
fn pairing_codes_match() {
    let vectors = load();
    let secret = secret(&vectors);
    for entry in entries(pairing(&vectors), "codes") {
        let index = number(entry, "index");
        assert_eq!(code(&secret, index), text(entry, "code"), "vectors: code at index {index}");
    }
}

#[test]
fn pairing_commitments_match() {
    let vectors = load();
    for entry in entries(pairing(&vectors), "commitments") {
        let role = match number(entry, "role") {
            1 => Role::Client,
            2 => Role::Host,
            other => panic!("vectors: unknown role {other}"),
        };
        let round = u8::try_from(number(entry, "round")).expect("vectors: `round` fits a u8");
        let bit = u8::try_from(number(entry, "bit")).expect("vectors: `bit` fits a u8");
        let digest = commitment(
            role,
            text(entry, "ownKey"),
            text(entry, "peerKey"),
            round,
            &hex_field(entry, "nonce"),
            bit,
        );
        assert_eq!(hex::encode(digest), text(entry, "commitment"), "vectors: commitment for round {round} bit {bit}");
    }
}
