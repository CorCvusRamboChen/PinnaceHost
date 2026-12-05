import Foundation

/// A sign-in kept current: hands out the API with an access token that hasn't expired, refreshing it first when it
/// is about to. Cloudflare replaces the refresh token with each use, so every refresh goes to `saved` to be kept.
public actor CloudflareSession {
  public let oauth: CloudflareOAuth
  public private(set) var tokens: CloudflareTokens
  private let saved: @Sendable (CloudflareTokens) -> Void
  /// The refresh under way, which every caller meanwhile waits for: a second one would spend a refresh token the
  /// first already used up.
  private var refreshing: Task<CloudflareTokens, Error>?

  public init(oauth: CloudflareOAuth, tokens: CloudflareTokens, saved: @escaping @Sendable (CloudflareTokens) -> Void) {
    self.oauth = oauth
    self.tokens = tokens
    self.saved = saved
  }

  public func api() async throws -> CloudflareAPI {
    if tokens.expiry > Date.now.addingTimeInterval(60) { return CloudflareAPI(token: tokens.accessToken) }
    let refresh = refreshing ?? Task { [oauth, tokens] in try await oauth.refresh(tokens) }
    refreshing = refresh
    let result = await refresh.result
    refreshing = nil
    // Cloudflare turning the refresh token down ends the sign-in; a failed connection only this attempt.
    let fresh = try result.mapError { error -> any Error in
      switch error {
      case CloudflareError.denied(let reason), CloudflareError.malformed(let reason):
        CloudflareError.signInExpired(reason)
      case let error as CloudflareError: CloudflareError.signInExpired(error.description)
      default: error
      }
    }.get()
    tokens = fresh
    saved(fresh)
    return CloudflareAPI(token: fresh.accessToken)
  }

  /// Signs out on Cloudflare's side.
  public func revoke() async {
    await oauth.revoke(tokens)
  }
}
