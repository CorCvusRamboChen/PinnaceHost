import AppKit
import ApplicationServices
import Foundation
import IOKit.pwr_mgt
import Observation
import OSLog
import PinnaceHostKit
import PinnaceProtocol

private let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "PinnaceHost", category: "AppLauncher")
/// Session ends and how long giving the Mac back takes, at notice level so they're kept on disk:
/// `log show --last 1h --predicate 'category == "Session" OR category == "AppLauncher"'`.
private let sessionLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "PinnaceHost", category: "Session")

/// Runs the relay and the sessions phones begin over it, and follows the frontmost app for them.
@Observable
final class HostModel {
  /// Which phones may connect; nil when this Mac's key can't be read or made.
  let trust: DeviceTrust?
  private(set) var controlPort: UInt16?
  private(set) var controlFailure: String?
  private(set) var activeSessionCount = 0
  /// Displays ColorSync keeps that aren't connected, once there are enough to make apps hang coming forward; else 0.
  private(set) var disconnectedDisplays = 0
  private let reader = TouchBarReader()
  private let menuReader = MenuBarReader()
  private let launcher = AppLauncher()
  private let privacyScreen = PrivacyScreen()
  private var pointer = PointerInjector()
  private var keys = KeyInjector()
  /// The glide after the phone's last flick, while it runs.
  private var glide: Task<Void, Never>?
  private var target: NSRunningApplication?
  /// The display every session shows, made at the size of the first one's phone; the operating session's phone resizes
  /// it.
  private var stage: VirtualDisplay?
  /// Makes `stage` while sessions begin without one; they all wait for it.
  private var stageMaking: Task<Void, Never>?
  /// Sessions waiting for `stage`, which leave the set if their phone goes meanwhile.
  private var startingSessions: Set<UUID> = []
  /// The sessions showing `stage`, with their device's key and name.
  private var viewers: [UUID: (key: String, name: String)] = [:]
  /// The one session operating the Mac. The others watch: their input, launches, presses and unlocking are ignored, as
  /// two phones operating at once would fight over the pointer, the keys held and the window shown.
  private var controller: UUID?
  /// The display of the last session to end, kept `spareTime` for the phone to come back to, as after a dropped
  /// connection.
  private var spareDisplay: VirtualDisplay?
  private var spareRelease: Task<Void, Never>?
  /// Where the Mac's pointer was when the first session began, for it to go back to when the last one ends.
  private var pointerHome: CGPoint?
  /// Where the window last put on `stage` came from.
  private var placement: WindowPlacement?
  /// Where the windows shown before the current one came from. They stay on `stage`, behind the current one, so showing
  /// one again only brings it forward; all go back when the last session ends.
  private var kept: [WindowPlacement] = []
  /// Every window's frame just before the stage was last made. Making it brings back the windows macOS remembers on a
  /// display with its ID, and their frames from then are where they go back to.
  private var homes: [CGWindowID: CGRect] = [:]
  /// Keeps the Mac's displays awake while any phone is connected, a sleeping Mac drawing nothing to capture, and until
  /// the spare display is gone, since WindowServer puts off taking a display away while they sleep: one let go then
  /// would stay until someone woke the Mac. The privacy screen keeps them black meanwhile.
  private var displayAwake: IOPMAssertionID = 0
  /// Keeps the Mac off its input methods while any phone is connected: the phone types with its own.
  @ObservationIgnored private var keyboardLayout: KeyboardLayoutHold?
  /// Every window that existed when the last one was put on `stage`: a window not among them is new.
  private var windowsAtPlacement: Set<CGWindowID>?
  /// The focused window at the last look, while `stage` shows a window.
  private var lastFocus: CGWindowID?
  /// Whether `awaitWindow` is looking for the window another app opens; focus changes are its own meanwhile.
  private var awaiting = false
  /// Launches under way, which move windows and focus themselves.
  private var launching = 0
  /// Looks for the shown window closing, while `stage` shows one.
  @ObservationIgnored private var placementWatch: Task<Void, Never>?
  /// Keeps a newly shown window filling `stage` while its app settles there.
  @ObservationIgnored private var settling: Task<Void, Never>?
  /// Room the shown window took on `stage` beyond the minimum its app lists, as its app kept it larger than that. Kept
  /// until another window is shown or the phone turns, so the stage doesn't shrink and grow again with each of its
  /// app's layouts.
  @ObservationIgnored private var extraRoom = CGSize.zero
  /// The minimize, zoom and full-screen buttons of the shown window, from its top-left corner, which stays at the
  /// stage's area's. The phone's pointer doesn't go there.
  @ObservationIgnored private var titleBarButtons: [CGRect] = []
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

  init() {
    trust = DeviceIdentity.load(tag: (Bundle.main.bundleIdentifier ?? "PinnaceHost") + ".identity")
      .map(DeviceTrust.init(identity:))
    // Accessibility and Screen Recording are asked for in the setup window, not here.
    Task.detached(priority: .utility) { TouchBarSymbols.prepare() }
    controlFailure = trust == nil ? "无法在钥匙串中读取或创建这台 Mac 的密钥" : nil
    if let trust { startControlServer(trust: trust) }
    Task {
      let count = await Task.detached(priority: .utility) { VirtualDisplay.disconnectedColorSyncDisplays() }.value
      // The host's own displays account for at most 4, real ones a few more. With 4 an app coming forward right after
      // a display change hung about 1 s, with 181 about 10 s.
      guard count > 16 else { return log.notice("ColorSync keeps \(count) disconnected displays") }
      log.error("ColorSync keeps \(count) disconnected displays; apps coming forward will hang for seconds")
      disconnectedDisplays = count
    }
    // A display coming, going or changing size needs its cover to follow.
    Task {
      for await _ in NotificationCenter.default.notifications(named: NSApplication.didChangeScreenParametersNotification) {
        applyPrivacyScreen()
      }
    }
    Task {
      for await _ in DistributedNotificationCenter.default().notifications(named: ScreenLock.didLock) {
        relayServer?.broadcast(.screenLocked(await DeviceTrust.currentUser()))
      }
    }
    Task {
      for await _ in DistributedNotificationCenter.default().notifications(named: ScreenLock.didUnlock) {
        relayServer?.broadcast(.screenUnlocked)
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
      }
    }
  }

  /// Shows session `id` the stage, making it first, or reusing the display a session left a moment ago, and blacks the
  /// Mac's displays out. With `.control` the session operates the Mac from now on, and the one that did watches.
  func beginSession(id: UUID, options: SessionOptions, role: SessionRole, key: String) async throws -> RelayServer.SessionStart {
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
    startingSessions.insert(id)
    defer { startingSessions.remove(id) }
    if stage == nil {
      let making = stageMaking ?? Task {
        defer { stageMaking = nil }
        if let spareDisplay, spareDisplay.highDynamicRange == options.highDynamicRange {
          self.spareDisplay = nil
          // A display made roomier for its last window starts the session at the phone's scale.
          if spareDisplay.geometry != options.display || spareDisplay.pointScale != 1 {
            await spareDisplay.resize(to: options.display)
          }
          stage = spareDisplay
          return
        }
        // A spare of the other dynamic range, the phone's HDR setting changed since, goes first.
        spareDisplay = nil
        homes = launcher.windowFrames()
        stage = await VirtualDisplay(options.display, highDynamicRange: options.highDynamicRange)
      }
      stageMaking = making
      await making.value
    }
    guard let stage else { throw HostFailure.virtualDisplay }
    // The session ended while the stage was made, and `endSession` found nothing to end: left in, the stage would keep
    // the privacy screen up for good, if no other session shows it.
    guard startingSessions.contains(id) else {
      if viewers.isEmpty, startingSessions.isEmpty {
        self.stage = nil
        keepSpare(stage)
        applyPrivacyScreen()
      }
      throw CancellationError()
    }
    if viewers.isEmpty { pointerHome = CGEvent(source: nil)?.location }
    viewers[id] = (key, trust?.approved.first { $0.key == key }?.name ?? "另一台设备")
    activeSessionCount = viewers.count
    // Told to the others now, and to this one with `sessionReady`.
    if role == .control { takeControl(for: id) }
    applyPrivacyScreen()
    return RelayServer.SessionStart(
      displayID: stage.id, menuBarHeight: stage.menuBarHeight, display: stage.geometry,
      highDynamicRange: stage.highDynamicRange, controller: controller(seenBy: id), showsWindow: placement != nil
    )
  }

  /// Makes session `id` the one operating the Mac, and tells every session.
  private func takeControl(for id: UUID) {
    guard viewers[id] != nil, controller != id else { return }
    // Whatever the last one held would stay held, under the new one's fingers.
    pointer.releaseButtons()
    keys.releaseModifiers()
    controller = id
    announceController()
    // The new one's keyboard follows the input focus is in.
    followFocus()
  }

  private func announceController() {
    viewers.keys.forEach { id in
      relayServer?.send(.controller(controller(seenBy: id), showsWindow: placement != nil), to: id)
    }
  }

  private func controller(seenBy id: UUID) -> Controller {
    guard let controller else { return .nobody }
    return controller == id ? .you : .other(name: viewers[controller]?.name ?? "另一台设备")
  }

  /// Sends what only the operating session acts on: its window closing, a window coming in its place, the input focus.
  private func tellController(_ response: ControlResponse) {
    guard let controller else { return }
    relayServer?.send(response, to: controller)
  }

  func resize(session id: UUID, to geometry: DisplayGeometry) async {
    guard id == controller, let stage else { return }
    await stage.resize(to: geometry)
    extraRoom = .zero
    // Turning the phone gives the display its own scale back, which the window may not fit.
    await fitPlacedWindow()
    relayServer?.displayResized(to: stage.geometry)
  }

  /// Once the last session ends, gives the Mac back at once, then puts back the windows shown, and keeps the stage
  /// `spareTime` for the phone to come back to.
  func endSession(id: UUID) async {
    guard viewers.removeValue(forKey: id) != nil else {
      startingSessions.remove(id)
      return
    }
    activeSessionCount = viewers.count
    if controller == id {
      controller = nil
      // A phone gone mid-drag or with a modifier down would leave it held, and the Mac's own clicks and typing with it.
      pointer.releaseButtons()
      keys.releaseModifiers()
      announceController()
    }
    guard viewers.isEmpty, let stage else { return }
    let start = ContinuousClock.now
    self.stage = nil
    windowsAtPlacement = nil
    settling?.cancel()
    settling = nil
    titleBarButtons = []
    keepSpare(stage)
    // Before the window goes back, which takes seconds: the cover takes every click and the pointer stays hidden.
    applyPrivacyScreen()
    // Left on the stage, kept as the spare, the pointer would keep the Mac's attention on a display nobody sees: the
    // menu bar, the Dock and the windows of apps brought up next would go there. A posted move, unlike a warp, also
    // moves that attention.
    if let pointerHome, let location = CGEvent(source: nil)?.location, CGDisplayBounds(stage.id).contains(location) {
      pointer.move(to: pointerHome, pressed: 0)
    }
    pointerHome = nil
    sessionLog.notice("Session \(id.uuidString, privacy: .public) ended; Mac uncovered in \(ContinuousClock.now - start, privacy: .public)")
    let placed = [placement].compactMap { $0 } + kept
    placement = nil
    kept = []
    guard !placed.isEmpty else { return }
    watchPlacements()
    let stageBounds = CGDisplayBounds(stage.id)
    for placement in placed { await launcher.restore(placement, to: homeFrame(of: placement, offStage: stageBounds)) }
    sessionLog.notice("Session \(id.uuidString, privacy: .public) \(placed.count) windows restored in \(ContinuousClock.now - start, privacy: .public)")
  }

  /// Where `placement`'s window goes back to, off the stage. macOS remembers the display a window was on by its ID, so a
  /// stage made again with the same ID brings the window back onto it, and its frame then is on the stage: its frame
  /// from before the stage was made is used, or else, for a window that came after, it is centered on the Mac's display.
  private func homeFrame(of placement: WindowPlacement, offStage stageBounds: CGRect) -> CGRect? {
    guard let frame = placement.frame else { return nil }
    if !stageBounds.contains(CGPoint(x: frame.midX, y: frame.midY)) { return frame }
    if let home = homes[placement.windowID] { return home }
    let display = CGDisplayBounds(CGMainDisplayID())
    let size = CGSize(width: min(frame.width, display.width), height: min(frame.height, display.height))
    return CGRect(x: display.midX - size.width / 2, y: display.midY - size.height / 2, width: size.width, height: size.height)
  }

  /// Keeps `display` `spareTime` for the phone to come back to, then lets the displays sleep if no session is left.
  private func keepSpare(_ display: VirtualDisplay) {
    // A spare from an earlier session goes now, while the displays are still kept awake.
    spareDisplay = display
    spareRelease?.cancel()
    spareRelease = Task {
      try? await Task.sleep(for: Self.spareTime)
      guard !Task.isCancelled else { return }
      spareDisplay = nil
      guard viewers.isEmpty else { return }
      IOPMAssertionRelease(displayAwake)
      displayAwake = 0
    }
  }

  private static let spareTime = Duration.seconds(15)

  /// Covers the Mac's own displays, the pointer clear over them, while any session runs.
  private func applyPrivacyScreen() {
    guard !viewers.isEmpty else {
      privacyScreen.uncover()
      keyboardLayout?.release()
      keyboardLayout = nil
      return
    }
    privacyScreen.cover(keeping: Set([stage?.id, spareDisplay?.id].compactMap { $0 }))
    if keyboardLayout == nil { keyboardLayout = KeyboardLayoutHold() }
  }

  /// Answers the phone's requests once its session is ready.
  func handleControl(_ request: ControlRequest, from id: UUID, reply: @escaping @Sendable (ControlResponse) -> Void) async {
    switch request {
    case .pointer, .scroll, .magnify, .key, .text, .leaveTextInput, .openApp, .showWindow, .closeWindow, .pressMenuItem, .pressTouchBarItem,
      .unlock:
      guard id == controller else { return }
    case .takeControl:
      return takeControl(for: id)
    default:
      break
    }
    switch request {
    case .pointer(let x, let y, let buttons):
      guard let bounds = stage?.area else { return }
      let at = location(x, y, in: bounds)
      // Minimizing leaves the phone showing nothing, and full screen switches the Spaces of every display; hovering
      // opens the green button's menu, which moves and tiles the window. So the pointer doesn't go onto these buttons,
      // unless a drag that began elsewhere passes over them.
      let onButton = titleBarButtons.contains {
        $0.offsetBy(dx: bounds.minX, dy: bounds.minY).insetBy(dx: -2, dy: -2).contains(at)
      }
      guard pointer.isPressing || !onButton else { return }
      pointer.move(to: at, pressed: buttons)
    case .scroll(let x, let y, let dx, let dy, let phase):
      guard let bounds = stage?.area else { return }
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
    case .magnify(let x, let y, let amount, let phase):
      guard let bounds = stage?.area else { return }
      pointer.magnify(at: location(x, y, in: bounds), by: amount, phase: phase)
    case .fetchLauncher(let cachedIcons):
      let start = ContinuousClock.now
      let contents = await launcher.contents()
      reply(.launcher(contents))
      log.notice("Launcher listed \(contents.windows.count) windows, \(contents.apps.count) apps in \(ContinuousClock.now - start, privacy: .public)")
      // The icons, in the launcher's order from the top: the windows' apps, the Dock, the grid. The window previews,
      // slower to capture and larger, come after, and each window shows its app's icon until its own arrives.
      var seen = Set(cachedIcons)
      let paths = contents.windows.compactMap(\.appPath) + (contents.dock + contents.apps).map(\.path)
      let missing = paths.filter { seen.insert($0).inserted }
      await launcher.icons(missing) { reply(.appIcon(path: $0, png: $1)) }
      log.notice("Launcher sent \(missing.count) icons by \(ContinuousClock.now - start, privacy: .public)")
      await launcher.thumbnails(contents.windows.map(\.id)) { reply(.windowThumbnail(id: $0, jpeg: $1)) }
      log.notice("Launcher sent window previews by \(ContinuousClock.now - start, privacy: .public)")
    case .key(let keysym, let down):
      keys.key(keysym, down: down)
    case .text(let text):
      keys.type(text)
    case .leaveTextInput:
      await focusedText?.leave()
    case .openApp(let path):
      await launch(reply: reply) { room throws(LaunchError) in
        try await launcher.open(appAt: path, in: room)
      }
    case .showWindow(let windowID, let processIdentifier):
      await launch(showing: windowID, reply: reply) { room throws(LaunchError) in
        try await launcher.show(window: windowID, of: processIdentifier, in: room)
      }
    case .closeWindow(let windowID, let processIdentifier):
      do throws(LaunchError) {
        guard try await launcher.close(window: windowID, of: processIdentifier) else {
          return reply(.closeFailed("App 没有关闭这个窗口，可能在等你确认是否存储"))
        }
        reply(.launcher(await launcher.contents()))
      } catch {
        reply(.closeFailed(error.description))
      }
    case .unlock(let password):
      // Checked first, so a wrong password is never typed and the lock screen doesn't shake at the Mac.
      guard await DeviceTrust.isLoginPassword(password) else { return reply(.unlockFailed(.wrongPassword)) }
      guard await ScreenLock.unlock(typing: password) else { return reply(.unlockFailed(.stillLocked)) }
      // Also when it wasn't locked any more, which no notification would tell.
      reply(.screenUnlocked)
    case .fetchTouchBar:
      guard let app = target ?? NSWorkspace.shared.frontmostApplication else { return }
      let responses = await touchBar(of: app, withEveryPreview: true)
      responses.forEach(reply)
    case .pressTouchBarItem(let processIdentifier, let path):
      guard let reader, let app = NSRunningApplication(processIdentifier: processIdentifier) else { return }
      do throws(TouchBarReadError) {
        try await reader.press(path, in: processIdentifier)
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
      let responses = await touchBar(of: app, withEveryPreview: false)
      responses.forEach(reply)
    default:
      guard let response = await handleMenuRequest(request) else { return }
      reply(response)
    }
  }

  /// Runs `body` with the stage's usable area, made ready for the window it places, and replies `launched`, or
  /// `launchFailed` when either fails. The window shown before stays on the stage, unless it is `windowID`, and goes back
  /// when the last session ends.
  private func launch(
    showing windowID: UInt32? = nil,
    reply: (ControlResponse) -> Void,
    _ body: (@escaping AppLauncher.WindowArea) async throws(LaunchError) -> WindowPlacement
  ) async {
    launching += 1
    defer { launching -= 1 }
    let start = ContinuousClock.now
    let step = { (name: String) in
      log.notice("Launch: \(name, privacy: .public) at \(ContinuousClock.now - start, privacy: .public)")
    }
    do throws(LaunchError) {
      guard let stage else { throw .displayNotFound("Pinnace") }
      // The window shown before stays on the phone's display, behind the next one, until the session ends.
      if let previous = placement, previous.windowID != windowID {
        placement = nil
        // Without an ID it can't be found again anyway.
        if previous.windowID != 0 { kept.append(previous) }
      }
      extraRoom = .zero
      let placed = try await body { [self] id in
        await makeRoom(for: id)
        return stage.area
      }
      step("window \(placed.windowID) placed")
      // A window shown before keeps its first placement, which still knows where it came from; so does the shown one
      // shown again.
      let earlier = kept.first { $0.windowID == placed.windowID }
      kept.removeAll { $0.windowID == placed.windowID }
      if placement == nil { placement = earlier ?? placed }
      watchPlacements()
      windowsAtPlacement = launcher.windowIDs()
      // Focus changes while the window moved were ignored; focus ends on the window shown.
      lastFocus = placed.windowID
      // The window is on the phone's display, already filled to it, so the phone stops waiting. A window that needs more
      // room gets it after: its app is often too busy right after the move to be asked again for seconds.
      reply(.launched)
      step("launched sent")
      settle()
      // An input focused before the window came over is now on the phone's display, though focus never moved.
      followFocus()
    } catch {
      reply(.launchFailed(error.description))
      step("failed: \(error.description)")
    }
  }

  /// Tells the operating session when the shown window closes, or its app quits, and the stage shows nothing, for the
  /// phone to open its launcher. Accessibility reports no window closing reliably; the window server does.
  private func watchPlacements() {
    placementWatch?.cancel()
    // A window without an ID was never found again anyway.
    guard let windowID = placement?.windowID, windowID != 0 else { return placementWatch = nil }
    placementWatch = Task {
      for await event in WindowServer.events(watching: [windowID]) where event == .closed(windowID) {
        guard placement?.windowID == windowID else { return }
        placement = nil
        windowsAtPlacement = nil
        tellController(.windowClosed)
        return
      }
    }
  }

  /// Keeps the shown window filling the stage for 15 s after it was placed, then reads its title bar buttons. Many apps
  /// lay a window out again on the display it came to, as the phone's has twice the pixels per point, which left it
  /// shorter than the display, after it had filled it; the window server tells each move and size change.
  private func settle() {
    settling?.cancel()
    titleBarButtons = []
    guard let windowID = placement?.windowID, windowID != 0 else { return }
    // Made before the task starts, so no change is missed meanwhile.
    let events = WindowServer.events(watching: [windowID], for: 15)
    settling = Task {
      await fitPlacedWindow()
      if let placement, placement.windowID == windowID {
        titleBarButtons = await launcher.titleBarButtons(of: placement) ?? []
      }
      for await event in events where event == .moved(windowID) || event == .resized(windowID) {
        guard !Task.isCancelled, placement?.windowID == windowID else { return }
        await fitPlacedWindow()
      }
    }
  }

  /// Fills the shown window to the stage's area, after the stage changed size or the window was placed. A window still
  /// larger than the area, its app keeping it larger than the minimum it lists, gives the stage more points: the part
  /// past the display's edge wouldn't show.
  private func fitPlacedWindow() async {
    guard let stage, let placement, placement.windowID != 0 else { return }
    await makeRoom(for: placement.windowID)
    await launcher.fill(placement, in: stage.area)
    guard let frame = launcher.frame(ofWindow: placement.windowID) else { return }
    let area = stage.area
    guard frame.width > area.width + 1 || frame.height > area.height + 1 else { return }
    log.info("Window \(placement.windowID) is \(Int(frame.width))x\(Int(frame.height)) pt on a \(Int(area.width))x\(Int(area.height)) pt area; making room")
    extraRoom = CGSize(width: max(extraRoom.width, frame.width), height: max(extraRoom.height, frame.height))
    await makeRoom(for: placement.windowID)
    await launcher.fill(placement, in: stage.area)
  }

  /// Gives the stage's area the points window `id` needs, and no more: the phone's own size, or the smallest the window's
  /// app lets it be when that is larger, as Music's 980 pt wide window on a phone held upright, which then shows all of
  /// it, smaller. A window that fits the phone gets the phone's size back from the one before.
  private func makeRoom(for id: CGWindowID) async {
    guard let stage else { return }
    let minimum = WindowServer.minimumSize(of: id) ?? .zero
    let needed = CGSize(width: max(minimum.width, extraRoom.width), height: max(minimum.height, extraRoom.height))
    guard await stage.fit(needed) else { return }
    log.info("Window \(id) needs at least \(Int(needed.width))x\(Int(needed.height)) pt; display points scaled \(stage.pointScale)")
    relayServer?.displayChanged()
  }

  /// Puts a window opened from the shown one, such as a document double-clicked in Finder, on the stage in its place.
  /// Only a new window that takes focus from the shown one counts, so someone at the Mac switching to their own windows
  /// keeps them. Runs on each change `FocusWatcher` reports.
  private func followOpenedWindow() async {
    guard placement != nil else {
      lastFocus = nil
      return
    }
    guard launching == 0, !awaiting else { return }
    let focus = await launcher.focusedWindow()
    guard launching == 0, !awaiting, focus?.id != lastFocus, let placed = placement, placed.windowID == lastFocus else {
      if let focus { lastFocus = focus.id }
      return
    }
    // Another app came forward from the shown window. Its window can take seconds, and apps such as Microsoft Word report
    // neither its creation nor its focus to Accessibility while they load, so it is looked for until it comes.
    guard let focus, focus.processIdentifier == placed.processIdentifier else {
      return await awaitWindow(replacing: placed.windowID)
    }
    lastFocus = focus.id
    guard windowsAtPlacement?.contains(focus.id) == false else { return }
    tellController(.awaitingWindow(appName: NSRunningApplication(processIdentifier: focus.processIdentifier)?.localizedName ?? ""))
    await show(focus)
  }

  /// Looks for a new window taking focus in the frontmost app, which took it from window `shownID` on the stage, and puts
  /// it there. The phone covers its stream from the start, so it never shows the old window for seconds. An app opening
  /// a document comes forward with its existing windows first, so only a window that wasn't there when the shown one was
  /// placed counts.
  private func awaitWindow(replacing shownID: CGWindowID) async {
    guard let app = NSWorkspace.shared.frontmostApplication else { return }
    awaiting = true
    defer { awaiting = false }
    tellController(.awaitingWindow(appName: app.localizedName ?? ""))
    let start = ContinuousClock.now
    // A cold launch shows its first window long after it comes forward.
    while ContinuousClock.now - start < .seconds(10) || !app.isFinishedLaunching && ContinuousClock.now - start < .seconds(30) {
      try? await Task.sleep(for: .milliseconds(150))
      // The session ended, or the phone picked a window itself.
      guard placement?.windowID == shownID, launching == 0 else { return }
      guard let focus = await launcher.focusedWindow() else { continue }
      if focus.id == shownID { break }
      guard windowsAtPlacement?.contains(focus.id) == false else { continue }
      lastFocus = focus.id
      awaiting = false
      return await show(focus)
    }
    lastFocus = await launcher.focusedWindow()?.id
    tellController(.noWindowOpened)
  }

  private func show(_ window: (id: CGWindowID, processIdentifier: pid_t)) async {
    await launch(showing: window.id, reply: tellController) { room throws(LaunchError) in
      try await launcher.show(window: window.id, of: window.processIdentifier, in: room)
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
        capabilities: { [weak self] key in
          // A device coming back, as after a dropped connection, takes over from itself without being asked.
          let operating = self?.controller.flatMap { self?.viewers[$0] }
          return HostCapabilities(
            computerName: DeviceTrust.computerName, controller: operating?.key == key ? nil : operating?.name
          )
        },
        onBeginSession: { [weak self] id, options, role, key in
          guard let self else { throw CancellationError() }
          return try await self.beginSession(id: id, options: options, role: role, key: key)
        },
        onResize: { [weak self] id, geometry in await self?.resize(session: id, to: geometry) },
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
    let responses = await touchBar(of: app, withEveryPreview: true)
    responses.forEach { relayServer?.broadcast($0) }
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
      let responses = await touchBar(of: app, withEveryPreview: false)
      guard responses.count > 1 || responses.first != titleFollowSent else { return }
      titleFollowSent = responses.first
      responses.forEach { relayServer?.broadcast($0) }
    }
  }

  /// `app`'s Touch Bar for the phone, empty when it can't be read, so the phone never presses into the app before; then
  /// the preview of its selected tab, freshly captured, or of every tab it has.
  private func touchBar(of app: NSRunningApplication, withEveryPreview: Bool) async -> [ControlResponse] {
    let snapshot = await readTouchBar(of: app)
    let captured = await reader?.selectedTabPreview(of: app.processIdentifier, in: snapshot)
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

  /// Reads `app`'s Touch Bar for the phone, empty when it can't be read.
  private func readTouchBar(of app: NSRunningApplication) async -> TouchBarSnapshot {
    let empty = TouchBarSnapshot(bundleIdentifier: app.bundleIdentifier, elements: [])
    guard let reader else { return empty }
    do throws(TouchBarReadError) {
      return try await reader.snapshot(of: app.processIdentifier, bundleIdentifier: app.bundleIdentifier)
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
  private func followFocus() {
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
      tellController(.textInputFocus(focusedTextLocation.flatMap(state(of:))))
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
      tellController(.textInputMoved(state))
    }
  }

  /// `location` on the stage, or nil when the input is on another display.
  private func state(of location: FocusedText.Location) -> TextInputState? {
    guard let bounds = stage?.area, bounds.contains(CGPoint(x: location.frame.midX, y: location.frame.midY))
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
