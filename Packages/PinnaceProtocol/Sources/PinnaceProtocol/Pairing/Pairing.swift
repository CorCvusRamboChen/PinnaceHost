import CryptoKit
import Foundation
import Security

/// Pairing lets a phone and a Mac that don't know each other's keys yet make sure they are talking to each other, and
/// not to a device between them or posing as the Mac, before the phone gives the Mac's login password. It works only
/// while the person at the Mac has opened the pairing window, and either way it needs someone who can see the Mac's
/// screen, so being on the same network, or knowing the Mac's address, is never enough.
///
/// The Mac shows a six-digit code that changes every 30 seconds (`CodeSchedule`), which the person types on the phone
/// after it sends `ControlRequest.requestCode(deviceName:)`. The code itself never crosses the network: the two ends
/// prove to each other that they hold the same one, a bit at a time, as Bluetooth's passkey entry does
/// (`Passkey`), so a device in between has to guess every bit, one chance in a million, and is found out at the
/// first wrong guess. Each code is checked once: after any attempt the Mac shows a new one. Once the code passed, the
/// Mac asks for the password with `ControlResponse.passwordRequired`, and the phone gives it with
/// `ControlRequest.authenticate`.
public enum Pairing {
  /// A fresh random value, 32 bytes unless said otherwise.
  public static func random(count: Int = 32) -> Data {
    var bytes = [UInt8](repeating: 0, count: count)
    let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    precondition(status == errSecSuccess, "No random bytes for pairing")
    return Data(bytes)
  }

  /// The code a window shows `index`-th, as six digits such as `042917`; see `CodeSchedule`.
  public static func code(secret: Data, index: UInt64) -> String {
    var counter = Data()
    withUnsafeBytes(of: index.bigEndian) { counter.append(contentsOf: $0) }
    let mac = Array(HMAC<SHA256>.authenticationCode(
      for: framed("pinnace-code-v1", [counter]), using: SymmetricKey(data: secret)
    ))
    let value = mac.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) } % 1_000_000
    return String(format: "%06llu", value)
  }

  /// The most UTF-8 bytes of a `deviceName`: about fifteen Chinese characters, or a long English name.
  public static let maxDeviceNameBytes = 48

  /// `name` as a `deviceName` goes over the wire: without control characters, and shortened to
  /// `maxDeviceNameBytes`. A host shows the name before it knows anything of the phone, and refuses any other.
  public static func deviceName(_ name: String) -> String {
    var fitted = String(String.UnicodeScalarView(name.unicodeScalars.filter { $0.properties.generalCategory != .control }))
    while fitted.utf8.count > maxDeviceNameBytes { fitted.removeLast() }
    return fitted
  }

  /// `042917` as `042 917`, for showing.
  public static func formatted(_ code: String) -> String {
    guard code.count == 6 else { return code }
    return "\(code.prefix(3)) \(code.suffix(3))"
  }

  /// `tag`, then each part after its length, so no two different sets of parts read the same.
  static func framed(_ tag: String, _ parts: [Data]) -> Data {
    var input = Data(tag.utf8)
    for part in parts {
      withUnsafeBytes(of: UInt32(part.count).bigEndian) { input.append(contentsOf: $0) }
      input.append(part)
    }
    return input
  }

  /// Which code the Mac shows when, and which attempts may check one, for one pairing window. A code shows for
  /// `interval`, like an authenticator app's, and an attempt is checked against the code showing when it starts.
  /// Attempts start at most once every `minimumGap`, one at a time, and after `maxFailures` failed ones no code may be
  /// tried in this window. Every attempt uses its code up, passed, wrong or abandoned: the Mac moves to a new one at
  /// once, so no code is ever checked twice.
  public struct CodeSchedule: Sendable {
    public static let interval: TimeInterval = 30
    public static let minimumGap: TimeInterval = 1
    public static let maxFailures = 5
    /// How long an attempt may take; one still running by then counts as failed when the next one asks.
    public static let attemptTimeout: TimeInterval = 15

    public enum Start: Equatable, Sendable {
      /// Check the phone against `code`.
      case check(code: String)
      /// Another attempt is running, or the last one began less than `minimumGap` ago. Nothing was used up.
      case tooSoon
      /// `maxFailures` attempts failed: no more codes in this window.
      case exhausted
    }

    private let secret: Data
    /// Which code shows now.
    public private(set) var index: UInt64 = 0
    /// When it began to show.
    public private(set) var shownAt: Date
    private var lastStart: Date?
    private var running: (owner: String, startedAt: Date)?
    public private(set) var failures = 0

    public init(secret: Data, now: Date = .now) {
      self.secret = secret
      shownAt = now
    }

    /// The code showing at `now`, and until when.
    public func current(at now: Date = .now) -> (code: String, until: Date) {
      let state = advanced(to: now)
      return (Pairing.code(secret: secret, index: state.index), state.shownAt.addingTimeInterval(Self.interval))
    }

    /// Starts `owner`'s attempt, one connection's, and says which code to check it against.
    public mutating func begin(owner: String, at now: Date = .now) -> Start {
      advance(to: now)
      if let running, now.timeIntervalSince(running.startedAt) >= Self.attemptTimeout {
        fail(owner: running.owner, at: now)
      }
      guard failures < Self.maxFailures else { return .exhausted }
      if running != nil { return .tooSoon }
      if let lastStart, now.timeIntervalSince(lastStart) < Self.minimumGap { return .tooSoon }
      lastStart = now
      running = (owner, now)
      return .check(code: Pairing.code(secret: secret, index: index))
    }

    /// Ends `owner`'s attempt as failed, wrong or abandoned, and moves to a new code. Returns whether no more attempts
    /// are allowed.
    @discardableResult
    public mutating func fail(owner: String, at now: Date = .now) -> Bool {
      guard running?.owner == owner else { return failures >= Self.maxFailures }
      running = nil
      failures += 1
      useUp(at: now)
      return failures >= Self.maxFailures
    }

    /// Ends `owner`'s attempt as passed. Its code is used up too.
    public mutating func succeed(owner: String, at now: Date = .now) {
      guard running?.owner == owner else { return }
      running = nil
      useUp(at: now)
    }

    public func isRunning(owner: String) -> Bool { running?.owner == owner }

    private mutating func useUp(at now: Date) {
      advance(to: now)
      index += 1
      shownAt = now
    }

    private mutating func advance(to now: Date) {
      (index, shownAt) = advanced(to: now)
    }

    private func advanced(to now: Date) -> (index: UInt64, shownAt: Date) {
      let elapsed = now.timeIntervalSince(shownAt)
      guard elapsed >= Self.interval else { return (index, shownAt) }
      let steps = UInt64((elapsed / Self.interval).rounded(.down))
      return (index + steps, shownAt.addingTimeInterval(Double(steps) * Self.interval))
    }
  }
}
