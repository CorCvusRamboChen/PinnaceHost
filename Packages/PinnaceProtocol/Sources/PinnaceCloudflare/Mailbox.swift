import Foundation

/// The D1 database every device signed in to the account shares to connect from afar (v1.md section 11): a phone
/// leaves an offer in it for a Mac, and the Mac its answer. Only a Mac makes or deletes it; a phone only finds it.
public struct Mailbox: Codable, Sendable {
  public static let databaseName = "pinnace"
  /// How long a signal waits for its recipient before any device's next take clears it away: longer than a phone
  /// waits for an answer.
  public static let signalLifetime = 300

  public let account: CloudflareAPI.Account
  public let database: CloudflareAPI.Database

  /// The mailbox a Mac made in the first account the sign-in can see, the account a Mac sets up in; nil when no Mac
  /// has made one yet.
  public static func find(api: CloudflareAPI) async throws -> Mailbox? {
    guard let account = try await api.accounts().first else { throw CloudflareError.noAccount }
    return try await api.database(named: databaseName, in: account).map { Mailbox(account: account, database: $0) }
  }

  /// Takes the signals waiting for `recipient` out of the mailbox, oldest first, in one request: one statement
  /// deletes them, and with them any signal older than `signalLifetime`, which no one is coming for.
  public func takeSignals(for recipient: String, api: CloudflareAPI) async throws -> [Signal] {
    let rows: [Signal] = try await api.query(
      "DELETE FROM signal WHERE recipient = ?1 OR created < unixepoch() - \(Self.signalLifetime) "
        + "RETURNING id, sender, recipient, body",
      [recipient], in: database, of: account
    )
    return rows.filter { $0.recipient == recipient }.sorted { $0.id < $1.id }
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
  public func register(_ host: Host, iceServers: [IceServers.Server], api: CloudflareAPI) async throws {
    let _: [NoRow] = try await api.query(Self.schema, in: database, of: account)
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

  /// The STUN and TURN servers the Mac known by `key` listed for reaching it; nil when it isn't listed.
  public func iceServers(of key: String, api: CloudflareAPI) async throws -> [IceServers.Server]? {
    let rows: [IceServersRow] = try await api.query(
      "SELECT iceServers FROM host WHERE key = ?1", [key], in: database, of: account
    )
    return try rows.first.map { try JSONDecoder().decode([IceServers.Server].self, from: Data($0.iceServers.utf8)) }
  }

  /// Takes the Mac known by `key` off the list.
  public func unregister(_ key: String, api: CloudflareAPI) async throws {
    let _: [NoRow] = try await api.query("DELETE FROM host WHERE key = ?1", [key], in: database, of: account)
  }

  /// The Macs that can be asked through the mailbox, leaving out a row it can't read.
  public func hosts(api: CloudflareAPI) async throws -> [Host] {
    let rows: [Host.Row] = try await api.query("SELECT key, name, addresses FROM host", in: database, of: account)
    return rows.compactMap(Host.init)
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

  /// A Mac listed in the mailbox (v1.md section 11), as it last said: its device key, its computer name, and where it
  /// answers on its own network, at most 3 names or IP addresses.
  public struct Host: Sendable, Hashable {
    public let key: String
    public let name: String
    public let addresses: [String]

    public init(key: String, name: String, addresses: [String]) {
      self.key = key
      self.name = name
      self.addresses = Array(addresses.prefix(3))
    }

    /// Nil when `addresses` isn't a JSON array of strings.
    init?(_ row: Row) {
      guard let addresses = try? JSONDecoder().decode([String].self, from: Data(row.addresses.utf8)) else { return nil }
      self.init(key: row.key, name: row.name, addresses: addresses)
    }

    /// A row as D1 gives it, with `addresses` still JSON text.
    struct Row: Decodable {
      let key: String
      let name: String
      let addresses: String
    }
  }
}

/// A message one device left in the mailbox for another, both named by their device keys.
public struct Signal: Decodable, Sendable {
  public let id: Int
  public let sender: String
  public let recipient: String
  public let body: String

  /// What the body says, or nil when it can't be read, which the recipient ignores (v1.md section 11): not JSON, a
  /// `type` it doesn't know, or a field missing or of the wrong kind.
  public var content: SignalBody? {
    try? JSONDecoder().decode(SignalBody.self, from: Data(body.utf8))
  }
}

/// A signal's body (v1.md section 11), one JSON object whose `type` says which. Both carry the same fields.
public enum SignalBody: Sendable, Equatable {
  /// From a client, opening an attempt.
  case offer(Ice)
  /// From the host, to the offer.
  case answer(Ice)

  /// One end's side of an attempt: the attempt it belongs to, the end's ICE credentials, all its candidates, and its NAT mapping.
  public struct Ice: Codable, Sendable, Equatable {
    public let attempt: String
    public let ufrag: String
    public let pwd: String
    public let candidates: [String]
    public let nat: Mapping

    public init(attempt: String, ufrag: String, pwd: String, candidates: [String], nat: Mapping) {
      self.attempt = attempt
      self.ufrag = ufrag
      self.pwd = pwd
      self.candidates = candidates
      self.nat = nat
    }
  }

  /// How an end's NAT maps its sockets, as the STUN servers saw it: which end sprays and which probes when one NAT is
  /// symmetric (section 11).
  public enum Mapping: String, Codable, Sendable {
    case independent, dependent, unknown
  }

  /// A new attempt's id: 16 random bytes as lowercase hex.
  public static func newAttempt() -> String {
    var generator = SystemRandomNumberGenerator()
    return (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator)) }.joined()
  }
}

extension SignalBody: Codable {
  private enum Kind: String, Codable {
    case offer, answer
  }

  private enum CodingKeys: String, CodingKey {
    case type
  }

  // The fields sit beside `type` in the same object, so each case's struct reads and writes the whole of it.
  public init(from decoder: Decoder) throws {
    let ice = try Ice(from: decoder)
    switch try decoder.container(keyedBy: CodingKeys.self).decode(Kind.self, forKey: .type) {
    case .offer: self = .offer(ice)
    case .answer: self = .answer(ice)
    }
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .offer(let ice):
      try container.encode(Kind.offer, forKey: .type)
      try ice.encode(to: encoder)
    case .answer(let ice):
      try container.encode(Kind.answer, forKey: .type)
      try ice.encode(to: encoder)
    }
  }
}
