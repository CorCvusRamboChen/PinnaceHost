import AppKit
import ApplicationServices
import PinnaceProtocol
import UniformTypeIdentifiers

/// Lists the Mac's windows and apps for the phone's launcher, and puts the chosen one full screen on the phone's virtual
/// display.
///
/// Windows are moved with the Accessibility API, whose calls are synchronous IPC to the owning app, so every call runs
/// off the caller's actor.
public struct AppLauncher: Sendable {
  public init() {}

  /// The open windows front to back, then every app in the Applications folders.
  @concurrent
  public func contents() async -> LauncherContents {
    let notice: String? = if !AXIsProcessTrusted() {
      "Pinnace Host 需要辅助功能权限才能打开窗口：系统设置 → 隐私与安全性 → 辅助功能"
    } else if !CGPreflightScreenCaptureAccess() {
      "在 Mac 的「系统设置 → 隐私与安全性 → 录屏与系统录音」中允许 Pinnace Host，即可显示窗口预览"
    } else {
      nil
    }
    return LauncherContents(windows: windows(), apps: applications(), notice: notice)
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

  /// Opens the app at `path` and puts its front window full screen on the display holding `area` (global coordinates,
  /// top-left origin, as `CGDisplayBounds` gives them), the usable part of the phone's display.
  @concurrent
  public func open(appAt path: String, in area: CGRect) async throws(LaunchError) -> WindowPlacement {
    guard AXIsProcessTrusted() else { throw .notTrusted }
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = true
    let processIdentifier: pid_t
    do {
      processIdentifier = try await NSWorkspace.shared.openApplication(at: URL(filePath: path), configuration: configuration)
        .processIdentifier
    } catch {
      throw .openFailed(error.localizedDescription)
    }
    let app = AXUIElementCreateApplication(processIdentifier)
    AXUIElementSetMessagingTimeout(app, 1)
    // A cold launch can take many seconds before its first window, and a running app without windows opens one when
    // reopened.
    guard let window = await poll(for: 30, { app.standardWindow }) else { throw .noWindow }
    return try await place(window, of: app, processIdentifier: processIdentifier, in: area)
  }

  /// Puts window `id` of `processIdentifier` full screen on the display holding `area`, like `open(appAt:in:)`.
  @concurrent
  public func show(
    window id: UInt32, of processIdentifier: pid_t, in area: CGRect
  ) async throws(LaunchError) -> WindowPlacement {
    guard AXIsProcessTrusted() else { throw .notTrusted }
    let app = AXUIElementCreateApplication(processIdentifier)
    AXUIElementSetMessagingTimeout(app, 1)
    let find = { app.windows.first { $0.windowID == id } }
    // AX lists only the windows on each display's current Space; bringing the app forward switches to its Space.
    if find() == nil { app.set(kAXFrontmostAttribute, true as CFBoolean) }
    guard let window = await poll(for: 2, find) else { throw .windowNotFound }
    return try await place(window, of: app, processIdentifier: processIdentifier, in: area)
  }

  /// The standard window with keyboard focus in the frontmost app, and that app's process.
  ///
  /// The system-wide element's focused application fails at once (cannot complete) while some apps, such as Microsoft
  /// Word, are in front, so the app is asked directly.
  @concurrent
  public func focusedWindow() async -> (id: CGWindowID, processIdentifier: pid_t)? {
    guard let processIdentifier = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
    let app = AXUIElementCreateApplication(processIdentifier)
    AXUIElementSetMessagingTimeout(app, 0.5)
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

  /// Puts a window back where it was before `open` or `show` moved it: its frame, then full screen or minimized again.
  @concurrent
  public func restore(_ placement: WindowPlacement) async {
    let app = AXUIElementCreateApplication(placement.processIdentifier)
    AXUIElementSetMessagingTimeout(app, 1)
    let find = { app.windows.first { $0.windowID == placement.windowID } }
    // As in `show`: a window on a Space that isn't current is listed only once its app is brought forward.
    if find() == nil { app.set(kAXFrontmostAttribute, true as CFBoolean) }
    guard let window = await poll(for: 2, find) else { return }
    // Put in full screen from the phone, it can't move until it has left.
    if window.value(fullScreenAttribute) as? Bool == true { await window.setFullScreen(false) }
    guard let frame = placement.frame else { return }
    // Chrome applies a move asynchronously: a size set before the window is back on its own display is still clamped
    // to the phone's, which left it 570 pt tall.
    _ = await wait(for: 1.5) {
      window.setFrame(frame)
      return window.frame == frame
    }
    if placement.wasMinimized { window.set(kAXMinimizedAttribute, true as CFBoolean) }
    if placement.wasFullScreen { window.set(fullScreenAttribute, true as CFBoolean) }
  }

  /// Moves the window into `area`, then puts it in full screen there, which animates for about a second and gives it a
  /// Space of its own on the phone's display. Returns once the animation is over.
  private func place(
    _ window: AXUIElement, of app: AXUIElement, processIdentifier: pid_t, in area: CGRect
  ) async throws(LaunchError) -> WindowPlacement {
    let isInArea = { window.frame.map { area.contains(CGPoint(x: $0.midX, y: $0.midY)) } ?? false }
    let wasFullScreen = window.value(fullScreenAttribute) as? Bool == true
    let wasMinimized = window.value(kAXMinimizedAttribute) as? Bool == true
    // Windows without an ID can't be found again, so 0 leaves them where they end up.
    let windowID = window.windowID ?? 0

    // Already full screen on the phone: it only comes forward. The session's first placement of it is kept.
    if wasFullScreen, isInArea() {
      AXUIElementPerformAction(window, kAXRaiseAction as CFString)
      app.set(kAXFrontmostAttribute, true as CFBoolean)
      return WindowPlacement(
        processIdentifier: processIdentifier, windowID: windowID, frame: nil, wasFullScreen: false, wasMinimized: false
      )
    }

    if wasMinimized {
      window.set(kAXMinimizedAttribute, false as CFBoolean)
      _ = await wait(for: 1) { window.value(kAXMinimizedAttribute) as? Bool == false }
    }
    // A full-screen window can't move: it leaves its Space first.
    if wasFullScreen { await window.setFullScreen(false) }
    let placement = WindowPlacement(
      processIdentifier: processIdentifier, windowID: windowID, frame: window.frame, wasFullScreen: wasFullScreen,
      wasMinimized: wasMinimized
    )

    // Size, position, then size again: a window larger than its old display is clamped on the way over.
    let moved = await wait(for: 1.5) {
      window.setFrame(area)
      return isInArea()
    }
    guard moved else { throw .cannotMove }
    AXUIElementPerformAction(window, kAXRaiseAction as CFString)
    app.set(kAXFrontmostAttribute, true as CFBoolean)
    // Windows that can't go full screen, such as fixed-size ones, stay filling the area.
    guard window.isSettable(fullScreenAttribute) else { return placement }
    // The phone keeps its cover up until the animation is over.
    await window.setFullScreen(true)
    return placement
  }

  private func windows() -> [LauncherWindow] {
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
    // current Spaces, minimized ones included, from the helper windows apps keep.
    let titles = Dictionary(
      Set(candidates.compactMap { $0[kCGWindowOwnerPID as String] as? Int32 }).flatMap { processIdentifier in
        let app = AXUIElementCreateApplication(processIdentifier)
        AXUIElementSetMessagingTimeout(app, 1)
        // Finder's hidden tabs are listed too, but only as untitled AXUnknown windows.
        return app.windows
          .filter { $0.value(kAXSubroleAttribute) as? String != kAXUnknownSubrole }
          .compactMap { window in window.windowID.map { ($0, window.value(kAXTitleAttribute) as? String ?? "") } }
      },
      uniquingKeysWith: { first, _ in first }
    )
    return candidates.compactMap { window in
      guard let id = window[kCGWindowNumber as String] as? UInt32,
            let processIdentifier = window[kCGWindowOwnerPID as String] as? Int32,
            let app = apps[processIdentifier]
      else { return nil }
      let title = titles[id].flatMap { $0.isEmpty ? nil : $0 } ?? window[kCGWindowName as String] as? String ?? ""
      // Windows on other Spaces aren't in AX, so they're kept only when Screen Recording gives their title.
      guard titles[id] != nil || !title.isEmpty else { return nil }
      return LauncherWindow(
        id: id,
        processIdentifier: processIdentifier,
        title: title,
        appName: app.localizedName ?? window[kCGWindowOwnerName as String] as? String ?? "",
        appPath: app.bundleURL?.path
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

/// Where a window was before the launcher put it on the phone's display, so `AppLauncher.restore(_:)` can put it back.
public struct WindowPlacement: Sendable {
  public let processIdentifier: pid_t
  public let windowID: CGWindowID
  /// Its frame outside full screen; nil when Accessibility didn't give one.
  let frame: CGRect?
  let wasFullScreen: Bool
  let wasMinimized: Bool
}

public enum LaunchError: Error, CustomStringConvertible {
  case notTrusted
  case displayNotFound(String)
  case openFailed(String)
  case noWindow
  case windowNotFound
  case cannotMove

  public var description: String {
    switch self {
    case .notTrusted: "Pinnace Host 需要辅助功能权限：系统设置 → 隐私与安全性 → 辅助功能"
    case .displayNotFound(let name): "Mac 上找不到名为「\(name)」的显示器"
    case .openFailed(let reason): "无法打开 App：\(reason)"
    case .noWindow: "App 没有打开窗口"
    case .windowNotFound: "窗口已关闭"
    case .cannotMove: "无法把窗口移到 iPhone 的屏幕上"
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

/// Checks `body` every 25 ms until it returns a value or `seconds` pass.
private func poll<Value>(for seconds: Double, _ body: () -> Value?) async -> Value? {
  let deadline = ContinuousClock.now + .seconds(seconds)
  while ContinuousClock.now < deadline {
    if let value = body() { return value }
    try? await Task.sleep(for: .milliseconds(25))
  }
  return body()
}

private func wait(for seconds: Double, until condition: () -> Bool) async -> Bool {
  await poll(for: seconds) { condition() ? true : nil } ?? false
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

  /// Enters or leaves full screen and returns once the animation is over, about 0.6 s on, or after 3 s.
  ///
  /// The attribute and the frame Accessibility reports change as the animation starts, but the window server leaves the
  /// window out until it ends. A window moved before then snaps back to its old frame, or stays in the phone display's
  /// Space while drawn on another display, and disappears when the next full-screen window takes that display.
  fileprivate func setFullScreen(_ isOn: Bool) async {
    set(fullScreenAttribute, isOn as CFBoolean)
    _ = await wait(for: 3) {
      guard value(fullScreenAttribute) as? Bool == isOn, let windowID,
            let info = (CGWindowListCopyWindowInfo(.optionIncludingWindow, windowID) as? [[String: Any]])?.first,
            info[kCGWindowIsOnscreen as String] as? Bool == true
      else { return false }
      return (info[kCGWindowBounds as String] as? NSDictionary)
        .flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) } == frame
    }
  }

  fileprivate func isSettable(_ name: String) -> Bool {
    var settable = DarwinBoolean(false)
    return AXUIElementIsAttributeSettable(self, name as CFString, &settable) == .success && settable.boolValue
  }

  fileprivate var windows: [AXUIElement] {
    value(kAXWindowsAttribute) as? [AXUIElement] ?? []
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
