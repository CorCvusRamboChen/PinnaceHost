import Foundation

/// Keeps phones that aren't let in from wearing down this Mac's login password. Only a password from a phone that
/// typed the code the Mac shows, or that is on its iCloud account, reaches the system's check, and at most
/// `maxWrongPasswords` wrong ones, from all phones together, in each `passwordWindow`. Typed codes are limited apart
/// from this, by `Pairing.CodeSchedule`.
///
/// Each wrong password also counts against the phone and the address it came from, which then wait before they may
/// give another.
struct PairingLimiter {
  /// A password is being checked; others are turned away until it is.
  var isChecking = false
  /// Wrong passwords since the last right one, by phone key and by address, with when the last one was.
  private var strikes: [String: (count: Int, last: ContinuousClock.Instant)] = [:]
  /// When the wrong passwords of the last `passwordWindow` were given.
  private var wrongPasswords: [ContinuousClock.Instant] = []

  static let maxWrongPasswords = 3
  static let passwordWindow = Duration.seconds(15 * 60)

  /// Whether a phone with `key` at `source` may give a password now.
  func mayAsk(key: String, source: String, now: ContinuousClock.Instant = .now) -> Bool {
    mayCheckPassword(now: now) && waitLeft(key: key, source: source, now: now) == .zero
  }

  /// How long a phone with `key` at `source` still has to wait before it may give a password.
  func waitLeft(key: String, source: String, now: ContinuousClock.Instant = .now) -> Duration {
    ["key:" + key, "source:" + source].compactMap { strikes[$0] }
      .map { Self.wait($0.count) - (now - $0.last) }
      .max().map { max($0, .zero) } ?? .zero
  }

  /// Whether a password may go to the system's check now.
  func mayCheckPassword(now: ContinuousClock.Instant = .now) -> Bool {
    wrongPasswords.filter { now - $0 < Self.passwordWindow }.count < Self.maxWrongPasswords
  }

  mutating func failed(key: String, source: String, now: ContinuousClock.Instant = .now) {
    for id in ["key:" + key, "source:" + source] {
      strikes[id] = ((strikes[id]?.count ?? 0) + 1, now)
    }
    wrongPasswords.removeAll { now - $0 >= Self.passwordWindow }
    wrongPasswords.append(now)
  }

  mutating func succeeded(key: String, source: String) {
    for id in ["key:" + key, "source:" + source] { strikes[id] = nil }
  }

  /// How long an approved phone with `key` still has to wait before it may try to unlock the screen. A phone the Mac
  /// let in gave the password once, so a slip or two costs it nothing: the wait starts with the third wrong one in a
  /// row, and grows as a new phone's does. Without it, whoever holds such a phone could try passwords as fast as the
  /// Mac checks them.
  func unlockWaitLeft(key: String, now: ContinuousClock.Instant = .now) -> Duration {
    guard let strike = strikes["unlock:" + key], strike.count >= Self.freeUnlockSlips else { return .zero }
    return max(Self.wait(strike.count - Self.freeUnlockSlips + 1) - (now - strike.last), .zero)
  }

  mutating func unlockFailed(key: String, now: ContinuousClock.Instant = .now) {
    strikes["unlock:" + key] = ((strikes["unlock:" + key]?.count ?? 0) + 1, now)
  }

  mutating func unlockSucceeded(key: String) {
    strikes["unlock:" + key] = nil
  }

  static let freeUnlockSlips = 3

  /// For one phone or address: 10 seconds after the first strike, doubling each time up to an hour.
  private static func wait(_ count: Int) -> Duration {
    .seconds(min(10 << min(count - 1, 9), 3600))
  }
}
