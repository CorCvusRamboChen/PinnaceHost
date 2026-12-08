import AppKit
import Foundation
import OSLog
import PinnaceProtocol

private let log = Logger.host("CodexPlugin")

/// Codex threads, through the app-server daemon that the ChatGPT app's remote control also uses (`CodexAppServer`).
///
/// Watching a thread resumes it, which subscribes Pinnace to its live turns: each item and token as it streams, and
/// the approvals the agent asks for. One process writes a thread at a time, though, and the ChatGPT app runs its own
/// app-server, which keeps a thread it showed loaded for hours. A thread it holds is followed read-only instead,
/// item by item, re-read as the app appends to its rollout file, until Pinnace sends to it: then Pinnace takes it from
/// the app, and gives it back once no one watches it here (`CodexDesktop`).
public actor CodexPlugin: SurfacePlugin {
  public nonisolated let provider = "codex"
  public nonisolated var isInstalled: Bool { CodexAppServer.cli != nil }

  private static let appPath = NSWorkspace.shared.urlForApplication(withBundleIdentifier: CodexDesktop.bundleID)?.path
  /// Unloading a thread as soon as its last subscriber leaves frees its writer lock for the ChatGPT app.
  private static let unloadAtOnce: JSON = ["thread_unload_delay_secs": 0]
  private static let historyTurns = 40

  private let server: CodexAppServer
  private var watched: [String: Watched] = [:]
  private var approvals: [String: (request: RequestID, threadID: String)] = [:]
  /// Threads Pinnace sent a prompt to while it held them, which the ChatGPT app shows stale until it opens them again.
  private var written: Set<String> = []
  /// Threads Pinnace took from the ChatGPT app, which archived them to let go and hides them until it unarchives them.
  private var taken: Set<String> = []

  public init() {
    self.init(server: CodexAppServer())
  }

  init(server: CodexAppServer) {
    self.server = server
    Task { [weak self] in
      for await incoming in server.incoming {
        await self?.handle(incoming)
      }
    }
  }

  public func threads() async throws -> [SurfaceThread] {
    try await allThreads().map {
      SurfaceThread(
        provider: provider,
        id: $0.id,
        title: String($0.title.prefix { !$0.isNewline }),
        cwd: $0.cwd,
        updatedAt: $0.updatedAt,
        status: watched[$0.id]?.status ?? ($0.status.type == "active" ? .running(activity: nil) : .idle),
        appPath: Self.appPath
      )
    }
  }

  /// The daemon pages its list and repeats threads, within a page and across them: one entry per thread, the latest.
  private func allThreads() async throws -> [CodexThread] {
    var latest: [String: CodexThread] = [:]
    var cursor: String?
    for _ in 0 ..< 10 {
      let page = try await server.call(
        "thread/list",
        ["limit": 60, "sortKey": "updated_at", "cursor": cursor.map(JSON.string) ?? .null],
        as: ThreadPage.self
      )
      for thread in page.data where latest[thread.id].map({ $0.updatedAt <= thread.updatedAt }) ?? true {
        latest[thread.id] = thread
      }
      guard let next = page.nextCursor else { break }
      cursor = next
    }
    return latest.values.sorted { $0.updatedAt > $1.updatedAt }
  }

  public nonisolated func watch(id: String) -> AsyncThrowingStream<SurfaceSnapshot, Error> {
    let (stream, continuation) = AsyncThrowingStream.makeStream(of: SurfaceSnapshot.self)
    let watcher = UUID()
    continuation.onTermination = { _ in Task { await self.removeWatcher(watcher, of: id) } }
    Task { await self.addWatcher(watcher, continuation, of: id) }
    return stream
  }

  public func perform(_ action: SurfaceAction, on id: String?) async throws {
    switch action {
    case .send(let text):
      guard let id else { throw SurfaceError.threadNotFound("") }
      try await claim(id)
      written.insert(id)
      guard let turnID = watched[id]?.turnID else {
        return try await server.call("turn/start", ["threadId": .string(id), "input": Self.input(text)])
      }
      try await server.call(
        "turn/steer", ["threadId": .string(id), "input": Self.input(text), "expectedTurnId": .string(turnID)]
      )
    case .create(let cwd, let text):
      let thread = try await server.call(
        "thread/start", ["cwd": cwd.map(JSON.string) ?? .null, "config": Self.unloadAtOnce], as: Started.self
      ).thread
      written.insert(thread.id)
      try await server.call("turn/start", ["threadId": .string(thread.id), "input": Self.input(text)])
      // The daemon lists a new thread a moment after its first turn starts (about 0.9 s), and the client looks for it
      // in the list sent once this returns.
      for _ in 0..<30 {
        let listed = try await server.call(
          "thread/list", ["limit": 10, "sortKey": "updated_at"], as: Page<CodexThread>.self
        ).data
        if listed.contains(where: { $0.id == thread.id }) { return }
        try await Task.sleep(for: .milliseconds(100))
      }
    case .approve(let approvalID, let allow):
      guard let approval = approvals.removeValue(forKey: approvalID) else {
        throw SurfaceError.actionFailed("The approval was already answered")
      }
      try await server.respond(to: approval.request, ["decision": allow ? "accept" : "decline"])
    case .interrupt:
      guard let id, let turnID = watched[id]?.turnID else { return }
      try await server.call("turn/interrupt", ["threadId": .string(id), "turnId": .string(turnID)])
    }
  }

  public func didFinishWatching(id: String) async {
    guard let state = watched.removeValue(forKey: id) else { return }
    state.stop()
    approvals = approvals.filter { $0.value.threadID != id }
    guard state.follower == nil else { return }
    try? await server.call("thread/unsubscribe", ["threadId": .string(id)])
    let wasTaken = taken.remove(id) != nil
    guard written.remove(id) != nil || wasTaken, CodexDesktop.isRunning else { return }
    Task { await handBack(id, wasTaken: wasTaken) }
  }

  /// The ChatGPT app shows a thread another process writes read-only, and doesn't try again. Once the daemon unloads
  /// it, about half a second after the last unsubscribe, opening it again has the app take it back, up to date. A thread
  /// Pinnace took the app hides as archived, so it is archived again, for the app to unarchive and open.
  private func handBack(_ id: String, wasTaken: Bool) async {
    try? await Task.sleep(for: .seconds(1))
    guard watched[id] == nil else {
      if wasTaken { taken.insert(id) }
      return
    }
    do {
      guard wasTaken else { return try await CodexDesktop.open("codex://threads/\(id)") }
      let title = try await title(of: id)
      try await server.call("thread/archive", ["threadId": .string(id)])
      try await CodexDesktop.takeBack(id, title: title)
    } catch {
      log.error("Couldn't hand thread \(id, privacy: .public) back to the ChatGPT app: \(error, privacy: .public)")
    }
  }

  private func addWatcher(
    _ watcher: UUID, _ continuation: AsyncThrowingStream<SurfaceSnapshot, Error>.Continuation, of id: String
  ) async {
    guard watched[id] == nil else {
      watched[id]?.watchers[watcher] = continuation
      guard let state = watched[id], state.isLoaded else { return }
      continuation.yield(state.everything)
      return
    }
    watched[id] = Watched(watchers: [watcher: continuation])
    await start(id)
  }

  private func start(_ id: String) async {
    do {
      try await load(id)
    } catch {
      watched.removeValue(forKey: id)?.watchers.values.forEach { $0.finish(throwing: error) }
    }
  }

  private func removeWatcher(_ watcher: UUID, of id: String) {
    watched[id]?.watchers[watcher] = nil
  }

  private func load(_ id: String) async throws {
    let resumed = try? await server.call(
      "thread/resume",
      [
        "threadId": .string(id), "excludeTurns": true, "config": Self.unloadAtOnce,
        "initialTurnsPage": ["itemsView": "full", "limit": .int(Self.historyTurns), "sortDirection": "desc"],
      ],
      as: Resumed.self
    )
    let history: [Turn]
    if let resumed {
      history = resumed.initialTurnsPage?.data ?? []
    } else {
      history = try await turns(of: id)
    }
    let follower = try await resumed == nil ? follow(id) : nil
    guard var state = watched[id] else {
      follower?.cancel()
      return
    }
    let blocks = history.reversed().flatMap { $0.items.compactMap(\.block) }
    let known = Set(blocks.map(\.id))
    // Items that streamed in while the history loaded come after it.
    state.blocks = blocks + state.blocks.filter { !known.contains($0.id) }
    state.changed = []
    state.follower = follower
    state.isLoaded = true
    if state.turnID == nil, let latest = history.first, latest.status == "inProgress" {
      state.turnID = latest.id
      state.status = .running(activity: state.blocks.last?.body.activity)
    }
    state.sentStatus = state.status
    watched[id] = state
    state.watchers.values.forEach { $0.yield(state.everything) }
  }

  private func turns(of id: String) async throws -> [Turn] {
    try await server.call(
      "thread/turns/list",
      ["threadId": .string(id), "itemsView": "full", "limit": .int(Self.historyTurns), "sortDirection": "desc"],
      as: Page<Turn>.self
    ).data
  }

  /// Re-reads a thread the ChatGPT app writes whenever it appends to the thread's rollout file.
  private func follow(_ id: String) async throws -> DispatchSourceFileSystemObject? {
    let thread = try await server.call("thread/read", ["threadId": .string(id)], as: Started.self).thread
    let descriptor = open(thread.path ?? "", O_EVTONLY)
    guard descriptor >= 0 else { return nil }
    let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .extend])
    source.setEventHandler { [weak self] in Task { await self?.scheduleRefresh(id) } }
    source.setCancelHandler { close(descriptor) }
    source.resume()
    return source
  }

  private func scheduleRefresh(_ id: String) {
    guard let state = watched[id], state.refreshing == nil else { return }
    watched[id]?.refreshing = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(150))
      await self?.refresh(id)
    }
  }

  private func refresh(_ id: String) async {
    watched[id]?.refreshing = nil
    guard let history = try? await turns(of: id), watched[id] != nil else { return }
    history.reversed().flatMap { $0.items.compactMap(\.block) }.forEach { watched[id]?.upsert($0) }
    watched[id]?.status = switch history.first {
    case let latest? where latest.status == "inProgress": .running(activity: watched[id]?.blocks.last?.body.activity)
    case let latest?: Self.status(after: latest)
    case nil: .idle
    }
    scheduleFlush(id)
  }

  /// Makes Pinnace the thread's writer, which resuming it is, taking it from the ChatGPT app if the app is.
  private func claim(_ id: String) async throws {
    if let state = watched[id], state.isLoaded, state.follower == nil { return }
    do {
      try await resume(id)
    } catch where CodexDesktop.isRunning {
      try await take(id)
    }
    // A followed thread streams live from here.
    watched[id]?.follower?.cancel()
    watched[id]?.follower = nil
  }

  /// Has the ChatGPT app let go of a thread it holds by archiving it, then unarchives and resumes it once its writer
  /// lock is free, about a second later.
  private func take(_ id: String) async throws {
    if case .running? = watched[id]?.status {
      throw SurfaceError.actionFailed("The ChatGPT app is still working in this thread")
    }
    try await CodexDesktop.release(id, title: try await title(of: id))
    taken.insert(id)
    for _ in 0..<25 {
      try await Task.sleep(for: .milliseconds(200))
      // Fails until the app has archived the thread, as resuming does until it is unarchived and unloaded.
      try? await server.call("thread/unarchive", ["threadId": .string(id)])
      if (try? await resume(id)) != nil { return }
    }
    throw SurfaceError.actionFailed("The ChatGPT app didn't let go of the thread")
  }

  private func resume(_ id: String) async throws {
    try await server.call("thread/resume", ["threadId": .string(id), "excludeTurns": true, "config": Self.unloadAtOnce])
  }

  /// The thread's title in full, as the ChatGPT app shows it.
  private func title(of id: String) async throws -> String {
    try await server.call("thread/read", ["threadId": .string(id)], as: Started.self).thread.title
  }

  private func handle(_ incoming: CodexAppServer.Incoming) {
    switch incoming {
    case .dropped:
      // The daemon restarted or was stopped: load each watched thread again, through a new daemon if need be.
      approvals = [:]
      for (id, state) in watched {
        state.stop()
        watched[id] = Watched(watchers: state.watchers)
        Task { await start(id) }
      }
    case .notification(let method, let message):
      guard let event = try? JSONDecoder().decode(Params<Event>.self, from: message).params,
        let id = event.threadId, watched[id] != nil
      else { return }
      apply(method, event, to: id)
      scheduleFlush(id)
    case .request(let request, let method, let message):
      guard method == "item/commandExecution/requestApproval" || method == "item/fileChange/requestApproval",
        let event = try? JSONDecoder().decode(Params<Event>.self, from: message).params,
        let id = event.threadId, let itemID = event.itemId, let state = watched[id]
      else { return }
      let approvalID = event.approvalId ?? itemID
      approvals[approvalID] = (request, id)
      let files = if case .patch(let files, _)? = state.blocks.last(where: { $0.id == itemID })?.body { files } else { [String]() }
      watched[id]?.status = .awaitingApproval(
        id: approvalID, command: event.command ?? files.joined(separator: ", "), reason: event.reason
      )
      scheduleFlush(id)
    }
  }

  private func apply(_ method: String, _ event: Event, to id: String) {
    switch method {
    case "turn/started":
      watched[id]?.turnID = event.turn?.id
      setActivity(.thinking, of: id)
    case "turn/completed":
      watched[id]?.turnID = nil
      watched[id]?.status = event.turn.map(Self.status(after:)) ?? .idle
    case "item/started", "item/completed":
      guard let block = event.item?.block else { return }
      watched[id]?.upsert(block)
      guard method == "item/started" else {
        guard case .command = block.body else { return }
        return setActivity(.continuing, of: id)
      }
      block.body.activity.map { setActivity($0, of: id) }
    case "item/agentMessage/delta", "item/plan/delta", "item/commandExecution/outputDelta",
      "item/reasoning/summaryTextDelta":
      guard let itemID = event.itemId, let delta = event.delta else { return }
      watched[id]?.append(delta, to: itemID)
    case "item/reasoning/summaryPartAdded":
      guard let itemID = event.itemId,
        case .thought(let text)? = watched[id]?.blocks.last(where: { $0.id == itemID })?.body, !text.isEmpty
      else { return }
      watched[id]?.append("\n\n", to: itemID)
    case "serverRequest/resolved":
      approvals = approvals.filter { $0.value.request != event.requestId }
      guard case .awaitingApproval? = watched[id]?.status else { return }
      watched[id]?.status = .running(activity: .continuing)
    default:
      break
    }
  }

  /// A running thread's activity, which never hides an approval it waits for.
  private func setActivity(_ activity: SurfaceActivity, of id: String) {
    if case .awaitingApproval? = watched[id]?.status { return }
    watched[id]?.status = .running(activity: activity)
  }

  /// Sends what changed in a thread at most every 50 ms, rather than for each streamed token.
  private func scheduleFlush(_ id: String) {
    guard let state = watched[id], state.isLoaded, state.flushing == nil else { return }
    watched[id]?.flushing = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(50))
      await self?.flush(id)
    }
  }

  private func flush(_ id: String) {
    watched[id]?.flushing = nil
    guard let snapshot = watched[id]?.takeChanges() else { return }
    watched[id]?.watchers.values.forEach { $0.yield(snapshot) }
  }

  private static func status(after turn: Turn) -> SurfaceStatus {
    switch turn.status {
    case "failed": .failed(message: turn.error?.message ?? "The turn failed")
    case "interrupted": .idle
    default: .completed(detail: nil)
    }
  }

  private static func input(_ text: String) -> JSON {
    [["type": "text", "text": .string(text)]]
  }
}

/// A watched thread: its blocks in order, and what changed since they were last sent.
private struct Watched {
  var watchers: [UUID: AsyncThrowingStream<SurfaceSnapshot, Error>.Continuation]
  var blocks: [SurfaceBlock] = []
  var changed: [String] = []
  var status = SurfaceStatus.idle
  /// The status watchers last got, so a flush with nothing new sends nothing.
  var sentStatus = SurfaceStatus.idle
  var turnID: String?
  var isLoaded = false
  /// Watches the rollout file of a thread the ChatGPT app writes; nil while Pinnace is subscribed to it.
  var follower: DispatchSourceFileSystemObject?
  var refreshing: Task<Void, Never>?
  var flushing: Task<Void, Never>?

  var everything: SurfaceSnapshot {
    SurfaceSnapshot(reset: true, blocks: blocks.filter(\.isShown), status: status)
  }

  mutating func takeChanges() -> SurfaceSnapshot? {
    let blocks = changed.compactMap { id in self.blocks.last { $0.id == id } }.filter(\.isShown)
    changed = []
    guard !blocks.isEmpty || status != sentStatus else { return nil }
    sentStatus = status
    return SurfaceSnapshot(reset: false, blocks: blocks, status: status)
  }

  mutating func upsert(_ block: SurfaceBlock) {
    if let index = blocks.lastIndex(where: { $0.id == block.id }) {
      guard blocks[index] != block else { return }
      blocks[index] = block
    } else {
      blocks.append(block)
    }
    if !changed.contains(block.id) { changed.append(block.id) }
  }

  mutating func append(_ delta: String, to id: String) {
    guard let index = blocks.lastIndex(where: { $0.id == id }) else { return }
    blocks[index].body = blocks[index].body.appending(delta)
    if !changed.contains(id) { changed.append(id) }
  }

  func stop() {
    follower?.cancel()
    refreshing?.cancel()
    flushing?.cancel()
  }
}

/// The most of a command's output sent to a client, from its end, as a client shows only a few lines of it.
private let outputLimit = 16 * 1024

private extension SurfaceBlock {
  /// A reasoning item has no text until its summary streams in.
  var isShown: Bool { body != .thought(text: "") }
}

private extension SurfaceBlockBody {
  var activity: SurfaceActivity? {
    switch self {
    case .command(let command, _, _, _, _): .running(command: String(command.prefix { !$0.isNewline }))
    case .patch(let files, _): .editing(files: files)
    case .thought(let text) where !text.isEmpty: .reasoning(text: String(text.prefix { !$0.isNewline }))
    default: nil
    }
  }

  func appending(_ delta: String) -> SurfaceBlockBody {
    switch self {
    case .markdown(let text): .markdown(text: text + delta)
    case .thought(let text): .thought(text: text + delta)
    case .command(let command, let cwd, let output, let exitCode, let isRunning):
      .command(
        command: command, cwd: cwd, output: String((output + delta).suffix(outputLimit)), exitCode: exitCode,
        isRunning: isRunning
      )
    default: self
    }
  }
}

private struct Page<Element: Decodable & Sendable>: Decodable, Sendable {
  let data: [Element]
}

private struct ThreadPage: Decodable, Sendable {
  let data: [CodexThread]
  let nextCursor: String?
}

private struct CodexThread: Decodable, Sendable {
  struct Status: Decodable, Sendable {
    let type: String
  }

  let id: String
  let name: String?
  let preview: String
  let cwd: String?
  let updatedAt: Int64
  let status: Status
  /// The rollout file.
  let path: String?

  var title: String { name ?? preview }
}

private struct Started: Decodable, Sendable {
  let thread: CodexThread
}

private struct Resumed: Decodable, Sendable {
  let initialTurnsPage: Page<Turn>?
}

private struct Turn: Decodable, Sendable {
  struct Problem: Decodable, Sendable {
    let message: String
  }

  let id: String
  let status: String
  let items: [CodexItem]
  let error: Problem?
}

/// The parameters of the notifications and server requests a watched thread gets, as one shape.
private struct Event: Decodable {
  let threadId: String?
  let itemId: String?
  let approvalId: String?
  let requestId: RequestID?
  let delta: String?
  let item: CodexItem?
  let turn: Turn?
  let command: String?
  let reason: String?
}

/// A Codex thread item as the block Pinnace shows for it; kinds it doesn't show have none.
struct CodexItem: Decodable, Sendable {
  private enum Key: String, CodingKey {
    case type, id, text, content, summary, command, cwd, aggregatedOutput, exitCode, status, changes
  }

  private struct Input: Decodable {
    let text: String?
  }

  private struct Change: Decodable {
    let path: String
    let diff: String
  }

  let block: SurfaceBlock?

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: Key.self)
    let body: SurfaceBlockBody?
    switch try container.decode(String.self, forKey: .type) {
    case "userMessage":
      let content = try container.decodeIfPresent([Input].self, forKey: .content) ?? []
      body = .input(text: content.compactMap(\.text).joined(separator: "\n"))
    case "agentMessage", "plan":
      body = .markdown(text: try container.decodeIfPresent(String.self, forKey: .text) ?? "")
    case "reasoning":
      let summary = try container.decodeIfPresent([String].self, forKey: .summary) ?? []
      let content = try container.decodeIfPresent([String].self, forKey: .content) ?? []
      body = .thought(text: (summary.isEmpty ? content : summary).joined(separator: "\n\n"))
    case "commandExecution":
      let output = try container.decodeIfPresent(String.self, forKey: .aggregatedOutput) ?? ""
      body = .command(
        command: try container.decodeIfPresent(String.self, forKey: .command) ?? "",
        cwd: try container.decodeIfPresent(String.self, forKey: .cwd),
        output: String(output.suffix(outputLimit)),
        exitCode: try container.decodeIfPresent(Int32.self, forKey: .exitCode),
        isRunning: try container.decodeIfPresent(String.self, forKey: .status) == "inProgress"
      )
    case "fileChange":
      let changes = try container.decodeIfPresent([Change].self, forKey: .changes) ?? []
      body = .patch(
        files: changes.map { URL(filePath: $0.path).lastPathComponent },
        diff: changes.map { "\($0.path)\n\($0.diff)" }.joined(separator: "\n")
      )
    default:
      body = nil
    }
    block = try body.map { SurfaceBlock(id: try container.decode(String.self, forKey: .id), body: $0) }
  }
}
