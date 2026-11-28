import Foundation
import Observation
import OpenDirectory
import PinnaceProtocol
import Security
import SystemConfiguration

/// Which phones may connect: every device on this Mac's iCloud account, and each phone someone let in at the Mac after
/// it gave the Mac's login password.
@Observable
final class DeviceTrust {
  struct Approved: Codable, Identifiable {
    var key: String
    var name: String
    var addedAt = Date.now

    var id: String { key }
  }

  private(set) var approved: [Approved]
  /// The devices on this Mac's iCloud account, this Mac among them.
  private(set) var accountDevices: [DeviceDirectory.Entry] = []
  /// Why the iCloud account's devices can't be read; nil once they have been.
  private(set) var accountFailure: String?
  /// This Mac's own key.
  let identity: DeviceIdentity
  /// Nil in a build without the iCloud entitlement, as anyone's own build of the host is.
  private let directory: DeviceDirectory?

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
  /// phone that joined the account since the last look.
  func trusts(_ key: String) async -> Bool {
    if isKnown(key) { return true }
    await syncAccount()
    return isKnown(key)
  }

  /// Lets in a phone that doesn't know it yet: its `password` has to be the Mac's login password, then the person at
  /// the Mac decides, after `awaitingApproval`. Returns why not, or nil once it is let in for good.
  func admit(
    key: String, password: String, deviceName: String, awaitingApproval: () -> Void
  ) async -> AuthenticationFailure? {
    guard await Self.isLoginPassword(password) else { return .wrongPassword }
    awaitingApproval()
    guard await ApprovalPanel.ask(deviceName: deviceName) else { return .denied }
    approved.removeAll { $0.key == key }
    approved.append(Approved(key: key, name: deviceName))
    persist()
    return nil
  }

  /// Takes back a phone's approval; it is asked for again the next time the phone connects.
  func remove(_ key: String) {
    approved.removeAll { $0.key == key }
    persist()
  }

  private static let defaultsKey = "approvedDevices.v1"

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
