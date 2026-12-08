import Foundation
public import PinnaceProtocol

/// The D1 database every device signed in to the account shares to connect from afar (v1.md section 11): a phone
/// leaves an offer in it for a Mac, and the Mac its answer. Only a Mac makes or deletes it; a phone only finds it.
public struct Mailbox: Codable, Sendable {
  public static let databaseName = "pinnace"

  public let account: CloudflareAPI.Account
  public let database: CloudflareAPI.Database

  /// The mailbox a Mac made in the first account the sign-in can see, the account a Mac sets up in; nil when no Mac
  /// has made one yet.
  public static func find(api: CloudflareAPI) async throws -> Mailbox? {
    guard let account = try await api.accounts().first else { throw CloudflareError.noAccount }
    return try await api.database(named: databaseName, in: account).map { Mailbox(account: account, database: $0) }
  }

  /// Takes the signals waiting for `recipient` out of the mailbox, oldest first, in one request: one statement
  /// deletes them, and with them any signal older than `SignalBody.lifetime`, which no one is coming for.
  /// A signal whose body can't be read is dropped, as the recipient ignores it (v1.md section 11).
  public func takeSignals(for recipient: String, api: CloudflareAPI) async throws -> [SignalEnvelope] {
    let rows: [SignalRow] = try await api.query(
      "DELETE FROM signal WHERE recipient = ?1 OR created < unixepoch() - \(SignalBody.lifetime) "
        + "RETURNING id, sender, recipient, body",
      [recipient], in: database, of: account
    )
    return rows.filter { $0.recipient == recipient }.sorted { $0.id < $1.id }.compactMap(\.envelope)
  }

  /// Takes the answer to `attempt` out of the mailbox for `recipient`, if one is there. Only that answer goes: attempts
  /// that wait together share the recipient, and taking every signal would drop the answers to the others. Signals
  /// older than `SignalBody.lifetime` go too, as in `takeSignals`.
  public func takeAnswer(to attempt: String, for recipient: String, api: CloudflareAPI) async throws -> SignalBody.Ice? {
    let rows: [SignalRow] = try await api.query(
      "DELETE FROM signal WHERE (recipient = ?1 AND json_extract(body, '$.attempt') = ?2) "
        + "OR created < unixepoch() - \(SignalBody.lifetime) RETURNING id, sender, recipient, body",
      [recipient, attempt], in: database, of: account
    )
    return rows.compactMap(\.envelope).compactMap { envelope in
      if case .answer(let answer) = envelope.body, answer.attempt == attempt { return answer }
      return nil
    }.first
  }

  /// Leaves `body` in the mailbox for `recipient`, both ends named by their device keys.
  public func send(_ body: SignalBody, from sender: String, to recipient: String, api: CloudflareAPI) async throws {
    let _: [NoRow] = try await api.query(
      "INSERT INTO signal (recipient, sender, body, created) VALUES (?1, ?2, ?3, unixepoch())",
      [recipient, sender, String(decoding: JSONEncoder().encode(body), as: UTF8.self)], in: database, of: account
    )
  }

  /// Lists `host` as a Mac phones can ask through the mailbox, with the STUN and TURN servers they may use to reach
  /// it, making the mailbox's tables first: a Mac does this each time it starts remote access, and every hour after,
  /// so its row follows its name and addresses and its TURN credentials stay fresh.
  public func register(_ host: AccountHost, iceServers: [IceServerEntry], api: CloudflareAPI) async throws {
    let insert = {
      let _: [NoRow] = try await api.query(
        "INSERT INTO host (key, name, addresses, iceServers) VALUES (?1, ?2, ?3, ?4) ON CONFLICT (key) DO UPDATE SET "
          + "name = excluded.name, addresses = excluded.addresses, iceServers = excluded.iceServers",
        [
          host.key, host.name, String(decoding: JSONEncoder().encode(host.addresses), as: UTF8.self),
          String(decoding: JSONEncoder().encode(iceServers), as: UTF8.self),
        ],
        in: database, of: account
      )
    }
    do {
      try await insert()
    } catch CloudflareError.denied(let reason) where reason.localizedCaseInsensitiveContains("no such table") {
      let _: [NoRow] = try await api.query(Self.schema, in: database, of: account)
      try await insert()
    }
  }

  /// The STUN and TURN servers the Mac known by `key` listed for reaching it; nil when it isn't listed.
  public func iceServers(of key: String, api: CloudflareAPI) async throws -> [IceServerEntry]? {
    let rows: [IceServersRow] = try await api.query(
      "SELECT iceServers FROM host WHERE key = ?1", [key], in: database, of: account
    )
    return try rows.first.map { try JSONDecoder().decode([IceServerEntry].self, from: Data($0.iceServers.utf8)) }
  }

  /// Takes the Mac known by `key` off the list.
  public func unregister(_ key: String, api: CloudflareAPI) async throws {
    let _: [NoRow] = try await api.query("DELETE FROM host WHERE key = ?1", [key], in: database, of: account)
  }

  /// The Macs that can be asked through the mailbox, leaving out a row it can't read.
  public func hosts(api: CloudflareAPI) async throws -> [AccountHost] {
    let rows: [HostRow] = try await api.query("SELECT key, name, addresses FROM host", in: database, of: account)
    return rows.compactMap(\.host)
  }

  static let schema = """
    CREATE TABLE IF NOT EXISTS signal (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      recipient TEXT NOT NULL,
      sender TEXT NOT NULL,
      body TEXT NOT NULL,
      created INTEGER NOT NULL
    );
    CREATE INDEX IF NOT EXISTS signal_recipient ON signal (recipient);
    CREATE INDEX IF NOT EXISTS signal_created ON signal (created);
    CREATE TABLE IF NOT EXISTS host (
      key TEXT PRIMARY KEY,
      name TEXT NOT NULL,
      addresses TEXT NOT NULL,
      iceServers TEXT NOT NULL
    )
    """

  /// A row of `iceServers` alone, still JSON text.
  struct IceServersRow: Decodable {
    let iceServers: String
  }

  /// A statement's rows when it gives none that matter.
  struct NoRow: Decodable {}

  /// A row as D1 gives it, with `addresses` still JSON text.
  struct HostRow: Decodable {
    let key: String
    let name: String
    let addresses: String

    var host: AccountHost? {
      guard let decoded = try? JSONDecoder().decode([String].self, from: Data(addresses.utf8)) else { return nil }
      return AccountHost(key: key, name: name, addresses: decoded)
    }
  }
}

/// A message one device left in the mailbox for another, as D1 gives it, both ends named by their device keys.
struct SignalRow: Decodable {
  let id: Int
  let sender: String
  let recipient: String
  let body: String

  /// The signal, or nil when its body can't be read: not JSON, a `type` it doesn't know, or a field missing or of the
  /// wrong kind.
  var envelope: SignalEnvelope? {
    (try? JSONDecoder().decode(SignalBody.self, from: Data(body.utf8))).map { SignalEnvelope(sender: sender, body: $0) }
  }
}
