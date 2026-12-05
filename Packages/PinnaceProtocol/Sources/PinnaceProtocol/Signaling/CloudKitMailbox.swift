import CloudKit
import Foundation
import Synchronization

/// Trades ICE offers and answers between devices on the same iCloud account, in a zone of the account's private
/// CloudKit database. Silent push notifications (`CKRecordZoneSubscription`) wake the recipient as soon as a signal is
/// saved, so neither end polls while idle.
public actor CloudKitMailbox {
  private static let subscriptionPrefix = "pinnace.signals"
  public nonisolated static var subscriptionID: String {
    "\(subscriptionPrefix).\(Bundle.main.bundleIdentifier ?? "app")"
  }

  private static let zone = CKRecordZone.ID(zoneName: "Signals")
  private static let recordType = "Signal"

  private let database: CKDatabase
  private var zoneReady = false
  private var subscribed = false

  public init(containerIdentifier: String) {
    database = CKContainer(identifier: containerIdentifier).privateCloudDatabase
  }

  /// Ensures the signals zone exists and subscribes this device to silent APNs pushes whenever a signal is written.
  public func subscribe() async throws {
    try await withSignalingQoS { db in
      try await self.subscribeConfigured(in: db)
    }
  }

  private func subscribeConfigured(in db: CKDatabase) async throws {
    try await ensureZone(in: db)
    guard !subscribed else { return }
    _ = try? await db.modifySubscriptions(saving: [], deleting: [Self.subscriptionPrefix])
    let subscription = CKRecordZoneSubscription(zoneID: Self.zone, subscriptionID: Self.subscriptionID)
    let info = CKSubscription.NotificationInfo()
    info.shouldSendContentAvailable = true
    subscription.notificationInfo = info
    _ = try await db.modifySubscriptions(saving: [subscription], deleting: [])
    subscribed = true
  }

  /// Leaves `body` in the private database for `recipient`, both ends named by their device keys.
  public func send(_ body: SignalBody, from sender: String, to recipient: String) async throws {
    let encodedBody = String(decoding: try JSONEncoder().encode(body), as: UTF8.self)
    try await withSignalingQoS { db in
      try await self.sendConfigured(encodedBody, from: sender, to: recipient, in: db)
    }
  }

  private func sendConfigured(_ encodedBody: String, from sender: String, to recipient: String, in db: CKDatabase) async throws {
    try await ensureZone(in: db)
    let makeRecord = {
      let record = CKRecord(
        recordType: Self.recordType,
        recordID: CKRecord.ID(recordName: UUID().uuidString, zoneID: Self.zone)
      )
      record["recipient"] = recipient
      record["sender"] = sender
      record["body"] = encodedBody
      record["created"] = Date.now
      return record
    }
    do {
      _ = try await db.modifyRecords(saving: [makeRecord()], deleting: [], savePolicy: .allKeys)
    } catch let error as CKError where error.code == .zoneNotFound {
      zoneReady = false
      try await ensureZone(in: db)
      _ = try await db.modifyRecords(saving: [makeRecord()], deleting: [], savePolicy: .allKeys)
    }
  }

  /// Reads and removes signals waiting for `recipient`, oldest first, and clears away any signal older than
  /// `SignalBody.lifetime` that nobody came for. Because consumed and expired signals are deleted at once, the zone
  /// holds at most a handful of live records and needs no CloudKit query index.
  public func takeSignals(for recipient: String) async throws -> [SignalEnvelope] {
    try await withSignalingQoS { db in
      try await self.takeSignalsConfigured(for: recipient, in: db)
    }
  }

  private func takeSignalsConfigured(for recipient: String, in db: CKDatabase) async throws -> [SignalEnvelope] {
    let cutoff = Date.now.addingTimeInterval(-TimeInterval(SignalBody.lifetime))
    var matched: [(created: Date, id: String, envelope: SignalEnvelope)] = []
    var obsolete: [CKRecord.ID] = []
    var token: CKServerChangeToken?
    var moreComing = true
    do {
      while moreComing {
        let changes = try await db.recordZoneChanges(inZoneWith: Self.zone, since: token)
        for (id, result) in changes.modificationResultsByID {
          guard let record = try? result.get().record, record.recordType == Self.recordType else { continue }
          let created = (record["created"] as? Date) ?? record.creationDate ?? .distantPast
          if created < cutoff {
            obsolete.append(id)
            continue
          }
          guard record["recipient"] as? String == recipient else { continue }
          obsolete.append(id)
          guard let sender = record["sender"] as? String,
                let raw = record["body"] as? String,
                let body = try? JSONDecoder().decode(SignalBody.self, from: Data(raw.utf8))
          else { continue }
          matched.append((created, id.recordName, SignalEnvelope(sender: sender, body: body)))
        }
        token = changes.changeToken
        moreComing = changes.moreComing
      }
    } catch let error as CKError where error.code == .zoneNotFound {
      zoneReady = false
      return []
    }
    if !obsolete.isEmpty {
      _ = try? await db.modifyRecords(saving: [], deleting: obsolete)
    }
    return matched
      .sorted { ($0.created, $0.id) < ($1.created, $1.id) }
      .map(\.envelope)
  }

  private func ensureZone(in db: CKDatabase) async throws {
    guard !zoneReady else { return }
    _ = try await db.modifyRecordZones(saving: [CKRecordZone(zoneID: Self.zone)], deleting: [])
    zoneReady = true
  }

  /// Runs real-time signaling requests at `.userInitiated` QoS instead of CloudKit's default discretionary scheduling.
  private func withSignalingQoS<T: Sendable>(_ body: @Sendable (CKDatabase) async throws -> T) async throws -> T {
    let config = CKOperation.Configuration()
    config.qualityOfService = .userInitiated
    return try await database.configuredWith(configuration: config, body: body)
  }

  // MARK: Push notifications

  private static let waiters = Mutex<[UUID: AsyncStream<Void>.Continuation]>([:])

  /// Whether a remote notification dictionary came from the signals zone subscription.
  public nonisolated static func isSignalNotification(_ userInfo: [AnyHashable: Any]) -> Bool {
    guard let notification = CKNotification(fromRemoteNotificationDictionary: userInfo) else { return false }
    if let id = notification.subscriptionID, id.hasPrefix(subscriptionPrefix) { return true }
    if let zone = notification as? CKRecordZoneNotification, zone.recordZoneID?.zoneName == Self.zone.zoneName {
      return true
    }
    return false
  }

  /// Wakes listeners waiting on `pushes()` after APNs delivered a CloudKit signal notification.
  public nonisolated static func postPush() {
    let continuations = waiters.withLock { Array($0.values) }
    continuations.forEach { $0.yield(()) }
  }

  /// Yields each time APNs delivers a silent notification for the signals zone.
  public nonisolated static func pushes() -> AsyncStream<Void> {
    let id = UUID()
    return AsyncStream { continuation in
      waiters.withLock { $0[id] = continuation }
      continuation.onTermination = { _ in
        _ = waiters.withLock { $0.removeValue(forKey: id) }
      }
    }
  }
}
