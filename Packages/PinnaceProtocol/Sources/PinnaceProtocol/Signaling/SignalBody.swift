import Foundation

/// One STUN or TURN server in WebRTC's `RTCIceServer` form, as listed by a host for reaching it from afar (v1.md
/// section 11). A STUN server takes no sign-in, so it has neither `username` nor `credential`.
public struct IceServerEntry: Codable, Sendable, Equatable, Hashable {
  public let urls: [String]
  public let username: String?
  public let credential: String?

  public init(urls: [String], username: String? = nil, credential: String? = nil) {
    self.urls = urls
    self.username = username
    self.credential = credential
  }
}

/// Public STUN servers both ends map their NAT with (v1.md section 11), none needing a sign-in: two in mainland China
/// and Cloudflare's, so a device on a Chinese carrier gets at least two answers from distinct IPs.
public enum StunServers {
  public static let defaults = ["hitv.com", "chat.bilibili.com", "cloudflare.com"].map { "stun:stun.\($0):3478" }
  public static let entry = IceServerEntry(urls: defaults)
}

extension [IceServerEntry] {
  /// One entry per kind: every STUN URL once, in one entry, then each TURN entry, so two lists merged for one
  /// attempt (say the public STUN servers and a host's D1 listing, which repeats them) map the NAT once per server.
  public func merged() -> [IceServerEntry] {
    var stun: [String] = []
    var turn: [IceServerEntry] = []
    for entry in self {
      for url in entry.urls where url.hasPrefix("stun:") && !stun.contains(url) { stun.append(url) }
      let relays = entry.urls.filter { $0.hasPrefix("turn:") || $0.hasPrefix("turns:") }
      if !relays.isEmpty, entry.username != nil, entry.credential != nil {
        let relay = IceServerEntry(urls: relays, username: entry.username, credential: entry.credential)
        if !turn.contains(relay) { turn.append(relay) }
      }
    }
    return (stun.isEmpty ? [] : [IceServerEntry(urls: stun)]) + turn
  }

  /// Whether the list has a TURN server with a sign-in, which is all a relay candidate needs.
  public var hasRelay: Bool {
    contains { $0.username != nil && $0.credential != nil && $0.urls.contains { $0.hasPrefix("turn:") } }
  }
}

/// A signal's body (v1.md section 11), one JSON object whose `type` says which, traded through any signaling channel
/// (CloudKit, a Cloudflare D1 mailbox, or a hosted service). Both cases carry the same fields.
public enum SignalBody: Sendable, Equatable {
  /// How long an uncollected signal lives in a mailbox before cleanup clears it away, in seconds.
  public static let lifetime = 300

  /// From a client, opening an attempt.
  case offer(Ice)
  /// From the host, answering the offer.
  case answer(Ice)

  /// One end's side of an attempt: the attempt it belongs to, the end's ICE credentials, all its candidates, and its
  /// NAT mapping.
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

    /// Whether the end gathered relay candidates. Relaying is relay to relay, so only then is it worth the other end
    /// asking its TURN server for one of its own.
    public var hasRelayCandidates: Bool {
      candidates.contains { $0.contains(" typ relay") }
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

/// One decoded signal delivered to its recipient, carrying the sender's device key and the signal body.
public struct SignalEnvelope: Sendable, Equatable {
  public let sender: String
  public let body: SignalBody

  public init(sender: String, body: SignalBody) {
    self.sender = sender
    self.body = body
  }
}
