import Foundation
import PinnaceProtocol
import Testing
@testable import PinnaceCloudflare

struct CloudflareOAuthTests {
  @Test func challengeMatchesRFC7636() {
    #expect(CloudflareOAuth.challenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk") == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
  }

  @Test func randomStringIsAVerifier() {
    let verifier = CloudflareOAuth.randomString()
    #expect(verifier.count == 43)
    #expect(verifier.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
    #expect(verifier != CloudflareOAuth.randomString())
  }

  @Test func authorizeURL() throws {
    let oauth = CloudflareOAuth(clientID: "client", scopes: ["d1.write", "offline_access"])
    let url = oauth.authorizeURL(redirect: URL(string: "http://127.0.0.1:5000")!, challenge: "challenge", state: "state")
    let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
    let query = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    #expect(url.absoluteString.hasPrefix("https://dash.cloudflare.com/oauth2/auth?"))
    #expect(query == [
      "client_id": "client", "response_type": "code", "redirect_uri": "http://127.0.0.1:5000",
      "scope": "d1.write offline_access", "state": "state", "code_challenge": "challenge", "code_challenge_method": "S256",
    ])
  }

  @Test func webRedirectGoesIntoTheRequest() async throws {
    let oauth = CloudflareOAuth(clientID: "client", scopes: ["d1.read"])
    let redirect = URL(string: "https://example.com/oauth")!
    // A callback that doesn't carry the request's state ends the sign-in before any token request.
    let shown = Shown()
    await #expect(throws: CloudflareError.self) {
      try await oauth.signIn(redirect: redirect) { url in
        await shown.set(url)
        return URL(string: "https://example.com/oauth?code=c&state=other")!
      }
    }
    let url = try #require(await shown.url)
    let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
    #expect(items.first { $0.name == "redirect_uri" }?.value == "https://example.com/oauth")
  }

  @Test func webRedirectReportsDenial() async throws {
    let oauth = CloudflareOAuth(clientID: "client", scopes: ["d1.read"])
    let error = await #expect(throws: CloudflareError.self) {
      try await oauth.signIn(redirect: URL(string: "https://example.com/oauth")!) { url in
        let state = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value
        var callback = URLComponents(string: "https://example.com/oauth")!
        callback.queryItems = [
          URLQueryItem(name: "error", value: "access_denied"),
          URLQueryItem(name: "error_description", value: "The resource owner denied the request"),
          URLQueryItem(name: "state", value: state),
        ]
        return callback.url!
      }
    }
    guard case .denied(let reason)? = error else {
      Issue.record("Expected a denial, got \(String(describing: error))")
      return
    }
    #expect(reason == "The resource owner denied the request")
    // Cloudflare's own words go into the sentence the person reads, whatever its language.
    #expect(String(localized: CloudflareError.denied(reason).message).contains(reason))
  }

  /// The authorize URL a sign-in showed, kept across the closure's isolation.
  private actor Shown {
    var url: URL?
    func set(_ url: URL) { self.url = url }
  }
}

struct SignalBodyTests {
  @Test func offerRoundTrips() throws {
    let offer = SignalBody.offer(.init(
      attempt: "00112233445566778899aabbccddeeff", ufrag: "abcd", pwd: "0123456789abcdefghijkl",
      candidates: ["candidate:1 1 udp 2130706431 192.168.1.20 61234 typ host"],
      nat: .dependent
    ))
    let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(offer)) as? [String: Any]
    #expect(json?["type"] as? String == "offer")
    #expect(json?["attempt"] as? String == "00112233445566778899aabbccddeeff")
    #expect(Set(json?.keys.map { $0 } ?? []) == ["type", "attempt", "ufrag", "pwd", "candidates", "nat"])
    #expect(json?["nat"] as? String == "dependent")
    #expect(try JSONDecoder().decode(SignalBody.self, from: JSONEncoder().encode(offer)) == offer)
  }

  @Test func readsAnAnswer() throws {
    let body = """
      {"type":"answer","attempt":"aa","ufrag":"wxyz","pwd":"0123456789abcdefghijkl","candidates":["c"],
       "nat":"independent","later":true}
      """
    let signal = SignalRow(id: 1, sender: "mac", recipient: "phone", body: body)
    #expect(signal.envelope?.body == .answer(.init(attempt: "aa", ufrag: "wxyz", pwd: "0123456789abcdefghijkl", candidates: ["c"],
      nat: .independent
    )))
  }

  @Test func iceServersRoundTrip() throws {
    let json = Data("""
      [{"urls":["stun:stun.cloudflare.com:3478"]},
       {"urls":["turn:turn.cloudflare.com:3478?transport=udp"],"username":"u","credential":"c"}]
      """.utf8)
    let servers = try JSONDecoder().decode([IceServerEntry].self, from: json)
    #expect(servers.map(\.username) == [nil, "u"])
    #expect(servers.last?.credential == "c")
    let stun = try JSONSerialization.jsonObject(with: JSONEncoder().encode(servers[0])) as? [String: Any]
    #expect(stun?.keys.sorted() == ["urls"])
  }

  @Test func ignoresWhatItCantRead() {
    for body in [
      "not json",
      #"{"type":"bye","attempt":"aa"}"#,
      #"{"type":"offer","attempt":"aa","ufrag":"abcd","candidates":[]}"#,
      #"{"type":"answer","attempt":7,"ufrag":"wxyz","pwd":"p","candidates":[]}"#,
      #"{"type":"answer","attempt":"aa","ufrag":"wxyz","pwd":"p","candidates":[]}"#,
      #"{"type":"answer","attempt":"aa","ufrag":"wxyz","pwd":"p","candidates":[],"nat":"cone"}"#,
    ] {
      #expect(SignalRow(id: 1, sender: "a", recipient: "b", body: body).envelope == nil)
    }
  }

  @Test func attemptIsSixteenBytesOfHex() {
    let attempt = SignalBody.newAttempt()
    #expect(attempt.count == 32)
    #expect(attempt.allSatisfy { "0123456789abcdef".contains($0) })
    #expect(attempt != SignalBody.newAttempt())
  }
}

struct LoopbackRedirectTests {
  @Test func readsTheRedirectQuery() {
    let request = "GET /?code=abc%2Bd&state=xyz HTTP/1.1\r\nHost: 127.0.0.1:5000\r\n\r\n"
    #expect(LoopbackRedirect.query(inRequest: request) == ["code": "abc+d", "state": "xyz"])
  }

  @Test func ignoresRequestsWithoutAQuery() {
    #expect(LoopbackRedirect.query(inRequest: "GET /favicon.ico HTTP/1.1\r\n\r\n") == nil)
    #expect(LoopbackRedirect.query(inRequest: "POST /?code=a HTTP/1.1\r\n\r\n") == nil)
  }

  @Test func catchesTheRedirect() async throws {
    let redirect = try await LoopbackRedirect.start()
    defer { redirect.stop() }
    async let query = redirect.query(state: "s")
    let (data, _) = try await URLSession.shared.data(from: redirect.url.appending(queryItems: [
      URLQueryItem(name: "code", value: "c"), URLQueryItem(name: "state", value: "s"),
    ]))
    #expect(try await query == ["code": "c", "state": "s"])
    let page = String(decoding: data, as: UTF8.self)
    #expect(page.contains("<html lang=\""))
    #expect(page.contains("status-dot ok"))
  }
}

struct CloudflareAPITests {
  @Test func readsQueryRows() throws {
    let reply = Data("""
      {"success":true,"errors":[],"messages":[],"result":[
        {"success":true,"meta":{"changes":1},"results":[{"id":7,"sender":"a","recipient":"b","body":"hi"}]}
      ]}
      """.utf8)
    let results: [CloudflareAPI.QueryResult<SignalRow>]? = try CloudflareAPI.result(of: reply)
    #expect(results?.flatMap(\.results).map(\.body) == ["hi"])
  }

  @Test func readsHostRows() throws {
    let reply = Data(#"""
      {"success":true,"errors":[],"messages":[],"result":[{"success":true,"meta":{},"results":[
        {"key":"k1","name":"Studio","addresses":"[\"studio.local\",\"192.168.1.20\",\"10.0.0.2\",\"10.0.0.3\"]"},
        {"key":"k2","name":"Broken","addresses":"studio.local"}
      ]}]}
      """#.utf8)
    let results: [CloudflareAPI.QueryResult<Mailbox.HostRow>]? = try CloudflareAPI.result(of: reply)
    let hosts = (results ?? []).flatMap(\.results).compactMap(\.host)
    #expect(hosts == [AccountHost(key: "k1", name: "Studio", addresses: ["studio.local", "192.168.1.20", "10.0.0.2"])])
  }

  @Test func reportsErrors() {
    let reply = Data(#"{"success":false,"errors":[{"code":10000,"message":"Authentication error"}],"result":null}"#.utf8)
    #expect(throws: CloudflareError.self) {
      let _: [CloudflareAPI.Account]? = try CloudflareAPI.result(of: reply)
    }
  }

  @Test func readsUsage() throws {
    let reply = Data("""
      {"data":{"viewer":{"accounts":[{
        "today":[{"sum":{"rowsRead":12,"rowsWritten":3}}],
        "month":[{"sum":{"rowsRead":4500,"rowsWritten":800}}],
        "turn":[]
      }]}},"errors":null}
      """.utf8)
    let usage: CloudflareUsage.Reply = try CloudflareAPI.graphQLData(of: reply)
    let groups = try #require(usage.viewer.accounts.first)
    #expect(groups.today.first?.sum.rowsWritten == 3)
    #expect(groups.month.first?.sum.rowsRead == 4500)
    #expect(groups.turn.isEmpty)
  }

  @Test func reportsGraphQLErrors() {
    let reply = Data(#"{"data":null,"errors":[{"message":"not authorized for that account"}]}"#.utf8)
    #expect(throws: CloudflareError.self) {
      let _: CloudflareUsage.Reply = try CloudflareAPI.graphQLData(of: reply)
    }
  }

  @Test func deletionHasNoResult() throws {
    let reply = Data(#"{"success":true,"errors":[],"result":null}"#.utf8)
    let result: [CloudflareAPI.Account]? = try CloudflareAPI.result(of: reply)
    #expect(result == nil)
  }
}
