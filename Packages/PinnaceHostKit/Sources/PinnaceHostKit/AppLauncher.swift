import AppKit
import ApplicationServices
import OSLog
import PinnaceProtocol
import UniformTypeIdentifiers

/// Steps of opening, showing and restoring windows are timed at notice level, so they're kept on disk:
/// `log show --last 10m --predicate 'category == "AppLauncher"'`.
private let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "PinnaceHost", category: "AppLauncher")

/// Lists the Mac's windows and apps for the phone's launcher, and puts the chosen one filling the area of the phone's
/// virtual display.
///
/// Windows are moved with the Accessibility API, whose calls are synchronous IPC to the owning app, so every call runs
/// off the caller's actor.
public struct AppLauncher: Sendable {
  public init() {}

  /// The open windows front to back, the Dock's apps, then every app in the Applications folders.
  @concurrent
  public func contents() async -> LauncherContents {
    let notice: String? = if !AXIsProcessTrusted() {
      "Pinnace Host 需要辅助功能权限才能打开窗口：系统设置 → 隐私与安全性 → 辅助功能"
    } else if !CGPreflightScreenCaptureAccess() {
      "在 Mac 的「系统设置 → 隐私与安全性 → 录屏与系统录音」中允许 Pinnace Host，即可显示窗口预览"
    } else {
      nil
    }
    let start = ContinuousClock.now
    let windows = await windows()
    let listedWindows = ContinuousClock.now
    let dock = dock()
    let listedDock = ContinuousClock.now
    let apps = applications()
    log.notice("""
      Launcher contents: windows \(listedWindows - start, privacy: .public), Dock \(listedDock - listedWindows, privacy: .public), \
      apps \(ContinuousClock.now - listedDock, privacy: .public)
      """)
    return LauncherContents(windows: windows, dock: dock, apps: apps, notice: notice)
  }

  /// Sends each app's icon as a 160 px PNG.
  @concurrent
  public func icons(_ paths: [String], send: @Sendable (String, Data) -> Void) async {
    let side = 160
    for path in paths {
      var rect = CGRect(x: 0, y: 0, width: side, height: side)
      guard let source = NSWorkspace.shared.icon(forFile: path).cgImage(forProposedRect: &rect, context: nil, hints: nil),
            let context = CGContext(
              data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
      else { continue }
      // The proposed rect only picks a representation; drawing pins the size.
      context.draw(source, in: CGRect(x: 0, y: 0, width: side, height: side))
      guard let image = context.makeImage(), let png = encoded(image, as: .png) else { continue }
      send(path, png)
    }
  }

  /// Sends a JPEG of each window that can be captured; nothing without the Screen Recording permission.
  ///
  /// ScreenCaptureKit fails on every window that isn't on screen: on another Space, in a full-screen Space such as the
  /// phone's, or hidden. The window server still keeps their contents, which its private capture call returns.
  @concurrent
  public func thumbnails(_ ids: [UInt32], send: @Sendable (UInt32, Data) -> Void) async {
    guard CGPreflightScreenCaptureAccess() else { return }
    let connection = CGSMainConnectionID()
    for id in ids {
      var windowID = id
      guard let source = (CGSHWCaptureWindowList(connection, &windowID, 1, captureOptions)?.takeRetainedValue() as? [CGImage])?
              .first,
            source.width > 0, source.height > 0
      else { continue }
      let scale = min(1, 600 / Double(max(source.width, source.height)))
      let width = Int(Double(source.width) * scale)
      let height = Int(Double(source.height) * scale)
      guard let context = CGContext(
              data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
      else { continue }
      context.interpolationQuality = .high
      context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
      guard let image = context.makeImage(), let jpeg = encoded(image, as: .jpeg, quality: 0.6) else { continue }
      send(id, jpeg)
    }
  }

  /// Where a window goes: the usable part of the phone's display, in global coordinates, top-left origin, as
  /// `CGDisplayBounds` gives them, once the display is made ready for the window with the ID passed, 0 for none.
  public typealias WindowArea = @MainActor @Sendable (CGWindowID) async -> CGRect

  /// Opens the app at `path` and puts its front window filling the area `room` gives for it.
  @concurrent
  public func open(appAt path: String, in room: WindowArea) async throws(LaunchError) -> WindowPlacement {
    guard AXIsProcessTrusted() else { throw .notTrusted }
    let start = ContinuousClock.now
    let step = { (name: String) in
      log.notice("Open \(path, privacy: .public): \(name, privacy: .public) at \(ContinuousClock.now - start, privacy: .public)")
    }
    let wasRunning = NSWorkspace.shared.runningApplications.contains { $0.bundleURL?.path == path }
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = true
    // Only events about every window come, as none is watched.
    let events = WindowServer.events(for: 30)
    let processIdentifier: pid_t
    do {
      processIdentifier = try await NSWorkspace.shared.openApplication(at: URL(filePath: path), configuration: configuration)
        .processIdentifier
    } catch {
      throw .openFailed(error.localizedDescription)
    }
    step(wasRunning ? "reopened" : "launched")
    let app = AXUIElementCreateApplication(processIdentifier)
    // A cold launch can take many seconds before its first window, and a running app without windows opens one when
    // reopened. Accessibility lists the window by the time the window server puts it on a Space, so it is looked for
    // then, or when a Space changes, as reopening an app on another Space does, or when the app itself says a window
    // came forward.
    guard let window = await check({ app.standardWindow }, on: events.merged(withWindowNotificationsOf: processIdentifier))
    else {
      log.error("\(path, privacy: .public) showed no standard window in 30 s; AX lists \(app.windows.count) windows")
      throw .noWindow
    }
    step("standard window found")
    return try await place(window, of: app, processIdentifier: processIdentifier, in: room, step: step)
  }

  /// Puts window `id` of `processIdentifier` filling the area `room` gives for it, like `open(appAt:in:)`.
  @concurrent
  public func show(
    window id: UInt32, of processIdentifier: pid_t, in room: WindowArea
  ) async throws(LaunchError) -> WindowPlacement {
    guard AXIsProcessTrusted() else { throw .notTrusted }
    let app = AXUIElementCreateApplication(processIdentifier)
    // A hung app is given up on after 1 s, as the window it would show isn't going to come any sooner.
    AXUIElementSetMessagingTimeout(app, 1)
    let start = ContinuousClock.now
    let step = { (name: String) in
      log.notice("Show window \(id): \(name, privacy: .public) at \(ContinuousClock.now - start, privacy: .public)")
    }
    let find = { app.windows.first { $0.windowID == id } }
    let events = WindowServer.events(watching: [id], for: 2)
    guard let current = app.answeringWindows else {
      step("app didn't answer")
      throw .notResponding(AXError.cannotComplete.rawValue)
    }
    let listed = current.contains { $0.windowID == id }
    // AX lists only the windows on each display's current Space; bringing the app forward switches to its Space.
    if !listed { app.set(kAXFrontmostAttribute, true as CFBoolean) }
    guard let window = await check(find, on: events) else {
      throw missingWindow(id, of: app, processIdentifier: processIdentifier)
    }
    step(listed ? "window found" : "window found after bringing its app forward")
    return try await place(window, of: app, processIdentifier: processIdentifier, in: room, step: step)
  }

  /// Presses the close button of window `id` of `processIdentifier`, and returns whether the window server saw it
  /// close within 2 s: an app may ask first whether to save, and the window stays open meanwhile.
  @concurrent
  public func close(window id: UInt32, of processIdentifier: pid_t) async throws(LaunchError) -> Bool {
    guard AXIsProcessTrusted() else { throw .notTrusted }
    let app = AXUIElementCreateApplication(processIdentifier)
    // A hung app is given up on after 1 s, like `show`.
    AXUIElementSetMessagingTimeout(app, 1)
    guard let current = app.answeringWindows else { throw .notResponding(AXError.cannotComplete.rawValue) }
    guard let window = current.first(where: { $0.windowID == id }) else {
      throw missingWindow(id, of: app, processIdentifier: processIdentifier)
    }
    guard let button = window.value(kAXCloseButtonAttribute), CFGetTypeID(button) == AXUIElementGetTypeID() else {
      throw .cannotClose
    }
    let events = WindowServer.events(watching: [id], for: 2)
    let pressed = AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString)
    guard pressed == .success else { throw .notResponding(pressed.rawValue) }
    for await event in events where event == .closed(id) {
      return true
    }
    return false
  }

  /// Logs what the window server and Accessibility know of window `id`, which Accessibility didn't list, and tells
  /// a window that is gone from one Accessibility can't reach. See them with
  /// `log show --last 10m --predicate 'category == "AppLauncher"'`.
  private func missingWindow(_ id: UInt32, of app: AXUIElement, processIdentifier: pid_t) -> LaunchError {
    let info = (CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]])?
      .first { $0[kCGWindowNumber as String] as? UInt32 == id }
    var raw: CFTypeRef?
    let axError = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &raw)
    let listed = (raw as? [AXUIElement] ?? []).compactMap(\.windowID)
    let running = NSRunningApplication(processIdentifier: processIdentifier)
    log.error("""
      Window \(id) of \(running?.bundleIdentifier ?? "pid \(processIdentifier)", privacy: .public) not in AX: \
      window server has it \(info != nil), on screen \(info?[kCGWindowIsOnscreen as String] as? Bool ?? false), \
      layer \(info?[kCGWindowLayer as String] as? Int ?? -1), \
      bounds \(String(describing: info?[kCGWindowBounds as String]), privacy: .public); \
      app running \(running != nil), hidden \(running?.isHidden ?? false), frontmost \(running?.isActive ?? false); \
      AX windows error \(axError.rawValue), listed \(listed.map(String.init).joined(separator: ","), privacy: .public)
      """)
    guard info != nil, running != nil else { return .windowNotFound }
    guard axError == .success else { return .notResponding(axError.rawValue) }
    return .windowUnreachable
  }

  /// The standard window with keyboard focus in the frontmost app, and that app's process.
  ///
  /// The system-wide element's focused application fails at once (cannot complete) while some apps, such as Microsoft
  /// Word, are in front, so the app is asked directly.
  @concurrent
  public func focusedWindow() async -> (id: CGWindowID, processIdentifier: pid_t)? {
    guard let processIdentifier = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
    let app = AXUIElementCreateApplication(processIdentifier)
    guard let window = app.value(kAXFocusedWindowAttribute), CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
    let element = window as! AXUIElement
    guard element.value(kAXSubroleAttribute) as? String == kAXStandardWindowSubrole, let id = element.windowID else { return nil }
    return (id, processIdentifier)
  }

  /// Every window's ID, on every Space.
  public func windowIDs() -> Set<CGWindowID> {
    Set((CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] ?? []).compactMap {
      $0[kCGWindowNumber as String] as? CGWindowID
    })
  }

  /// Every window's frame, on every Space, like `frame(ofWindow:)`.
  public func windowFrames() -> [CGWindowID: CGRect] {
    Dictionary(uniqueKeysWithValues: (CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] ?? [])
      .compactMap { info in
        guard let id = info[kCGWindowNumber as String] as? CGWindowID,
              let frame = (info[kCGWindowBounds as String] as? NSDictionary)
                .flatMap({ CGRect(dictionaryRepresentation: $0 as CFDictionary) })
        else { return nil }
        return (id, frame)
      })
  }

  /// Window `id`'s frame in global coordinates, top-left origin, as `CGDisplayBounds` gives a display's.
  public func frame(ofWindow id: CGWindowID) -> CGRect? {
    ((CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]])?.first?[kCGWindowBounds as String]
      as? NSDictionary)
      .flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
  }

  /// Puts a window back where it was before `open` or `show` moved it: at `frame`, then full screen or minimized again.
  @concurrent
  public func restore(_ placement: WindowPlacement, to frame: CGRect?) async {
    let start = ContinuousClock.now
    let step = { (name: String) in
      log.notice("Restore window \(placement.windowID): \(name, privacy: .public) at \(ContinuousClock.now - start, privacy: .public)")
    }
    let app = AXUIElementCreateApplication(placement.processIdentifier)
    AXUIElementSetMessagingTimeout(app, 1)
    let find = { app.windows.first { $0.windowID == placement.windowID } }
    let events = WindowServer.events(watching: [placement.windowID], for: 2)
    // A hung app's window stays where it is, and the next window to come over doesn't wait on it.
    guard let current = app.answeringWindows else { return step("app didn't answer, window left as it is") }
    // As in `show`: a window on a Space that isn't current is listed only once its app is brought forward.
    if !current.contains(where: { $0.windowID == placement.windowID }) { app.set(kAXFrontmostAttribute, true as CFBoolean) }
    guard let window = await check(find, on: events) else { return step("window not found") }
    step("window found")
    // Put in full screen from the phone, it can't move until it has left.
    if window.value(fullScreenAttribute) as? Bool == true {
      guard await window.setFullScreen(false) else {
        return step("full screen exit didn't settle in 3 s, window left as it is")
      }
      step("left full screen")
    }
    guard let frame else { return step("done, no frame to restore") }
    let tries = await window.setFrame(frame) { window.frame == frame }
    step(tries.map { "frame \(frame) set \($0) times" }
      ?? "frame \(frame) set 6 times, doesn't match: window server has \(String(describing: self.frame(ofWindow: placement.windowID)))")
    if placement.wasMinimized { window.set(kAXMinimizedAttribute, true as CFBoolean) }
    if placement.wasFullScreen { window.set(fullScreenAttribute, true as CFBoolean) }
    step("done")
  }

  /// Moves the window into `area`, filling it, and brings it forward. It doesn't go full screen: with the Mac's
  /// displays sharing their Spaces, full screen switches the Space of every display, the covered ones too, with an
  /// animation of about a second on the way in and again on the way out. Each step is passed to `step` to be logged
  /// with the time since the launch began.
  private func place(
    _ window: AXUIElement, of app: AXUIElement, processIdentifier: pid_t, in room: WindowArea, step: (String) -> Void
  ) async throws(LaunchError) -> WindowPlacement {
    // Windows without an ID can't be found again, so 0 leaves them where they end up.
    let windowID = window.windowID ?? 0
    // Asked before the window moves, so the display is already the size it needs when it arrives.
    let area = await room(windowID)
    let isInArea = { window.frame.map { area.contains(CGPoint(x: $0.midX, y: $0.midY)) } ?? false }
    let wasFullScreen = window.value(fullScreenAttribute) as? Bool == true
    let wasMinimized = window.value(kAXMinimizedAttribute) as? Bool == true

    // Already on the phone's display, full screen or shown earlier in the session: it only comes forward. The session's
    // first placement of it is kept.
    if isInArea(), !wasMinimized {
      if !wasFullScreen { await fill(window, in: area, step: step) }
      AXUIElementPerformAction(window, kAXRaiseAction as CFString)
      app.set(kAXFrontmostAttribute, true as CFBoolean)
      step("window \(windowID) already here, raised")
      return WindowPlacement(
        processIdentifier: processIdentifier, windowID: windowID, frame: wasFullScreen ? nil : window.frame,
        wasFullScreen: false, wasMinimized: false
      )
    }

    if wasMinimized {
      let events = WindowServer.events(watching: [windowID], for: 1)
      window.set(kAXMinimizedAttribute, false as CFBoolean)
      let restored = await check({ window.value(kAXMinimizedAttribute) as? Bool == false ? true : nil }, on: events) {
        $0 == .orderedIn(windowID)
      }
      step(restored != nil ? "unminimized" : "still minimized after 1 s")
    }
    // A full-screen window can't move: it leaves its Space first.
    if wasFullScreen {
      step(await window.setFullScreen(false) ? "left full screen" : "full screen exit didn't settle in 3 s")
    }
    let placement = WindowPlacement(
      processIdentifier: processIdentifier, windowID: windowID, frame: window.frame, wasFullScreen: wasFullScreen,
      wasMinimized: wasMinimized
    )

    // Size, position, then size again: a window larger than its old display is clamped on the way over.
    guard await window.setFrame(area, until: isInArea) != nil else {
      log.error("""
        Window \(windowID) of pid \(processIdentifier) didn't move into \(String(describing: area), privacy: .public): \
        at \(String(describing: window.frame), privacy: .public), position settable \
        position settable \(String(describing: window.isSettable(kAXPositionAttribute))), size settable \
        \(String(describing: window.isSettable(kAXSizeAttribute)))
        """)
      throw .cannotMove
    }
    step("window \(windowID) moved to the phone's display")
    // Sized again once there: a size set while it was still on its old display was clamped to that display.
    await fill(window, in: area, step: step)
    AXUIElementPerformAction(window, kAXRaiseAction as CFString)
    app.set(kAXFrontmostAttribute, true as CFBoolean)
    step("raised")
    return placement
  }

  /// Makes the window `placement` put on the phone's display fill `area` again, as the display changed size under it or
  /// its app laid it out again. The window server answers whether it already does, so a window that does costs its app
  /// nothing.
  @concurrent
  public func fill(_ placement: WindowPlacement, in area: CGRect) async {
    guard !covers(placement.windowID, area) else { return }
    let start = ContinuousClock.now
    let step = { (name: String) in
      log.notice("Fill window \(placement.windowID): \(name, privacy: .public) at \(ContinuousClock.now - start, privacy: .public)")
    }
    guard let window = await answeringWindow(placement, step: step) else { return }
    await fill(window, in: area, step: step)
  }

  /// Where the minimize, zoom and full-screen buttons of the window `placement` put on the phone's display are, from the
  /// window's top-left corner; nil when its app didn't answer.
  @concurrent
  public func titleBarButtons(of placement: WindowPlacement) async -> [CGRect]? {
    let step = { (name: String) in log.notice("Title bar buttons of window \(placement.windowID): \(name, privacy: .public)") }
    guard let window = await answeringWindow(placement, step: step), let origin = window.frame?.origin else { return nil }
    let buttons = [kAXMinimizeButtonAttribute, kAXZoomButtonAttribute, kAXFullScreenButtonAttribute].compactMap { name -> CGRect? in
      guard let raw = window.value(name), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
      return (raw as! AXUIElement).frame?.offsetBy(dx: -origin.x, dy: -origin.y)
    }
    step("\(buttons.count) found")
    return buttons
  }

  /// The window `placement` put on the phone's display, from its app once it answers. Right after its window first comes
  /// to the phone's display an app is often too busy to answer for seconds, as it lays the window out again for a display
  /// with twice the pixels per point, so it is asked again for up to 10 s. Nil when it never answered or doesn't list the
  /// window.
  private func answeringWindow(_ placement: WindowPlacement, step: (String) -> Void) async -> AXUIElement? {
    let app = AXUIElementCreateApplication(placement.processIdentifier)
    AXUIElementSetMessagingTimeout(app, 1)
    let start = ContinuousClock.now
    var windows = app.answeringWindows
    // No event tells an app answering again; each ask waits out the 1 s timeout while it doesn't.
    while windows == nil, ContinuousClock.now - start < .seconds(10) {
      try? await Task.sleep(for: .milliseconds(100))
      windows = app.answeringWindows
    }
    guard let windows else {
      step("app didn't answer in 10 s")
      return nil
    }
    guard let window = windows.first(where: { $0.windowID == placement.windowID }) else {
      step("not listed by its app")
      return nil
    }
    return window
  }

  /// Sizes `window`, already on the phone's display, until it covers `area`, as the window server shows it. Accessibility
  /// reports the frame asked for at once, while Chromium and Electron apps such as magpie apply it a moment later, if at
  /// all. A window its app keeps larger than `area` covers it from its top-left corner, and the display makes room.
  private func fill(_ window: AXUIElement, in area: CGRect, step: (String) -> Void) async {
    guard let id = window.windowID, !covers(id, area) else { return }
    // A fixed-size window, such as a settings window, would never take the size. Only a refusal says so: an app too busy
    // to answer leaves it unknown, and it is still asked.
    guard window.isSettable(kAXSizeAttribute) != false else { return step("window \(id) has a fixed size") }
    let tries = await window.setFrame(area) { self.covers(id, area) }
    step(tries.map { "window \(id) filled the display, frame set \($0) times" }
      ?? "window \(id) at \(String(describing: self.frame(ofWindow: id))) after 6 sets, wanted \(area)")
  }

  /// Whether window `id` covers `area` from its top-left corner, as the window server shows it.
  private func covers(_ id: CGWindowID, _ area: CGRect) -> Bool {
    frame(ofWindow: id).map {
      abs($0.minX - area.minX) <= 1 && abs($0.minY - area.minY) <= 1 && $0.width >= area.width - 1
        && $0.height >= area.height - 1
    } ?? false
  }

  private func windows() async -> [LauncherWindow] {
    let apps = Dictionary(
      NSWorkspace.shared.runningApplications
        .filter { $0.activationPolicy == .regular && $0.processIdentifier != getpid() }
        .map { ($0.processIdentifier, $0) },
      uniquingKeysWith: { first, _ in first }
    )
    let info = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    let candidates = info.filter { window in
      guard let processIdentifier = window[kCGWindowOwnerPID as String] as? Int32, apps[processIdentifier] != nil,
            window[kCGWindowLayer as String] as? Int == 0,
            let bounds = (window[kCGWindowBounds as String] as? NSDictionary)
              .flatMap({ CGRect(dictionaryRepresentation: $0 as CFDictionary) })
      else { return false }
      return bounds.width >= 100 && bounds.height >= 100
    }
    // Titles from AX need no Screen Recording permission, unlike kCGWindowName. AX also tells real windows on the
    // current Spaces, minimized ones included, from the helper windows apps keep. Every app is asked at once, so apps
    // that don't answer cost the launcher one timeout between them, not one each.
    let owners = Set(candidates.compactMap { $0[kCGWindowOwnerPID as String] as? Int32 })
      .map { ($0, apps[$0]?.localizedName ?? "pid \($0)") }
    let titles = await withTaskGroup(of: [(UInt32, String)].self) { group in
      owners.forEach { owner in
        group.addTask {
          let start = ContinuousClock.now
          let app = AXUIElementCreateApplication(owner.0)
          // A busy app's titles aren't worth a longer wait: after 1 s its windows are listed without them.
          AXUIElementSetMessagingTimeout(app, 1)
          // Finder's hidden tabs are listed too, but only as untitled AXUnknown windows.
          let titles = app.windows
            .filter { $0.value(kAXSubroleAttribute) as? String != kAXUnknownSubrole }
            .compactMap { window in window.windowID.map { ($0, window.value(kAXTitleAttribute) as? String ?? "") } }
          let took = ContinuousClock.now - start
          if took > .milliseconds(100) {
            log.notice("Launcher window titles of \(owner.1, privacy: .public): \(titles.count) in \(took, privacy: .public)")
          }
          return titles
        }
      }
      return await group.reduce(into: [UInt32: String]()) { titles, found in
        titles.merge(found, uniquingKeysWith: { first, _ in first })
      }
    }
    return candidates.compactMap { window in
      guard let id = window[kCGWindowNumber as String] as? UInt32,
            let processIdentifier = window[kCGWindowOwnerPID as String] as? Int32,
            let app = apps[processIdentifier],
            let bounds = (window[kCGWindowBounds as String] as? NSDictionary)
              .flatMap({ CGRect(dictionaryRepresentation: $0 as CFDictionary) })
      else { return nil }
      let title = titles[id].flatMap { $0.isEmpty ? nil : $0 } ?? window[kCGWindowName as String] as? String ?? ""
      // Windows on other Spaces aren't in AX, so they're kept only when Screen Recording gives their title.
      guard titles[id] != nil || !title.isEmpty else { return nil }
      return LauncherWindow(
        id: id,
        processIdentifier: processIdentifier,
        title: title,
        appName: app.localizedName ?? window[kCGWindowOwnerName as String] as? String ?? "",
        appPath: app.bundleURL?.path,
        width: bounds.width,
        height: bounds.height
      )
    }
  }

  /// The Dock's apps in its order, from the Dock's own Accessibility list: one AXList of AXDockItems, kept apps first,
  /// then running ones, then folders and the Trash. That isn't a documented contract, but has held for many macOS
  /// releases; should it change, the launcher only goes without its Dock row. Works with the Dock hidden too.
  private func dock() -> [LauncherApp] {
    guard let process = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return [] }
    let dock = AXUIElementCreateApplication(process.processIdentifier)
    let list = (dock.value(kAXChildrenAttribute) as? [AXUIElement] ?? []).first { $0.value(kAXRoleAttribute) as? String == kAXListRole }
    // The Dock's own running flag is off on the kept tile of an app it also shows a second, running tile for.
    let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
    var seen = Set<String>()
    return (list?.value(kAXChildrenAttribute) as? [AXUIElement] ?? []).compactMap { item in
      guard item.value(kAXSubroleAttribute) as? String == "AXApplicationDockItem", let url = item.value(kAXURLAttribute) as? URL,
            seen.insert(url.path).inserted
      else { return nil }
      let identifier = Bundle(url: url)?.bundleIdentifier
      // The phone's launcher already is what the Apps (Launchpad) tile opens.
      guard identifier != "com.apple.apps.launcher", identifier != "com.apple.launchpad.launcher" else { return nil }
      let fileName = url.deletingPathExtension().lastPathComponent
      return LauncherApp(
        path: url.path,
        name: item.value(kAXTitleAttribute) as? String ?? fileName,
        fileName: fileName,
        isRunning: identifier.map(running.contains) ?? false,
        badge: (item.value("AXStatusLabel") as? String).flatMap { $0.isEmpty ? nil : $0 }
      )
    }
  }

  private func applications() -> [LauncherApp] {
    let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
    let folders = ["/Applications", "/System/Applications", FileManager.default.homeDirectoryForCurrentUser.appending(path: "Applications").path]
    let bundles = folders.flatMap { appBundles(in: URL(filePath: $0), depth: 1) }
      + [URL(filePath: "/System/Library/CoreServices/Finder.app")]
    var seen = Set<String>()
    return bundles
      .compactMap { url -> LauncherApp? in
        guard let bundle = Bundle(url: url), let info = bundle.infoDictionary else { return nil }
        let flag = { (key: String) in (info[key] as? NSNumber)?.boolValue ?? (info[key] as? NSString)?.boolValue ?? false }
        // Menu bar extras and background agents have no window to show.
        guard !flag("LSUIElement"), !flag("LSBackgroundOnly") else { return nil }
        let identifier = info["CFBundleIdentifier"] as? String
        guard seen.insert(identifier ?? url.path).inserted else { return nil }
        let fileName = url.deletingPathExtension().lastPathComponent
        // FileManager.displayName follows this process's localization, not the user's, so the localized name is read
        // from the bundle's InfoPlist table in the user's language. A missing key comes back unchanged.
        let languages = Bundle.preferredLocalizations(from: bundle.localizations, forPreferences: Locale.preferredLanguages)
          .prefix(1).map { Locale.Language(identifier: $0) }
        let name = ["CFBundleDisplayName", "CFBundleName"].lazy
          .map { ($0, bundle.localizedString(forKey: $0, value: nil, table: "InfoPlist", localizations: languages)) }
          .first { key, value in value != key && !value.isEmpty }?.1
        return LauncherApp(
          path: url.path,
          name: name ?? fileName,
          fileName: fileName,
          isRunning: identifier.map(running.contains) ?? false
        )
      }
      .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }

  /// App bundles in `directory` and, `depth` levels down, in its subfolders, such as Utilities.
  private func appBundles(in directory: URL, depth: Int) -> [URL] {
    let entries = (try? FileManager.default.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles
    )) ?? []
    return entries.flatMap { url -> [URL] in
      if url.pathExtension == "app" { return [url] }
      guard depth > 0, (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return [] }
      return appBundles(in: url, depth: depth - 1)
    }
  }
}

/// Where a window was before the launcher put it on the phone's display, so `AppLauncher.restore(_:to:)` can put it back.
public struct WindowPlacement: Sendable {
  public let processIdentifier: pid_t
  public let windowID: CGWindowID
  /// Its frame outside full screen; nil when Accessibility didn't give one.
  public let frame: CGRect?
  let wasFullScreen: Bool
  let wasMinimized: Bool
}

public enum LaunchError: Error, CustomStringConvertible {
  case notTrusted
  case displayNotFound(String)
  case openFailed(String)
  case noWindow
  case windowNotFound
  /// The window is there, but not among those Accessibility lists, as on a Space the Mac didn't switch to.
  case windowUnreachable
  /// The app didn't answer Accessibility, with this AXError.
  case notResponding(Int32)
  case cannotMove
  case cannotClose

  public var description: String {
    switch self {
    case .notTrusted: "Pinnace Host 需要辅助功能权限：系统设置 → 隐私与安全性 → 辅助功能"
    case .displayNotFound(let name): "Mac 上找不到名为「\(name)」的显示器"
    case .openFailed(let reason): "无法打开 App：\(reason)"
    case .noWindow: "App 没有打开窗口"
    case .windowNotFound: "窗口已关闭"
    case .windowUnreachable: "够不到这个窗口：它可能在 Mac 的另一个桌面或全屏空间里"
    case .notResponding(let code): "App 没有响应辅助功能（\(code)）"
    case .cannotMove: "无法把窗口移到 iPhone 的屏幕上"
    case .cannotClose: "这个窗口没有关闭按钮"
    }
  }
}

private let fullScreenAttribute = "AXFullScreen"

/// The CGWindowID behind an AX window; private, but stable since Mac OS X 10.5 and used by every window manager.
@_silgen_name("_AXUIElementGetWindow")
func axWindowID(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

@_silgen_name("CGSMainConnectionID")
func CGSMainConnectionID() -> UInt32

/// Private SkyLight call that window switchers such as AltTab use to capture windows off screen.
@_silgen_name("CGSHWCaptureWindowList")
func CGSHWCaptureWindowList(
  _ connection: UInt32, _ windows: UnsafeMutablePointer<CGWindowID>, _ count: UInt32, _ options: UInt32
) -> Unmanaged<CFArray>?

/// Ignore the global clip shape (1 << 11), at nominal rather than Retina resolution (1 << 9), full size even under
/// Stage Manager (1 << 19).
let captureOptions: UInt32 = 1 << 11 | 1 << 9 | 1 << 19

/// Checks `body` now, then after each of `events` that `wakes` accepts, until it gives a value. When the events end, it
/// is checked once more, in case an event never came.
private func check<Value, Event>(
  _ body: () -> Value?,
  on events: AsyncStream<Event>,
  when wakes: (Event) -> Bool = { _ in true }
) async -> Value? {
  if let value = body() { return value }
  for await event in events where wakes(event) {
    if let value = body() { return value }
  }
  return body()
}

extension AsyncStream<WindowServerEvent> {
  /// These events, and the app's own word that a window may have come forward: one opening or taking focus, or the
  /// app being shown or activated. Reopening a hidden app brings its windows back with no window-server event about
  /// windows nobody watches, and a wait on those events alone ran its full 30 s.
  fileprivate func merged(withWindowNotificationsOf processIdentifier: pid_t) -> AsyncStream<Void> {
    let (stream, continuation) = AsyncStream<Void>.makeStream()
    let forwarding = Task {
      for await _ in self { continuation.yield() }
      continuation.finish()
    }
    var created: AXObserver?
    AXObserverCreate(processIdentifier, { _, _, _, context in
      guard let context else { return }
      Unmanaged<Observing>.fromOpaque(context).takeUnretainedValue().continuation.yield()
    }, &created)
    // An app still launching can't be observed yet; its first window still comes with a window-server event.
    guard let observer = created else {
      continuation.onTermination = { _ in forwarding.cancel() }
      return stream
    }
    // Held by the observer's callbacks until they stop.
    let observing = Unmanaged.passRetained(Observing(observer: observer, continuation: continuation))
    let app = AXUIElementCreateApplication(processIdentifier)
    [
      kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification,
      kAXApplicationShownNotification, kAXApplicationActivatedNotification,
    ].forEach { AXObserverAddNotification(observer, app, $0 as CFString, observing.toOpaque()) }
    CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
    continuation.onTermination = { _ in
      forwarding.cancel()
      // The callbacks run on the main run loop, so they are stopped and let go there, after the last of them.
      DispatchQueue.main.async {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observing.takeUnretainedValue().observer), .defaultMode)
        observing.release()
      }
    }
    return stream
  }
}

/// An app's observer and the wait it wakes. Its observer is only touched on the main run loop once it is running.
private final class Observing: @unchecked Sendable {
  let observer: AXObserver
  let continuation: AsyncStream<Void>.Continuation
  init(observer: AXObserver, continuation: AsyncStream<Void>.Continuation) {
    self.observer = observer
    self.continuation = continuation
  }
}

/// What the window server knows of window `id`, on any Space; nil when it doesn't list it.
private func windowServerInfo(_ id: CGWindowID) -> [String: Any]? {
  (CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]])?.first
}

/// A window's frame from its window server info, in global coordinates, top-left origin.
private func windowServerFrame(_ info: [String: Any]) -> CGRect? {
  (info[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
}

func encoded(_ image: CGImage, as type: UTType, quality: Double = 1) -> Data? {
  let data = NSMutableData()
  guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
  CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
  guard CGImageDestinationFinalize(destination) else { return nil }
  return data as Data
}

extension AXUIElement {
  fileprivate func value(_ name: String) -> CFTypeRef? {
    var raw: CFTypeRef?
    return AXUIElementCopyAttributeValue(self, name as CFString, &raw) == .success ? raw : nil
  }

  @discardableResult
  fileprivate func set(_ name: String, _ value: CFTypeRef) -> AXError {
    AXUIElementSetAttributeValue(self, name as CFString, value)
  }

  /// Enters or leaves full screen and returns once the animation is over, about 0.6 s on, or after 3 s. Returns whether
  /// the animation was seen to end.
  ///
  /// The attribute and the frame Accessibility reports change as the animation starts, but the window server takes the
  /// window off screen until it ends, then brings it back in its new Space. A window moved before then snaps back to its
  /// old frame, or stays in the phone display's Space while drawn on another display, and disappears when the next
  /// full-screen window takes that display. A window without an ID can't be followed, so it is left animating.
  fileprivate func setFullScreen(_ isOn: Bool) async -> Bool {
    guard let id = windowID else {
      set(fullScreenAttribute, isOn as CFBoolean)
      return false
    }
    let events = WindowServer.events(watching: [id], for: 3)
    let begin = ContinuousClock.now
    set(fullScreenAttribute, isOn as CFBoolean)
    let setDuration = ContinuousClock.now - begin
    // The window can come on screen once more as the animation starts, before it leaves; only a return counts.
    var hasLeftScreen = false
    for await event in events {
      if event == .orderedOut(id) { hasLeftScreen = true }
      if hasLeftScreen, event == .orderedIn(id) { return true }
    }
    let waitDuration = ContinuousClock.now - begin
    // A window already off screen, such as one on a Space that isn't shown, may never leave or return.
    let axFullScreen = value(fullScreenAttribute) as? Bool
    let axFrame = frame
    let info = windowServerInfo(id)
    let onScreen = info?[kCGWindowIsOnscreen as String] as? Bool == true
    let serverFrame = info.flatMap(windowServerFrame)
    let diagnosisDuration = ContinuousClock.now - begin - waitDuration
    guard axFullScreen != isOn || !onScreen || serverFrame != axFrame else { return true }
    log.error("""
      Window \(id) full screen \(isOn) not settled in 3 s: AX full screen \(axFullScreen.map(String.init) ?? "no answer", privacy: .public), \
      AX frame \(String(describing: axFrame), privacy: .public); window server \
      \(info == nil ? "doesn't list it" : onScreen ? "on screen at \(String(describing: serverFrame))" : "off screen", privacy: .public); \
      timing: AX set \(setDuration, privacy: .public), events until \(waitDuration, privacy: .public), \
      diagnosis \(diagnosisDuration, privacy: .public)
      """)
    return false
  }

  /// Sets the frame until `holds` says the window has taken it, and returns how many times it was set, or nil when the
  /// window never took it.
  ///
  /// Chrome applies a move asynchronously: a size set before the window is back on its own display is still clamped to
  /// the phone's, which left it 570 pt tall. So the frame is set again when it doesn't hold, but at most six times,
  /// each given 250 ms of the window server's move and resize events: each set moves and resizes the window, and
  /// setting it every 25 ms kept the app too busy to answer its input method.
  fileprivate func setFrame(_ frame: CGRect, until holds: () -> Bool) async -> Int? {
    let id = windowID ?? 0
    for tries in 1...6 {
      let events = WindowServer.events(watching: [id], for: 0.25)
      setFrame(frame)
      let held = await check({ holds() ? true : nil }, on: events) { $0 == .moved(id) || $0 == .resized(id) }
      if held != nil { return tries }
    }
    return nil
  }

  /// Nil when the app didn't answer, which is not the same as refusing.
  fileprivate func isSettable(_ name: String) -> Bool? {
    var settable = DarwinBoolean(false)
    guard AXUIElementIsAttributeSettable(self, name as CFString, &settable) == .success else { return nil }
    return settable.boolValue
  }

  fileprivate var windows: [AXUIElement] {
    value(kAXWindowsAttribute) as? [AXUIElement] ?? []
  }

  /// `windows`, or nil when the app didn't answer within the messaging timeout set on it: it is hung for now, as Find My
  /// is for seconds at a time, and asking it again only waits out the timeout again.
  fileprivate var answeringWindows: [AXUIElement]? {
    var raw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(self, kAXWindowsAttribute as CFString, &raw) != .cannotComplete else { return nil }
    return raw as? [AXUIElement] ?? []
  }

  /// The focused or main window, or else any window, as long as it is a regular titled window rather than a panel.
  fileprivate var standardWindow: AXUIElement? {
    let preferred = [kAXFocusedWindowAttribute, kAXMainWindowAttribute].compactMap { name -> AXUIElement? in
      guard let raw = value(name), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
      return (raw as! AXUIElement)
    }
    return (preferred + windows).first { $0.value(kAXSubroleAttribute) as? String == kAXStandardWindowSubrole }
  }

  fileprivate var windowID: CGWindowID? {
    var id = CGWindowID(0)
    return axWindowID(self, &id) == .success && id != 0 ? id : nil
  }

  fileprivate var frame: CGRect? {
    guard let position = value(kAXPositionAttribute), let size = value(kAXSizeAttribute) else { return nil }
    var origin = CGPoint.zero
    var extent = CGSize.zero
    guard AXValueGetValue(position as! AXValue, .cgPoint, &origin), AXValueGetValue(size as! AXValue, .cgSize, &extent)
    else { return nil }
    return CGRect(origin: origin, size: extent)
  }

  fileprivate func setFrame(_ frame: CGRect) {
    var origin = frame.origin
    var extent = frame.size
    guard let position = AXValueCreate(.cgPoint, &origin), let size = AXValueCreate(.cgSize, &extent) else { return }
    set(kAXSizeAttribute, size)
    set(kAXPositionAttribute, position)
    set(kAXSizeAttribute, size)
  }
}
