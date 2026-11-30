import Foundation

/// A payload that doesn't parse as its channel's message: a protocol error, so the reader closes.
public enum WireError: Error, Equatable, Sendable {
  case malformed(RelayChannel)
}

extension Data {
  mutating func appendBigEndian(_ value: some FixedWidthInteger) {
    Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
  }
}

/// Reads the big-endian fields of one payload, failing on the first that runs past its end.
struct WireReader {
  private let bytes: [UInt8]
  private let channel: RelayChannel
  private var offset = 0

  init(_ payload: Data, channel: RelayChannel) {
    bytes = [UInt8](payload)
    self.channel = channel
  }

  mutating func unsigned<T: FixedWidthInteger>(_ type: T.Type) throws(WireError) -> T {
    try take(MemoryLayout<T>.size).reduce(T.zero) { $0 << 8 | T(truncatingIfNeeded: $1) }
  }

  mutating func float() throws(WireError) -> Double {
    Double(Float(bitPattern: try unsigned(UInt32.self)))
  }

  mutating func utf8(_ count: Int) throws(WireError) -> String {
    guard let string = String(validating: try take(count), as: UTF8.self) else { throw .malformed(channel) }
    return string
  }

  var isAtEnd: Bool { offset == bytes.count }

  mutating func skip(_ count: Int) throws(WireError) {
    _ = try take(count)
  }

  /// Everything not read yet.
  mutating func rest() -> [UInt8] {
    defer { offset = bytes.count }
    return Array(bytes[offset...])
  }

  /// Fails unless every byte was read.
  mutating func finish() throws(WireError) {
    guard isAtEnd else { throw .malformed(channel) }
  }

  private mutating func take(_ count: Int) throws(WireError) -> ArraySlice<UInt8> {
    guard bytes.count - offset >= count else { throw .malformed(channel) }
    defer { offset += count }
    return bytes[offset..<(offset + count)]
  }
}
