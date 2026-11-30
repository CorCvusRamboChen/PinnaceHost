//! Section 8: attachments, host to client.

use bytes::{Buf, Bytes};

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum Error {
    #[error("unknown blob kind {0:#04x}")]
    UnknownKind(u8),
    #[error("truncated blob")]
    Truncated,
    #[error("blob key is not UTF-8")]
    KeyNotUtf8,
    #[error("blob key of {0} bytes is longer than 65535")]
    KeyTooLong(usize),
    #[error("blob key is not what a {0:?} blob takes")]
    BadKey(BlobKind),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum BlobKind {
    /// Key: the app's path. Data: PNG.
    AppIcon = 0x01,
    /// Key: the window's ID in decimal. Data: JPEG.
    WindowThumbnail = 0x02,
    /// Key: empty. Data: JPEG of the host's screen, empty when it can't be captured.
    Preview = 0x03,
    /// Key: the tab's title. Data: JPEG.
    TouchBarPreview = 0x04,
}

impl TryFrom<u8> for BlobKind {
    type Error = Error;

    fn try_from(value: u8) -> Result<Self, Error> {
        match value {
            0x01 => Ok(BlobKind::AppIcon),
            0x02 => Ok(BlobKind::WindowThumbnail),
            0x03 => Ok(BlobKind::Preview),
            0x04 => Ok(BlobKind::TouchBarPreview),
            other => Err(Error::UnknownKind(other)),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Blob {
    pub kind: BlobKind,
    pub key: String,
    pub data: Bytes,
}

impl Blob {
    pub fn encode(&self) -> Result<Vec<u8>, Error> {
        let key_len = u16::try_from(self.key.len()).map_err(|_| Error::KeyTooLong(self.key.len()))?;
        let mut bytes = Vec::with_capacity(3 + self.key.len() + self.data.len());
        bytes.push(self.kind as u8);
        bytes.extend_from_slice(&key_len.to_be_bytes());
        bytes.extend_from_slice(self.key.as_bytes());
        bytes.extend_from_slice(&self.data);
        Ok(bytes)
    }

    pub fn decode(mut bytes: Bytes) -> Result<Self, Error> {
        if bytes.len() < 3 {
            return Err(Error::Truncated);
        }
        let kind = BlobKind::try_from(bytes.get_u8())?;
        let key_len = usize::from(bytes.get_u16());
        if bytes.len() < key_len {
            return Err(Error::Truncated);
        }
        let key = String::from_utf8(bytes.split_to(key_len).to_vec()).map_err(|_| Error::KeyNotUtf8)?;
        let fits = match kind {
            // One form only: "+5" and "007" parse too.
            BlobKind::WindowThumbnail => key.parse::<u32>().is_ok_and(|id| id.to_string() == key),
            BlobKind::Preview => key.is_empty(),
            BlobKind::AppIcon | BlobKind::TouchBarPreview => true,
        };
        if !fits {
            return Err(Error::BadKey(kind));
        }
        Ok(Blob { kind, key, data: bytes })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn layout() {
        let blob = Blob { kind: BlobKind::AppIcon, key: "/A.app".into(), data: Bytes::from_static(&[0x89, 0x50]) };
        let bytes = blob.encode().unwrap();
        assert_eq!(bytes, [&[0x01, 0x00, 0x06][..], b"/A.app", &[0x89, 0x50]].concat());
        assert_eq!(Blob::decode(Bytes::from(bytes)).unwrap(), blob);
    }

    #[test]
    fn every_kind_round_trips() {
        let blobs = [
            Blob { kind: BlobKind::AppIcon, key: "/System/Applications/备忘录.app".into(), data: Bytes::from_static(b"png") },
            Blob { kind: BlobKind::WindowThumbnail, key: "4242".into(), data: Bytes::from_static(b"jpeg") },
            Blob { kind: BlobKind::Preview, key: String::new(), data: Bytes::new() },
            Blob { kind: BlobKind::TouchBarPreview, key: "Tab".into(), data: Bytes::from_static(b"jpeg") },
        ];
        for blob in blobs {
            assert_eq!(Blob::decode(Bytes::from(blob.encode().unwrap())).unwrap(), blob);
        }
    }

    #[test]
    fn rejects_bad_payloads() {
        assert_eq!(Blob::decode(Bytes::from_static(&[0x01, 0x00])), Err(Error::Truncated));
        assert_eq!(Blob::decode(Bytes::from_static(&[0x01, 0x00, 0x05, b'a'])), Err(Error::Truncated));
        assert_eq!(Blob::decode(Bytes::from_static(&[0x05, 0x00, 0x00])), Err(Error::UnknownKind(5)));
        assert_eq!(Blob::decode(Bytes::from_static(&[0x02, 0x00, 0x01, 0xFF])), Err(Error::KeyNotUtf8));
        let bad_key = |kind, key: &[u8]| Blob::decode(Bytes::from([&[kind, 0, key.len() as u8][..], key].concat()));
        assert_eq!(bad_key(0x02, b"007"), Err(Error::BadKey(BlobKind::WindowThumbnail)));
        assert_eq!(bad_key(0x02, b"+5"), Err(Error::BadKey(BlobKind::WindowThumbnail)));
        assert_eq!(bad_key(0x03, b"a"), Err(Error::BadKey(BlobKind::Preview)));
        let long = Blob { kind: BlobKind::AppIcon, key: "a".repeat(65536), data: Bytes::new() };
        assert_eq!(long.encode(), Err(Error::KeyTooLong(65536)));
    }
}
