import Foundation

extension ControlRequest {
  /// Decodes a client's control message, refusing a message or field `Host/Protocol/v1.md` doesn't have.
  public static func decode(_ payload: Data) throws(WireError) -> ControlRequest {
    guard let request = try? CBORDecoder().decode(ControlRequest.self, from: payload) else { throw .malformed(.control) }
    return request
  }
}

extension ControlResponse {
  /// Decodes a host's control message, refusing a message or field `Host/Protocol/v1.md` doesn't have.
  public static func decode(_ payload: Data) throws(WireError) -> ControlResponse {
    guard let response = try? CBORDecoder().decode(ControlResponse.self, from: payload) else { throw .malformed(.control) }
    return response
  }
}
