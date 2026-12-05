//! The wire format of the apps' messages, from `Host/Protocol/v1.md`: CBOR control messages, binary input events,
//! attachments, video packets and receiver reports, and the pairing code's arithmetic. The core frames payloads and
//! carries them; this reads and writes what is inside, the same way for every app, which calls it through UniFFI.
//! A decoder answers `None` for a payload that isn't exactly what the spec allows, which is a protocol error.

pub mod cbor;
pub mod messages;
pub mod pairing;
pub mod payloads;

pub use messages::*;
pub use pairing::*;
pub use payloads::*;

/// A message a sender built that the profile can't hold. The derives make none, so this would be a bug.
#[derive(Debug, thiserror::Error, uniffi::Error)]
#[uniffi(flat_error)]
pub enum CodecError {
    #[error("unencodable: {0}")]
    Unencodable(String),
}

impl From<cbor::Error> for CodecError {
    fn from(error: cbor::Error) -> Self {
        CodecError::Unencodable(error.to_string())
    }
}

/// The CBOR of a control frame from the client. The core frames it, deflating it when big.
#[uniffi::export]
pub fn encode_request(request: ControlRequest) -> Result<Vec<u8>, CodecError> {
    Ok(cbor::to_vec(&request)?)
}

/// A client's control message, or `None` for one the spec doesn't have, or with a field it doesn't.
#[uniffi::export]
pub fn decode_request(payload: Vec<u8>) -> Option<ControlRequest> {
    cbor::from_slice(&payload).ok()
}

#[uniffi::export]
pub fn encode_response(response: ControlResponse) -> Result<Vec<u8>, CodecError> {
    Ok(cbor::to_vec(&response)?)
}

#[uniffi::export]
pub fn decode_response(payload: Vec<u8>) -> Option<ControlResponse> {
    cbor::from_slice(&payload).ok()
}

#[uniffi::export]
pub fn encode_input(event: InputEvent) -> Vec<u8> {
    event.encode()
}

#[uniffi::export]
pub fn decode_input(payload: Vec<u8>) -> Option<InputEvent> {
    InputEvent::decode(&payload)
}

#[uniffi::export]
pub fn encode_blob(blob: Blob) -> Vec<u8> {
    blob.encode()
}

#[uniffi::export]
pub fn decode_blob(payload: Vec<u8>) -> Option<Blob> {
    Blob::decode(&payload)
}

#[uniffi::export]
pub fn encode_video_packet(packet: VideoPacket) -> Vec<u8> {
    packet.encode()
}

#[uniffi::export]
pub fn decode_video_packet(payload: Vec<u8>) -> Option<VideoPacket> {
    VideoPacket::decode(&payload)
}

#[uniffi::export]
pub fn encode_receiver_report(report: ReceiverReport) -> Vec<u8> {
    report.encode()
}

#[uniffi::export]
pub fn decode_receiver_report(payload: Vec<u8>) -> Option<ReceiverReport> {
    ReceiverReport::decode(&payload)
}
