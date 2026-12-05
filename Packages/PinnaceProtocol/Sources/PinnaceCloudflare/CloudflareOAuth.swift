import CryptoKit
import Foundation

/// Signs in to the person's Cloudflare account with the Authorization Code flow and PKCE, which Cloudflare requires of
/// native apps: there is no client secret, and the code comes back to a redirect the OAuth client registers (RFC 8252),
/// a listener on 127.0.0.1 on the Mac, and on the phone an https URL that hands the redirect on to the app's own scheme
/// (Cloudflare takes no other scheme). The client must allow the `refresh_token` grant and the `offline_access` scope,
/// or every sign-in lasts only as long as its first access token.
public struct CloudflareOAuth: Sendable {
  public struct Permission: Sendable {
    public let symbol: String
    public let title: LocalizedStringResource
    public let detail: LocalizedStringResource
  }

  /// Unified OAuth scopes shared by Host and Client: account discovery & usage analytics, D1 signaling, Realtime TURN,
  /// and refresh tokens.
  public static let defaultScopes = [
    "account-settings.read", "account-analytics.read", "d1.read", "d1.write", "realtime.read", "realtime.write",
    "offline_access",
  ]

  /// What the scopes let Pinnace do, for the person to read before signing in.
  public static let permissions: [Permission] = [
    Permission(
      symbol: "cylinder.split.1x2",
      title: .Cloudflare.permissionD1Title,
      detail: .Cloudflare.permissionD1Detail
    ),
    Permission(
      symbol: "arrow.triangle.branch",
      title: .Cloudflare.permissionRealtimeTitle,
      detail: .Cloudflare.permissionRealtimeDetail
    ),
    Permission(
      symbol: "chart.bar",
      title: .Cloudflare.permissionAccountTitle,
      detail: .Cloudflare.permissionAccountDetail
    ),
    Permission(
      symbol: "arrow.clockwise.circle",
      title: .Cloudflare.permissionOfflineTitle,
      detail: .Cloudflare.permissionOfflineDetail
    ),
  ]

  /// What Cloudflare's free plan includes of what Pinnace uses.
  public static let freeTierSummary: LocalizedStringResource = .Cloudflare.freeTierSummary

  public let clientID: String
  public let scopes: [String]

  static let authorizeEndpoint = URL(string: "https://dash.cloudflare.com/oauth2/auth")!
  static let tokenEndpoint = URL(string: "https://dash.cloudflare.com/oauth2/token")!
  static let revokeEndpoint = URL(string: "https://dash.cloudflare.com/oauth2/revoke")!

  public init(clientID: String, scopes: [String] = Self.defaultScopes) {
    self.clientID = clientID
    self.scopes = scopes
  }

  /// Signs in with the redirect to 127.0.0.1: `open` shows the person Cloudflare's consent page in their browser, and
  /// the tokens come once they allow it. Waits until then; cancelling the task gives up.
  public func signIn(open: @Sendable (URL) -> Void) async throws -> CloudflareTokens {
    let redirect = try await LoopbackRedirect.start()
    defer { redirect.stop() }
    return try await signIn(redirect: redirect.url) { url, state in
      open(url)
      return try await redirect.query(state: state)
    }
  }

  /// Signs in with Cloudflare coming back to `redirect`, which the OAuth client must register exactly: `authorize`
  /// shows the person the consent page at the URL it is given and returns the URL the redirect ended at, such as the
  /// app's own scheme once the server at `redirect` has handed it on, with the same query.
  public func signIn(redirect: URL, authorize: (URL) async throws -> URL) async throws -> CloudflareTokens {
    try await signIn(redirect: redirect) { url, _ in
      let callback = try await authorize(url)
      let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
      return Dictionary(items.map { ($0.name, $0.value ?? "") }) { first, _ in first }
    }
  }

  /// The flow both redirects share: `callback` shows the consent page at the URL it is given, made with the state it
  /// is given, and returns the query of the redirect that came back.
  private func signIn(
    redirect: URL, callback: (URL, String) async throws -> [String: String]
  ) async throws -> CloudflareTokens {
    let verifier = Self.randomString()
    let state = Self.randomString()
    let query = try await callback(authorizeURL(redirect: redirect, challenge: Self.challenge(for: verifier), state: state), state)
    // Checked before the error too: a redirect with another state didn't come from this request.
    guard query["state"] == state else { throw CloudflareError.malformed("The redirect's state isn't this sign-in's") }
    if let error = query["error"] { throw CloudflareError.denied(query["error_description"] ?? error) }
    guard let code = query["code"] else { throw CloudflareError.malformed("The redirect has no authorization code") }
    return try await requestTokens([
      "grant_type": "authorization_code", "code": code, "redirect_uri": redirect.absoluteString,
      "code_verifier": verifier, "client_id": clientID,
    ])
  }

  /// New tokens for `tokens`, whose refresh token Cloudflare replaces with each use.
  public func refresh(_ tokens: CloudflareTokens) async throws -> CloudflareTokens {
    try await requestTokens(["grant_type": "refresh_token", "refresh_token": tokens.refreshToken, "client_id": clientID])
  }

  /// Ends the sign-in on Cloudflare's side; the refresh token takes its access tokens with it.
  public func revoke(_ tokens: CloudflareTokens) async {
    _ = try? await URLSession.shared.data(for: Self.formRequest(
      Self.revokeEndpoint, ["token": tokens.refreshToken, "token_type_hint": "refresh_token", "client_id": clientID]
    ))
  }

  func authorizeURL(redirect: URL, challenge: String, state: String) -> URL {
    Self.authorizeEndpoint.appending(queryItems: [
      URLQueryItem(name: "client_id", value: clientID),
      URLQueryItem(name: "response_type", value: "code"),
      URLQueryItem(name: "redirect_uri", value: redirect.absoluteString),
      URLQueryItem(name: "scope", value: scopes.joined(separator: " ")),
      URLQueryItem(name: "state", value: state),
      URLQueryItem(name: "code_challenge", value: challenge),
      URLQueryItem(name: "code_challenge_method", value: "S256"),
    ])
  }

  private func requestTokens(_ form: [String: String]) async throws -> CloudflareTokens {
    let (data, response) = try await URLSession.shared.data(for: Self.formRequest(Self.tokenEndpoint, form))
    let body = try? JSONDecoder().decode(TokenResponse.self, from: data)
    guard let body, (response as? HTTPURLResponse)?.statusCode == 200, let accessToken = body.access_token else {
      throw CloudflareError.denied(body?.error_description ?? body?.error ?? String(decoding: data, as: UTF8.self))
    }
    guard let refreshToken = body.refresh_token ?? form["refresh_token"] else {
      throw CloudflareError.noRefreshToken
    }
    return CloudflareTokens(
      accessToken: accessToken,
      refreshToken: refreshToken,
      expiry: Date.now.addingTimeInterval(TimeInterval(body.expires_in ?? 0))
    )
  }

  private static func formRequest(_ url: URL, _ form: [String: String]) -> URLRequest {
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    var components = URLComponents()
    components.queryItems = form.map { URLQueryItem(name: $0.key, value: $0.value) }
    // URLComponents leaves "+" alone, which a form body reads as a space.
    request.httpBody = Data((components.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
    return request
  }

  /// PKCE's S256 code challenge for `verifier` (RFC 7636 §4.2).
  static func challenge(for verifier: String) -> String {
    base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
  }

  /// 32 random bytes in base64url: 43 characters, as long as RFC 7636 asks of a verifier and enough for a state.
  static func randomString() -> String {
    var generator = SystemRandomNumberGenerator()
    return base64URL(Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }))
  }

  private static func base64URL(_ data: Data) -> String {
    data.base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  /// The token endpoint's reply, a success or an OAuth error.
  private struct TokenResponse: Decodable {
    let access_token: String?
    let refresh_token: String?
    let expires_in: Int?
    let error: String?
    let error_description: String?
  }
}

/// A sign-in to Cloudflare: the access token the API takes, and the refresh token that gets the next one.
public struct CloudflareTokens: Codable, Sendable {
  public let accessToken: String
  public let refreshToken: String
  public let expiry: Date
}

public enum CloudflareError: LocalizedError, CustomStringConvertible {
  /// Cloudflare refused a sign-in or a request, in its own words.
  case denied(String)
  /// Cloudflare's reply wasn't one Pinnace can read; `detail` says how, in English.
  case malformed(String)
  case noRefreshToken
  /// The sign-in can't be refreshed any more, as once it was revoked: the person has to sign in again.
  case signInExpired(String)
  /// The person's account has none of what Pinnace needs.
  case noAccount

  /// What went wrong, for the person; Cloudflare's own words and the details go into it as they are.
  public var message: LocalizedStringResource {
    switch self {
    case .denied(let reason): .Cloudflare.errorDenied(reason: reason)
    case .malformed(let detail): .Cloudflare.errorMalformed(detail: detail)
    case .noRefreshToken: .Cloudflare.errorNoRefreshToken
    case .signInExpired(let reason): .Cloudflare.errorSignInExpired(reason: reason)
    case .noAccount: .Cloudflare.errorNoAccount
    }
  }

  public var errorDescription: String? { String(localized: message) }

  public var description: String {
    switch self {
    case .denied(let reason): "Cloudflare refused: \(reason)"
    case .malformed(let detail): "Unexpected reply from Cloudflare: \(detail)"
    case .noRefreshToken: "Cloudflare gave no refresh token"
    case .signInExpired(let reason): "The Cloudflare sign-in expired: \(reason)"
    case .noAccount: "The Cloudflare sign-in sees no account"
    }
  }
}
