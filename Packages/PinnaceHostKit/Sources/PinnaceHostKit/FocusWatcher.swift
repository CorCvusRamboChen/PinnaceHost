import AppKit

/// Tells its owner what changes in the frontmost app, as Accessibility reports it. Nothing is polled.
@MainActor
public final class FocusWatcher {
  public enum Event {
    /// The focused window may have changed: an app came forward, or a window of the frontmost app opened or took focus.
    case window
    /// A title changed, as a browser's window does when another tab is shown.
    case title
    /// Focus moved, or is somewhere new because its app came forward. Apps report passing states on the way, such as
    /// Safari focusing its window right after its address field, so where it ended up is for the owner to ask.
    case focus
    /// The text or the selection of `element` changed.
    case text(AXUIElement)
    /// A menu opened, such as a context menu or a pop-up button's.
    case menuOpened(AXUIElement)
    case menuClosed(AXUIElement)
  }

  private let onEvent: @MainActor (Event) -> Void
  private var observer: AXObserver?
  private var notifications: [Task<Void, Never>] = []

  public init(onEvent: @escaping @MainActor (Event) -> Void) {
    self.onEvent = onEvent
    // An app comes forward before it has finished launching, when Accessibility can't observe it yet and its first window
    // may not be open. Its finished launch counts as coming forward again.
    notifications = [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didLaunchApplicationNotification].map { name in
      Task { [weak self] in
        for await _ in NSWorkspace.shared.notificationCenter.notifications(named: name) {
          guard let self else { return }
          if let app = NSWorkspace.shared.frontmostApplication { watch(app.processIdentifier) }
          onEvent(.window)
        }
      }
    }
    if let app = NSWorkspace.shared.frontmostApplication { watch(app.processIdentifier) }
  }

  isolated deinit {
    notifications.forEach { $0.cancel() }
    stopObserving()
  }

  /// Follows `processIdentifier`, the app now in front, instead of the one before.
  private func watch(_ processIdentifier: pid_t) {
    stopObserving()
    var created: AXObserver?
    // AX calls the callback on the run loop the source is added to, the main one here.
    let callback: AXObserverCallback = { _, element, notification, context in
      guard let context else { return }
      MainActor.assumeIsolated {
        let watcher = Unmanaged<FocusWatcher>.fromOpaque(context).takeUnretainedValue()
        switch notification as String {
        case kAXTitleChangedNotification: watcher.onEvent(.title)
        case kAXFocusedUIElementChangedNotification: watcher.onEvent(.focus)
        case kAXValueChangedNotification, kAXSelectedTextChangedNotification: watcher.onEvent(.text(element))
        case kAXMenuOpenedNotification: watcher.onEvent(.menuOpened(element))
        case kAXMenuClosedNotification: watcher.onEvent(.menuClosed(element))
        default: watcher.onEvent(.window)
        }
      }
    }
    guard AXObserverCreate(processIdentifier, callback, &created) == .success, let created else { return }
    let app = AXUIElementCreateApplication(processIdentifier)
    // Chromium and Electron apps build their Accessibility tree, text inputs included, only once a client asks for it.
    AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    // Focus moving within the app is reported from now on, but where it already is when the app comes forward is not.
    onEvent(.focus)
    let context = Unmanaged.passUnretained(self).toOpaque()
    // A cold-launched app's first window may arrive already focused, so its creation counts too.
    [
      kAXFocusedWindowChangedNotification, kAXWindowCreatedNotification, kAXTitleChangedNotification,
      kAXFocusedUIElementChangedNotification, kAXValueChangedNotification, kAXSelectedTextChangedNotification,
      kAXMenuOpenedNotification, kAXMenuClosedNotification,
    ].forEach {
      AXObserverAddNotification(created, app, $0 as CFString, context)
    }
    CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .defaultMode)
    observer = created
  }

  private func stopObserving() {
    guard let observer else { return }
    CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
    self.observer = nil
  }
}
