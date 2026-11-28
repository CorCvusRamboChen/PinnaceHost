import AppKit
import Foundation
import IOKit.pwr_mgt
import Observation
import PinnaceHostKit
import PinnaceProtocol

/// Follows the frontmost app and keeps its latest Touch Bar snapshot.
@Observable
final class HostModel {
  private(set) var appName: String?
  private(set) var snapshot: TouchBarSnapshot?
  private(set) var failure: String?
  /// Which phones may connect; nil when this Mac's key can't be read or made.
  let trust: DeviceTrust?
  /// Whether a phone may keep the Mac's own displays lit during its session.
  var allowsVisibleScreen: Bool {
    didSet {
      UserDefaults.standard.set(allowsVisibleScreen, forKey: "allowsVisibleScreen")
      applyPrivacyScreen()
    }
  }
  private(set) var controlPort: UInt16?
  private(set) var controlFailure: String?
  private(set) var activeSessionCount = 0
  private let reader = TouchBarReader()
  private let menuReader = MenuBarReader()
  private let launcher = AppLauncher()
  private let privacyScreen = PrivacyScreen()
  private var pointer = PointerInjector()
  private var keys = KeyInjector()
  /// The glide after the phone's last flick, while it runs.
  private var glide: Task<Void, Never>?
  private var target: NSRunningApplication?
  private var activeSessions: [UUID: (options: SessionOptions, display: VirtualDisplay)] = [:]
  /// The display of the last session to end, kept `spareTime` for the phone to come back to, as after a dropped
  /// connection.
  private var spareDisplay: VirtualDisplay?
  private var spareRelease: Task<Void, Never>?
  /// Where the window each session last put on its display came from.
  private var placements: [UUID: WindowPlacement] = [:]
  /// Keeps the Mac's displays awake while any phone is connected, a sleeping Mac drawing nothing to capture, and until
  /// the spare display is gone, since WindowServer puts off taking a display away while they sleep: one let go then
  /// would stay until someone woke the Mac. The privacy screen keeps them black meanwhile.
  private var displayAwake: IOPMAssertionID = 0
  /// Keeps the pointer hidden while any phone is connected: touch needs none, and the Mac draws it into the video.
  private var pointerHiding: Task<Void, Never>?
  /// Every window that existed when each session last put one on its display: a window not among them is new.
  private var windowsAtPlacement: [UUID: Set<CGWindowID>] = [:]
  /// The focused window at the last look, while any session has a window on its display.
  private var lastFocus: CGWindowID?
  /// Whether `awaitWindow` is looking for the window another app opens; focus changes are its own meanwhile.
  private var awaiting = false
  /// Launches under way, which move windows and focus themselves.
  private var launching = 0
  @ObservationIgnored private var focusWatcher: FocusWatcher?
  private var relayServer: RelayServer?
  /// Previews of the tabs in Touch Bar tab scrubbers, by title, captured as each tab is shown.
  @ObservationIgnored private var tabPreviews: [String: Data] = [:]
  /// The Touch Bar read after the frontmost app's titles settle, while they are still changing.
  @ObservationIgnored private var titleFollow: Task<Void, Never>?
  /// The Touch Bar last sent after a title change, so an unchanged bar without a new preview is not sent again.
  @ObservationIgnored private var titleFollowSent: ControlResponse?
  /// Where focus is sent to the phone once it settles: an app coming forward can report it in a text field, then in the
  /// window, within milliseconds.
  @ObservationIgnored private var focusFollow: Task<Void, Never>?
  /// The text input focus is in, while it is in one.
  @ObservationIgnored private var focusedText: FocusedText?
  /// Where `focusedText` was last sent, so a notification that moved nothing sends nothing.
  @ObservationIgnored private var focusedTextLocation: FocusedText.Location?
  /// Coalesces the burst of value and selection notifications one keystroke sets off.
  @ObservationIgnored private var caretFollow: Task<Void, Never>?
  /// The menu the phone was sent as `contextMenu`, while it is open on the Mac.
  @ObservationIgnored private var openMenu: AXUIElement?

  var capabilities: HostCapabilities {
    HostCapabilities(canDisablePrivacyScreen: allowsVisibleScreen, computerName: DeviceTrust.computerName)
  }

  init() {
    trust = DeviceIdentity.load(tag: (Bundle.main.bundleIdentifier ?? "PinnaceHost") + ".identity")
      .map(DeviceTrust.init(identity:))
    allowsVisibleScreen = UserDefaults.standard.bool(forKey: "allowsVisibleScreen")
    UserDefaults.standard.removeObject(forKey: "pairingCode")
    if !TouchBarReader.isTrusted { TouchBarReader.requestTrust() }
    Task.detached(priority: .utility) { TouchBarSymbols.prepare() }
    // The stream and the launcher's window previews need Screen Recording. Asked here, while someone is at the Mac;
    // macOS shows the prompt only the first time.
    if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
    controlFailure = trust == nil ? "无法在钥匙串中读取或创建这台 Mac 的密钥" : nil
    if let trust { startControlServer(trust: trust) }
    // A display coming, going or changing size needs its cover to follow.
    Task {
      for await _ in NotificationCenter.default.notifications(named: NSApplication.didChangeScreenParametersNotification) {
        applyPrivacyScreen()
      }
    }
    // A cold-launched app comes forward before its menus can be read, so its finished launch is read again.
    [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didLaunchApplicationNotification].forEach { name in
      Task {
        for await _ in NSWorkspace.shared.notificationCenter.notifications(named: name) {
          await followFrontmostApp()
        }
      }
    }
    focusWatcher = FocusWatcher { [weak self] event in
      guard let self else { return }
      switch event {
      case .window: Task { await self.followOpenedWindow() }
      case .title: followTitleChange()
      case .focus: followFocus()
      case .text(let element):
        if let focusedText, CFEqual(focusedText.element, element) { followCaret() }
      case .menuOpened(let menu): showMenu(menu)
      case .menuClosed(let menu):
        guard let openMenu, CFEqual(openMenu, menu) else { return }
        self.openMenu = nil
        relayServer?.broadcast(.contextMenuClosed)
      }
    }
  }

  func refresh() {
    guard let target else { return }
    guard let reader else {
      failure = "此系统不支持虚拟 Touch Bar"
      return
    }
    appName = target.localizedName
    do {
      snapshot = try reader.snapshot(of: target)
      failure = nil
    } catch .notTrusted {
      failure = "需要辅助功能权限：系统设置 → 隐私与安全性 → 辅助功能"
    } catch {
      failure = "读取失败：\(error)"
    }
  }

  /// Makes session `id`'s display, or reuses the one a session left a moment ago, and blacks the Mac's out.
  func beginSession(id: UUID, options: SessionOptions) async throws -> RelayServer.SessionStart {
    guard CGPreflightScreenCaptureAccess() else { throw HostFailure.screenRecording }
    spareRelease?.cancel()
    var activity: IOPMAssertionID = 0
    IOPMAssertionDeclareUserActivity("Pinnace" as CFString, kIOPMUserActiveLocal, &activity)
    if displayAwake == 0 {
      IOPMAssertionCreateWithName(
        kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
        "Pinnace" as CFString, &displayAwake
      )
    }
    let display: VirtualDisplay
    if let spareDisplay {
      self.spareDisplay = nil
      if spareDisplay.geometry != options.display { await spareDisplay.resize(to: options.display) }
      display = spareDisplay
    } else {
      guard let created = await VirtualDisplay(options.display) else { throw HostFailure.virtualDisplay }
      display = created
    }
    activeSessions[id] = (options, display)
    activeSessionCount = activeSessions.count
    if pointerHiding == nil {
      pointerHiding = Task {
        // Another app coming forward or a display being added shows the pointer again, with no notice to listen for.
        while !Task.isCancelled {
          pointer.keepHidden()
          try? await Task.sleep(for: .milliseconds(100))
        }
      }
    }
    return RelayServer.SessionStart(
      appliedPrivacyScreen: applyPrivacyScreen(), displayID: display.id, display: display.geometry
    )
  }

  func resize(session id: UUID, to geometry: DisplayGeometry) async -> DisplayGeometry {
    guard let display = activeSessions[id]?.display else { return geometry }
    await display.resize(to: geometry)
    return display.geometry
  }

  /// Puts back the window the session showed and keeps its display `spareTime` for the phone to come back to.
  func endSession(id: UUID) async {
    guard let session = activeSessions.removeValue(forKey: id) else { return }
    activeSessionCount = activeSessions.count
    if let placement = placements.removeValue(forKey: id) { await launcher.restore(placement) }
    windowsAtPlacement[id] = nil
    // A spare from an earlier session goes now, while the displays are still kept awake.
    spareDisplay = session.display
    spareRelease?.cancel()
    spareRelease = Task {
      try? await Task.sleep(for: Self.spareTime)
      guard !Task.isCancelled else { return }
      spareDisplay = nil
      guard activeSessions.isEmpty else { return }
      IOPMAssertionRelease(displayAwake)
      displayAwake = 0
    }
    if activeSessions.isEmpty {
      pointerHiding?.cancel()
      pointerHiding = nil
      pointer.show()
    }
    applyPrivacyScreen()
  }

  private static let spareTime = Duration.seconds(15)

  /// Covers the Mac's own displays while any session runs, unless every session asked to keep them visible and the
  /// Mac's owner allows that. Returns whether they are covered.
  @discardableResult private func applyPrivacyScreen() -> Bool {
    let blanking = !activeSessions.isEmpty
      && (!allowsVisibleScreen || activeSessions.values.contains { $0.options.privacyScreen })
    guard blanking else {
      privacyScreen.uncover()
      return false
    }
    privacyScreen.cover(keeping: Set(activeSessions.values.map(\.display.id) + [spareDisplay?.id].compactMap { $0 }))
    return true
  }

  /// Answers the phone's requests once its session is ready.
  func handleControl(_ request: ControlRequest, from id: UUID, reply: @escaping @Sendable (ControlResponse) -> Void) async {
    switch request {
    case .pointer(let x, let y, let buttons):
      guard let bounds = displayBounds(of: id) else { return }
      pointer.move(to: location(x, y, in: bounds), pressed: buttons)
    case .scroll(let x, let y, let dx, let dy, let phase):
      guard let bounds = displayBounds(of: id) else { return }
      let at = location(x, y, in: bounds)
      let delta = CGVector(dx: dx * bounds.width, dy: dy * bounds.height)
      switch phase {
      case .momentumBegan:
        stopGlide(at: at)
        pointer.scroll(at: at, by: .zero, phase: .momentumBegan)
        glide = Task { await runGlide(at: at, velocity: delta) }
      case .momentumEnded:
        stopGlide(at: at)
      case .began, .changed, .ended, .momentum:
        pointer.scroll(at: at, by: delta, phase: phase)
      }
    case .fetchLauncher(let cachedIcons):
      let contents = await launcher.contents()
      reply(.launcher(contents))
      // The windows sit at the top of the launcher, so their icons and previews come before the app grid's icons.
      var seen = Set(cachedIcons)
      await launcher.icons(contents.windows.compactMap(\.appPath).filter { seen.insert($0).inserted }) {
        reply(.appIcon(path: $0, png: $1))
      }
      await launcher.thumbnails(contents.windows.map(\.id)) { reply(.windowThumbnail(id: $0, jpeg: $1)) }
      await launcher.icons(contents.apps.map(\.path).filter { seen.insert($0).inserted }) {
        reply(.appIcon(path: $0, png: $1))
      }
    case .key(let keysym, let down):
      keys.key(keysym, down: down)
    case .text(let text):
      keys.type(text)
    case .openApp(let path):
      await launch(for: id, reply: reply) { area throws(LaunchError) in
        try await launcher.open(appAt: path, in: area)
      }
    case .showWindow(let windowID, let processIdentifier):
      await launch(for: id, showing: windowID, reply: reply) { area throws(LaunchError) in
        try await launcher.show(window: windowID, of: processIdentifier, in: area)
      }
    case .fetchTouchBar:
      guard let app = target ?? NSWorkspace.shared.frontmostApplication else { return }
      touchBar(of: app, withEveryPreview: true).forEach(reply)
    case .pressTouchBarItem(let processIdentifier, let path):
      guard let reader, let app = NSRunningApplication(processIdentifier: processIdentifier) else { return }
      do throws(TouchBarReadError) {
        try reader.press(path, in: processIdentifier)
      } catch {
        switch error {
        case .notTrusted:
          return reply(.touchBarFailed("需要辅助功能权限：系统设置 → 隐私与安全性 → 辅助功能"))
        case .itemNotFound:
          reply(.touchBarFailed("Touch Bar 已变化，请重试"))
        case .accessibility(let code):
          reply(.touchBarFailed("\(app.localizedName ?? "App")没有响应这个按钮（\(code.rawValue)）"))
        }
      }
      // A press often changes the bar, such as play turning into pause, and the app redraws it a moment later.
      try? await Task.sleep(for: .milliseconds(250))
      touchBar(of: app, withEveryPreview: false).forEach(reply)
    case .closeContextMenu(let path):
      guard let menu = openMenu else { return }
      openMenu = nil
      do throws(MenuBarError) {
        try menuReader.close(menu, choosing: path)
      } catch {
        reply(.menuFailed(error.description))
      }
    default:
      guard let response = await handleMenuRequest(request) else { return }
      reply(response)
    }
  }

  /// Runs `body` with the usable area of session `id`'s display, and replies `launched`, or `launchFailed` when either
  /// fails. The window the session showed before goes back first, unless it is `windowID`.
  private func launch(
    for id: UUID,
    showing windowID: UInt32? = nil,
    reply: (ControlResponse) -> Void,
    _ body: (CGRect) async throws(LaunchError) -> WindowPlacement
  ) async {
    launching += 1
    defer { launching -= 1 }
    do throws(LaunchError) {
      guard let displayID = activeSessions[id]?.display.id,
            let phoneScreen = NSScreen.screens.first(where: { $0.displayID == displayID }),
            let primary = NSScreen.screens.first
      else { throw .displayNotFound("Pinnace") }
      // The window shown before goes back to its own display before the next one comes over.
      if let previous = placements[id], previous.windowID != windowID {
        placements[id] = nil
        await launcher.restore(previous)
      }
      // Below the display's own menu bar, flipped to the top-left origin Accessibility uses.
      let visible = phoneScreen.visibleFrame
      let placement = try await body(
        CGRect(x: visible.minX, y: primary.frame.maxY - visible.maxY, width: visible.width, height: visible.height)
      )
      // Showing the same window again keeps its first placement, which still knows where it came from.
      if placements[id] == nil { placements[id] = placement }
      windowsAtPlacement[id] = launcher.windowIDs()
      // Focus changes while the window moved were ignored; focus ends on the window shown.
      lastFocus = placement.windowID
      reply(.launched)
      // An input focused before the window came over is now on the phone's display, though focus never moved.
      followFocus()
    } catch {
      reply(.launchFailed(error.description))
    }
  }

  /// Puts a window opened from the one a session shows, such as a document double-clicked in Finder, on that session's
  /// display in its place. Only a new window that takes focus from the shown one counts, so someone at the Mac switching
  /// to their own windows keeps them. Runs on each change `FocusWatcher` reports.
  private func followOpenedWindow() async {
    guard !placements.isEmpty else {
      lastFocus = nil
      return
    }
    guard launching == 0, !awaiting else { return }
    let focus = await launcher.focusedWindow()
    guard launching == 0, !awaiting, focus?.id != lastFocus,
          let placed = placements.first(where: { $0.value.windowID == lastFocus })
    else {
      if let focus { lastFocus = focus.id }
      return
    }
    // Another app came forward from the shown window. Its window can take seconds, and apps such as Microsoft Word report
    // neither its creation nor its focus to Accessibility while they load, so it is looked for until it comes.
    guard let focus, focus.processIdentifier == placed.value.processIdentifier else {
      return await awaitWindow(for: placed.key, replacing: placed.value.windowID)
    }
    lastFocus = focus.id
    guard windowsAtPlacement[placed.key]?.contains(focus.id) == false else { return }
    relayServer?.send(.awaitingWindow(appName: NSRunningApplication(processIdentifier: focus.processIdentifier)?.localizedName ?? ""), to: placed.key)
    await show(focus, on: placed.key)
  }

  /// Looks for a new window taking focus in the frontmost app, which took it from window `shownID` on session `id`'s
  /// display, and puts it there. The phone covers its stream from the start, so it never shows the old window for
  /// seconds. An app opening a document comes forward with its existing windows first, so only a window that wasn't
  /// there when the shown one was placed counts.
  private func awaitWindow(for id: UUID, replacing shownID: CGWindowID) async {
    guard let app = NSWorkspace.shared.frontmostApplication else { return }
    awaiting = true
    defer { awaiting = false }
    relayServer?.send(.awaitingWindow(appName: app.localizedName ?? ""), to: id)
    let start = ContinuousClock.now
    // A cold launch shows its first window long after it comes forward.
    while ContinuousClock.now - start < .seconds(10) || !app.isFinishedLaunching && ContinuousClock.now - start < .seconds(30) {
      try? await Task.sleep(for: .milliseconds(150))
      // The session ended, or the phone picked a window itself.
      guard placements[id]?.windowID == shownID, launching == 0 else { return }
      guard let focus = await launcher.focusedWindow() else { continue }
      if focus.id == shownID { break }
      guard windowsAtPlacement[id]?.contains(focus.id) == false else { continue }
      lastFocus = focus.id
      awaiting = false
      return await show(focus, on: id)
    }
    lastFocus = await launcher.focusedWindow()?.id
    relayServer?.send(.noWindowOpened, to: id)
  }

  private func show(_ window: (id: CGWindowID, processIdentifier: pid_t), on id: UUID) async {
    let send = { [relayServer] (response: ControlResponse) -> Void in relayServer?.send(response, to: id) }
    await launch(for: id, showing: window.id, reply: send) { area throws(LaunchError) in
      try await launcher.show(window: window.id, of: window.processIdentifier, in: area)
    }
  }

  /// Glides a flick on from `velocity`, in points per second, as a trackpad's driver does: here rather than on the phone,
  /// so the network's jitter doesn't make it stutter.
  private func runGlide(at location: CGPoint, velocity: CGVector) async {
    var velocity = velocity
    var last = ContinuousClock.now
    while true {
      try? await Task.sleep(for: .milliseconds(8))
      // `stopGlide` ends a glide it cancels itself, so the next scroll's events never come before the end.
      guard !Task.isCancelled else { return }
      let now = ContinuousClock.now
      let elapsed = (now - last) / .seconds(1)
      last = now
      // UIScrollView's normal deceleration, which the phone also follows: 0.998 of the velocity is kept every millisecond.
      let decay = pow(0.998, elapsed * 1000)
      velocity = CGVector(dx: velocity.dx * decay, dy: velocity.dy * decay)
      guard hypot(velocity.dx, velocity.dy) > 20 else { break }
      pointer.scroll(at: location, by: CGVector(dx: velocity.dx * elapsed, dy: velocity.dy * elapsed), phase: .momentum)
    }
    glide = nil
    pointer.scroll(at: location, by: .zero, phase: .momentumEnded)
  }

  private func stopGlide(at location: CGPoint) {
    guard let glide else { return }
    glide.cancel()
    self.glide = nil
    pointer.scroll(at: location, by: .zero, phase: .momentumEnded)
  }

  /// Session `id`'s virtual display in global points.
  private func displayBounds(of id: UUID) -> CGRect? {
    activeSessions[id].map { CGDisplayBounds($0.display.id) }
  }

  /// The global point at fractions `x`, `y` of `bounds`, kept inside it.
  private func location(_ x: Double, _ y: Double, in bounds: CGRect) -> CGPoint {
    CGPoint(
      x: bounds.minX + min(max(x, 0), 1) * (bounds.width - 1),
      y: bounds.minY + min(max(y, 0), 1) * (bounds.height - 1)
    )
  }

  /// Answers the phone's menu requests. Presses reply only when they fail.
  private func handleMenuRequest(_ request: ControlRequest) async -> ControlResponse? {
    do throws(MenuBarError) {
      switch request {
      case .fetchMenuBar:
        guard let app = target ?? NSWorkspace.shared.frontmostApplication else { return nil }
        return .menuBar(try await menuBar(of: app))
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
      return .menuFailed(error.description)
    }
  }

  private func startControlServer(trust: DeviceTrust) {
    do {
      let server = try RelayServer(
        trust: trust,
        capabilities: { [weak self] in self?.capabilities ?? HostCapabilities(canDisablePrivacyScreen: false) },
        onBeginSession: { [weak self] id, options in
          guard let self else { throw CancellationError() }
          return try await self.beginSession(id: id, options: options)
        },
        onResize: { [weak self] id, geometry in await self?.resize(session: id, to: geometry) ?? geometry },
        onEndSession: { [weak self] id in await self?.endSession(id: id) },
        onControl: { [weak self] id, request, reply in await self?.handleControl(request, from: id, reply: reply) },
        onStateChange: { [weak self] port, failure in
          self?.controlPort = port
          self?.controlFailure = failure
        }
      )
      relayServer = server
      server.start()
    } catch {
      controlFailure = "中继服务启动失败：\(error.localizedDescription)"
    }
  }

  private func followFrontmostApp() async {
    guard let app = NSWorkspace.shared.frontmostApplication, app != .current else { return }
    target = app
    // Apps build their Touch Bar after they become active, not at the activation notification.
    try? await Task.sleep(for: .milliseconds(500))
    refresh()
    touchBar(of: app, withEveryPreview: true).forEach { relayServer?.broadcast($0) }
    // An app without a readable menu bar still replaces the old one, so the phone never presses into the previous app.
    let menuBar = (try? await menuBar(of: app))
      ?? MenuBar(processIdentifier: app.processIdentifier, appName: app.localizedName, titles: [])
    relayServer?.broadcast(.menuBar(menuBar))
  }

  /// Sends the phone the Touch Bar again, with a fresh preview, once the frontmost app's titles stop changing: a browser
  /// retitles its window for each tab shown, however it was switched to, and again as the page loads.
  private func followTitleChange() {
    guard activeSessionCount > 0 else { return }
    titleFollow?.cancel()
    titleFollow = Task {
      try? await Task.sleep(for: .milliseconds(400))
      guard !Task.isCancelled, let app = NSWorkspace.shared.frontmostApplication, app != .current else { return }
      let responses = touchBar(of: app, withEveryPreview: false)
      guard responses.count > 1 || responses.first != titleFollowSent else { return }
      titleFollowSent = responses.first
      responses.forEach { relayServer?.broadcast($0) }
    }
  }

  /// `app`'s Touch Bar for the phone, empty when it can't be read, so the phone never presses into the app before; then
  /// the preview of its selected tab, freshly captured, or of every tab it has.
  private func touchBar(of app: NSRunningApplication, withEveryPreview: Bool) -> [ControlResponse] {
    let snapshot = (try? reader?.snapshot(of: app)) ?? TouchBarSnapshot(bundleIdentifier: app.bundleIdentifier, elements: [])
    let captured = reader?.selectedTabPreview(of: app, in: snapshot)
    let titles = snapshot.elements.scrubberItemTitles
    // Tabs that closed long ago are let go once many have piled up.
    if tabPreviews.count > 100 { tabPreviews = tabPreviews.filter { titles.contains($0.key) } }
    if let captured { tabPreviews[captured.title] = captured.jpeg }
    let previews = withEveryPreview
      ? titles.compactMap { title in tabPreviews[title].map { (title, $0) } }
      : [captured].compactMap { $0 }
    return [.touchBar(processIdentifier: app.processIdentifier, snapshot: snapshot)]
      + previews.map { .touchBarPreview(title: $0.0, jpeg: $0.1) }
  }

  private func menuBar(of app: NSRunningApplication) async throws(MenuBarError) -> MenuBar {
    MenuBar(
      processIdentifier: app.processIdentifier,
      appName: app.localizedName,
      titles: try await menuReader.titles(of: app.processIdentifier)
    )
  }

  /// Sends each phone the text input focus moved into once focus settles, or nil when it left one. A phone is sent only
  /// an input on its own display, so typing at the Mac never brings up its keyboard.
  private func followFocus() {
    focusFollow?.cancel()
    focusFollow = Task {
      try? await Task.sleep(for: .milliseconds(150))
      guard !Task.isCancelled else { return }
      focusedText = FocusedText.current()
      focusedTextLocation = focusedText?.locate()
      activeSessions.keys.forEach { id in
        relayServer?.send(.textInputFocus(focusedTextLocation.flatMap { state(of: $0, for: id) }), to: id)
      }
    }
  }

  /// Sends the phones where the focused input's insertion point went once it settles after a keystroke or a click.
  private func followCaret() {
    caretFollow?.cancel()
    caretFollow = Task {
      try? await Task.sleep(for: .milliseconds(30))
      guard !Task.isCancelled, let location = focusedText?.locate(), location != focusedTextLocation else { return }
      focusedTextLocation = location
      activeSessions.keys.forEach { id in
        guard let state = state(of: location, for: id) else { return }
        relayServer?.send(.textInputMoved(state), to: id)
      }
    }
  }

  /// `location` on session `id`'s display, or nil when the input is on another display.
  private func state(of location: FocusedText.Location, for id: UUID) -> TextInputState? {
    guard let bounds = displayBounds(of: id), bounds.contains(CGPoint(x: location.frame.midX, y: location.frame.midY))
    else { return nil }
    let fraction = { (rect: CGRect) in
      CGRect(
        x: (rect.minX - bounds.minX) / bounds.width, y: (rect.minY - bounds.minY) / bounds.height,
        width: rect.width / bounds.width, height: rect.height / bounds.height
      )
    }
    return TextInputState(frame: fraction(location.frame), caret: location.caret.map(fraction))
  }

  /// Sends `menu`, which just opened, to the phone whose display it opened on, to show there as a native menu.
  private func showMenu(_ menu: AXUIElement) {
    var parent: CFTypeRef?
    AXUIElementCopyAttributeValue(menu, kAXParentAttribute as CFString, &parent)
    var parentRole: CFTypeRef?
    if let parent { AXUIElementCopyAttributeValue(parent as! AXUIElement, kAXRoleAttribute as CFString, &parentRole) }
    // A submenu opens inside a menu the phone was already sent whole.
    guard parentRole as? String != kAXMenuItemRole, let frame = menuReader.frame(ofOpenMenu: menu),
          let id = activeSessions.keys.first(where: { displayBounds(of: $0)?.contains(frame.origin) == true }),
          let bounds = displayBounds(of: id)
    else { return }
    let items = menuReader.items(ofOpenMenu: menu)
    // Lists drawn as menus, such as Safari's address suggestions, have no titled items and are used on the Mac's terms.
    guard items.contains(where: { !$0.title.isEmpty }) else { return }
    openMenu = menu
    relayServer?.send(
      .contextMenu(
        items: items, x: (frame.minX - bounds.minX) / bounds.width, y: (frame.minY - bounds.minY) / bounds.height
      ),
      to: id
    )
  }
}

enum HostFailure: Error, CustomStringConvertible {
  case screenRecording
  case virtualDisplay

  var description: String {
    switch self {
    case .screenRecording: "需要录屏权限：在 Mac 的「系统设置 → 隐私与安全性 → 录屏与系统录音」中允许 Pinnace Host"
    case .virtualDisplay: "无法为 iPhone 创建虚拟显示器"
    }
  }
}

extension NSScreen {
  var displayID: CGDirectDisplayID? {
    (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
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
