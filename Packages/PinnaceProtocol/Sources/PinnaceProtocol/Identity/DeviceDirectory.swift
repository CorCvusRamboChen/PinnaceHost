import CloudKit
import Foundation

/// Device category reported during pairing, authentication, and account discovery (`Host/Protocol/v1.md`, section 5.3).
/// Defaults to `.iphone` (`0`).
public enum DeviceKind: Int, Codable, Hashable, Sendable, CaseIterable {
  case iphone = 0
  case ipad = 1
  case duo = 2
  case android = 3
  case harmony = 4
  case mac = 5
  case pc = 6

  public init?(tag: String) {
    switch tag {
    case "iphone": self = .iphone
    case "ipad": self = .ipad
    case "duo": self = .duo
    case "android": self = .android
    case "harmony": self = .harmony
    case "mac": self = .mac
    case "pc": self = .pc
    default: return nil
    }
  }

  public var tag: String {
    switch self {
    case .iphone: "iphone"
    case .ipad: "ipad"
    case .duo: "duo"
    case .android: "android"
    case .harmony: "harmony"
    case .mac: "mac"
    case .pc: "pc"
    }
  }
}

/// What a client tells a host about itself during pairing and authentication (`Host/Protocol/v1.md`, section 5.3).
public struct ClientInfo: Codable, Hashable, Sendable {
  public var name: String
  public var kind: DeviceKind

  public init(name: String, kind: DeviceKind = .iphone) {
    self.name = name
    self.kind = kind
  }

  enum CodingKeys: Int, CodingKey {
    case name, kind
  }
}

/// A host discovered on the user's own account (CloudKit or Cloudflare D1), carrying its pinned key, computer name,
/// up to three local addresses, and its host kind (`.mac` or `.pc`).
public struct AccountHost: Codable, Hashable, Sendable {
  public let key: String
  public let name: String
  public let addresses: [String]
  public let kind: DeviceKind

  public init(key: String, name: String, addresses: [String], kind: DeviceKind = .mac) {
    self.key = key
    self.name = name
    self.addresses = Array(addresses.prefix(3))
    self.kind = kind
  }
}

public extension Error {
  /// True when a Swift task or `CKOperation` was cancelled normally rather than failing on iCloud.
  var isCloudKitCancellation: Bool {
    if self is CancellationError { return true }
    if let ck = self as? CKError, ck.code == .operationCancelled { return true }
    return false
  }
}

/// The devices on one iCloud account that run Pinnace, kept in the account's private CloudKit database. Devices listed
/// there trust each other without asking: only the account's owner can write to it, and only apps signed by the team
/// that owns the container can read it.
public actor DeviceDirectory {
  public enum Role: String, Sendable {
    case host, client
  }

  public struct Entry: Sendable, Hashable {
    /// As `DeviceIdentity.key`.
    public var key: String
    public var role: Role
    public var name: String
    /// Where a Mac answers on its own network, each a name or IP address on the relay's usual port: its local name,
    /// such as `studio.local`, then its IP addresses there. Empty for a client.
    public var addresses: [String]
    public var kind: DeviceKind

    public init(key: String, role: Role, name: String, addresses: [String], kind: DeviceKind = .iphone) {
      self.key = key
      self.role = role
      self.name = name
      self.addresses = addresses
      self.kind = kind
    }

    public var accountHost: AccountHost? {
      role == .host ? AccountHost(key: key, name: name, addresses: addresses, kind: kind) : nil
    }
  }

  private static let zone = CKRecordZone.ID(zoneName: "Devices")
  private let database: CKDatabase
  private var zoneReady = false
  /// This device as it was last listed, so it is written again only when something about it changed.
  private var published: Entry?
  /// Cached zone state for incremental `recordZoneChanges(inZoneWith:since:)` fetches.
  private var changeToken: CKServerChangeToken?
  private var entriesByKey: [String: Entry] = [:]

  /// `containerIdentifier` has to be among the app's entitlements, or CloudKit ends the app.
  public init(containerIdentifier: String) {
    database = CKContainer(identifier: containerIdentifier).privateCloudDatabase
  }

  /// Publishes `own` when changed and incrementally fetches updates since the last `CKServerChangeToken`.
  public func sync(publishing own: Entry) async throws -> [Entry] {
    let config = CKOperation.Configuration()
    config.qualityOfService = .userInitiated
    return try await database.configuredWith(configuration: config) { db in
      try await self.syncConfigured(publishing: own, db: db)
    }
  }

  private func syncConfigured(publishing own: Entry, db: CKDatabase) async throws -> [Entry] {
    if own != published {
      try await publish(own, to: db)
      published = own
    }
    return try await fetchChanges(from: db)
  }

  private func publish(_ own: Entry, to db: CKDatabase) async throws {
    try await ensureZone(in: db)
    let record = Self.makeRecord(for: own)
    do {
      _ = try await db.modifyRecords(saving: [record], deleting: [], savePolicy: .allKeys)
    } catch let error as CKError where error.code == .zoneNotFound {
      zoneReady = false
      changeToken = nil
      entriesByKey.removeAll()
      try await ensureZone(in: db)
      _ = try await db.modifyRecords(saving: [Self.makeRecord(for: own)], deleting: [], savePolicy: .allKeys)
    }
  }

  private static func makeRecord(for own: Entry) -> CKRecord {
    let record = CKRecord(recordType: "Device", recordID: CKRecord.ID(recordName: own.key, zoneID: Self.zone))
    record["role"] = own.role.rawValue
    record["name"] = own.name
    record["addresses"] = own.addresses
    record["kind"] = own.kind.tag
    return record
  }

  private func ensureZone(in db: CKDatabase) async throws {
    guard !zoneReady else { return }
    _ = try await db.modifyRecordZones(saving: [CKRecordZone(zoneID: Self.zone)], deleting: [])
    zoneReady = true
  }

  private func fetchChanges(from db: CKDatabase) async throws -> [Entry] {
    do {
      try await pullZoneChanges(from: db)
    } catch let error as CKError where error.code == .changeTokenExpired {
      changeToken = nil
      entriesByKey.removeAll()
      try await pullZoneChanges(from: db)
    } catch let error as CKError where error.code == .zoneNotFound {
      zoneReady = false
      published = nil
      changeToken = nil
      entriesByKey.removeAll()
      return []
    }
    return entriesByKey.values.sorted { $0.key < $1.key }
  }

  private func pullZoneChanges(from db: CKDatabase) async throws {
    var token = changeToken
    var moreComing = true
    while moreComing {
      let changes = try await db.recordZoneChanges(inZoneWith: Self.zone, since: token)
      for deletion in changes.deletions {
        entriesByKey.removeValue(forKey: deletion.recordID.recordName)
      }
      for (id, result) in changes.modificationResultsByID {
        guard let record = try? result.get().record,
              let role = (record["role"] as? String).flatMap(Role.init)
        else { continue }
        let kind = (record["kind"] as? String).flatMap(DeviceKind.init(tag:))
          ?? (role == .host ? .mac : .iphone)
        entriesByKey[id.recordName] = Entry(
          key: id.recordName,
          role: role,
          name: record["name"] as? String ?? "",
          addresses: record["addresses"] as? [String] ?? [],
          kind: kind
        )
      }
      token = changes.changeToken
      moreComing = changes.moreComing
    }
    changeToken = token
  }
}
