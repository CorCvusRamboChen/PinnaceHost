import AppKit
import Foundation
import OSLog
import PinnaceHostKit
import PinnaceProtocol

private let log = Logger.host("FrontAppFeed")

/// What follows the frontmost app to the phones: its menu bar, its Touch Bar, and the text input focus is in.
final class FrontAppFeed {
  /// Nil when this macOS has no Touch Bar simulator to start.
  private let touchBarReader = TouchBarReader()
  private let menuReader = MenuBarReader()
  /// The stage's area, while there is a stage; only an input on it is told to the phone.
  private let stageArea: () -> CGRect?
  private let hasSessions: () -> Bool
  /// Sends to every session.
  private let broadcast: Reply
  /// Sends to the session operating the Mac.
  private let tellController: (ControlResponse) -> Void

  /// The app last seen in front, other than the host itself.
  private var target: NSRunningApplication?
  /// Previews of the tabs in Touch Bar tab scrubbers, by title, captured as each tab is shown.
  private var tabPreviews: [String: Data] = [:]
  /// Coalesces in-app UI, focus, and title changes before reading and diffing the Touch Bar.
  private var touchBarSync: Task<Void, Never>?
  /// The last Touch Bar broadcast or replied, so unchanged snapshots are not re-sent.
  private var lastSentTouchBar: (pid: pid_t, items: [TouchBarItem])?
  /// Where focus is sent to the phone once it settles: an app coming forward can report it in a text field, then in
  /// the window, within milliseconds.
  private var focusFollow: Task<Void, Never>?
  /// The text input focus is in, while it is in one.
  private var focusedText: FocusedText?
  /// Where `focusedText` was last sent, so a notification that moved nothing sends nothing.
  private var focusedTextLocation: FocusedText.Location?
  /// Coalesces the burst of value and selection notifications one keystroke sets off.
  private var caretFollow: Task<Void, Never>?

  init(
    stageArea: @escaping () -> CGRect?, hasSessions: @escaping () -> Bool,
    broadcast: Reply, tellController: @escaping (ControlResponse) -> Void
  ) {
    self.stageArea = stageArea
    self.hasSessions = hasSessions
    self.broadcast = broadcast
    self.tellController = tellController
  }

  /// Answers `fetchTouchBar` with the frontmost app's Touch Bar and every tab preview kept for it.
  func fetchTouchBar(reply: Reply) async {
    guard let app = target ?? NSWorkspace.shared.frontmostApplication else { return }
    let snapshot = await touchBar(of: app, withEveryPreview: true, capturePreview: true)
    lastSentTouchBar = (app.processIdentifier, snapshot.items)
    reply(.touchBar(pid: app.processIdentifier, items: snapshot.items))
    snapshot.previews.forEach(reply.blob)
  }

  /// Presses the Touch Bar item at `path`, replies fast (~35ms) for snappy toggle/popover feedback, then schedules a
  /// settle check (220ms) for animated transitions and tab previews.
  func pressTouchBarItem(at path: [Int], in processIdentifier: pid_t, reply: Reply) async {
    guard let touchBarReader, let app = NSRunningApplication(processIdentifier: processIdentifier) else { return }
    do throws(TouchBarReadError) {
      try await touchBarReader.press(path, in: processIdentifier)
    } catch {
      return reply(.touchBarFailed(message: touchBarFailureMessage(error, appName: app.localizedName)))
    }
    try? await Task.sleep(for: .milliseconds(35))
    let snapshot = await touchBar(of: app, withEveryPreview: false, capturePreview: false)
    lastSentTouchBar = (app.processIdentifier, snapshot.items)
    reply(.touchBar(pid: app.processIdentifier, items: snapshot.items))
    scheduleTouchBarSync(delay: .milliseconds(220), capturePreview: true)
  }

  /// Sets the normalized `0...1` value of a Touch Bar slider at `path`, then coalesces a state sync.
  func setTouchBarValue(_ value: Double, at path: [Int], in processIdentifier: pid_t, reply: Reply) async {
    guard let touchBarReader, let app = NSRunningApplication(processIdentifier: processIdentifier) else { return }
    do throws(TouchBarReadError) {
      try await touchBarReader.setValue(value, at: path, in: processIdentifier)
    } catch {
      return reply(.touchBarFailed(message: touchBarFailureMessage(error, appName: app.localizedName)))
    }
    scheduleTouchBarSync(delay: .milliseconds(90), capturePreview: false)
  }

  private func touchBarFailureMessage(_ error: TouchBarReadError, appName: String?) -> String {
    switch error {
    case .notTrusted:
      "需要辅助功能权限：系统设置 → 隐私与安全性 → 辅助功能"
    case .itemNotFound:
      "Touch Bar 已变化，请重试"
    case .accessibility(let code):
      "\(appName ?? "App")没有响应这个控件（\(code.rawValue)）"
    }
  }

  /// Takes keyboard focus out of the text input it is in, as the phone puts its keyboard away.
  func leaveTextInput() async {
    await focusedText?.leave()
  }

  /// The text or value of `element` changed: follow the caret if typing in `focusedText`, otherwise sync Touch Bar state
  /// (e.g. a segment, checkbox, color well, or slider value changed in the app).
  func textChanged(in element: AXUIElement) {
    if let focusedText, CFEqual(focusedText.element, element) {
      followCaret()
    } else {
      scheduleTouchBarSync(delay: .milliseconds(90))
    }
  }

  /// Answers the phone's menu requests. Presses reply only when they fail.
  func menuResponse(to request: ControlRequest) async -> ControlResponse? {
    do throws(MenuBarError) {
      switch request {
      case .fetchMenuBar:
        guard let app = target ?? NSWorkspace.shared.frontmostApplication else { return nil }
        return .menuBar(try await menuBar(of: app))
      case .fetchMenu(let processIdentifier, let index):
        let items = try await menuReader.items(ofMenu: index, in: processIdentifier)
        return .menu(pid: processIdentifier, index: index, items: items)
      case .pressMenuItem(let processIdentifier, let path):
        try await menuReader.press(path, in: processIdentifier)
        scheduleTouchBarSync(delay: .milliseconds(120), capturePreview: true)
        return nil
      default:
        return nil
      }
    } catch {
      return .menuFailed(message: error.description)
    }
  }

  func followFrontmostApp() async {
    guard let app = NSWorkspace.shared.frontmostApplication, app != .current else { return }
    target = app
    touchBarSync?.cancel()
    try? await Task.sleep(for: .milliseconds(80))
    guard target == app else { return }
    touchBarSync?.cancel()
    let menuBar = (try? await menuBar(of: app))
      ?? MenuBar(pid: app.processIdentifier, appName: app.localizedName, titles: [])
    broadcast(.menuBar(menuBar))
    let snapshot = await touchBar(of: app, withEveryPreview: true, capturePreview: false)
    lastSentTouchBar = (app.processIdentifier, snapshot.items)
    broadcast(.touchBar(pid: app.processIdentifier, items: snapshot.items))
    snapshot.previews.forEach(broadcast.blob)
    // Cold-launched or heavy apps finish populating their Touch Bar and window content shortly after activation.
    scheduleTouchBarSync(delay: .milliseconds(380), capturePreview: true)
  }

  /// Debounces Touch Bar reads across focus, UI, and title notifications, broadcasting only when items or previews change.
  func scheduleTouchBarSync(delay: Duration = .milliseconds(80), capturePreview: Bool = false) {
    guard hasSessions() else { return }
    touchBarSync?.cancel()
    touchBarSync = Task {
      try? await Task.sleep(for: delay)
      guard !Task.isCancelled,
            let app = NSWorkspace.shared.frontmostApplication,
            app != .current
      else { return }
      target = app
      let snapshot = await touchBar(of: app, withEveryPreview: false, capturePreview: capturePreview)
      guard !Task.isCancelled else { return }
      let changed = lastSentTouchBar?.pid != app.processIdentifier || lastSentTouchBar?.items != snapshot.items
      if changed {
        lastSentTouchBar = (app.processIdentifier, snapshot.items)
        broadcast(.touchBar(pid: app.processIdentifier, items: snapshot.items))
      }
      snapshot.previews.forEach(broadcast.blob)
    }
  }

  private func touchBar(
    of app: NSRunningApplication, withEveryPreview: Bool, capturePreview: Bool
  ) async -> (items: [TouchBarItem], previews: [Blob]) {
    let items = await readTouchBar(of: app)
    let captured = capturePreview ? await touchBarReader?.selectedTabPreview(of: app.processIdentifier, in: items) : nil
    let titles = items.tabScrubberTitles
    if tabPreviews.count > 100 { tabPreviews = tabPreviews.filter { titles.contains($0.key) } }
    if let captured { tabPreviews[captured.title] = captured.jpeg }
    let previews = withEveryPreview
      ? titles.compactMap { title in tabPreviews[title].map { (title, $0) } }
      : [captured].compactMap { $0 }
    return (items, previews.map { Blob.touchBarPreview(title: $0.0, jpeg: $0.1) })
  }

  private func readTouchBar(of app: NSRunningApplication) async -> [TouchBarItem] {
    guard let touchBarReader else { return [] }
    do throws(TouchBarReadError) {
      return try await touchBarReader.items(of: app.processIdentifier)
    } catch {
      log.error("Touch Bar of \(app.localizedName ?? "?", privacy: .public) unreadable: \(String(describing: error), privacy: .public)")
      return []
    }
  }

  private func menuBar(of app: NSRunningApplication) async throws(MenuBarError) -> MenuBar {
    MenuBar(
      pid: app.processIdentifier,
      appName: app.localizedName,
      titles: try await menuReader.titles(of: app.processIdentifier)
    )
  }

  /// Sends the operating phone the text input focus moved into once focus settles, or nil when it left one.
  func followFocus() {
    focusFollow?.cancel()
    focusFollow = Task {
      try? await Task.sleep(for: .milliseconds(150))
      guard !Task.isCancelled else { return }
      let text = await FocusedText.current()
      guard !Task.isCancelled else { return }
      focusedText = text
      focusedTextLocation = await text?.locate()
      guard !Task.isCancelled else { return }
      tellController(.textInputFocus(state: focusedTextLocation.flatMap(state(of:))))
    }
  }

  /// Sends the operating phone where the focused input's insertion point went once it settles after a keystroke or a click.
  private func followCaret() {
    caretFollow?.cancel()
    caretFollow = Task {
      try? await Task.sleep(for: .milliseconds(30))
      guard !Task.isCancelled, let location = await focusedText?.locate(), !Task.isCancelled else { return }
      guard location != focusedTextLocation else { return }
      focusedTextLocation = location
      guard let state = state(of: location) else { return }
      tellController(.textInputMoved(state: state))
    }
  }

  private func state(of location: FocusedText.Location) -> TextInputState? {
    guard let bounds = stageArea(), bounds.contains(CGPoint(x: location.frame.midX, y: location.frame.midY))
    else { return nil }
    let fraction = { (rect: CGRect) in
      CGRect(
        x: (rect.minX - bounds.minX) / bounds.width, y: (rect.minY - bounds.minY) / bounds.height,
        width: rect.width / bounds.width, height: rect.height / bounds.height
      )
    }
    return TextInputState(frame: fraction(location.frame), caret: location.caret.map(fraction))
  }
}

extension [TouchBarItem] {
  fileprivate var tabScrubberTitles: Set<String> {
    reduce(into: []) { titles, item in
      guard case .scrubber(_, let buttons) = item, buttons.allSatisfy({ $0.color == nil }) else { return }
      for title in buttons.compactMap(\.title) { titles.insert(title) }
    }
  }
}
