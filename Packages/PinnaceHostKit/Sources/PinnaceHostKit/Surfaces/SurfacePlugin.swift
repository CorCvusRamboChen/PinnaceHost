import Foundation
import IOKit.pwr_mgt
import PinnaceProtocol

/// Incremental batch emitted while watching a structured thread.
public struct SurfaceSnapshot: Sendable, Equatable {
  public var cursor: UInt64
  public var reset: Bool
  public var blocks: [SurfaceBlock]
  public var status: SurfaceStatus

  public init(cursor: UInt64, reset: Bool, blocks: [SurfaceBlock], status: SurfaceStatus) {
    self.cursor = cursor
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

  /// Streams structured blocks and status changes of thread `id` starting at byte offset `cursor`.
  func watch(id: String, from cursor: UInt64) -> AsyncThrowingStream<SurfaceSnapshot, Error>

  /// Executes a discrete write action (`send`, `create`, `approve`, `interrupt`) on thread `id`.
  func perform(_ action: SurfaceAction, on id: String?) async throws
}

/// Multiplexes registered `SurfacePlugin` instances across connected client sessions and holds an idle-sleep assertion
/// while any watched thread is actively running a turn.
public actor SurfaceHub {
  private let plugins: [String: any SurfacePlugin]
  private let orderedProviders: [String]
  private var watches: [UUID: [String: Task<Void, Never>]] = [:]
  private var activeStatuses: [String: SurfaceStatus] = [:]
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
    cursor: UInt64,
    send: @escaping @Sendable (ControlResponse) -> Void,
    broadcastThreads: @escaping @Sendable ([SurfaceThread]) -> Void
  ) {
    let key = "\(provider):\(id)"
    watches[sessionID, default: [:]][key]?.cancel()
    guard let plugin = plugins[provider] else {
      send(.surfaceActionFailed(failure: .unknownProvider(provider: provider)))
      return
    }
    let stream = plugin.watch(id: id, from: cursor)
    let task = Task { [weak self] in
      do {
        for try await snapshot in stream {
          guard !Task.isCancelled else { break }
          send(.surfaceUpdate(
            provider: provider, id: id, cursor: snapshot.cursor, reset: snapshot.reset,
            blocks: snapshot.blocks, status: snapshot.status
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
    watches[sessionID, default: [:]][key] = task
  }

  public func unwatch(sessionID: UUID, provider: String, id: String) {
    let key = "\(provider):\(id)"
    watches[sessionID]?[key]?.cancel()
    watches[sessionID]?[key] = nil
    pruneInactiveStatus(forKey: key)
  }

  public func endSession(_ sessionID: UUID) {
    guard let sessionWatches = watches.removeValue(forKey: sessionID) else { return }
    let keys = Array(sessionWatches.keys)
    sessionWatches.values.forEach { $0.cancel() }
    keys.forEach(pruneInactiveStatus(forKey:))
  }

  public func perform(_ action: SurfaceAction, provider: String, id: String?) async throws {
    guard let plugin = plugins[provider] else {
      throw SurfaceError.pluginNotFound(provider)
    }
    try await plugin.perform(action, on: id)
  }

  private func noteStatus(
    _ status: SurfaceStatus, forKey key: String, broadcastThreads: @escaping @Sendable ([SurfaceThread]) -> Void
  ) async {
    let previous = activeStatuses[key]
    activeStatuses[key] = status
    updateSleepAssertion()
    guard previous != status else { return }
    let current = await threads()
    broadcastThreads(current)
  }

  private func pruneInactiveStatus(forKey key: String) {
    let stillWatched = watches.values.contains { $0[key] != nil }
    if !stillWatched {
      activeStatuses.removeValue(forKey: key)
      updateSleepAssertion()
    }
  }

  private func updateSleepAssertion() {
    let needsAwake = activeStatuses.values.contains {
      if case .running = $0 { return true }
      return false
    }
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
