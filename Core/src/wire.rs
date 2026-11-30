//! Sections 3 and 4: the preamble, frames and their channels, and the datagram layout of section 9.

use std::time::Duration;

use bytes::{Buf, Bytes, BytesMut};

pub const VERSION: u8 = 1;
pub const PREAMBLE: [u8; 4] = [0x42, 0x4E, VERSION, 0x00];
pub const HEADER_LEN: usize = 5;
pub const MAX_PAYLOAD: usize = 16 << 20;
pub const MAX_BOTTLE: usize = 256;
pub const BOTTLE: &str = "BN · fair winds — Bitnil";
pub const PING_LEN: usize = 8;
/// An end that has sent nothing for this long sends a ping.
pub const PING_AFTER: Duration = Duration::from_secs(15);
/// An end that has received no frame for this long may take the connection for dead.
pub const DEAD_AFTER: Duration = Duration::from_secs(45);
pub const DATAGRAM_HEADER_LEN: usize = 5;
/// The whole datagram, header included.
pub const MAX_DATAGRAM: usize = 1200;

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum Error {
    #[error("bad preamble {0:02x?}")]
    BadPreamble([u8; 4]),
    #[error("the peer speaks protocol version {0}")]
    UnsupportedVersion(u8),
    #[error("unknown channel {0:#04x}")]
    UnknownChannel(u8),
    #[error("{length} bytes is too long for a {channel:?} payload")]
    Oversize { channel: Channel, length: usize },
    #[error("truncated frame")]
    Truncated,
    #[error("bytes after the frame")]
    TrailingBytes,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(u8)]
pub enum Channel {
    Control = 0x01,
    Video = 0x02,
    Audio = 0x03,
    Input = 0x04,
    Blob = 0x05,
    Ping = 0x06,
    Pong = 0x07,
    Bottle = 0x42,
}

impl Channel {
    fn max_payload(self) -> usize {
        match self {
            Channel::Bottle => MAX_BOTTLE,
            _ => MAX_PAYLOAD,
        }
    }
}

impl TryFrom<u8> for Channel {
    type Error = Error;

    fn try_from(value: u8) -> Result<Self, Error> {
        match value {
            0x01 => Ok(Channel::Control),
            0x02 => Ok(Channel::Video),
            0x03 => Ok(Channel::Audio),
            0x04 => Ok(Channel::Input),
            0x05 => Ok(Channel::Blob),
            0x06 => Ok(Channel::Ping),
            0x07 => Ok(Channel::Pong),
            0x42 => Ok(Channel::Bottle),
            other => Err(Error::UnknownChannel(other)),
        }
    }
}

/// Checks the four bytes an end read first. A good magic with another version is `UnsupportedVersion`, whatever its
/// flags, since flags belong to the version.
pub fn check_preamble(bytes: [u8; 4]) -> Result<(), Error> {
    if bytes[0..2] != PREAMBLE[0..2] {
        return Err(Error::BadPreamble(bytes));
    }
    if bytes[2] != VERSION {
        return Err(Error::UnsupportedVersion(bytes[2]));
    }
    if bytes[3] != 0 {
        return Err(Error::BadPreamble(bytes));
    }
    Ok(())
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Frame {
    pub channel: Channel,
    pub payload: Bytes,
}

impl Frame {
    pub fn new(channel: Channel, payload: impl Into<Bytes>) -> Result<Self, Error> {
        let payload = payload.into();
        check_length(channel, payload.len())?;
        Ok(Frame { channel, payload })
    }

    pub fn ping(data: [u8; PING_LEN]) -> Self {
        Frame { channel: Channel::Ping, payload: Bytes::copy_from_slice(&data) }
    }

    /// The pong that answers `ping`, carrying its bytes back.
    pub fn pong(ping: &Frame) -> Self {
        Frame { channel: Channel::Pong, payload: ping.payload.clone() }
    }

    pub fn bottle(text: &str) -> Result<Self, Error> {
        Frame::new(Channel::Bottle, Bytes::copy_from_slice(text.as_bytes()))
    }

    /// The bottle's text, if it is UTF-8.
    pub fn bottle_text(&self) -> Option<&str> {
        if self.channel != Channel::Bottle {
            return None;
        }
        std::str::from_utf8(&self.payload).ok()
    }

    pub fn encode(&self) -> Vec<u8> {
        let mut bytes = Vec::with_capacity(HEADER_LEN + self.payload.len());
        bytes.push(self.channel as u8);
        // `Frame::new` and the decoder keep payloads within 16 MiB, so the length fits a u32.
        bytes.extend_from_slice(&(self.payload.len() as u32).to_be_bytes());
        bytes.extend_from_slice(&self.payload);
        bytes
    }

    /// Decodes a buffer that holds exactly one frame, as a QUIC video stream does.
    pub fn decode_exact(bytes: &[u8]) -> Result<Self, Error> {
        let mut decoder = FrameDecoder::default();
        decoder.push(bytes);
        let frame = decoder.next_frame()?.ok_or(Error::Truncated)?;
        if !decoder.buffer.is_empty() {
            return Err(Error::TrailingBytes);
        }
        Ok(frame)
    }
}

fn check_length(channel: Channel, length: usize) -> Result<(), Error> {
    if length > channel.max_payload() {
        return Err(Error::Oversize { channel, length });
    }
    Ok(())
}

/// A streaming frame parser: push bytes as they arrive, take frames as they complete. A bad channel or length is
/// reported as soon as the header is in, without waiting for the payload.
#[derive(Debug, Default)]
pub struct FrameDecoder {
    buffer: BytesMut,
}

impl FrameDecoder {
    pub fn push(&mut self, bytes: &[u8]) {
        self.buffer.extend_from_slice(bytes);
    }

    pub fn next_frame(&mut self) -> Result<Option<Frame>, Error> {
        if self.buffer.len() < HEADER_LEN {
            return Ok(None);
        }
        let channel = Channel::try_from(self.buffer[0])?;
        let length = u32::from_be_bytes([self.buffer[1], self.buffer[2], self.buffer[3], self.buffer[4]]) as usize;
        check_length(channel, length)?;
        if self.buffer.len() < HEADER_LEN + length {
            return Ok(None);
        }
        self.buffer.advance(HEADER_LEN);
        let payload = self.buffer.split_to(length).freeze();
        Ok(Some(Frame { channel, payload }))
    }
}

/// A QUIC datagram: a channel, its sequence number, and a payload as in a frame.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Datagram {
    pub channel: Channel,
    pub sequence: u32,
    pub payload: Bytes,
}

impl Datagram {
    pub fn encode(&self) -> Vec<u8> {
        let mut bytes = Vec::with_capacity(DATAGRAM_HEADER_LEN + self.payload.len());
        bytes.push(self.channel as u8);
        bytes.extend_from_slice(&self.sequence.to_be_bytes());
        bytes.extend_from_slice(&self.payload);
        bytes
    }

    pub fn decode(mut bytes: Bytes) -> Result<Self, Error> {
        if bytes.len() < DATAGRAM_HEADER_LEN {
            return Err(Error::Truncated);
        }
        let channel = Channel::try_from(bytes.get_u8())?;
        let sequence = bytes.get_u32();
        check_length(channel, bytes.len())?;
        Ok(Datagram { channel, sequence, payload: bytes })
    }

    pub fn into_frame(self) -> Frame {
        Frame { channel: self.channel, payload: self.payload }
    }
}

/// Whether `sequence` is newer than `last`, counting across the u32 wrap.
pub fn is_newer(sequence: u32, last: u32) -> bool {
    (sequence.wrapping_sub(last) as i32) > 0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preamble_accepts_version_one() {
        assert_eq!(check_preamble(PREAMBLE), Ok(()));
        assert_eq!(PREAMBLE, [0x42, 0x4E, 0x01, 0x00]);
    }

    #[test]
    fn preamble_rejects_wrong_magic() {
        assert_eq!(check_preamble([0x42, 0x4F, 1, 0]), Err(Error::BadPreamble([0x42, 0x4F, 1, 0])));
        assert_eq!(check_preamble(*b"GET "), Err(Error::BadPreamble(*b"GET ")));
    }

    #[test]
    fn preamble_rejects_nonzero_flags() {
        assert_eq!(check_preamble([0x42, 0x4E, 1, 1]), Err(Error::BadPreamble([0x42, 0x4E, 1, 1])));
    }

    #[test]
    fn preamble_reports_other_versions() {
        assert_eq!(check_preamble([0x42, 0x4E, 2, 0]), Err(Error::UnsupportedVersion(2)));
        assert_eq!(check_preamble([0x42, 0x4E, 2, 7]), Err(Error::UnsupportedVersion(2)));
        assert_eq!(check_preamble([0x42, 0x4E, 0, 0]), Err(Error::UnsupportedVersion(0)));
    }

    #[test]
    fn frame_encodes_channel_length_payload() {
        let frame = Frame::new(Channel::Control, &b"{}"[..]).unwrap();
        assert_eq!(frame.encode(), vec![0x01, 0, 0, 0, 2, b'{', b'}']);
        assert_eq!(Frame::decode_exact(&frame.encode()).unwrap(), frame);
    }

    #[test]
    fn decoder_handles_fragmented_input() {
        let frames = [
            Frame::new(Channel::Control, &b"{\"takeControl\":{}}"[..]).unwrap(),
            Frame::ping([1, 2, 3, 4, 5, 6, 7, 8]),
            Frame::new(Channel::Video, vec![9u8; 3000]).unwrap(),
            Frame::new(Channel::Audio, Bytes::new()).unwrap(),
        ];
        let wire: Vec<u8> = frames.iter().flat_map(Frame::encode).collect();
        for chunk_size in [1, 2, 3, 5, 7, 64, 4096] {
            let mut decoder = FrameDecoder::default();
            let mut decoded = Vec::new();
            for chunk in wire.chunks(chunk_size) {
                decoder.push(chunk);
                while let Some(frame) = decoder.next_frame().unwrap() {
                    decoded.push(frame);
                }
            }
            assert_eq!(decoded, frames, "chunk size {chunk_size}");
        }
    }

    #[test]
    fn decoder_rejects_unknown_channel_at_once() {
        let mut decoder = FrameDecoder::default();
        decoder.push(&[0x08, 0, 0, 0, 1]);
        assert_eq!(decoder.next_frame(), Err(Error::UnknownChannel(0x08)));
        let mut decoder = FrameDecoder::default();
        decoder.push(&[0x00, 0, 0, 0, 0]);
        assert_eq!(decoder.next_frame(), Err(Error::UnknownChannel(0x00)));
    }

    #[test]
    fn decoder_rejects_oversize_before_payload() {
        let mut decoder = FrameDecoder::default();
        decoder.push(&[0x02, 0x01, 0x00, 0x00, 0x01]);
        assert_eq!(decoder.next_frame(), Err(Error::Oversize { channel: Channel::Video, length: (16 << 20) + 1 }));
        let mut decoder = FrameDecoder::default();
        decoder.push(&[0x02, 0x01, 0x00, 0x00, 0x00]);
        assert_eq!(decoder.next_frame(), Ok(None));
    }

    #[test]
    fn bottle_is_limited_to_256_bytes() {
        let frame = Frame::bottle(BOTTLE).unwrap();
        assert_eq!(frame.bottle_text(), Some(BOTTLE));
        assert!(Frame::bottle(&"a".repeat(256)).is_ok());
        assert!(matches!(Frame::bottle(&"a".repeat(257)), Err(Error::Oversize { .. })));
        let mut decoder = FrameDecoder::default();
        decoder.push(&[0x42, 0, 0, 1, 1]);
        assert!(matches!(decoder.next_frame(), Err(Error::Oversize { .. })));
    }

    #[test]
    fn pong_echoes_ping() {
        let ping = Frame::ping(*b"abcdefgh");
        assert_eq!(ping.encode(), [&[0x06, 0, 0, 0, 8][..], b"abcdefgh"].concat());
        let pong = Frame::pong(&ping);
        assert_eq!(pong.channel, Channel::Pong);
        assert_eq!(pong.payload, ping.payload);
    }

    #[test]
    fn decode_exact_rejects_short_and_long() {
        assert_eq!(Frame::decode_exact(&[0x02, 0, 0, 0, 2, 1]), Err(Error::Truncated));
        assert_eq!(Frame::decode_exact(&[0x02, 0, 0, 0, 1, 1, 2]), Err(Error::TrailingBytes));
    }

    #[test]
    fn datagram_round_trips() {
        let datagram = Datagram { channel: Channel::Audio, sequence: 0x0102_0304, payload: Bytes::from_static(b"op") };
        let bytes = datagram.encode();
        assert_eq!(bytes, vec![0x03, 1, 2, 3, 4, b'o', b'p']);
        assert_eq!(Datagram::decode(Bytes::from(bytes)).unwrap(), datagram);
        assert_eq!(Datagram::decode(Bytes::from_static(&[3, 0, 0])), Err(Error::Truncated));
        assert_eq!(Datagram::decode(Bytes::from_static(&[9, 0, 0, 0, 0])), Err(Error::UnknownChannel(9)));
    }

    #[test]
    fn sequence_order_wraps() {
        assert!(is_newer(2, 1));
        assert!(!is_newer(1, 1));
        assert!(!is_newer(1, 2));
        assert!(is_newer(0, u32::MAX));
    }
}
