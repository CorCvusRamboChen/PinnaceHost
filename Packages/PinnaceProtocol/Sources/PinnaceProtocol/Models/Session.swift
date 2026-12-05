import Foundation
import PinnaceCore

// What a session is made of (`HostInfo`, `SessionOptions`, `StreamQuality`, `ReceiverReport` and the rest) is the
// Rust core's.

extension HostPlatform {
  /// How a phone shows a host on this platform.
  public var deviceKind: DeviceKind {
    self == .macos ? .mac : .pc
  }
}

extension ReceiverReport {
  /// Reads a report's payload, failing unless it is exactly the 24 bytes.
  public init(_ payload: Data) throws(WireError) {
    guard let report = decodeReceiverReport(payload: payload) else { throw .malformed(.report) }
    self = report
  }

  /// The 24 bytes of `Host/Protocol/v1.md`, section 5.3, each count clamped to its field.
  public func encode() -> Data { encodeReceiverReport(report: self) }
}
