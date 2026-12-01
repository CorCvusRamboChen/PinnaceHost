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

  static let schema = """
    CREATE TABLE IF NOT EXISTS signal (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      recipient TEXT NOT NULL,
      sender TEXT NOT NULL,
      body TEXT NOT NULL,
      created INTEGER NOT NULL
    );
    CREATE INDEX IF NOT EXISTS signal_recipient ON signal (recipient);
    CREATE INDEX IF NOT EXISTS signal_created ON signal (created)
    """

  /// A statement's rows when it gives none that matter.
  struct NoRow: Decodable {}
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

/// A signal's body (v1.md section 11), one JSON object whose `type` says which. Every signal of one connection attempt
/// carries its `attempt`.
public enum SignalBody: Sendable, Equatable {
  /// From a client, opening an attempt.
  case offer(Offer)
  /// From the host, to the offer.
  case answer(Answer)
  /// From either end, more candidates for an attempt under way.
  case candidates(Candidates)

  public struct Offer: Codable, Sendable, Equatable {
    public let attempt: String
    public let ufrag: String
    public let pwd: String
    public let candidates: [String]

    public init(attempt: String, ufrag: String, pwd: String, candidates: [String]) {
      self.attempt = attempt
      self.ufrag = ufrag
      self.pwd = pwd
      self.candidates = candidates
    }
  }

  public struct Answer: Codable, Sendable, Equatable {
    public let attempt: String
    public let ufrag: String
    public let pwd: String
    public let candidates: [String]
    public let iceServers: [IceServer]

    public init(attempt: String, ufrag: String, pwd: String, candidates: [String], iceServers: [IceServer]) {
      self.attempt = attempt
      self.ufrag = ufrag
      self.pwd = pwd
      self.candidates = candidates
      self.iceServers = iceServers
    }
  }

  public struct Candidates: Codable, Sendable, Equatable {
    public let attempt: String
    public let candidates: [String]

    public init(attempt: String, candidates: [String]) {
      self.attempt = attempt
      self.candidates = candidates
    }
  }

  /// A STUN or TURN server the host lets the client use for one attempt, in WebRTC's `RTCIceServer` form. A STUN server
  /// takes no sign-in, so Cloudflare gives it neither `username` nor `credential`, and neither is sent for it.
  public struct IceServer: Codable, Sendable, Equatable {
    public let urls: [String]
    public let username: String?
    public let credential: String?

    public init(urls: [String], username: String?, credential: String?) {
      self.urls = urls
      self.username = username
      self.credential = credential
    }
  }

  public var attempt: String {
    switch self {
    case .offer(let offer): offer.attempt
    case .answer(let answer): answer.attempt
    case .candidates(let candidates): candidates.attempt
    }
  }

  /// A new attempt's id: 16 random bytes as lowercase hex.
  public static func newAttempt() -> String {
    var generator = SystemRandomNumberGenerator()
    return (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator)) }.joined()
  }
}

extension SignalBody: Codable {
  private enum Kind: String, Codable {
    case offer, answer, candidates
  }

  private enum CodingKeys: String, CodingKey {
    case type
  }

  // The fields sit beside `type` in the same object, so each case's struct reads and writes the whole of it.
  public init(from decoder: Decoder) throws {
    switch try decoder.container(keyedBy: CodingKeys.self).decode(Kind.self, forKey: .type) {
    case .offer: self = .offer(try Offer(from: decoder))
    case .answer: self = .answer(try Answer(from: decoder))
    case .candidates: self = .candidates(try Candidates(from: decoder))
    }
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .offer(let offer):
      try container.encode(Kind.offer, forKey: .type)
      try offer.encode(to: encoder)
    case .answer(let answer):
      try container.encode(Kind.answer, forKey: .type)
      try answer.encode(to: encoder)
    case .candidates(let candidates):
      try container.encode(Kind.candidates, forKey: .type)
      try candidates.encode(to: encoder)
    }
  }
}
