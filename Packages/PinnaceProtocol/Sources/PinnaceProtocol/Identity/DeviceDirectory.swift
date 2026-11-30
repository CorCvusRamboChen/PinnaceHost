import CloudKit
import Foundation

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
    /// such as `studio.local`, then its IP addresses there. Empty for a phone.
    public var addresses: [String]

    public init(key: String, role: Role, name: String, addresses: [String]) {
      self.key = key
      self.role = role
      self.name = name
      self.addresses = addresses
    }
  }

  private static let zone = CKRecordZone.ID(zoneName: "Devices")
  private let database: CKDatabase
  /// This device as it was last listed, so it is written again only when something about it changed.
  private var published: Entry?

  /// `containerIdentifier` has to be among the app's entitlements, or CloudKit ends the app.
  public init(containerIdentifier: String) {
    database = CKContainer(identifier: containerIdentifier).privateCloudDatabase
  }

  /// Lists this device as `own`, then returns every device listed, `own` included. `own` is written the first time
  /// and when it changed since, as a Mac's addresses do on another network: any other look only reads, so a run of
  /// them, as unknown phones connecting cause at a Mac, costs one request each.
  public func sync(publishing own: Entry) async throws -> [Entry] {
    if own != published {
      // Saving a zone that exists already changes nothing, so a new account and a known one take the same path.
      _ = try await database.modifyRecordZones(saving: [CKRecordZone(zoneID: Self.zone)], deleting: [])
      let record = CKRecord(recordType: "Device", recordID: CKRecord.ID(recordName: own.key, zoneID: Self.zone))
      record["role"] = own.role.rawValue
      record["name"] = own.name
      record["addresses"] = own.addresses
      _ = try await database.modifyRecords(saving: [record], deleting: [], savePolicy: .allKeys)
      published = own
    }
    var entries: [Entry] = []
    var token: CKServerChangeToken?
    var moreComing = true
    while moreComing {
      let changes = try await database.recordZoneChanges(inZoneWith: Self.zone, since: token)
      entries += changes.modificationResultsByID.compactMap { id, result in
        guard let record = try? result.get().record, let role = (record["role"] as? String).flatMap(Role.init) else {
          return nil
        }
        return Entry(
          key: id.recordName, role: role, name: record["name"] as? String ?? "",
          addresses: record["addresses"] as? [String] ?? []
        )
      }
      token = changes.changeToken
      moreComing = changes.moreComing
    }
    return entries
  }
}
