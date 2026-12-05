import Foundation

/// What a Mac keeps in the person's Cloudflare account to connect from afar: the mailbox every device signed in to the
/// account shares, and a Realtime TURN key per Mac, to relay through when neither a direct path nor hole punching works.
public struct RemoteAccount: Codable, Sendable {
  public let account: CloudflareAPI.Account
  public let database: CloudflareAPI.Database
  public let turnKey: TurnKey

  public struct TurnKey: Codable, Sendable {
    public let uid: String
    public let name: String
    public let secret: String
  }

  public var mailbox: Mailbox {
    Mailbox(account: account, database: database)
  }

  /// The name of the TURN key of the Mac known by `deviceKey`, by which it finds a key it lost the secret to.
  public static func turnKeyName(deviceKey: String) -> String {
    "Pinnace Mac \(deviceKey.prefix(8))"
  }

  /// Finds or makes everything for the Mac known by `deviceKey`, in the first account the sign-in can see.
  public static func setUp(api: CloudflareAPI, deviceKey: String) async throws -> RemoteAccount {
    guard let account = try await api.accounts().first else { throw CloudflareError.noAccount }
    let database = try await api.database(named: Mailbox.databaseName, in: account)
    // Its tables come with the Mac's `Mailbox.register(_:api:)`, which starting remote access does.
    let mailbox = if let database { database } else { try await api.createDatabase(named: Mailbox.databaseName, in: account) }
    // A TURN key's secret comes only with the request that makes it, so a Mac that lost it makes its key again.
    let name = turnKeyName(deviceKey: deviceKey)
    for key in try await api.turnKeys(in: account) where key.name == name {
      try await api.deleteTurnKey(key.uid, in: account)
    }
    let key = try await api.createTurnKey(named: name, in: account)
    guard let secret = key.secret else { throw CloudflareError.malformed("The new TURN key has no secret") }
    return RemoteAccount(account: account, database: mailbox, turnKey: TurnKey(uid: key.uid, name: key.name, secret: secret))
  }

  /// Takes away this Mac's TURN key and its row in the mailbox, or the whole mailbox when `deletingDatabase`, which
  /// every device of the account shares.
  public func tearDown(api: CloudflareAPI, deviceKey: String, deletingDatabase: Bool) async throws {
    try await api.deleteTurnKey(turnKey.uid, in: account)
    if deletingDatabase { return try await api.deleteDatabase(database, in: account) }
    try await mailbox.unregister(deviceKey, api: api)
  }
}
