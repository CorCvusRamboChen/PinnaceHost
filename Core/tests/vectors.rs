//! Checks this crate against the shared vectors in `Protocol/vectors/v1.json`. The file is required: a missing file
//! fails the test rather than skipping it.

use bytes::Bytes;
use pinnace_core::blob::Blob;
use pinnace_core::identity::key_for_point;
use pinnace_core::input::InputEvent;
use pinnace_core::messages::{ReceiverReport, Request, Response};
use pinnace_core::pairing::{Role, code, commitment};
use pinnace_core::video::VideoPacket;
use pinnace_core::wire::{self, Channel, Frame, FrameDecoder, Peer};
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
        "report" => Channel::Report,
        "videoPart" => Channel::VideoPart,
        "bottle" => Channel::Bottle,
        other => panic!("vectors: unknown channel `{other}`"),
    }
}

/// The end that sends on `channel`, the host where both do: what a frame may be depends on who sent it.
fn sender(channel: Channel) -> Peer {
    if channel.sent_by(Peer::Host) { Peer::Host } else { Peer::Client }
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
        let named = channel(text(entry, "channel"));
        let frame = Frame::decode_exact(&wire_bytes, sender(named))
            .unwrap_or_else(|error| panic!("vectors: frame on `{}` does not decode: {error}", text(entry, "channel")));
        assert_eq!(frame.channel, named, "vectors: channel of {}", text(entry, "channel"));
        assert_eq!(frame.encode(), wire_bytes, "vectors: frame on `{}` re-encodes differently", text(entry, "channel"));
        // The end that never sends on a channel is refused there.
        if !named.sent_by(Peer::Client) {
            assert_eq!(Frame::decode_exact(&wire_bytes, Peer::Client), Err(wire::Error::UnexpectedChannel(named)));
        }
        if !named.sent_by(Peer::Host) {
            assert_eq!(Frame::decode_exact(&wire_bytes, Peer::Host), Err(wire::Error::UnexpectedChannel(named)));
        }
    }
}

/// A part is a frame of its own on the wire, and no frame to a reader until the `video` frame that ends its packet.
#[test]
fn video_parts_join_the_video_frame_after_them() {
    let vectors = load();
    let frame_of = |name: &str| {
        let entry = entries(&vectors, "frames")
            .iter()
            .find(|entry| text(entry, "channel") == name)
            .unwrap_or_else(|| panic!("vectors: a `{name}` frame"));
        hex_field(entry, "frame")
    };
    let (part, last) = (frame_of("videoPart"), frame_of("video"));
    let mut decoder = FrameDecoder::new(Peer::Host);
    decoder.push(&part);
    assert_eq!(decoder.next_frame(), Ok(None), "vectors: a part alone is no frame yet");
    decoder.push(&last);
    let joined = decoder.next_frame().expect("vectors: the parts join").expect("vectors: the packet is complete");
    assert_eq!(joined.channel, Channel::Video);
    assert_eq!(joined.payload, [&part[wire::HEADER_LEN..], &last[wire::HEADER_LEN..]].concat());
}

#[test]
fn report_frames_decode_to_their_fields() {
    let vectors = load();
    let entry = entries(&vectors, "frames")
        .iter()
        .find(|entry| text(entry, "channel") == "report")
        .expect("vectors: a report frame");
    let frame = Frame::decode_exact(&hex_field(entry, "frame"), Peer::Client).expect("vectors: report frame decodes");
    assert_eq!(
        ReceiverReport::decode(&frame.payload),
        Ok(ReceiverReport { bytes: 120_000, milliseconds: 250, queue_delay: 4, capacity: Some(180_000_000) })
    );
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
        assert_eq!(
            pinnace_core::video::keyframe_and_sequence(&payload),
            Some((packet.keyframe, packet.sequence)),
            "vectors: video packet's sequence"
        );
    }
}

#[test]
fn messages_decode_and_encode_to_their_bytes() {
    let vectors = load();
    for entry in entries(&vectors, "messages") {
        let cbor = hex_field(entry, "cbor");
        let encoded = match text(entry, "direction") {
            "request" => Request::decode(&cbor).and_then(|message| message.encode()),
            "response" => Response::decode(&cbor).and_then(|message| message.encode()),
            other => panic!("vectors: unknown direction `{other}`"),
        }
        .unwrap_or_else(|error| panic!("vectors: message {} does not round-trip: {error}", text(entry, "cbor")));
        assert_eq!(hex::encode(encoded), text(entry, "cbor"), "vectors: message re-encodes differently");
    }
}

/// Deflate output differs between implementations, so a deflated frame is checked by what it inflates to.
#[test]
fn deflated_frames_inflate_to_their_payloads() {
    let vectors = load();
    for entry in entries(&vectors, "deflated") {
        let wire_bytes = hex_field(entry, "frame");
        let payload = hex_field(entry, "payload");
        assert_eq!(wire_bytes[0], Channel::Control as u8 | wire::DEFLATE_FLAG, "vectors: deflated frame is flagged");
        let frame = Frame::decode_exact(&wire_bytes, Peer::Host)
            .unwrap_or_else(|error| panic!("vectors: deflated frame does not decode: {error}"));
        assert_eq!(frame.payload.as_ref(), payload.as_slice(), "vectors: deflated frame inflates differently");
        Response::decode(&payload).unwrap_or_else(|error| panic!("vectors: deflated payload is not a response: {error}"));
        assert_eq!(Frame::decode_exact(&frame.encode(), Peer::Host).unwrap(), frame, "vectors: deflated frame round-trips");
    }
}

#[test]
fn identities_derive_their_keys() {
    let vectors = load();
    for entry in entries(&vectors, "identities") {
        let point = hex_field(entry, "point");
        let key = key_for_point(&point).unwrap_or_else(|error| panic!("vectors: identity point: {error}"));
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
