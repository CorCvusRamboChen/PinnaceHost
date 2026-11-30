//! Section 7: video packets.

use bytes::{Buf, BufMut, Bytes, BytesMut};

pub const HEADER_LEN: usize = 13;
const KEYFRAME: u8 = 0x01;

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum Error {
    #[error("video packet shorter than its header")]
    Truncated,
    #[error("NAL unit runs past the end of the packet")]
    TruncatedUnit,
    #[error("video packet holds no NAL unit, or an empty one")]
    EmptyUnit,
    #[error("NAL unit of {0} bytes does not fit a u32 length")]
    UnitTooLong(usize),
}

/// One encoded picture. `units` holds the NAL units, each after its u32 length, as on the wire; `decode` has checked
/// that they parse, so `units()` never fails.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VideoPacket {
    pub keyframe: bool,
    /// 0 for the session's first packet and one more for each after it, wrapping. On QUIC, where pictures may finish
    /// out of order, the client hands them on in this order.
    pub sequence: u32,
    /// The host's clock in microseconds when the picture left the encoder.
    pub sent_at: u64,
    units: Bytes,
}

impl VideoPacket {
    /// A keyframe's parameter sets come before its picture. There is at least one unit, and none is empty.
    pub fn new<U: AsRef<[u8]>>(keyframe: bool, sequence: u32, sent_at: u64, units: &[U]) -> Result<Self, Error> {
        if units.is_empty() || units.iter().any(|unit| unit.as_ref().is_empty()) {
            return Err(Error::EmptyUnit);
        }
        let mut bytes = BytesMut::new();
        for unit in units {
            let unit = unit.as_ref();
            let length = u32::try_from(unit.len()).map_err(|_| Error::UnitTooLong(unit.len()))?;
            bytes.put_u32(length);
            bytes.put_slice(unit);
        }
        Ok(VideoPacket { keyframe, sequence, sent_at, units: bytes.freeze() })
    }

    pub fn encode(&self) -> Vec<u8> {
        let mut bytes = Vec::with_capacity(HEADER_LEN + self.units.len());
        bytes.push(if self.keyframe { KEYFRAME } else { 0 });
        bytes.extend_from_slice(&self.sequence.to_be_bytes());
        bytes.extend_from_slice(&self.sent_at.to_be_bytes());
        bytes.extend_from_slice(&self.units);
        bytes
    }

    /// Flag bits other than the keyframe bit are ignored.
    pub fn decode(mut bytes: Bytes) -> Result<Self, Error> {
        if bytes.len() < HEADER_LEN {
            return Err(Error::Truncated);
        }
        let flags = bytes.get_u8();
        let sequence = bytes.get_u32();
        let sent_at = bytes.get_u64();
        check_units(&bytes)?;
        Ok(VideoPacket { keyframe: flags & KEYFRAME != 0, sequence, sent_at, units: bytes })
    }

    /// The NAL units without their lengths.
    pub fn units(&self) -> Units<'_> {
        Units { rest: &self.units }
    }
}

/// Whether an encoded packet is a keyframe, and its sequence, without decoding the rest; the QUIC carrier orders
/// pictures by them. `None` for a payload shorter than a packet's header.
pub fn keyframe_and_sequence(payload: &[u8]) -> Option<(bool, u32)> {
    if payload.len() < HEADER_LEN {
        return None;
    }
    Some((payload[0] & KEYFRAME != 0, u32::from_be_bytes([payload[1], payload[2], payload[3], payload[4]])))
}

fn check_units(mut bytes: &[u8]) -> Result<(), Error> {
    if bytes.is_empty() {
        return Err(Error::EmptyUnit);
    }
    while !bytes.is_empty() {
        if bytes.len() < 4 {
            return Err(Error::TruncatedUnit);
        }
        let length = bytes.get_u32() as usize;
        if length == 0 {
            return Err(Error::EmptyUnit);
        }
        if bytes.len() < length {
            return Err(Error::TruncatedUnit);
        }
        bytes.advance(length);
    }
    Ok(())
}

pub struct Units<'a> {
    rest: &'a [u8],
}

impl<'a> Iterator for Units<'a> {
    type Item = &'a [u8];

    fn next(&mut self) -> Option<&'a [u8]> {
        if self.rest.len() < 4 {
            return None;
        }
        let length = u32::from_be_bytes([self.rest[0], self.rest[1], self.rest[2], self.rest[3]]) as usize;
        let unit = self.rest.get(4..4 + length)?;
        self.rest = &self.rest[4 + length..];
        Some(unit)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn layout() {
        let packet = VideoPacket::new(true, 0x0A0B_0C0D, 0x0102_0304_0506_0708, &[&b"vps"[..], b"pic"]).unwrap();
        let bytes = packet.encode();
        let expected =
            [&[0x01, 0x0A, 0x0B, 0x0C, 0x0D, 1, 2, 3, 4, 5, 6, 7, 8][..], &[0, 0, 0, 3], b"vps", &[0, 0, 0, 3], b"pic"].concat();
        assert_eq!(bytes, expected);
        assert_eq!(keyframe_and_sequence(&bytes), Some((true, 0x0A0B_0C0D)));
        assert_eq!(keyframe_and_sequence(&bytes[..12]), None);
        let decoded = VideoPacket::decode(Bytes::from(bytes)).unwrap();
        assert_eq!(decoded, packet);
        assert_eq!(decoded.units().collect::<Vec<_>>(), vec![&b"vps"[..], b"pic"]);
    }

    #[test]
    fn rejects_missing_and_empty_units() {
        assert_eq!(VideoPacket::new::<&[u8]>(false, 0, 0, &[]), Err(Error::EmptyUnit));
        assert_eq!(VideoPacket::new(false, 0, 0, &[&b"pic"[..], b""]), Err(Error::EmptyUnit));
        assert_eq!(VideoPacket::decode(Bytes::from(vec![0; HEADER_LEN])), Err(Error::EmptyUnit));
        let empty_unit = [&[0x00; HEADER_LEN][..], &[0, 0, 0, 0]].concat();
        assert_eq!(VideoPacket::decode(Bytes::from(empty_unit)), Err(Error::EmptyUnit));
    }

    #[test]
    fn ignores_other_flag_bits() {
        let bytes = [&[0xFE, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1][..], &[0, 0, 0, 1, 9]].concat();
        let decoded = VideoPacket::decode(Bytes::from(bytes)).unwrap();
        assert!(!decoded.keyframe);
    }

    #[test]
    fn rejects_truncation() {
        assert_eq!(VideoPacket::decode(Bytes::from_static(&[1, 0, 0])), Err(Error::Truncated));
        let short_unit = [&[0x01, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0][..], &[0, 0, 0, 5, 1, 2]].concat();
        assert_eq!(VideoPacket::decode(Bytes::from(short_unit)), Err(Error::TruncatedUnit));
        let short_length = [&[0x01, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0][..], &[0, 0]].concat();
        assert_eq!(VideoPacket::decode(Bytes::from(short_length)), Err(Error::TruncatedUnit));
    }
}
