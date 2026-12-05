import Foundation
// The messages, the models they carry, and their encoding are the Rust core's (Host/Core/ffi/src/codec), the one
// implementation every app shares. Whoever imports this package sees them as its own.
@_exported import PinnaceCore

extension ControlRequest {
  /// The CBOR a control frame carries. The core frames it, deflating it when big.
  public func encoded() throws -> Data { try encodeRequest(request: self) }

  /// Decodes a client's control message, refusing a message or field `Host/Protocol/v1.md` doesn't have.
  public static func decode(_ payload: Data) throws(WireError) -> ControlRequest {
    guard let request = decodeRequest(payload: payload) else { throw .malformed(.control) }
    return request
  }
}

extension ControlResponse {
  /// The CBOR a control frame carries. The core frames it, deflating it when big.
  public func encoded() throws -> Data { try encodeResponse(response: self) }

  /// Decodes a host's control message, refusing a message or field `Host/Protocol/v1.md` doesn't have.
  public static func decode(_ payload: Data) throws(WireError) -> ControlResponse {
    guard let response = decodeResponse(payload: payload) else { throw .malformed(.control) }
    return response
  }
}
