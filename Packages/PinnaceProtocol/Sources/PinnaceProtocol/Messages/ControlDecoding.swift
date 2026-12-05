import Foundation

extension ControlRequest {
  /// The CBOR a control frame carries. The core frames it, deflating it when big.
  public func encoded() throws -> Data { try CBOREncoder().encode(self) }

  /// Decodes a client's control message, refusing a message or field `Host/Protocol/v1.md` doesn't have.
  public static func decode(_ payload: Data) throws(WireError) -> ControlRequest {
    guard let request = try? CBORDecoder().decode(ControlRequest.self, from: payload) else { throw .malformed(.control) }
    return request
  }
}

extension ControlResponse {
  /// The CBOR a control frame carries. The core frames it, deflating it when big.
  public func encoded() throws -> Data { try CBOREncoder().encode(self) }

  /// Decodes a host's control message, refusing a message or field `Host/Protocol/v1.md` doesn't have.
  public static func decode(_ payload: Data) throws(WireError) -> ControlResponse {
    guard let response = try? CBORDecoder().decode(ControlResponse.self, from: payload) else { throw .malformed(.control) }
    return response
  }
}
