import CryptoKit
import Foundation
import Security

/// Pairing lets a phone and a Mac that don't know each other's keys yet make sure they are talking to each other, and
/// not to a device between them or posing as the Mac, before the phone gives the Mac's login password. It works only
/// while the person at the Mac has opened the pairing window, and either way it needs someone who can see the Mac's
/// screen, so being on the same network, or knowing the Mac's address, is never enough.
///
/// **Scanning**, the usual way. The Mac shows a QR code with its key and a random secret for this window
/// (`Invitation`). The phone scans it, checks that the Mac it is connected to presented that key, and answers with
/// `ControlRequest.pairScanned(proof:deviceName:password:)`: `scanProof(secret:hostKey:clientKey:)` proves to the Mac
/// that it saw the code, and the password goes only to the key the code named.
///
/// **Typing a code**, when the phone can't scan: no camera permission, or the person taps 无法扫描. The phone sends
/// `ControlRequest.requestCode(deviceName:)` and the Mac shows a six-digit code that changes every 30 seconds
/// (`CodeSchedule`), which the person types on the phone. The code itself never crosses the network: the two ends
/// prove to each other that they hold the same one, a bit at a time, as Bluetooth's passkey entry does
/// (`PinnacePasskey`), so a device in between has to guess every bit, one chance in a million, and is found out at the
/// first wrong guess. Each code is checked once: after any attempt the Mac shows a new one.
public enum PinnacePairing {
  /// A fresh random value, 32 bytes unless said otherwise.
  public static func random(count: Int = 32) -> Data {
    var bytes = [UInt8](repeating: 0, count: count)
    let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    precondition(status == errSecSuccess, "No random bytes for pairing")
    return Data(bytes)
  }

  /// What the Mac's QR code carries: its key, so the phone can tell it from a device posing as it, and the window's
  /// secret, so the Mac can tell a phone that saw its screen from one that only reached it over the network. Written as
  /// `pinnace-pair:1:<key>:<secret, base64url>`.
  public struct Invitation: Hashable, Sendable {
    public var hostKey: String
    public var secret: Data

    public static let scheme = "pinnace-pair"

    public init(hostKey: String, secret: Data) {
      self.hostKey = hostKey
      self.secret = secret
    }

    /// Reads a scanned code; nil for anything that isn't a Pinnace invitation.
    public init?(scanned text: String) {
      let parts = text.split(separator: ":", omittingEmptySubsequences: false)
      guard parts.count == 4, parts[0] == Self.scheme, parts[1] == "1",
            parts[2].count == 64, parts[2].allSatisfy(\.isHexDigit),
            let secret = Self.base64URLDecoded(String(parts[3])), secret.count == 32
      else { return nil }
      hostKey = parts[2].lowercased()
      self.secret = secret
    }

    public var text: String {
      "\(Self.scheme):1:\(hostKey):\(Self.base64URLEncoded(secret))"
    }

    private static func base64URLEncoded(_ data: Data) -> String {
      data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    }

    private static func base64URLDecoded(_ text: String) -> Data? {
      var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
      base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
      return Data(base64Encoded: base64)
    }
  }

  /// What a phone that scanned `secret` sends, tied to both keys as it sees them, so it can't be replayed from another
  /// connection, nor used by a device in between, which sees other keys.
  public static func scanProof(secret: Data, hostKey: String, clientKey: String) -> Data {
    Data(HMAC<SHA256>.authenticationCode(
      for: scanInput(hostKey: hostKey, clientKey: clientKey), using: SymmetricKey(data: secret)
    ))
  }

  /// Checks `proof` in constant time.
  public static func isValidScanProof(_ proof: Data, secret: Data, hostKey: String, clientKey: String) -> Bool {
    HMAC<SHA256>.isValidAuthenticationCode(
      proof, authenticating: scanInput(hostKey: hostKey, clientKey: clientKey), using: SymmetricKey(data: secret)
    )
  }

  private static func scanInput(hostKey: String, clientKey: String) -> Data {
    framed("pinnace-scan-v1", [Data(hostKey.utf8), Data(clientKey.utf8)])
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
  /// `interval`, like an authenticator app's; an attempt that starts within `grace` of the change is checked against
  /// the code before, which the person was most likely typing. Attempts start at most once every `minimumGap`, one at
  /// a time, and after `maxFailures` failed ones the window should close. Every attempt uses its code up, passed,
  /// wrong or abandoned: the Mac moves to a new one at once, so no code is ever checked twice.
  public struct CodeSchedule: Sendable {
    public static let interval: TimeInterval = 30
    public static let grace: TimeInterval = 3
    public static let minimumGap: TimeInterval = 1
    public static let maxFailures = 5
    /// How long an attempt may take; one still running by then counts as failed when the next one asks.
    public static let attemptTimeout: TimeInterval = 15

    public enum Start: Equatable, Sendable {
      /// Check the phone against `code`.
      case check(code: String)
      /// Another attempt is running, or the last one began less than `minimumGap` ago. Nothing was used up.
      case tooSoon
      /// `maxFailures` attempts failed: the window should close.
      case exhausted
    }

    private let secret: Data
    /// Which code shows now.
    public private(set) var index: UInt64 = 0
    /// When it began to show.
    public private(set) var shownAt: Date
    /// The code shown before, while an attempt may still be checked against it: only after it changed with time,
    /// never after it was used up.
    private var previousIndex: UInt64?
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
      return (PinnacePairing.code(secret: secret, index: state.index), state.shownAt.addingTimeInterval(Self.interval))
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
      let graced = previousIndex.flatMap { now.timeIntervalSince(shownAt) < Self.grace ? $0 : nil }
      running = (owner, now)
      return .check(code: PinnacePairing.code(secret: secret, index: graced ?? index))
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
      previousIndex = nil
      shownAt = now
    }

    private mutating func advance(to now: Date) {
      (index, shownAt, previousIndex) = advanced(to: now)
    }

    private func advanced(to now: Date) -> (index: UInt64, shownAt: Date, previous: UInt64?) {
      let elapsed = now.timeIntervalSince(shownAt)
      guard elapsed >= Self.interval else { return (index, shownAt, previousIndex) }
      let steps = UInt64((elapsed / Self.interval).rounded(.down))
      // Only the code that showed until the last change is graced.
      return (index + steps, shownAt.addingTimeInterval(Double(steps) * Self.interval), index + steps - 1)
    }
  }
}

/// Proves that both ends hold the same six-digit code without sending it, as Bluetooth LE Secure Connections passkey
/// entry does, with SHA-256 commitments over both TLS keys in place of its AES-CMAC over both public keys.
///
/// For each of the code's 20 bits, lowest first: the phone commits to its bit (`ControlRequest.passkeyCommit`), the Mac
/// commits to its own (`ControlResponse.passkeyCommit`), the phone reveals its random value and the Mac checks the
/// phone's commitment against its own bit, then the Mac reveals and the phone checks. Neither end reveals before the
/// other has committed, so a device in between, which can't know a bit before an end reveals it, has to guess it,
/// and is found out the first time it guesses wrong.
///
/// One code must never be checked twice, or a device in between could learn a few more of its bits each time: the Mac
/// uses each code up after one attempt (see `PinnacePairing.CodeSchedule`), and a phone that caught the other end out
/// won't use that code again.
public enum PinnacePasskey {
  public static let rounds = 20

  public enum Role: UInt8, Sendable {
    case phone = 1
    case host = 2
  }

  /// Bit `round` of `code`, lowest first; nil for anything but six digits.
  public static func bit(_ round: Int, of code: String) -> UInt8? {
    guard code.utf8.count == 6, code.utf8.allSatisfy({ (0x30...0x39).contains($0) }), let value = UInt32(code),
          (0..<rounds).contains(round)
    else { return nil }
    return UInt8((value >> UInt32(round)) & 1)
  }

  /// One end's commitment to its bit for `round`, with `ownKey` and `peerKey` as that end sees them.
  public static func commitment(
    role: Role, ownKey: String, peerKey: String, round: Int, nonce: Data, bit: UInt8
  ) -> Data {
    let input = PinnacePairing.framed(
      "pinnace-passkey-v1",
      [Data([role.rawValue]), Data(ownKey.utf8), Data(peerKey.utf8), Data([UInt8(round), bit]), nonce]
    )
    return Data(SHA256.hash(data: input))
  }

  /// Whether the other end's `nonce` opens its `commitment` to `bit`. `ownKey` and `peerKey` are as this end sees them,
  /// and `role` is the other end's.
  public static func opens(
    _ commitment: Data, by role: Role, ownKey: String, peerKey: String, round: Int, nonce: Data, bit: UInt8
  ) -> Bool {
    // The committer's own key is this end's peer.
    let expected = Self.commitment(role: role, ownKey: peerKey, peerKey: ownKey, round: round, nonce: nonce, bit: bit)
    return expected.count == commitment.count && zip(expected, commitment).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
  }
}
