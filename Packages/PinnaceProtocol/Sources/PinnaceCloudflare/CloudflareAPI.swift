import Foundation

/// The parts of Cloudflare's API Pinnace uses, with one access token: the account, its D1 databases and its Realtime
/// TURN keys.
public struct CloudflareAPI: Sendable {
  let token: String
  static let base = URL(string: "https://api.cloudflare.com/client/v4/")!

  public struct Account: Codable, Sendable {
    public let id: String
    public let name: String
  }

  public struct Database: Codable, Sendable {
    public let uuid: String
    public let name: String
  }

  public struct TurnKey: Decodable, Sendable {
    public let uid: String
    public let name: String
    /// Given only by the request that makes the key.
    public let secret: String?
  }

  public func accounts() async throws -> [Account] {
    try await send("GET", "accounts")
  }

  public func database(named name: String, in account: Account) async throws -> Database? {
    let databases: [Database] = try await send("GET", "accounts/\(account.id)/d1/database", query: ["name": name])
    return databases.first { $0.name == name }
  }

  public func createDatabase(named name: String, in account: Account) async throws -> Database {
    try await send("POST", "accounts/\(account.id)/d1/database", body: ["name": name])
  }

  public func deleteDatabase(_ database: Database, in account: Account) async throws {
    try await delete("accounts/\(account.id)/d1/database/\(database.uuid)")
  }

  /// The rows `sql` gives, `?1`… bound to `params`. Several statements joined by semicolons run as one batch, their
  /// rows put together.
  public func query<Row: Decodable>(
    _ sql: String, _ params: [String] = [], in database: Database, of account: Account
  ) async throws -> [Row] {
    let results: [QueryResult<Row>] = try await send(
      "POST", "accounts/\(account.id)/d1/database/\(database.uuid)/query", body: Query(sql: sql, params: params)
    )
    return results.flatMap(\.results)
  }

  public func turnKeys(in account: Account) async throws -> [TurnKey] {
    try await send("GET", "accounts/\(account.id)/calls/turn_keys")
  }

  public func createTurnKey(named name: String, in account: Account) async throws -> TurnKey {
    try await send("POST", "accounts/\(account.id)/calls/turn_keys", body: ["name": name])
  }

  public func deleteTurnKey(_ uid: String, in account: Account) async throws {
    try await delete("accounts/\(account.id)/calls/turn_keys/\(uid)")
  }

  /// What a GraphQL Analytics API query gives, `variables` bound.
  public func graphQL<Result: Decodable>(_ query: String, variables: [String: String]) async throws -> Result {
    try Self.graphQLData(of: await perform("POST", "graphql", query: [:], body: JSONEncoder().encode(
      GraphQLRequest(query: query, variables: variables)
    )))
  }

  /// The data in a GraphQL reply, which has its own envelope, or the errors it gave instead.
  static func graphQLData<Result: Decodable>(of data: Data) throws -> Result {
    let reply = try? JSONDecoder().decode(GraphQLReply<Result>.self, from: data)
    if let errors = reply?.errors, !errors.isEmpty {
      throw CloudflareError.denied(errors.map(\.message).joined(separator: "；"))
    }
    guard let result = reply?.data else { throw CloudflareError.denied(String(decoding: data.prefix(500), as: UTF8.self)) }
    return result
  }

  private struct GraphQLRequest: Encodable {
    let query: String
    let variables: [String: String]
  }

  private struct GraphQLReply<Result: Decodable>: Decodable {
    let data: Result?
    let errors: [Message]?

    struct Message: Decodable {
      let message: String
    }
  }

  /// A statement's result: its rows, the only part used.
  struct QueryResult<Row: Decodable>: Decodable {
    let results: [Row]
  }

  /// A reply whose result doesn't matter.
  private struct Ignored: Decodable {}

  private struct Query: Encodable {
    let sql: String
    let params: [String]
  }

  /// Every reply comes in this envelope; `result` is null on failure and for some deletions.
  struct Envelope<Result: Decodable>: Decodable {
    let success: Bool
    let errors: [Message]
    let result: Result?

    struct Message: Decodable {
      let code: Int
      let message: String
    }
  }

  private func send<Result: Decodable>(_ method: String, _ path: String, query: [String: String] = [:]) async throws
    -> Result
  {
    try Self.required(Self.result(of: await perform(method, path, query: query, body: nil)))
  }

  private func send<Result: Decodable>(_ method: String, _ path: String, body: some Encodable) async throws -> Result {
    try Self.required(Self.result(of: await perform(method, path, query: [:], body: JSONEncoder().encode(body))))
  }

  /// Deletes what `path` names; Cloudflare's reply has nothing more than whether it did.
  private func delete(_ path: String) async throws {
    let _: Ignored? = try Self.result(of: await perform("DELETE", path, query: [:], body: nil))
  }

  private func perform(_ method: String, _ path: String, query: [String: String], body: Data?) async throws -> Data {
    var request = URLRequest(url: Self.base.appending(path: path).appending(
      queryItems: query.map { URLQueryItem(name: $0.key, value: $0.value) }
    ))
    request.httpMethod = method
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    if let body {
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.httpBody = body
    }
    return try await URLSession.shared.data(for: request).0
  }

  /// The result in a reply's envelope, or the errors Cloudflare gave instead.
  static func result<Result: Decodable>(of data: Data) throws -> Result? {
    guard let envelope = try? JSONDecoder().decode(Envelope<Result>.self, from: data) else {
      throw CloudflareError.denied(String(decoding: data.prefix(500), as: UTF8.self))
    }
    guard envelope.success else {
      throw CloudflareError.denied(envelope.errors.map { "\($0.message)（\($0.code)）" }.joined(separator: "；"))
    }
    return envelope.result
  }

  private static func required<Result>(_ result: Result?) throws -> Result {
    guard let result else { throw CloudflareError.denied("Cloudflare 的回复里没有结果") }
    return result
  }
}

/// Short-lived TURN credentials, made with a TURN key's secret on Realtime's own API rather than Cloudflare's.
public struct IceServers: Decodable, Sendable {
  public let iceServers: [Server]

  /// One STUN or TURN server in WebRTC's `RTCIceServer` form, as a Mac lists them in the mailbox too (v1.md section
  /// 11). A STUN server takes no sign-in, so it has neither `username` nor `credential`, and neither is written for it.
  public struct Server: Codable, Sendable, Equatable {
    public let urls: [String]
    public let username: String?
    public let credential: String?

    public init(urls: [String], username: String?, credential: String?) {
      self.urls = urls
      self.username = username
      self.credential = credential
    }
  }

  /// Credentials lasting `ttl`, for `key`, whose secret is needed.
  public static func generate(key: String, secret: String, ttl: Duration) async throws -> IceServers {
    var request = URLRequest(url: URL(
      string: "https://rtc.live.cloudflare.com/v1/turn/keys/\(key)/credentials/generate-ice-servers"
    )!)
    request.httpMethod = "POST"
    request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONEncoder().encode(["ttl": ttl.components.seconds])
    let (data, response) = try await URLSession.shared.data(for: request)
    guard (response as? HTTPURLResponse)?.statusCode == 201, let servers = try? JSONDecoder().decode(Self.self, from: data)
    else { throw CloudflareError.denied(String(decoding: data.prefix(500), as: UTF8.self)) }
    return servers
  }
}
