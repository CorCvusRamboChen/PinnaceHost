import Foundation
import IOKit.pwr_mgt
import PinnaceProtocol

/// What changed in a watched thread: the blocks to show in place of the ones with their ids, or all of them when `reset`.
public struct SurfaceSnapshot: Sendable, Equatable {
  public var reset: Bool
  public var blocks: [SurfaceBlock]
  public var status: SurfaceStatus

  public init(reset: Bool, blocks: [SurfaceBlock], status: SurfaceStatus) {
    self.reset = reset
    self.blocks = blocks
    self.status = status
  }
}

public enum SurfaceError: Error, CustomStringConvertible, Sendable {
  case pluginNotFound(String)
  case threadNotFound(String)
  case accessibilityRequired
  case appNotInstalled(String)
  /// A plugin couldn't do an action, said in English for the log and passed on as it is.
  case actionFailed(String)

  public var description: String {
    switch self {
    case .pluginNotFound(let provider): "No plugin for \(provider)"
    case .threadNotFound(let id): "No thread \(id)"
    case .accessibilityRequired: "Not trusted for Accessibility"
    case .appNotInstalled(let name): "\(name) isn't installed"
    case .actionFailed(let message): message
    }
  }

  /// The case a client words for the person.
  public var failure: Failure {
    switch self {
    case .pluginNotFound(let provider): .unknownProvider(provider: provider)
    case .threadNotFound: .threadNotFound
    case .accessibilityRequired: .accessibility
    case .appNotInstalled(let name): .appNotInstalled(app: name)
    case .actionFailed(let message): .other(detail: message)
    }
  }
}

/// Pluggable adapter for an AI coding agent (Codex, Claude Code, Antigravity) or block-capable terminal (Warp, OSC 133).
public protocol SurfacePlugin: Sendable {
  /// Stable wire identifier, such as `"codex"`, `"claude"`, `"warp"`, or `"terminal"`.
  var provider: String { get }

  /// Whether the corresponding desktop app or CLI tool is installed on this host.
  var isInstalled: Bool { get }

  /// Lists recent threads ordered newest first.
  func threads() async throws -> [SurfaceThread]

  /// Streams thread `id`: all of it first (`reset`), then the blocks that change and its status.
  func watch(id: String) -> AsyncThrowingStream<SurfaceSnapshot, Error>

  /// Executes a discrete write action (`send`, `create`, `approve`, `interrupt`) on thread `id`.
  func perform(_ action: SurfaceAction, on id: String?) async throws

  /// Called when the last client watching thread `id` stops, by `unwatch` or by disconnecting.
  func didFinishWatching(id: String) async
}

extension SurfacePlugin {
  public func didFinishWatching(id: String) async {}
}

/// Multiplexes registered `SurfacePlugin` instances across connected client sessions and holds an idle-sleep assertion
/// while any watched thread is running or awaiting approval.
public actor SurfaceHub {
  private let plugins: [String: any SurfacePlugin]
  private let orderedProviders: [String]
  private var watches: [UUID: [String: (provider: String, id: String, task: Task<Void, Never>)]] = [:]
  private var activeStatuses: [String: SurfaceStatus] = [:]
  private var broadcasting: Task<Void, Never>?
  private var sleepAssertion: IOPMAssertionID = 0

  public init(plugins: [any SurfacePlugin] = [CodexPlugin()]) {
    var map: [String: any SurfacePlugin] = [:]
    var order: [String] = []
    for plugin in plugins {
      map[plugin.provider] = plugin
      order.append(plugin.provider)
    }
    self.plugins = map
    self.orderedProviders = order
  }

  public func installedProviders() -> [String] {
    orderedProviders.filter { plugins[$0]?.isInstalled == true }
  }

  public func threads(provider: String? = nil) async -> [SurfaceThread] {
    let targets: [any SurfacePlugin] = if let provider {
      plugins[provider].map { [$0] } ?? []
    } else {
      orderedProviders.compactMap { plugins[$0] }
    }
    var collected: [SurfaceThread] = []
    for plugin in targets {
      guard plugin.isInstalled, let items = try? await plugin.threads() else { continue }
      for var item in items {
        if let live = activeStatuses[item.key] {
          item.status = live
        }
        collected.append(item)
      }
    }
    return collected.sorted { $0.updatedAt > $1.updatedAt }
  }

  public func watch(
    sessionID: UUID,
    provider: String,
    id: String,
    send: @escaping @Sendable (ControlResponse) -> Void,
    broadcastThreads: @escaping @Sendable ([SurfaceThread]) -> Void
  ) {
    let key = "\(provider):\(id)"
    watches[sessionID]?[key]?.task.cancel()
    guard let plugin = plugins[provider] else {
      send(.surfaceActionFailed(failure: .unknownProvider(provider: provider)))
      return
    }
    let stream = plugin.watch(id: id)
    let task = Task { [weak self] in
      do {
        for try await snapshot in stream {
          guard !Task.isCancelled else { break }
          // A client asks to watch from a cursor, but every watch starts with the whole thread, so none is kept.
          send(.surfaceUpdate(
            provider: provider, id: id, cursor: 0, reset: snapshot.reset, blocks: snapshot.blocks, status: snapshot.status
          ))
          if let self {
            await self.noteStatus(snapshot.status, forKey: key, broadcastThreads: broadcastThreads)
          }
        }
      } catch {
        if !Task.isCancelled {
          send(.surfaceActionFailed(failure: Failure(error)))
        }
      }
    }
    watches[sessionID, default: [:]][key] = (provider, id, task)
  }

  public func unwatch(sessionID: UUID, provider: String, id: String) async {
    let key = "\(provider):\(id)"
    watches[sessionID]?.removeValue(forKey: key)?.task.cancel()
    await finishIfUnwatched(key, provider: provider, id: id)
  }

  public func endSession(_ sessionID: UUID) async {
    for (key, watch) in watches.removeValue(forKey: sessionID) ?? [:] {
      watch.task.cancel()
      await finishIfUnwatched(key, provider: watch.provider, id: watch.id)
    }
  }

  public func perform(_ action: SurfaceAction, provider: String, id: String?) async throws {
    guard let plugin = plugins[provider] else {
      throw SurfaceError.pluginNotFound(provider)
    }
    try await plugin.perform(action, on: id)
  }

  private func noteStatus(
    _ status: SurfaceStatus, forKey key: String, broadcastThreads: @escaping @Sendable ([SurfaceThread]) -> Void
  ) {
    let previous = activeStatuses[key]
    activeStatuses[key] = status
    updateSleepAssertion()
    // A running thread's activity changes all the time, and the thread list doesn't show it.
    guard !Self.listsAlike(previous, status), broadcasting == nil else { return }
    broadcasting = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(80))
      guard let self else { return }
      await self.broadcast(broadcastThreads)
    }
  }

  private func broadcast(_ broadcastThreads: @Sendable ([SurfaceThread]) -> Void) async {
    broadcasting = nil
    broadcastThreads(await threads())
  }

  private static func listsAlike(_ previous: SurfaceStatus?, _ status: SurfaceStatus) -> Bool {
    switch (previous, status) {
    case (.idle?, .idle), (.running?, .running), (.completed?, .completed): true
    case (.awaitingApproval(let previous, _, _)?, .awaitingApproval(let id, _, _)): previous == id
    case (.failed(let previous)?, .failed(let message)): previous == message
    default: false
    }
  }

  private func finishIfUnwatched(_ key: String, provider: String, id: String) async {
    guard !watches.values.contains(where: { $0[key] != nil }) else { return }
    activeStatuses.removeValue(forKey: key)
    updateSleepAssertion()
    await plugins[provider]?.didFinishWatching(id: id)
  }

  private func updateSleepAssertion() {
    let needsAwake = activeStatuses.values.contains { $0.isActive }
    if needsAwake, sleepAssertion == 0 {
      IOPMAssertionCreateWithName(
        kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
        IOPMAssertionLevel(kIOPMAssertionLevelOn),
        "Pinnace Structured Task" as CFString,
        &sleepAssertion
      )
    } else if !needsAwake, sleepAssertion != 0 {
      IOPMAssertionRelease(sleepAssertion)
      sleepAssertion = 0
    }
  }
}
