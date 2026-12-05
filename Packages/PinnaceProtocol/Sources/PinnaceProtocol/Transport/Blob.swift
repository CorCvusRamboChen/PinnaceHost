import Foundation
import PinnaceCore

extension Blob {
  /// The payload a blob frame carries, `[kind: u8][key: u16 length, UTF-8][data]` (`Host/Protocol/v1.md`, section 8).
  public func encode() -> Data { encodeBlob(blob: self) }

  /// Reads a blob frame, failing on an unknown kind, a key that isn't UTF-8, or one of another form than its kind's.
  public init(_ payload: Data) throws(WireError) {
    guard let blob = decodeBlob(payload: payload) else { throw .malformed(.blob) }
    self = blob
  }
}
