import Foundation
import OSLog
import PinnaceCore
import PinnaceHostKit
import PinnaceProtocol
import Synchronization

nonisolated private let log = Logger.host("Remote")

/// Writes the ICE and TURN libraries' records to the log under "ICE", for attempts that never connect.
nonisolated private final class IceLog: LogSink {
  static let shared = IceLog()

  private let ice = Logger.host("ICE")

  func record(level: String, target: String, message: String) {
    switch level {
    case "ERROR":
      ice.error("\(target, privacy: .public): \(message, privacy: .public)")
    case "WARN":
      ice.warning("\(target, privacy: .public): \(message, privacy: .public)")
    default:
      ice.info("\(target, privacy: .public): \(message, privacy: .public)")
    }
  }
}

/// Answers incoming ICE offers from any signaling channel (`CloudKitSignalChannel`, `RemoteAccess`, etc.),
/// deduplicating attempt IDs across wakeups so a single offer never spawns two ICE agents.
nonisolated final class AfarResponder: Sendable {
  private let answerAttempt: @Sendable (IceAgent, String, String) async throws -> AnswerOutcome?
  private let seenAttempts = Mutex<[(id: String, at: ContinuousClock.Instant)]>([])

  init(
    answerAttempt: @escaping @Sendable (IceAgent, String, String) async throws -> AnswerOutcome?
  ) {
    setLogSink(sink: IceLog.shared)
    self.answerAttempt = answerAttempt
  }

  /// Gathers candidates with `servers`, hands the agent to the QUIC listener, sends the answer over `sendAnswer`, and
  /// waits for ICE to pick a pair. Duplicate deliveries of the same `offer.attempt` are ignored.
  func respond(
    to offer: SignalBody.Ice,
    from phone: String,
    via channel: String,
    servers: [IceServerEntry],
    sendAnswer: (SignalBody.Ice) async throws -> Void
  ) async {
    guard claimAttempt(offer.attempt) else { return }
    do {
      let agent = try await IceAgent.gather(servers: servers.flatMap { server in
        server.urls.map { IceServer(url: $0, username: server.username ?? "", credential: server.credential ?? "") }
      })
      let candidates = try await agent.candidates()
      let credentials = try await agent.credentials()
      let mapping = try await agent.mapping()
      try await agent.addRemote(candidates: offer.candidates, mapping: offer.nat.core)
      log.notice(
        "Attempt \(offer.attempt.prefix(8), privacy: .public) via \(channel, privacy: .public) offers \(Self.describe(offer.candidates), privacy: .public), NAT \(offer.nat.rawValue, privacy: .public); answers with \(Self.describe(candidates), privacy: .public), NAT \(String(describing: mapping), privacy: .public)"
      )
      guard let outcome = try await answerAttempt(agent, offer.ufrag, offer.pwd) else { return }
      let answer = SignalBody.Ice(
        attempt: offer.attempt, ufrag: credentials.ufrag, pwd: credentials.pwd, candidates: candidates,
        nat: SignalBody.Mapping(mapping)
      )
      try await sendAnswer(answer)
      log.notice(
        "Answered attempt \(offer.attempt.prefix(8), privacy: .public) from \(phone.prefix(8), privacy: .public) via \(channel, privacy: .public)"
      )
      let pair = try await outcome.wait()
      log.notice(
        "Attempt \(offer.attempt.prefix(8), privacy: .public) connected via \(channel, privacy: .public): \(pair, privacy: .public)"
      )
    } catch {
      log.error(
        "Attempt \(offer.attempt.prefix(8), privacy: .public) from \(phone.prefix(8), privacy: .public) via \(channel, privacy: .public) failed: \(String(describing: error), privacy: .public)"
      )
    }
  }

  private func claimAttempt(_ id: String) -> Bool {
    let cutoff = ContinuousClock.now - .seconds(SignalBody.lifetime)
    return seenAttempts.withLock { seen in
      seen.removeAll { $0.at < cutoff }
      guard !seen.contains(where: { $0.id == id }) else { return false }
      seen.append((id, .now))
      return true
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
}

nonisolated extension SignalBody.Mapping {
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
