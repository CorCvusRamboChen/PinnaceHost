import Foundation
import Observation
import OpenDirectory
import PinnaceProtocol
import Security
import SystemConfiguration

/// Which phones may connect: every device on this Mac's iCloud account, and each phone someone let in at the Mac after
/// pairing with it and giving the Mac's login password. Any other phone is turned away before anything is asked, unless
/// the person at the Mac opened the pairing window with 连接新设备: see `openPairingWindow()`.
@Observable
final class DeviceTrust {
  struct Approved: Codable, Identifiable {
    var key: String
    var name: String
    var addedAt = Date.now

    var id: String { key }
  }

  private(set) var approved: [Approved]
  /// Phones the person at the Mac allowed in this window whose password hasn't been checked yet. Only a phone listed
  /// here has its password checked; it moves to `approved` once the password is right, and goes if it isn't. It
  /// doesn't let a phone connect by itself, so a second connection from it meanwhile still has to pair.
  private(set) var awaitingPassword: [Approved] = []
  /// The devices on this Mac's iCloud account, this Mac among them.
  private(set) var accountDevices: [DeviceDirectory.Entry] = []
  /// Why the iCloud account's devices can't be read; nil once they have been.
  private(set) var accountFailure: String?
  /// This Mac's own key.
  let identity: DeviceIdentity
  /// Nil in a build without the iCloud entitlement, as anyone's own build of the host is.
  private let directory: DeviceDirectory?
  /// Until when phones this Mac doesn't know may pair; nil while the window is closed, as it is unless the person at
  /// the Mac opens it.
  private(set) var pairingWindowEnd: Date?
  /// Told when the pairing window opens or closes, so the Mac is advertised on the network only while it is open.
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

  /// Whether the phone with `key` may connect without asking. An unknown key looks at iCloud again first, for a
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
  static let pairingWindow = Duration.seconds(120)

  var isPairingOpen: Bool {
    pairingWindowEnd.map { $0 > .now } ?? false
  }

  /// Lets phones this Mac doesn't know pair for the next `pairingWindow`, and advertises the Mac on the network
  /// meanwhile. It closes by itself, or once a phone is let in.
  func openPairingWindow() {
    pairingWindowEnd = .now + TimeInterval(Self.pairingWindow.components.seconds)
    onPairingWindowChange?(true)
    windowTimer?.cancel()
    windowTimer = Task { [weak self] in
      try? await Task.sleep(for: Self.pairingWindow)
      guard !Task.isCancelled else { return }
      self?.closePairingWindow()
    }
  }

  func closePairingWindow() {
    windowTimer?.cancel()
    windowTimer = nil
    pairingWindowEnd = nil
    onPairingWindowChange?(false)
  }

  /// Lets in a phone that paired with `code` (see `PinnacePairing`), from address `source`: the person at the Mac
  /// decides first, then `password` gives what the phone sends once its own person confirmed the code, which has to be
  /// the Mac's login password. `onAsking` comes just before the Mac asks. Returns why not, or nil once it is let in for
  /// good.
  ///
  /// The login password is checked the way the login window checks it, so every wrong one counts toward locking the
  /// account. So nothing happens at all outside the pairing window, a password is checked only for a phone the person
  /// at the Mac allowed (see `awaitingPassword`), pairings are asked about one at a time, each refusal
  /// makes its phone and its address wait twice as long as the last, and a few wrong passwords stop new pairings for
  /// everyone for a while; see `PairingLimiter`.
  func pair(
    key: String, source: String, deviceName: String, code: String,
    onAsking: () -> Void, password: () async -> String?
  ) async -> AuthenticationFailure? {
    guard isPairingOpen else { return .pairingClosed }
    guard limiter.mayAsk(key: key, source: source) else { return .tooManyAttempts }
    limiter.isAsking = true
    defer { limiter.isAsking = false }
    onAsking()
    guard await ApprovalPanel.ask(deviceName: deviceName, source: source, code: code) else {
      limiter.failed(key: key, source: source, wrongPassword: false)
      return .denied
    }
    // Allowed, so listed; only a listed phone may have a password checked.
    awaitingPassword.removeAll { $0.key == key }
    awaitingPassword.append(Approved(key: key, name: deviceName))
    defer { awaitingPassword.removeAll { $0.key == key } }
    guard let password = await password(), limiter.mayCheckPassword(), awaitingPassword.contains(where: { $0.key == key })
    else {
      limiter.failed(key: key, source: source, wrongPassword: false)
      return .denied
    }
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

  /// Takes back a phone's approval, or the person's yes to one waiting to give its password; it is asked for again the
  /// next time the phone connects.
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

/// Keeps phones that aren't let in from wearing down this Mac's login password, or from keeping its person busy with
/// requests. A wrong password from a phone the person let in is the only kind that reaches the system's check, and at
/// most `maxWrongPasswords` of those, from all phones together, in each `passwordWindow`.
struct PairingLimiter {
  /// A pairing is being asked about at the Mac; others are turned away until it ends.
  var isAsking = false
  /// Refusals, timeouts, abandoned pairings and wrong passwords since the last success, by phone key, by address, and
  /// for all phones together under `everyone`, with when the last one was.
  private var strikes: [String: (count: Int, last: ContinuousClock.Instant)] = [:]
  /// When the wrong passwords of the last `passwordWindow` were given.
  private var wrongPasswords: [ContinuousClock.Instant] = []

  static let maxWrongPasswords = 3
  static let passwordWindow = Duration.seconds(15 * 60)
  private static let everyone = "*"

  /// Whether a phone with `key` at `source` may be asked about now.
  func mayAsk(key: String, source: String, now: ContinuousClock.Instant = .now) -> Bool {
    guard !isAsking, mayCheckPassword(now: now) else { return false }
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
