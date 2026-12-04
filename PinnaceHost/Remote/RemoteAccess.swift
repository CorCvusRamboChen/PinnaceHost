import AppKit
import Foundation
import Observation
import OSLog
import PinnaceCloudflare
import PinnaceHostKit
import PinnaceProtocol

private let log = Logger.host("Remote")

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
  private let responder: AfarResponder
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

  /// Nil when this build has no Cloudflare OAuth client, as an open-source build without one of its own.
  init?(
    deviceKey: String,
    hasSessions: @escaping () -> Bool,
    responder: AfarResponder
  ) {
    guard let clientID = Bundle.main.object(forInfoDictionaryKey: "PinnaceCloudflareClientID") as? String,
          !clientID.isEmpty
    else { return nil }
    oauth = CloudflareOAuth(clientID: clientID, scopes: Self.scopes)
    self.deviceKey = deviceKey
    self.hasSessions = hasSessions
    self.responder = responder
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

  /// Takes the signals left for this Mac, until signed out. A phone asking to connect through D1 waits for the next
  /// poll, so it comes every 5 s while idle; while a phone is connected, every 30 s, as a second one seldom comes.
  /// Nothing polls while the Mac sleeps. First this Mac lists itself in the mailbox with fresh TURN credentials, for
  /// phones signed in to the account to find and relay with, trying again each poll until it has, and again every hour,
  /// as the credentials last 24.
  private func poll(_ account: RemoteAccount, session: CloudflareSession) async {
    var servers: [IceServerEntry] = []
    var listed: ContinuousClock.Instant?
    while !Task.isCancelled {
      do {
        if relistRequested || listed.map({ ContinuousClock.now - $0 >= .seconds(3600) }) ?? true {
          relistRequested = false
          servers = [StunServers.entry] + (try await turnServers(for: account.turnKey))
          let own = Mailbox.Host(key: deviceKey, name: LocalMac.name, addresses: LocalMac.addresses)
          try await account.mailbox.register(own, iceServers: servers, api: session.api())
          listed = .now
        }
        for signal in try await account.mailbox.takeSignals(for: deviceKey, api: session.api()) {
          guard case .offer(let offer)? = signal.content else { continue }
          let responder = self.responder
          let deviceKey = self.deviceKey
          let sender = signal.sender
          Task { [servers] in
            await responder.respond(to: offer, from: sender, via: "cloudflare", servers: servers) { answer in
              try await account.mailbox.send(.answer(answer), from: deviceKey, to: sender, api: session.api())
            }
          }
        }
        failure = nil
      } catch is CancellationError {
        return
      } catch let urlError as URLError where urlError.code == .cancelled {
        return
      } catch CloudflareError.signInExpired(let reason) {
        log.error("Cloudflare sign-in expired: \(reason)")
        signOut()
        failure = CloudflareError.signInExpired(reason).localizedDescription
        return
      } catch {
        log.error("Polling the mailbox failed: \(error.localizedDescription)")
        failure = "检查连接请求失败：\(error.localizedDescription)"
      }
      try? await Task.sleep(for: hasSessions() ? .seconds(30) : .seconds(5))
    }
  }

  /// This Mac's TURN servers with credentials from its TURN key lasting 24 hours, their UDP URLs only (v1.md section
  /// 11).
  private func turnServers(for key: RemoteAccount.TurnKey) async throws -> [IceServerEntry] {
    let made = try await IceServers.generate(key: key.uid, secret: key.secret, ttl: .seconds(86_400))
    return made.iceServers
      .map { server in
        IceServerEntry(
          urls: server.urls.filter { $0.hasPrefix("turn:") && $0.contains("transport=udp") },
          username: server.username, credential: server.credential
        )
      }
      .filter { !$0.urls.isEmpty }
  }
}
