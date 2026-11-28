import Foundation
import Observation
import OpenDirectory
import PinnaceProtocol
import Security
import SystemConfiguration

/// Which phones may connect: every device on this Mac's iCloud account, and each phone that paired with this Mac and
/// gave its login password. Any other phone is turned away before anything is asked, unless the person at the Mac
/// opened the pairing window with 连接新设备, and even then it has to show it can see the Mac's screen, by scanning
/// the fleet of boats the Mac shows or typing the code beside it: see `PinnacePairing` and `openPairingWindow()`.
@Observable
final class DeviceTrust {
  struct Approved: Codable, Identifiable {
    var key: String
    var name: String
    var addedAt = Date.now

    var id: String { key }
  }

  /// One opening of the pairing window, as `PairingPanel` shows it.
  struct PairingWindow {
    var end: Date
    /// What the fleet of boats carries.
    let invitation: PinnacePairing.Invitation
    /// The codes to type instead, which change every 30 seconds.
    var codes: PinnacePairing.CodeSchedule
    /// The phone that last asked to type a code instead of scanning; the panel shows the code once one has.
    var typingDevice: String?
  }

  private(set) var approved: [Approved]
  /// Phones that paired in this window whose password is being checked. Listing one doesn't let it connect, so a
  /// second connection from it meanwhile still has to pair.
  private(set) var awaitingPassword: [Approved] = []
  /// The devices on this Mac's iCloud account, this Mac among them.
  private(set) var accountDevices: [DeviceDirectory.Entry] = []
  /// Why the iCloud account's devices can't be read; nil once they have been.
  private(set) var accountFailure: String?
  /// This Mac's own key.
  let identity: DeviceIdentity
  /// Nil in a build without the iCloud entitlement, as anyone's own build of the host is.
  private let directory: DeviceDirectory?
  /// Nil while the window is closed, as it is unless the person at the Mac opens it.
  private(set) var pairingWindow: PairingWindow?
  /// Told when the pairing window opens or closes, so the Mac is advertised on the network only while it is open, and
  /// pairings still going when it closes end.
  @ObservationIgnored var onPairingWindowChange: ((Bool) -> Void)?
  @ObservationIgnored private var windowTimer: Task<Void, Never>?
  @ObservationIgnored private var limiter = PairingLimiter()
  /// When iCloud was last looked at for a key it didn't know.
  @ObservationIgnored private var lastAccountLook: ContinuousClock.Instant?

  init(identity: DeviceIdentity) {
    self.identity = identity
    approved = UserDefaults.standard.data(forKey: Self.defaultsKey)
      .flatMap { try? JSONDecoder().decode([Approved].self, from: $0) } ?? []
    // Read from the signature rather than written here, so the open-source host names no one's container.
    let containers = SecTaskCreateFromSelf(nil).flatMap {
      SecTaskCopyValueForEntitlement($0, "com.apple.developer.icloud-container-identifiers" as CFString, nil)
    } as? [String]
    directory = containers?.first.map(DeviceDirectory.init(containerIdentifier:))
    accountFailure = directory == nil ? "此版本未启用 iCloud" : nil
    Task { await syncAccount() }
  }

  /// Whether the phone with `key` may connect without pairing. An unknown key looks at iCloud again first, for a
  /// phone that joined the account since the last look, at most every half minute, so a run of unknown connections
  /// can't keep CloudKit busy.
  func trusts(_ key: String) async -> Bool {
    if isKnown(key) { return true }
    if let last = lastAccountLook, ContinuousClock.now - last < .seconds(30) { return false }
    lastAccountLook = .now
    await syncAccount()
    return isKnown(key)
  }

  /// How long the pairing window stays open.
  static let pairingWindowLength = Duration.seconds(120)

  var isPairingOpen: Bool {
    pairingWindow.map { $0.end > .now } ?? false
  }

  var pairingWindowEnd: Date? { pairingWindow?.end }

  /// Lets phones this Mac doesn't know pair for the next `pairingWindowLength`, with a new fleet and new codes, and
  /// advertises the Mac on the network meanwhile. It closes by itself, once a phone pairs, or after
  /// `CodeSchedule.maxFailures` wrong codes.
  func openPairingWindow() {
    let now = Date.now
    pairingWindow = PairingWindow(
      end: now + TimeInterval(Self.pairingWindowLength.components.seconds),
      invitation: PinnacePairing.Invitation.random(hostKey: identity.key),
      codes: PinnacePairing.CodeSchedule(secret: PinnacePairing.random(), now: now)
    )
    onPairingWindowChange?(true)
    PairingPanel.show(trust: self)
    windowTimer?.cancel()
    windowTimer = Task { [weak self] in
      try? await Task.sleep(for: Self.pairingWindowLength)
      guard !Task.isCancelled else { return }
      self?.closePairingWindow()
    }
  }

  func closePairingWindow() {
    windowTimer?.cancel()
    windowTimer = nil
    let wasOpen = pairingWindow != nil
    pairingWindow = nil
    PairingPanel.close()
    if wasOpen { onPairingWindowChange?(false) }
  }

  /// A phone that read the fleet, from address `source`: `proof` shows it did (see `PinnacePairing.scanProof`).
  /// Returns the Mac's own proof, which the phone checks before it gives the password, or why not.
  func checkScan(key: String, source: String, proof: Data) -> ScanCheck {
    guard isPairingOpen, let pairingWindow else { return .refused(.pairingClosed) }
    guard limiter.mayAsk(key: key, source: source) else { return .refused(.tooManyAttempts) }
    let secret = pairingWindow.invitation.secret
    guard PinnacePairing.isValidScanProof(proof, by: .phone, secret: secret, hostKey: identity.key, clientKey: key)
    else {
      limiter.failed(key: key, source: source, wrongPassword: false)
      return .refused(.denied)
    }
    return .accepted(hostProof: PinnacePairing.scanProof(by: .host, secret: secret, hostKey: identity.key, clientKey: key))
  }

  nonisolated enum ScanCheck: Sendable {
    case accepted(hostProof: Data)
    case refused(AuthenticationFailure)
  }

  /// A phone that can't scan asks to type a code; the panel shows it from now on. Returns why not, or nil.
  func requestCode(deviceName: String) -> AuthenticationFailure? {
    guard isPairingOpen else { return .pairingClosed }
    pairingWindow?.typingDevice = deviceName
    return nil
  }

  nonisolated enum CodeAttempt: Sendable {
    /// Check the phone against `code`, a bit at a time: see `PinnacePasskey`.
    case check(code: String)
    /// Another attempt is running, or one began less than a second ago.
    case tooSoon
    case closed
    /// The window's attempts ran out; it is closed now.
    case exhausted
  }

  /// Starts connection `connection`'s attempt at the code showing now. Every attempt that starts ends with
  /// `codeAttemptFailed` or `codeAttemptPassed`, and uses its code up either way.
  func beginCodeAttempt(connection: UUID) -> CodeAttempt {
    guard isPairingOpen, pairingWindow != nil else { return .closed }
    switch pairingWindow!.codes.begin(owner: connection.uuidString) {
    case .check(let code):
      return .check(code: code)
    case .tooSoon:
      return .tooSoon
    case .exhausted:
      closePairingWindow()
      return .exhausted
    }
  }

  /// Ends an attempt that didn't pass, or was given up on. Returns whether the window closed because no attempts are
  /// left.
  func codeAttemptFailed(connection: UUID) -> Bool {
    guard pairingWindow != nil else { return false }
    guard pairingWindow!.codes.fail(owner: connection.uuidString) else { return false }
    closePairingWindow()
    return true
  }

  /// Ends an attempt that passed every round. Returns false if it is no longer the attempt running, as after it ran
  /// out of time, or the window closed; it doesn't count as passed then.
  func codeAttemptPassed(connection: UUID) -> Bool {
    guard isPairingOpen, pairingWindow?.codes.isRunning(owner: connection.uuidString) == true else { return false }
    pairingWindow?.codes.succeed(owner: connection.uuidString)
    return true
  }

  /// A phone that paired, by the fleet or a typed code, gives the password; returns why not, or nil once it is let in
  /// for good.
  func finishPairing(
    key: String, source: String, deviceName: String, password: String
  ) async -> AuthenticationFailure? {
    guard isPairingOpen else { return .pairingClosed }
    guard limiter.mayAsk(key: key, source: source) else { return .tooManyAttempts }
    return await finish(key: key, source: source, deviceName: deviceName, password: password)
  }

  /// The login password is checked the way the login window checks it, so every wrong one counts toward locking the
  /// account. So a password is checked only for a phone that showed it can see the Mac's screen, one at a time, each
  /// wrong one makes its phone and its address wait twice as long as the last, and a few stop pairings for everyone
  /// for a while; see `PairingLimiter`.
  private func finish(key: String, source: String, deviceName: String, password: String) async -> AuthenticationFailure? {
    // Another phone's password is being checked: wait for it, a few seconds at most.
    for _ in 0..<50 where limiter.isChecking { try? await Task.sleep(for: .milliseconds(200)) }
    guard !limiter.isChecking, limiter.mayCheckPassword() else { return .tooManyAttempts }
    limiter.isChecking = true
    defer { limiter.isChecking = false }
    awaitingPassword.removeAll { $0.key == key }
    awaitingPassword.append(Approved(key: key, name: deviceName))
    defer { awaitingPassword.removeAll { $0.key == key } }
    guard await Self.isLoginPassword(password) else {
      limiter.failed(key: key, source: source, wrongPassword: true)
      return .wrongPassword
    }
    limiter.succeeded(key: key, source: source)
    approve(key: key, name: deviceName)
    // One phone per window: the next one needs the person at the Mac to open it again.
    closePairingWindow()
    return nil
  }

  /// Takes back a phone's approval; it has to pair again the next time it connects.
  func remove(_ key: String) {
    approved.removeAll { $0.key == key }
    awaitingPassword.removeAll { $0.key == key }
    persist()
  }

  private static let defaultsKey = "approvedDevices.v1"

  private func approve(key: String, name: String) {
    approved.removeAll { $0.key == key }
    approved.append(Approved(key: key, name: name))
    persist()
  }

  private func isKnown(_ key: String) -> Bool {
    approved.contains { $0.key == key } || accountDevices.contains { $0.key == key }
  }

  private func persist() {
    guard let data = try? JSONEncoder().encode(approved) else { return }
    UserDefaults.standard.set(data, forKey: Self.defaultsKey)
  }

  private func syncAccount() async {
    guard let directory else { return }
    let own = DeviceDirectory.Entry(
      key: identity.key, role: .host, name: SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "Mac"
    )
    do {
      accountDevices = try await directory.sync(publishing: own)
      accountFailure = nil
    } catch {
      accountFailure = "无法读取 iCloud：\(error.localizedDescription)"
    }
  }

  /// Checked the way the login window checks it, so it counts toward the account's failed attempts the same way.
  @concurrent private nonisolated static func isLoginPassword(_ password: String) async -> Bool {
    let node = try? ODNode(session: .default(), type: ODNodeType(kODNodeTypeAuthentication))
    let record = try? node?.record(withRecordType: kODRecordTypeUsers, name: NSUserName(), attributes: nil)
    return (try? record?.verifyPassword(password)) != nil
  }
}

/// Keeps phones that aren't let in from wearing down this Mac's login password. A password from a phone that showed
/// it can see the Mac's screen is the only kind that reaches the system's check, and at most `maxWrongPasswords`
/// wrong ones, from all phones together, in each `passwordWindow`. Typed codes are limited apart from this, by
/// `PinnacePairing.CodeSchedule`.
struct PairingLimiter {
  /// A password is being checked; others are turned away until it is.
  var isChecking = false
  /// Scanned codes that didn't check and wrong passwords since the last success, by phone key, by address, and for all
  /// phones together under `everyone`, with when the last one was.
  private var strikes: [String: (count: Int, last: ContinuousClock.Instant)] = [:]
  /// When the wrong passwords of the last `passwordWindow` were given.
  private var wrongPasswords: [ContinuousClock.Instant] = []

  static let maxWrongPasswords = 3
  static let passwordWindow = Duration.seconds(15 * 60)
  private static let everyone = "*"

  /// Whether a phone with `key` at `source` may try to pair now.
  func mayAsk(key: String, source: String, now: ContinuousClock.Instant = .now) -> Bool {
    guard mayCheckPassword(now: now) else { return false }
    let limits: [(id: String, wait: (Int) -> Duration)] = [
      ("key:" + key, Self.wait), ("source:" + source, Self.wait), (Self.everyone, Self.everyoneWait),
    ]
    return limits.allSatisfy { limit in
      guard let strike = strikes[limit.id] else { return true }
      return now - strike.last >= limit.wait(strike.count)
    }
  }

  /// Whether a password may go to the system's check now.
  func mayCheckPassword(now: ContinuousClock.Instant = .now) -> Bool {
    wrongPasswords.filter { now - $0 < Self.passwordWindow }.count < Self.maxWrongPasswords
  }

  mutating func failed(key: String, source: String, wrongPassword: Bool, now: ContinuousClock.Instant = .now) {
    for id in ["key:" + key, "source:" + source, Self.everyone] {
      strikes[id] = ((strikes[id]?.count ?? 0) + 1, now)
    }
    wrongPasswords.removeAll { now - $0 >= Self.passwordWindow }
    if wrongPassword { wrongPasswords.append(now) }
  }

  mutating func succeeded(key: String, source: String) {
    for id in ["key:" + key, "source:" + source, Self.everyone] { strikes[id] = nil }
  }

  /// For one phone or address: 10 seconds after the first strike, doubling each time up to an hour.
  private static func wait(_ count: Int) -> Duration {
    .seconds(min(10 << min(count - 1, 9), 3600))
  }

  /// For all phones together, so changing address or key doesn't escape it: 5 seconds doubling up to 5 minutes.
  private static func everyoneWait(_ count: Int) -> Duration {
    .seconds(min(5 << min(count - 1, 6), 300))
  }
}
