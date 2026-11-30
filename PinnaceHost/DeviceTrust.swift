import Foundation
import ImageIO
import Observation
import OpenDirectory
import os
import PinnaceProtocol
import Security
import SystemConfiguration
import UniformTypeIdentifiers

private let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "PinnaceHost", category: "DeviceTrust")

/// Which phones may connect: each phone that gave this Mac's login password once. A phone on this Mac's iCloud account
/// is asked for it the first time it connects. Any other phone is turned away before anything is asked, unless the
/// person at the Mac opened the pairing window with 连接新设备, and even then it has to show it can see the Mac's
/// screen, by typing the code the Mac shows, before it is asked: see `PinnacePairing` and `openPairingWindow()`.
@Observable
final class DeviceTrust {
  struct Approved: Codable, Identifiable {
    var key: String
    var name: String
    var addedAt = Date.now

    var id: String { key }
  }

  /// One opening of the pairing window, as `PairingView` shows it.
  struct PairingWindow {
    var end: Date
    /// The codes to type, which change every 30 seconds.
    var codes: PinnacePairing.CodeSchedule
    /// The phone that last asked for a code.
    var typingDevice: String?
    /// A code passed, and its phone is being asked for the password.
    var codePassed = false
  }

  nonisolated enum Standing: Sendable {
    /// Gave the password before: it connects at once.
    case approved
    /// On this Mac's iCloud account, but hasn't given the password yet.
    case onAccount
    /// Has to pair first.
    case unknown
  }

  private(set) var approved: [Approved]
  /// Phones whose password is being checked. Listing one doesn't let it connect, so a second connection from it
  /// meanwhile still has to give it.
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
  /// Told whether the pairing window is open whenever it opens or closes, so the Mac's advertisement says so, and
  /// pairings still going end when it closes.
  @ObservationIgnored var onPairingWindowChanged: ((_ isOpen: Bool) -> Void)?
  @ObservationIgnored private var windowTimer: Task<Void, Never>?
  @ObservationIgnored private var limiter = PairingLimiter()
  /// The look at iCloud for an unknown key that is waiting or running, which other unknown keys share meanwhile.
  @ObservationIgnored private var accountLook: Task<Void, Never>?
  /// When the last look at iCloud for an unknown key began.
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

  /// What the phone with `key` has to do to connect. A key neither approved nor on the account looks at iCloud again
  /// first, for a phone that joined the account since the last look. Unknown keys that arrive while a look waits or
  /// runs share it, and looks begin at least `accountLookGap` apart: a run of unknown connections can't keep CloudKit
  /// busy, and each still gets a look of its own within seconds, so it can't crowd out a phone that just joined.
  func standing(of key: String) async -> Standing {
    if approved.contains(where: { $0.key == key }) { return .approved }
    if isOnAccount(key) { return .onAccount }
    guard directory != nil else { return .unknown }
    let look = accountLook ?? Task {
      if let lastAccountLook { try? await Task.sleep(until: lastAccountLook + Self.accountLookGap) }
      lastAccountLook = .now
      await syncAccount()
      accountLook = nil
    }
    accountLook = look
    await look.value
    return isOnAccount(key) ? .onAccount : .unknown
  }

  private static let accountLookGap = Duration.seconds(5)

  /// How long the pairing window stays open.
  static let pairingWindowLength = Duration.seconds(120)

  /// How long the window stays open at least after a code passed, or a wrong password, for typing the password.
  private static let passwordTime: TimeInterval = 60

  /// The longest a phone that gave a wrong password is kept waiting to try again; past it, it is turned away.
  private static let longestPasswordWait = Duration.seconds(60)

  var isPairingOpen: Bool {
    pairingWindow.map { $0.end > .now } ?? false
  }

  /// Lets phones this Mac doesn't know pair for the next `pairingWindowLength`, with new codes. It closes by itself,
  /// once a phone pairs, or once its codes ran out.
  func openPairingWindow() {
    let now = Date.now
    pairingWindow = PairingWindow(
      end: now + TimeInterval(Self.pairingWindowLength.components.seconds),
      codes: PinnacePairing.CodeSchedule(secret: PinnacePairing.random(), now: now)
    )
    windowTimer?.cancel()
    windowTimer = Task { [weak self] in
      // `codeAttemptPassed` may move the end on meanwhile.
      while let end = self?.pairingWindow?.end, end > .now {
        try? await Task.sleep(for: .seconds(end.timeIntervalSinceNow))
        guard !Task.isCancelled else { return }
      }
      self?.closePairingWindow()
    }
    onPairingWindowChanged?(true)
  }

  func closePairingWindow() {
    windowTimer?.cancel()
    windowTimer = nil
    let wasOpen = pairingWindow != nil
    pairingWindow = nil
    if wasOpen { onPairingWindowChanged?(false) }
  }

  /// A phone asks to type a code; the panel names it. Returns why not, or nil.
  func requestCode(deviceName: String) -> AuthenticationFailure? {
    guard isPairingOpen, let pairingWindow else { return .pairingClosed }
    guard pairingWindow.codes.failures < PinnacePairing.CodeSchedule.maxFailures else { return .tooManyAttempts }
    self.pairingWindow?.typingDevice = deviceName
    return nil
  }

  nonisolated enum CodeAttempt: Sendable {
    /// Check the phone against `code`, a bit at a time: see `PinnacePasskey`.
    case check(code: String)
    /// Another attempt is running, or one began less than a second ago.
    case tooSoon
    case closed
    /// The window's attempts ran out, and it closed.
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

  /// Ends an attempt that didn't pass, or was given up on. Returns whether no attempts are left; the window closed then.
  func codeAttemptFailed(connection: UUID) -> Bool {
    guard pairingWindow != nil else { return false }
    guard pairingWindow!.codes.fail(owner: connection.uuidString) else { return false }
    closePairingWindow()
    return true
  }

  /// Ends an attempt that passed every round, and keeps the window open long enough to type the password. Returns
  /// false if it is no longer the attempt running, as after it ran out of time, or the window closed; it doesn't count
  /// as passed then.
  func codeAttemptPassed(connection: UUID) -> Bool {
    guard isPairingOpen, var window = pairingWindow, window.codes.isRunning(owner: connection.uuidString) else {
      return false
    }
    window.codes.succeed(owner: connection.uuidString)
    window.end = max(window.end, .now + Self.passwordTime)
    window.codePassed = true
    pairingWindow = window
    return true
  }

  /// The phone whose code passed went away without giving the password: the panel shows the codes again.
  func passwordAbandoned() {
    pairingWindow?.codePassed = false
  }

  /// A phone gives the login password: when `paired`, one whose code passed in this window, else one on this Mac's
  /// iCloud account. Returns why not, or nil once it is let in for good.
  ///
  /// The login password is checked the way the login window checks it, so every wrong one counts toward locking the
  /// account. So a password is checked only for a phone that showed it can see the Mac's screen or shares its iCloud
  /// account, one at a time, each wrong one makes its phone and its address wait twice as long as the last, and a few
  /// stop password checks for everyone for a while; see `PairingLimiter`. A phone that gave a wrong one may try again
  /// in the same connection: it waits out its wait here, if short, rather than being turned away.
  func admit(
    key: String, source: String, deviceName: String, password: String, paired: Bool
  ) async -> AuthenticationFailure? {
    let wait = limiter.waitLeft(key: key, source: source)
    guard wait <= Self.longestPasswordWait else { return .tooManyAttempts }
    if wait > .zero { try? await Task.sleep(for: wait) }
    if paired, !isPairingOpen { return .pairingClosed }
    if !paired, !isOnAccount(key) { return .denied }
    guard limiter.mayAsk(key: key, source: source) else { return .tooManyAttempts }
    // Another phone's password is being checked: wait for it, a few seconds at most.
    for _ in 0..<50 where limiter.isChecking { try? await Task.sleep(for: .milliseconds(200)) }
    guard !limiter.isChecking, limiter.mayCheckPassword() else { return .tooManyAttempts }
    limiter.isChecking = true
    defer { limiter.isChecking = false }
    awaitingPassword.removeAll { $0.key == key }
    awaitingPassword.append(Approved(key: key, name: deviceName))
    defer { awaitingPassword.removeAll { $0.key == key } }
    guard await Self.isLoginPassword(password) else {
      limiter.failed(key: key, source: source)
      // Said now rather than after the person typed it again.
      guard limiter.mayCheckPassword() else { return .tooManyAttempts }
      // Time to type it again.
      if paired, let end = pairingWindow?.end { pairingWindow?.end = max(end, .now + Self.passwordTime) }
      return .wrongPassword
    }
    limiter.succeeded(key: key, source: source)
    approve(key: key, name: deviceName)
    // One phone per window: the next one needs the person at the Mac to open it again.
    if paired { closePairingWindow() }
    return nil
  }

  /// Takes back a phone's approval; it has to give the password again the next time it connects, and pair first
  /// unless it is on the iCloud account.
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

  private func isOnAccount(_ key: String) -> Bool {
    accountDevices.contains { $0.key == key }
  }

  private func persist() {
    guard let data = try? JSONEncoder().encode(approved) else { return }
    UserDefaults.standard.set(data, forKey: Self.defaultsKey)
  }

  private func syncAccount() async {
    guard let directory else { return }
    let own = DeviceDirectory.Entry(
      key: identity.key, role: .host, name: Self.computerName, addresses: Self.networkAddresses
    )
    do {
      accountDevices = try await directory.sync(publishing: own)
      accountFailure = nil
      log.info("iCloud lists \(self.accountDevices.count) devices")
    } catch {
      accountFailure = "无法读取 iCloud：\(error.localizedDescription)"
      log.error("iCloud sync failed: \(String(describing: error), privacy: .public)")
    }
  }

  /// Checked the way the login window checks it, so it counts toward the account's failed attempts the same way.
  @concurrent nonisolated static func isLoginPassword(_ password: String) async -> Bool {
    let node = try? ODNode(session: .default(), type: ODNodeType(kODNodeTypeAuthentication))
    let record = try? node?.record(withRecordType: kODRecordTypeUsers, name: NSUserName(), attributes: nil)
    return (try? record?.verifyPassword(password)) != nil
  }

  /// Whose password the phone is asked for: this Mac's user, with their account picture made small enough to send.
  @concurrent nonisolated static func currentUser() async -> MacUser {
    let node = try? ODNode(session: .default(), type: ODNodeType(kODNodeTypeAuthentication))
    let record = try? node?.record(
      withRecordType: kODRecordTypeUsers, name: NSUserName(),
      attributes: [kODAttributeTypeJPEGPhoto, kODAttributeTypePicture]
    )
    // The picture is kept in the record, despite the attribute's name not always as JPEG, or else as a file.
    let photo = (try? record?.values(forAttribute: kODAttributeTypeJPEGPhoto))?.first as? Data
    let path = (try? record?.values(forAttribute: kODAttributeTypePicture))?.first as? String
    let source = photo.flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }
      ?? path.flatMap { CGImageSourceCreateWithURL(URL(fileURLWithPath: $0) as CFURL, nil) }
    let thumbnail = source.flatMap {
      CGImageSourceCreateThumbnailAtIndex($0, 0, [
        kCGImageSourceThumbnailMaxPixelSize: 240,
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
      ] as CFDictionary)
    }
    let picture = thumbnail.flatMap { image -> Data? in
      let data = NSMutableData()
      guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
      else { return nil }
      CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
      return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
    let fullName = NSFullUserName()
    return MacUser(name: fullName.isEmpty ? NSUserName() : fullName, picture: picture, computerName: computerName)
  }

  /// This Mac's name, as in its Sharing settings.
  nonisolated static var computerName: String {
    SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "Mac"
  }

  /// Where phones on this Mac's network reach it, as they list it from iCloud: its local name, which follows it as its
  /// IP address changes, then the IPv4 addresses of its Wi-Fi and Ethernet, for a network that doesn't resolve local
  /// names. Three at most, as many as a phone keeps.
  nonisolated static var networkAddresses: [String] {
    let localName = (SCDynamicStoreCopyLocalHostName(nil) as String?).map { $0 + ".local" }
    var first: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&first) == 0 else { return localName.map { [$0] } ?? [] }
    defer { freeifaddrs(first) }
    let interfaces = sequence(first: first, next: { $0?.pointee.ifa_next }).compactMap { $0?.pointee }
    let ips = interfaces.compactMap { interface -> String? in
      let flags = Int32(interface.ifa_flags)
      guard let address = interface.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
            flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0,
            String(cString: interface.ifa_name).hasPrefix("en")
      else { return nil }
      var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
      guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0
      else { return nil }
      let ip = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
      // Self-assigned, when no network gave the Mac an address: no phone reaches it there.
      return ip.hasPrefix("169.254.") ? nil : ip
    }
    return Array(((localName.map { [$0] } ?? []) + ips).prefix(3))
  }
}

/// Keeps phones that aren't let in from wearing down this Mac's login password. Only a password from a phone that
/// typed the code the Mac shows, or that is on its iCloud account, reaches the system's check, and at most
/// `maxWrongPasswords` wrong ones, from all phones together, in each `passwordWindow`. Typed codes are limited apart
/// from this, by `PinnacePairing.CodeSchedule`.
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

  /// For one phone or address: 10 seconds after the first strike, doubling each time up to an hour.
  private static func wait(_ count: Int) -> Duration {
    .seconds(min(10 << min(count - 1, 9), 3600))
  }
}
