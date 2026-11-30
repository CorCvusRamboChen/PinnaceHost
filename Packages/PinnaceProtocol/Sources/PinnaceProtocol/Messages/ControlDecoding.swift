import Foundation

extension ControlRequest {
  /// Decodes a client's control message, refusing a message or field `Host/Protocol/v1.md` doesn't have.
  public static func decode(_ payload: Data) throws(WireError) -> ControlRequest {
    try decodeControl(ControlRequest.self, from: payload)
  }
}

extension ControlResponse {
  /// Decodes a host's control message, refusing a message or field `Host/Protocol/v1.md` doesn't have.
  public static func decode(_ payload: Data) throws(WireError) -> ControlResponse {
    try decodeControl(ControlResponse.self, from: payload)
  }
}

/// The synthesized decoders skip keys they don't read. So the message is encoded again, and every key that came in
/// must come back out: a key without a field behind it is missing from the encoding. An optional field sent as `null`
/// is refused too, since the encoding leaves an absent field out.
private func decodeControl<T: Codable>(_ type: T.Type, from payload: Data) throws(WireError) -> T {
  guard let value = try? JSONDecoder().decode(type, from: payload) else { throw .malformed(.control) }
  let encoder = JSONEncoder()
  encoder.outputFormatting = .sortedKeys
  guard
    let encoded = try? encoder.encode(value),
    let written = try? JSONSerialization.jsonObject(with: encoded),
    let received = try? JSONSerialization.jsonObject(with: payload),
    keysWereWritten(received, in: written)
  else { throw .malformed(.control) }
  return value
}

/// Whether every key in `received` is also in `written`, at every depth. Arrays are compared element by element; the
/// decoders read every element, so the two arrays have the same length.
private func keysWereWritten(_ received: Any, in written: Any) -> Bool {
  if let object = received as? [String: Any] {
    guard let writtenObject = written as? [String: Any] else { return false }
    return object.allSatisfy { key, value in writtenObject[key].map { keysWereWritten(value, in: $0) } ?? false }
  }
  if let array = received as? [Any] {
    guard let writtenArray = written as? [Any], writtenArray.count == array.count else { return false }
    return zip(array, writtenArray).allSatisfy { keysWereWritten($0, in: $1) }
  }
  return true
}
