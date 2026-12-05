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
