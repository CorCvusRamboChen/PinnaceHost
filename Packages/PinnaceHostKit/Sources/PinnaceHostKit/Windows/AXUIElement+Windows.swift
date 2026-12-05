import ApplicationServices
import CoreGraphics
import OSLog

private let log = Logger.host("AppLauncher")

let fullScreenAttribute = "AXFullScreen"

/// What the launcher asks of windows and of the apps that own them.
extension AXUIElement {
  /// Enters or leaves full screen and returns once the animation is over, about 0.6 s on, or after 3 s. Returns whether
  /// the animation was seen to end.
  ///
  /// The attribute and the frame Accessibility reports change as the animation starts, but the window server takes the
  /// window off screen until it ends, then brings it back in its new Space. A window moved before then snaps back to its
  /// old frame, or stays in the phone display's Space while drawn on another display, and disappears when the next
  /// full-screen window takes that display. A window without an ID can't be followed, so it is left animating.
  func setFullScreen(_ isOn: Bool) async -> Bool {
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
    let info = WindowServer.info(of: id)
    let onScreen = info?[kCGWindowIsOnscreen as String] as? Bool == true
    let serverFrame = info.flatMap(WindowServer.frame(in:))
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
  func setFrame(_ frame: CGRect, until holds: () -> Bool) async -> Int? {
    let id = windowID ?? 0
    for tries in 1...6 {
      let events = WindowServer.events(watching: [id], for: 0.25)
      setFrame(frame)
      let held = await check({ holds() ? true : nil }, on: events) { $0 == .moved(id) || $0 == .resized(id) }
      if held != nil { return tries }
    }
    return nil
  }

  var windows: [AXUIElement] {
    value(kAXWindowsAttribute) as? [AXUIElement] ?? []
  }

  /// `windows`, or nil when the app didn't answer within the messaging timeout set on it: it is hung for now, as Find My
  /// is for seconds at a time, and asking it again only waits out the timeout again.
  var answeringWindows: [AXUIElement]? {
    var raw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(self, kAXWindowsAttribute as CFString, &raw) != .cannotComplete else { return nil }
    return raw as? [AXUIElement] ?? []
  }

  /// Window `id` among the focused window and `listed` (or `windows`), so floating panels such as Quick Look are found too.
  func window(_ id: CGWindowID, in listed: [AXUIElement]? = nil) -> AXUIElement? {
    ([element(kAXFocusedWindowAttribute)].compactMap { $0 } + (listed ?? windows)).first { $0.windowID == id }
  }

  /// The focused or main window, or else any window, as long as it is a regular titled window rather than a panel.
  var standardWindow: AXUIElement? {
    let preferred = [kAXFocusedWindowAttribute, kAXMainWindowAttribute].compactMap(element)
    return (preferred + windows).first { $0.value(kAXSubroleAttribute) as? String == kAXStandardWindowSubrole }
  }

  func setFrame(_ frame: CGRect) {
    var origin = frame.origin
    var extent = frame.size
    guard let position = AXValueCreate(.cgPoint, &origin), let size = AXValueCreate(.cgSize, &extent) else { return }
    set(kAXSizeAttribute, size)
    set(kAXPositionAttribute, position)
    set(kAXSizeAttribute, size)
  }
}
