import AppKit
import ApplicationServices
import CoreGraphics
import Dispatch
import Foundation
import PinnaceProtocol
import SQLite3

/// Structured surface plugin for the ChatGPT / Codex macOS desktop app (`com.openai.codex`, `com.openai.chat`).
///
/// Reads local threads from `$CODEX_HOME/state_*.sqlite` (`SQLITE_OPEN_READONLY`) and tails `rollout-*.jsonl` via
/// `DispatchSource` (`kqueue`), while routing prompts, new threads, approvals, and interrupts into the live desktop
/// window through `codex://` deep links and atomic pasteboard injection so the desktop UI hot-refreshes natively.
public final class CodexPlugin: SurfacePlugin, @unchecked Sendable {
  public let provider = "codex"
  public static let bundleIdentifiers = ["com.openai.codex", "com.openai.chat"]

  private let codexHomeOverride: URL?
  private let queue = DispatchQueue(label: "PinnaceHostKit.CodexPlugin", qos: .userInitiated)

  public init(codexHome: URL? = nil) {
    self.codexHomeOverride = codexHome
  }

  public var isInstalled: Bool {
    if codexHomeOverride != nil { return true }
    return Self.bundleIdentifiers.contains { id in
      !NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty
        || NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) != nil
    }
  }

  private var codexHome: URL {
    if let codexHomeOverride { return codexHomeOverride }
    if let env = ProcessInfo.processInfo.environment["CODEX_HOME"], !env.isEmpty {
      return URL(filePath: env)
    }
    return FileManager.default.homeDirectoryForCurrentUser.appending(path: ".codex")
  }

  // MARK: - Thread Discovery

  public func threads() async throws -> [SurfaceThread] {
    let home = codexHome
    guard FileManager.default.fileExists(atPath: home.path) else { return [] }
    let appInfo = await MainActor.run { Self.desktopAppInfo() }

    var indexed = readSQLiteThreads(in: home)
    let fallback = scanRecentRolloutThreads(in: home, excluding: Set(indexed.map(\.id)))
    indexed.append(contentsOf: fallback)
    indexed.sort { $0.updatedAt > $1.updatedAt }

    return indexed.prefix(40).map { entry in
      let resolvedPath = resolveLatestRollout(for: entry.id, preferred: entry.rolloutPath, in: home)
      let status = resolvedPath.map { quickTailStatus(of: $0, appPID: appInfo.pid) } ?? .idle
      let mtime = resolvedPath.flatMap(Self.modificationEpoch(of:)) ?? entry.updatedAt
      return SurfaceThread(
        provider: provider,
        id: entry.id,
        title: entry.title.isEmpty ? Self.fallbackTitle(cwd: entry.cwd, id: entry.id) : entry.title,
        cwd: entry.cwd,
        updatedAt: max(entry.updatedAt, mtime),
        status: status,
        appPath: appInfo.appPath
      )
    }
    .sorted { $0.updatedAt > $1.updatedAt }
  }

  // MARK: - Live Rollout Tailing

  public func watch(id: String, from cursor: UInt64) -> AsyncThrowingStream<SurfaceSnapshot, Error> {
    let home = codexHome
    return AsyncThrowingStream { continuation in
      let watcher = RolloutWatcher(
        threadID: id,
        initialCursor: cursor,
        codexHome: home,
        queue: queue,
        resolveRollout: { [weak self] in
          guard let self else { return nil }
          let preferred = self.lookupRolloutPath(for: id, in: home)
          return self.resolveLatestRollout(for: id, preferred: preferred, in: home)
        },
        detectApproval: { pendingCommand in
          Self.detectDesktopApproval(pendingCommand: pendingCommand)
        },
        yield: { snapshot in continuation.yield(snapshot) },
        fail: { error in continuation.finish(throwing: error) }
      )
      continuation.onTermination = { _ in watcher.stop() }
      watcher.start()
    }
  }

  // MARK: - Desktop Hot-Sync Write Actions

  public func perform(_ action: SurfaceAction, on id: String?) async throws {
    guard AXIsProcessTrusted() else { throw SurfaceError.accessibilityRequired }
    switch action {
    case .send(let text):
      let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { return }
      guard let id, !id.isEmpty else {
        throw SurfaceError.actionFailed("Sending a message needs a thread ID")
      }
      let pid = try await ensureDesktopAppRunning()
      try await openDeepLink("codex://threads/\(id)")
      try await Task.sleep(for: .milliseconds(240))
      try await pasteAndSubmit(trimmed, into: pid)

    case .create(let cwd, let text):
      let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { return }
      let pid = try await ensureDesktopAppRunning()
      var components = URLComponents()
      components.scheme = "codex"
      components.host = "new"
      var items: [URLQueryItem] = [URLQueryItem(name: "prompt", value: trimmed)]
      if let cwd, !cwd.isEmpty {
        items.insert(URLQueryItem(name: "path", value: cwd), at: 0)
      }
      components.queryItems = items
      guard let url = components.url else {
        throw SurfaceError.actionFailed("Can't make the link for a new Codex thread")
      }
      try await openDeepLink(url.absoluteString)
      try await Task.sleep(for: .milliseconds(380))
      focusComposerIfNeeded(pid: pid)
      await MainActor.run {
        var keys = KeyInjector()
        keys.key(Keysym.returnKey, down: true)
        keys.key(Keysym.returnKey, down: false)
      }

    case .approve(_, let allow):
      let pid = try await ensureDesktopAppRunning()
      if let id, !id.isEmpty {
        try await openDeepLink("codex://threads/\(id)")
        try await Task.sleep(for: .milliseconds(160))
      }
      if pressApprovalButton(allow: allow, pid: pid) {
        return
      }
      await MainActor.run {
        var keys = KeyInjector()
        let sym = allow ? Keysym.returnKey : Keysym.escape
        keys.key(sym, down: true)
        keys.key(sym, down: false)
      }

    case .interrupt:
      let pid = try await ensureDesktopAppRunning()
      if let id, !id.isEmpty {
        try await openDeepLink("codex://threads/\(id)")
        try await Task.sleep(for: .milliseconds(140))
      }
      if pressStopButton(pid: pid) {
        return
      }
      await MainActor.run {
        var keys = KeyInjector()
        keys.key(Keysym.escape, down: true)
        keys.key(Keysym.escape, down: false)
      }
    }
  }

  // MARK: - SQLite & Filesystem Discovery

  private struct IndexedThread {
    var id: String
    var cwd: String?
    var title: String
    var rolloutPath: URL?
    var updatedAt: Int64
  }

  private func latestStateDB(in home: URL) -> URL? {
    guard let entries = try? FileManager.default.contentsOfDirectory(at: home, includingPropertiesForKeys: nil) else {
      return nil
    }
    return entries
      .filter { $0.lastPathComponent.hasPrefix("state_") && $0.pathExtension == "sqlite" }
      .max { lhs, rhs in
        let lNum = Int(lhs.deletingPathExtension().lastPathComponent.dropFirst("state_".count)) ?? 0
        let rNum = Int(rhs.deletingPathExtension().lastPathComponent.dropFirst("state_".count)) ?? 0
        return lNum < rNum
      }
  }

  private func readSQLiteThreads(in home: URL) -> [IndexedThread] {
    guard let dbURL = latestStateDB(in: home) else { return [] }
    var db: OpaquePointer?
    guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
          let db
    else {
      if let db { sqlite3_close(db) }
      return []
    }
    defer { sqlite3_close(db) }
    sqlite3_busy_timeout(db, 150)

    let sql = """
      SELECT id, cwd, title, rollout_path, updated_at
      FROM threads
      WHERE archived = 0
      ORDER BY updated_at DESC
      LIMIT 50;
      """
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
    defer { sqlite3_finalize(stmt) }

    var rows: [IndexedThread] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      guard let idPtr = sqlite3_column_text(stmt, 0) else { continue }
      let id = String(cString: idPtr)
      let cwd = sqlite3_column_text(stmt, 1).map { String(cString: $0) }.flatMap { $0.isEmpty ? nil : $0 }
      let title = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
      let rawRollout = sqlite3_column_text(stmt, 3).map { String(cString: $0) }
      let updatedAt = sqlite3_column_int64(stmt, 4)
      let rolloutURL = rawRollout.flatMap { path -> URL? in
        guard !path.isEmpty else { return nil }
        let expanded = (path as NSString).expandingTildeInPath
        return expanded.hasPrefix("/") ? URL(filePath: expanded) : home.appending(path: path)
      }
      rows.append(IndexedThread(id: id, cwd: cwd, title: title, rolloutPath: rolloutURL, updatedAt: updatedAt))
    }
    return rows
  }

  private func lookupRolloutPath(for threadID: String, in home: URL) -> URL? {
    readSQLiteThreads(in: home).first { $0.id == threadID }?.rolloutPath
  }

  private func scanRecentRolloutThreads(in home: URL, excluding knownIDs: Set<String>) -> [IndexedThread] {
    let sessionsDir = home.appending(path: "sessions")
    guard let enumerator = FileManager.default.enumerator(
      at: sessionsDir,
      includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
      options: [.skipsHiddenFiles]
    ) else { return [] }

    var candidates: [(url: URL, mtime: Int64)] = []
    while let url = enumerator.nextObject() as? URL {
      guard url.pathExtension == "jsonl", url.lastPathComponent.hasPrefix("rollout-") else { continue }
      let mtime = Self.modificationEpoch(of: url) ?? 0
      candidates.append((url, mtime))
    }
    candidates.sort { $0.mtime > $1.mtime }

    var discovered: [IndexedThread] = []
    var seen = knownIDs
    for candidate in candidates.prefix(30) {
      guard let head = Self.readHead(of: candidate.url, maxBytes: 24 * 1024) else { continue }
      var state = CodexRolloutState()
      _ = state.consume(head, from: 0)
      guard !state.isSubagent, let id = state.sessionID ?? Self.extractThreadIDFromFilename(candidate.url.lastPathComponent),
            seen.insert(id).inserted
      else { continue }
      discovered.append(IndexedThread(
        id: id,
        cwd: state.cwd,
        title: state.firstPromptTitle ?? "",
        rolloutPath: candidate.url,
        updatedAt: candidate.mtime
      ))
    }
    return discovered
  }

  /// Resolves the active `.jsonl` file for `threadID`, including reverted threads (`rollout-*-<threadID>_<rolloutID>.jsonl`).
  private func resolveLatestRollout(for threadID: String, preferred: URL?, in home: URL) -> URL? {
    var matches: [URL] = []
    if let preferred, FileManager.default.fileExists(atPath: preferred.path) {
      matches.append(preferred)
      let dir = preferred.deletingLastPathComponent()
      if let siblings = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) {
        for url in siblings where url.pathExtension == "jsonl" && Self.filenameMatchesThread(url.lastPathComponent, threadID: threadID) {
          matches.append(url)
        }
      }
    }
    if matches.isEmpty {
      let sessionsDir = home.appending(path: "sessions")
      if let enumerator = FileManager.default.enumerator(
        at: sessionsDir,
        includingPropertiesForKeys: [.contentModificationDateKey],
        options: [.skipsHiddenFiles]
      ) {
        while let url = enumerator.nextObject() as? URL {
          if url.pathExtension == "jsonl", Self.filenameMatchesThread(url.lastPathComponent, threadID: threadID) {
            matches.append(url)
          }
        }
      }
    }
    return matches.max { (Self.modificationEpoch(of: $0) ?? 0) < (Self.modificationEpoch(of: $1) ?? 0) }
  }

  private static func filenameMatchesThread(_ name: String, threadID: String) -> Bool {
    name.contains("-\(threadID).jsonl") || name.contains("-\(threadID)_")
  }

  private static func extractThreadIDFromFilename(_ name: String) -> String? {
    // `rollout-YYYY-MM-DDTHH-MM-SS-<threadId>[_<rolloutId>].jsonl`
    let prefix = "rollout-"
    guard name.hasPrefix(prefix), name.hasSuffix(".jsonl") else { return nil }
    let core = String(name.dropFirst(prefix.count).dropLast(".jsonl".count))
    guard core.count > 20 else { return nil }
    let idPart = String(core.dropFirst(20))
    return idPart.split(separator: "_").first.map(String.init)
  }

  private func quickTailStatus(of url: URL, appPID: pid_t?) -> SurfaceStatus {
    guard let tail = Self.readTail(of: url, maxBytes: 64 * 1024) else { return .idle }
    let mtime = Self.modificationEpoch(of: url) ?? 0
    let ageSeconds = Int64(Date.now.timeIntervalSince1970) - mtime
    // Stale files untouched for > 30 minutes without an open process are idle even if aborted earlier.
    if ageSeconds > 1800, appPID == nil { return .idle }
    var parser = CodexRolloutState()
    _ = parser.consume(tail, from: 0)
    if let pending = parser.pendingCall,
       let prompt = Self.detectDesktopApproval(pendingCommand: pending.command) {
      return .awaitingApproval(id: pending.id, command: prompt, reason: nil)
    }
    if case .running = parser.status, ageSeconds > 600, appPID == nil {
      return .idle
    }
    return parser.status
  }

  private static func readHead(of url: URL, maxBytes: Int) -> Data? {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
    defer { try? handle.close() }
    return try? handle.read(upToCount: maxBytes)
  }

  private static func readTail(of url: URL, maxBytes: Int) -> Data? {
    guard let handle = try? FileHandle(forReadingFrom: url),
          let end = try? handle.seekToEnd()
    else { return nil }
    defer { try? handle.close() }
    if end <= UInt64(maxBytes) {
      try? handle.seek(toOffset: 0)
      return try? handle.readToEnd()
    }
    try? handle.seek(toOffset: end - UInt64(maxBytes))
    guard var chunk = try? handle.readToEnd() else { return nil }
    // Align to the first newline so we don't feed a sliced mid-JSON line.
    if let firstNL = chunk.firstIndex(of: 0x0A) {
      chunk = Data(chunk[(firstNL + 1)...])
    }
    return chunk
  }

  private static func modificationEpoch(of url: URL) -> Int64? {
    guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
          let date = values.contentModificationDate
    else { return nil }
    return Int64(date.timeIntervalSince1970)
  }

  private static func fallbackTitle(cwd: String?, id: String) -> String {
    if let cwd, !cwd.isEmpty {
      return (cwd as NSString).lastPathComponent
    }
    return String(id.prefix(8))
  }

  // MARK: - Desktop App, Window & Input Helpers

  @MainActor
  private static func desktopAppInfo() -> (appPath: String?, pid: pid_t?) {
    let running = bundleIdentifiers.lazy
      .flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
      .first { !$0.isTerminated }
    let installedURL = running?.bundleURL
      ?? bundleIdentifiers.lazy.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }.first
    return (installedURL?.path, running?.processIdentifier)
  }

  private func ensureDesktopAppRunning() async throws -> pid_t {
    if let pid = await MainActor.run(body: {
      Self.bundleIdentifiers.lazy
        .flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
        .first { !$0.isTerminated }?.processIdentifier
    }) {
      return pid
    }
    guard let appURL = await MainActor.run(body: {
      Self.bundleIdentifiers.lazy.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }.first
    }) else {
      throw SurfaceError.appNotInstalled("ChatGPT")
    }
    let config = NSWorkspace.OpenConfiguration()
    config.activates = true
    let app = try await NSWorkspace.shared.openApplication(at: appURL, configuration: config)
    let start = ContinuousClock.now
    while !app.isFinishedLaunching, ContinuousClock.now - start < .seconds(8) {
      try await Task.sleep(for: .milliseconds(120))
    }
    return app.processIdentifier
  }

  private func openDeepLink(_ raw: String) async throws {
    guard let url = URL(string: raw) else {
      throw SurfaceError.actionFailed("Not a link: \(raw)")
    }
    let opened = await MainActor.run {
      NSWorkspace.shared.open(url)
    }
    guard opened else {
      throw SurfaceError.actionFailed("The ChatGPT app didn't open \(url.absoluteString)")
    }
  }

  private func pasteAndSubmit(_ text: String, into pid: pid_t) async throws {
    await MainActor.run {
      _ = NSRunningApplication(processIdentifier: pid)?.activate()
    }
    focusComposerIfNeeded(pid: pid)
    try await Task.sleep(for: .milliseconds(50))

    let snapshot = await MainActor.run { () -> [[NSPasteboard.PasteboardType: Data]] in
      let pb = NSPasteboard.general
      let saved = (pb.pasteboardItems ?? []).map { item in
        var dict: [NSPasteboard.PasteboardType: Data] = [:]
        for type in item.types {
          if let data = item.data(forType: type) { dict[type] = data }
        }
        return dict
      }
      pb.clearContents()
      pb.setString(text, forType: .string)
      var keys = KeyInjector()
      keys.key(Keysym.commandLeft, down: true)
      keys.key(UInt32(UnicodeScalar("v").value), down: true)
      keys.key(UInt32(UnicodeScalar("v").value), down: false)
      keys.key(Keysym.commandLeft, down: false)
      return saved
    }

    try await Task.sleep(for: .milliseconds(60))
    await MainActor.run {
      var keys = KeyInjector()
      keys.key(Keysym.returnKey, down: true)
      keys.key(Keysym.returnKey, down: false)
    }

    try await Task.sleep(for: .milliseconds(90))
    await MainActor.run {
      let pb = NSPasteboard.general
      pb.clearContents()
      guard !snapshot.isEmpty else { return }
      let restored = snapshot.map { dict -> NSPasteboardItem in
        let item = NSPasteboardItem()
        for (type, data) in dict { item.setData(data, forType: type) }
        return item
      }
      pb.writeObjects(restored)
    }
  }

  private func focusComposerIfNeeded(pid: pid_t) {
    let systemFocused = AXUIElementCreateSystemWide().element(kAXFocusedUIElementAttribute)
    if let systemFocused {
      var focusedPID: pid_t = 0
      AXUIElementGetPid(systemFocused, &focusedPID)
      if focusedPID == pid, systemFocused.isSettable(kAXSelectedTextRangeAttribute) == true {
        return
      }
    }
    let appElement = AXUIElementCreateApplication(pid)
    guard let window = appElement.standardWindow else { return }
    if let input = Self.findEditableInput(in: window, budget: 300) {
      input.set(kAXFocusedAttribute, kCFBooleanTrue)
    }
  }

  private static func findEditableInput(in root: AXUIElement, budget: Int) -> AXUIElement? {
    var queue = [root]
    var visited = 0
    var bestInput: (element: AXUIElement, maxY: CGFloat)?
    while !queue.isEmpty, visited < budget {
      let current = queue.removeFirst()
      visited += 1
      let role = current.value(kAXRoleAttribute) as? String ?? ""
      if (role == kAXTextAreaRole as String || role == kAXTextFieldRole as String),
         current.isSettable(kAXSelectedTextRangeAttribute) == true {
        let maxY = current.frame?.maxY ?? 0
        // Composer sits near the bottom of the window; pick the lowest editable text area.
        if bestInput == nil || maxY >= (bestInput?.maxY ?? 0) {
          bestInput = (current, maxY)
        }
      }
      if let children = current.value(kAXChildrenAttribute) as? [AXUIElement] {
        queue.append(contentsOf: children)
      }
    }
    return bestInput?.element
  }

  // Codex's own button titles across shipped languages.
  private static let allowKeywords = [
    "allow", "approve", "accept", "run", "yes",
    "允许", "批准", "同意", "运行", "继续", // l10n: not interface text
    "允許", "核准", "執行", "繼續", // l10n: not interface text
    "許可", "承認", "実行", "続行", // l10n: not interface text
    "разрешить", "одобрить", "выполнить", "продолжить",
    "izin ver", "onayla", "kabul et", "çalıştır",
  ]
  private static let denyKeywords = [
    "deny", "reject", "decline", "cancel", "no",
    "拒绝", "取消", "不允许", // l10n: not interface text
    "拒絕", "不允許", // l10n: not interface text
    "拒否", "キャンセル", // l10n: not interface text
    "отклонить", "запретить", "отмена", "отменить",
    "reddet", "iptal", "vazgeç",
  ]
  private static let stopKeywords = [
    "stop", "interrupt", "abort",
    "停止", "中断", "中斷", // l10n: not interface text
    "остановить", "прервать",
    "durdur",
  ]

  /// Checks whether the running ChatGPT/Codex window is displaying an approval button for an in-flight tool call.
  private static func detectDesktopApproval(pendingCommand: String) -> String? {
    guard AXIsProcessTrusted(),
          let app = bundleIdentifiers.lazy
            .flatMap({ NSRunningApplication.runningApplications(withBundleIdentifier: $0) })
            .first(where: { !$0.isTerminated })
    else { return nil }
    let appElement = AXUIElementCreateApplication(app.processIdentifier)
    guard let window = appElement.standardWindow else { return nil }
    let buttons = findButtons(in: window, budget: 260)
    let hasAllow = buttons.contains { matches($0.label, anyOf: allowKeywords) }
    let hasDeny = buttons.contains { matches($0.label, anyOf: denyKeywords) }
    return (hasAllow && hasDeny) ? pendingCommand : nil
  }

  private func pressApprovalButton(allow: Bool, pid: pid_t) -> Bool {
    let appElement = AXUIElementCreateApplication(pid)
    guard let window = appElement.standardWindow else { return false }
    let keywords = allow ? Self.allowKeywords : Self.denyKeywords
    guard let match = Self.findButtons(in: window, budget: 280).first(where: { Self.matches($0.label, anyOf: keywords) })
    else { return false }
    return AXUIElementPerformAction(match.element, kAXPressAction as CFString) == .success
  }

  private func pressStopButton(pid: pid_t) -> Bool {
    let appElement = AXUIElementCreateApplication(pid)
    guard let window = appElement.standardWindow else { return false }
    guard let match = Self.findButtons(in: window, budget: 240).first(where: { Self.matches($0.label, anyOf: Self.stopKeywords) })
    else { return false }
    return AXUIElementPerformAction(match.element, kAXPressAction as CFString) == .success
  }

  private static func findButtons(in root: AXUIElement, budget: Int) -> [(element: AXUIElement, label: String)] {
    var queue = [root]
    var visited = 0
    var results: [(AXUIElement, String)] = []
    while !queue.isEmpty, visited < budget {
      let current = queue.removeFirst()
      visited += 1
      let role = current.value(kAXRoleAttribute) as? String ?? ""
      if role == kAXButtonRole as String {
        let title = (current.value(kAXTitleAttribute) as? String)
          ?? (current.value(kAXDescriptionAttribute) as? String)
          ?? ""
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !trimmed.isEmpty {
          results.append((current, trimmed))
        }
      }
      if let children = current.value(kAXChildrenAttribute) as? [AXUIElement] {
        queue.append(contentsOf: children)
      }
    }
    return results
  }

  private static func matches(_ label: String, anyOf keywords: [String]) -> Bool {
    keywords.contains { word in
      label == word || label.hasPrefix("\(word) ") || label.hasSuffix(" \(word)") || label.contains(word)
    }
  }
}

// MARK: - DispatchSource File Watcher

private final class RolloutWatcher: @unchecked Sendable {
  private let threadID: String
  private let queue: DispatchQueue
  private let resolveRollout: @Sendable () -> URL?
  private let detectApproval: @Sendable (String) -> String?
  private let yield: @Sendable (SurfaceSnapshot) -> Void
  private let fail: @Sendable (Error) -> Void

  private var state = CodexRolloutState()
  private var currentURL: URL?
  private var fd: Int32 = -1
  private var fileSource: DispatchSourceFileSystemObject?
  private var pollTimer: DispatchSourceTimer?
  private var stopped = false
  private var initialCursor: UInt64
  private var hasEmittedInitial = false
  private var lastEmittedStatus: SurfaceStatus?

  init(
    threadID: String,
    initialCursor: UInt64,
    codexHome: URL,
    queue: DispatchQueue,
    resolveRollout: @escaping @Sendable () -> URL?,
    detectApproval: @escaping @Sendable (String) -> String?,
    yield: @escaping @Sendable (SurfaceSnapshot) -> Void,
    fail: @escaping @Sendable (Error) -> Void
  ) {
    self.threadID = threadID
    self.initialCursor = initialCursor
    self.queue = queue
    self.resolveRollout = resolveRollout
    self.detectApproval = detectApproval
    self.yield = yield
    self.fail = fail
  }

  func start() {
    queue.async { [self] in
      guard !stopped else { return }
      guard let url = resolveRollout() else {
        fail(SurfaceError.threadNotFound(threadID))
        return
      }
      openAndTail(url, resetState: true, targetCursor: initialCursor)
      let timer = DispatchSource.makeTimerSource(queue: queue)
      timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
      timer.setEventHandler { [weak self] in self?.tick() }
      timer.resume()
      pollTimer = timer
    }
  }

  func stop() {
    queue.async { [self] in
      guard !stopped else { return }
      stopped = true
      pollTimer?.cancel()
      pollTimer = nil
      closeSource()
    }
  }

  private func openAndTail(_ url: URL, resetState: Bool, targetCursor: UInt64) {
    closeSource()
    let descriptor = open(url.path, O_RDONLY | O_EVTONLY)
    guard descriptor >= 0 else {
      fail(SurfaceError.threadNotFound(threadID))
      return
    }
    currentURL = url
    fd = descriptor
    if resetState {
      state = CodexRolloutState()
    }

    // Parse from byte 0 so in-flight tool call IDs and context are reconstructed accurately, then emit either full
    // snapshot (when `targetCursor == 0` or rollout switched) or only bytes past `targetCursor`.
    drainFile(targetCursor: targetCursor, forceReset: !hasEmittedInitial && targetCursor == 0 || resetState && hasEmittedInitial)

    let source = DispatchSource.makeFileSystemObjectSource(
      fileDescriptor: descriptor,
      eventMask: [.extend, .write, .rename, .delete],
      queue: queue
    )
    source.setEventHandler { [weak self] in
      guard let self, !self.stopped else { return }
      let flags = source.data
      if flags.contains(.delete) || flags.contains(.rename) {
        if let latest = self.resolveRollout() {
          self.openAndTail(latest, resetState: latest != self.currentURL, targetCursor: 0)
        }
        return
      }
      self.drainFile(targetCursor: nil, forceReset: false)
    }
    source.setCancelHandler {
      close(descriptor)
    }
    source.resume()
    fileSource = source
  }

  private func closeSource() {
    if let fileSource {
      fileSource.cancel()
      self.fileSource = nil
      fd = -1
    } else if fd >= 0 {
      close(fd)
      fd = -1
    }
  }

  private func tick() {
    guard !stopped else { return }
    // Check if thread reverted to a newer rollout file (`rollout-*-<threadID>_<rolloutID>.jsonl`).
    if let latest = resolveRollout(), latest != currentURL {
      openAndTail(latest, resetState: true, targetCursor: 0)
      return
    }
    drainFile(targetCursor: nil, forceReset: false)

    // When a tool call has been awaiting execution for >= 800 ms, check whether the desktop window shows an approval card.
    if let pending = state.pendingCall, ContinuousClock.now - pending.startedAt >= .milliseconds(800) {
      let effectiveStatus: SurfaceStatus = if let prompt = detectApproval(pending.command) {
        .awaitingApproval(id: pending.id, command: prompt, reason: nil)
      } else {
        state.status
      }
      if effectiveStatus != lastEmittedStatus {
        lastEmittedStatus = effectiveStatus
        yield(SurfaceSnapshot(cursor: state.cursor, reset: false, blocks: [], status: effectiveStatus))
      }
    }
  }

  private func drainFile(targetCursor: UInt64?, forceReset: Bool) {
    guard let url = currentURL, let handle = try? FileHandle(forReadingFrom: url) else { return }
    defer { try? handle.close() }

    let fileLength = (try? handle.seekToEnd()) ?? 0
    if let targetCursor, targetCursor > 0, state.cursor == 0 {
      // Reconstruct state up to `min(targetCursor, fileLength)` silently, then emit delta after `targetCursor`.
      let replayEnd = min(targetCursor, fileLength)
      try? handle.seek(toOffset: 0)
      if let prefix = try? handle.read(upToCount: Int(replayEnd)) {
        _ = state.consume(prefix, from: 0)
      }
      let start = state.cursor
      try? handle.seek(toOffset: start)
      let tail = (try? handle.readToEnd()) ?? Data()
      let deltaBlocks = state.consume(tail, from: start)
      hasEmittedInitial = true
      lastEmittedStatus = state.status
      yield(SurfaceSnapshot(cursor: state.cursor, reset: false, blocks: deltaBlocks, status: state.status))
      return
    }

    let readFrom = state.cursor
    guard fileLength > readFrom || !hasEmittedInitial || forceReset else { return }
    try? handle.seek(toOffset: readFrom)
    let chunk = (try? handle.readToEnd()) ?? Data()
    let deltaBlocks = state.consume(chunk, from: readFrom)
    let isReset = forceReset || (!hasEmittedInitial && (targetCursor ?? 0) == 0)
    let outgoingBlocks = isReset ? state.blocks : deltaBlocks

    guard !outgoingBlocks.isEmpty || !hasEmittedInitial || state.status != lastEmittedStatus else { return }
    hasEmittedInitial = true
    lastEmittedStatus = state.status
    yield(SurfaceSnapshot(cursor: state.cursor, reset: isReset, blocks: outgoingBlocks, status: state.status))
  }
}
