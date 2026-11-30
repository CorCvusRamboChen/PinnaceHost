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
  /// The Touch Bar read after the frontmost app's titles settle, while they are still changing.
  private var titleFollow: Task<Void, Never>?
  /// The Touch Bar last sent after a title change, so an unchanged bar without a new preview is not sent again.
  private var titleFollowSent: ControlResponse?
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
    let (bar, previews) = await touchBar(of: app, withEveryPreview: true)
    reply(bar)
    previews.forEach(reply.blob)
  }

  /// Presses the Touch Bar item at `path`, and replies with the bar as it is afterwards, or `touchBarFailed`.
  func pressTouchBarItem(at path: [Int], in processIdentifier: pid_t, reply: Reply) async {
    guard let touchBarReader, let app = NSRunningApplication(processIdentifier: processIdentifier) else { return }
    do throws(TouchBarReadError) {
      try await touchBarReader.press(path, in: processIdentifier)
    } catch {
      switch error {
      case .notTrusted:
        return reply(.touchBarFailed(message: "需要辅助功能权限：系统设置 → 隐私与安全性 → 辅助功能"))
      case .itemNotFound:
        reply(.touchBarFailed(message: "Touch Bar 已变化，请重试"))
      case .accessibility(let code):
        reply(.touchBarFailed(message: "\(app.localizedName ?? "App")没有响应这个按钮（\(code.rawValue)）"))
      }
    }
    // A press often changes the bar, such as play turning into pause, and the app redraws it a moment later.
    try? await Task.sleep(for: .milliseconds(250))
    let (bar, previews) = await touchBar(of: app, withEveryPreview: false)
    reply(bar)
    previews.forEach(reply.blob)
  }

  /// Takes keyboard focus out of the text input it is in, as the phone puts its keyboard away.
  func leaveTextInput() async {
    await focusedText?.leave()
  }

  /// The text or the selection of `element` changed: the insertion point may have moved, if focus is in it.
  func textChanged(in element: AXUIElement) {
    if let focusedText, CFEqual(focusedText.element, element) { followCaret() }
  }

  /// Answers the phone's menu requests. Presses reply only when they fail.
  func menuResponse(to request: ControlRequest) async -> ControlResponse? {
    do throws(MenuBarError) {
      switch request {
      case .fetchMenuBar:
        guard let app = target ?? NSWorkspace.shared.frontmostApplication else { return nil }
        return .menuBar(menuBar: try await menuBar(of: app))
      case .fetchMenu(let processIdentifier, let index):
        let items = try await menuReader.items(ofMenu: index, in: processIdentifier)
        return .menu(processIdentifier: processIdentifier, index: index, items: items)
      case .pressMenuItem(let processIdentifier, let path):
        try await menuReader.press(path, in: processIdentifier)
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
    // Apps build their Touch Bar after they become active, not at the activation notification.
    try? await Task.sleep(for: .milliseconds(500))
    let (bar, previews) = await touchBar(of: app, withEveryPreview: true)
    broadcast(bar)
    previews.forEach(broadcast.blob)
    // An app without a readable menu bar still replaces the old one, so the phone never presses into the previous app.
    let menuBar = (try? await menuBar(of: app))
      ?? MenuBar(processIdentifier: app.processIdentifier, appName: app.localizedName, titles: [])
    broadcast(.menuBar(menuBar: menuBar))
  }

  /// Sends the phone the Touch Bar again, with a fresh preview, once the frontmost app's titles stop changing: a browser
  /// retitles its window for each tab shown, however it was switched to, and again as the page loads.
  func followTitleChange() {
    guard hasSessions() else { return }
    titleFollow?.cancel()
    titleFollow = Task {
      try? await Task.sleep(for: .milliseconds(400))
      guard !Task.isCancelled, let app = NSWorkspace.shared.frontmostApplication, app != .current else { return }
      let (bar, previews) = await touchBar(of: app, withEveryPreview: false)
      guard !previews.isEmpty || bar != titleFollowSent else { return }
      titleFollowSent = bar
      broadcast(bar)
      previews.forEach(broadcast.blob)
    }
  }

  /// `app`'s Touch Bar for the phone, empty when it can't be read, so the phone never presses into the app before; then
  /// the preview of its selected tab, freshly captured, or of every tab it has.
  private func touchBar(of app: NSRunningApplication, withEveryPreview: Bool) async -> (bar: ControlResponse, previews: [Blob]) {
    let snapshot = await readTouchBar(of: app)
    let captured = await touchBarReader?.selectedTabPreview(of: app.processIdentifier, in: snapshot)
    let titles = snapshot.elements.scrubberItemTitles
    // Tabs that closed long ago are let go once many have piled up.
    if tabPreviews.count > 100 { tabPreviews = tabPreviews.filter { titles.contains($0.key) } }
    if let captured { tabPreviews[captured.title] = captured.jpeg }
    let previews = withEveryPreview
      ? titles.compactMap { title in tabPreviews[title].map { (title, $0) } }
      : [captured].compactMap { $0 }
    return (
      .touchBar(processIdentifier: app.processIdentifier, snapshot: snapshot),
      previews.map { Blob.touchBarPreview(title: $0.0, jpeg: $0.1) }
    )
  }

  /// Reads `app`'s Touch Bar for the phone, empty when it can't be read.
  private func readTouchBar(of app: NSRunningApplication) async -> TouchBarSnapshot {
    let empty = TouchBarSnapshot(bundleIdentifier: app.bundleIdentifier, elements: [])
    guard let touchBarReader else { return empty }
    do throws(TouchBarReadError) {
      return try await touchBarReader.snapshot(of: app.processIdentifier, bundleIdentifier: app.bundleIdentifier)
    } catch {
      log.error("Touch Bar of \(app.localizedName ?? "?", privacy: .public) unreadable: \(String(describing: error), privacy: .public)")
      return empty
    }
  }

  private func menuBar(of app: NSRunningApplication) async throws(MenuBarError) -> MenuBar {
    MenuBar(
      processIdentifier: app.processIdentifier,
      appName: app.localizedName,
      titles: try await menuReader.titles(of: app.processIdentifier)
    )
  }

  /// Sends the operating phone the text input focus moved into once focus settles, or nil when it left one. It is sent
  /// only an input on the stage, so typing at the Mac never brings up its keyboard.
  func followFocus() {
    focusFollow?.cancel()
    focusFollow = Task {
      try? await Task.sleep(for: .milliseconds(150))
      guard !Task.isCancelled else { return }
      let text = await FocusedText.current()
      guard !Task.isCancelled else { return }
      focusedText = text
      focusedTextLocation = await text?.locate()
      // A newer look has taken over if this one was cancelled while Accessibility answered.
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

  /// `location` on the stage, or nil when the input is on another display.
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

extension [TouchBarElement] {
  /// The titles of every scrubber item, such as each tab of Safari's tab scrubber.
  fileprivate var scrubberItemTitles: Set<String> {
    reduce(into: []) { titles, element in
      if element.role == "AXScrubberItem", let title = element.title { titles.insert(title) }
      titles.formUnion(element.children.scrubberItemTitles)
    }
  }
}
