import AppKit
import Foundation
import Observation
import OSLog
import PinnaceCloudflare
import PinnaceCore
import PinnaceHostKit

private let log = Logger.host("Remote")

/// Writes the ICE and TURN libraries' records to the log under "ICE", for attempts that never connect.
private final class IceLog: LogSink {
  private let ice = Logger.host("ICE")

  func record(level: String, target: String, message: String) {
    ice.info("\(level, privacy: .public) \(target, privacy: .public): \(message, privacy: .public)")
  }
}

/// Connecting from afar through the person's own Cloudflare account: signing in, the resources it makes there, which
/// the person is shown before signing in, and watching the mailbox in it for phones asking to connect.
@Observable
final class RemoteAccess {
  enum Phase {
    case off
    /// Showing what turning it on makes in the account, for the person to agree to.
    case confirming
    case signingIn
    case settingUp
    case on(RemoteAccount)
    case turningOff
  }

  private(set) var phase = Phase.off
  private(set) var failure: String?
  private let oauth: CloudflareOAuth
  private let deviceKey: String
  private let hasSessions: () -> Bool
  /// Answers an ICE attempt on this Mac's listener with the phone's ufrag and pwd. Nil when there is no listener.
  private let answerAttempt: (IceAgent, String, String) async throws -> AnswerOutcome?
  @ObservationIgnored private var session: CloudflareSession?
  @ObservationIgnored private var work: Task<Void, Never>?
  @ObservationIgnored private var polling: Task<Void, Never>?
  /// Lists this Mac in the mailbox again at the next poll, as when the addresses it gives phones change.
  @ObservationIgnored private var relistRequested = false
  private let tokensItem: KeychainItem<CloudflareTokens>
  private let accountItem: KeychainItem<RemoteAccount>
  /// What the account used of its plan, once read, or why it couldn't be.
  private(set) var usage: Result<CloudflareUsage, Error>?
  @ObservationIgnored private var usageRead: Date?
  /// Whether the account pays for Workers, which Cloudflare doesn't tell an OAuth client: the person says.
  var paysForWorkers = UserDefaults.standard.bool(forKey: "paysForWorkers") {
    didSet { UserDefaults.standard.set(paysForWorkers, forKey: "paysForWorkers") }
  }

  /// What the sign-in may do: list the account it is in (Account Settings Read in the dashboard; without it Cloudflare
  /// lists none, not an error), read its usage (Account Analytics Read), make and use the mailbox database, make TURN
  /// keys, and last past its first hour.
  static let scopes = [
    "account-settings.read", "account-analytics.read", "d1.read", "d1.write", "realtime.read", "realtime.write",
    "offline_access",
  ]

  /// The STUN servers both ends map their NAT with (v1.md section 11), none needing a sign-in: two in mainland China and
  /// Cloudflare's, so a phone on a Chinese carrier gets at least two answers. miwifi's is left out: half its servers at
  /// 3478 never answer.
  static let stun = ["stun:stun.hitv.com:3478", "stun:stun.chat.bilibili.com:3478", "stun:stun.cloudflare.com:3478"]

  /// Nil when this build has no Cloudflare OAuth client, as an open-source build without one of its own.
  init?(
    deviceKey: String,
    hasSessions: @escaping () -> Bool,
    answerAttempt: @escaping (IceAgent, String, String) async throws -> AnswerOutcome?
  ) {
    guard let clientID = Bundle.main.object(forInfoDictionaryKey: "PinnaceCloudflareClientID") as? String,
          !clientID.isEmpty
    else { return nil }
    setLogSink(sink: IceLog())
    oauth = CloudflareOAuth(clientID: clientID, scopes: Self.scopes)
    self.deviceKey = deviceKey
    self.hasSessions = hasSessions
    self.answerAttempt = answerAttempt
    let service = (Bundle.main.bundleIdentifier ?? "PinnaceHost") + ".cloudflare"
    tokensItem = KeychainItem(service: service + ".tokens")
    accountItem = KeychainItem(service: service + ".account")
    guard let tokens = tokensItem.load(), let account = accountItem.load() else { return }
    start(account, session: makeSession(tokens))
  }

  /// Gives phones on the account this Mac's current addresses within a poll, instead of at the next hourly listing.
  func relist() {
    relistRequested = true
  }

  func confirm() {
    failure = nil
    phase = .confirming
  }

  func cancel() {
    work?.cancel()
    phase = .off
  }

  /// Signs in in the browser, then finds or makes the resources the person agreed to.
  func turnOn() {
    phase = .signingIn
    failure = nil
    work = Task {
      do {
        let tokens = try await oauth.signIn { url in Task { @MainActor in NSWorkspace.shared.open(url) } }
        NSApp.activate()
        phase = .settingUp
        let session = makeSession(tokens)
        tokensItem.save(tokens)
        let account = try await RemoteAccount.setUp(api: session.api(), deviceKey: deviceKey)
        accountItem.save(account)
        log.notice("Remote access on in account \(account.account.id), database \(account.database.uuid)")
        start(account, session: session)
      } catch is CancellationError {
        phase = .off
      } catch {
        log.error("Turning remote access on failed: \(error.localizedDescription)")
        failure = error.localizedDescription
        phase = .off
      }
    }
  }

  /// Takes this Mac's TURN key away, and the mailbox too when `deletingDatabase`, then signs out.
  func turnOff(deletingDatabase: Bool) {
    guard case .on(let account) = phase, let session else { return }
    polling?.cancel()
    phase = .turningOff
    work = Task {
      do {
        try await account.tearDown(api: session.api(), deviceKey: deviceKey, deletingDatabase: deletingDatabase)
      } catch {
        failure = "没能删除 Cloudflare 账号中的资源（\(error.localizedDescription)），可在 Cloudflare 控制台中手动删除"
      }
      await session.revoke()
      signOut()
    }
  }

  /// Reads the account's usage again, unless it was read in the last minute: Cloudflare's counts run minutes behind.
  func refreshUsage() {
    guard case .on(let account) = phase, let session, usageRead.map({ $0.timeIntervalSinceNow < -60 }) ?? true else {
      return
    }
    usageRead = .now
    Task {
      do {
        let read = try await CloudflareUsage.fetch(in: account.account, api: session.api())
        log.notice(
          "Usage: D1 \(read.rowsReadToday, privacy: .public) read, \(read.rowsWrittenToday, privacy: .public) written today; TURN \(read.turnEgressThisMonth, privacy: .public) bytes this month"
        )
        usage = .success(read)
      } catch {
        log.error("Reading Cloudflare usage failed: \(error.localizedDescription, privacy: .public)")
        usage = .failure(error)
      }
    }
  }

  private func makeSession(_ tokens: CloudflareTokens) -> CloudflareSession {
    let session = CloudflareSession(oauth: oauth, tokens: tokens) { [tokensItem] in tokensItem.save($0) }
    self.session = session
    return session
  }

  private func start(_ account: RemoteAccount, session: CloudflareSession) {
    phase = .on(account)
    polling = Task { await poll(account, session: session) }
  }

  private func signOut() {
    polling?.cancel()
    tokensItem.delete()
    accountItem.delete()
    session = nil
    usage = nil
    usageRead = nil
    phase = .off
  }

  /// Takes the signals left for this Mac, until signed out. A phone asking to connect waits for the next poll, so it
  /// comes every 2 s; while a phone is connected, every 30 s, as a second one seldom comes. Nothing polls while the Mac
  /// sleeps. First this Mac lists itself in the mailbox with fresh TURN credentials, for phones signed in to the account
  /// to find and relay with, trying again each poll until it has, and again every hour, as the credentials last 24.
  /// Until it has, it answers no one: an answer without a relay can't reach a phone on a carrier's NAT.
  private func poll(_ account: RemoteAccount, session: CloudflareSession) async {
    var servers: [IceServers.Server] = []
    var listed: ContinuousClock.Instant?
    while !Task.isCancelled {
      do {
        if relistRequested || listed.map({ ContinuousClock.now - $0 >= .seconds(3600) }) ?? true {
          relistRequested = false
          servers = try await iceServers(for: account.turnKey)
          let own = Mailbox.Host(key: deviceKey, name: LocalMac.name, addresses: LocalMac.addresses)
          try await account.mailbox.register(own, iceServers: servers, api: session.api())
          listed = .now
        }
        for signal in try await account.mailbox.takeSignals(for: deviceKey, api: session.api()) {
          guard case .offer(let offer)? = signal.content else { continue }
          Task { [servers] in await answer(offer, from: signal.sender, servers: servers, account: account, session: session) }
        }
        failure = nil
      } catch CloudflareError.signInExpired(let reason) {
        log.error("Cloudflare sign-in expired: \(reason)")
        signOut()
        failure = CloudflareError.signInExpired(reason).localizedDescription
        return
      } catch {
        log.error("Polling the mailbox failed: \(error.localizedDescription)")
        failure = "检查连接请求失败：\(error.localizedDescription)"
      }
      try? await Task.sleep(for: hasSessions() ? .seconds(30) : .seconds(2))
    }
  }

  /// Answers an offer: gathers this Mac's candidates with `servers`, the ones it lists, gives the listener the phone's
  /// candidates and the agent, then leaves the answer for the phone. Without a listener nothing is left, so the phone
  /// gives up after 60 seconds.
  private func answer(
    _ offer: SignalBody.Ice, from phone: String, servers: [IceServers.Server], account: RemoteAccount,
    session: CloudflareSession
  ) async {
    do {
      let agent = try await IceAgent.gather(servers: servers.flatMap { server in
        server.urls.map { IceServer(url: $0, username: server.username ?? "", credential: server.credential ?? "") }
      })
      let candidates = try await agent.candidates()
      let credentials = try await agent.credentials()
      let mapping = try await agent.mapping()
      try await agent.addRemote(candidates: offer.candidates, mapping: offer.nat.core)
      log.notice("Attempt \(offer.attempt.prefix(8), privacy: .public) offers \(Self.describe(offer.candidates), privacy: .public), NAT \(offer.nat.rawValue, privacy: .public); answers with \(Self.describe(candidates), privacy: .public), NAT \(String(describing: mapping), privacy: .public)")
      guard let outcome = try await answerAttempt(agent, offer.ufrag, offer.pwd) else { return }
      let answer = SignalBody.Ice(
        attempt: offer.attempt, ufrag: credentials.ufrag, pwd: credentials.pwd, candidates: candidates,
        nat: SignalBody.Mapping(mapping)
      )
      try await account.mailbox.send(.answer(answer), from: deviceKey, to: phone, api: session.api())
      log.notice("Answered attempt \(offer.attempt.prefix(8), privacy: .public) from \(phone.prefix(8), privacy: .public)")
      let pair = try await outcome.wait()
      log.notice("Attempt \(offer.attempt.prefix(8), privacy: .public) connected: \(pair, privacy: .public)")
    } catch {
      log.error("Attempt \(offer.attempt.prefix(8), privacy: .public) from \(phone.prefix(8), privacy: .public) failed: \(String(describing: error), privacy: .public)")
    }
  }

  /// Counts candidate lines by their type, as in "host 3, srflx 1, relay 0".
  private static func describe(_ candidates: [String]) -> String {
    let types = candidates.compactMap { line in
      line.split(separator: " ").drop { $0 != "typ" }.dropFirst().first.map(String.init)
    }
    return Dictionary(grouping: types, by: \.self)
      .sorted { $0.key < $1.key }
      .map { "\($0.key) \($0.value.count)" }
      .joined(separator: ", ")
  }

  /// The STUN servers, and this Mac's TURN servers with credentials from its TURN key lasting 24 hours, their UDP URLs
  /// only (v1.md section 11).
  private func iceServers(for key: RemoteAccount.TurnKey) async throws -> [IceServers.Server] {
    let made = try await IceServers.generate(key: key.uid, secret: key.secret, ttl: .seconds(86_400))
    let turn = made.iceServers.map { server in
      IceServers.Server(
        urls: server.urls.filter { $0.hasPrefix("turn:") && $0.contains("transport=udp") },
        username: server.username, credential: server.credential
      )
    }
    return [IceServers.Server(urls: Self.stun, username: nil, credential: nil)] + turn.filter { !$0.urls.isEmpty }
  }
}

extension SignalBody.Mapping {
  /// The core's mapping as the signal carries it.
  init(_ mapping: PinnaceCore.Mapping) {
    self = switch mapping {
    case .independent: .independent
    case .dependent: .dependent
    case .unknown: .unknown
    }
  }

  /// The signal's mapping as the core takes it.
  var core: PinnaceCore.Mapping {
    switch self {
    case .independent: .independent
    case .dependent: .dependent
    case .unknown: .unknown
    }
  }
}
