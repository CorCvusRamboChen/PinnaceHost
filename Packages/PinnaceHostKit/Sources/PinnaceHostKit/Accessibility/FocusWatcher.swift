import AppKit

/// Tells its owner what changes in the frontmost app, as Accessibility reports it. Nothing is polled.
@MainActor
public final class FocusWatcher {
  public enum Event {
    /// An app came forward, or finished launching.
    case app
    /// The focused window may have changed: a window of the frontmost app opened or took focus.
    case window
    /// A title changed, as a browser's window does when another tab is shown.
    case title
    /// Focus moved, or is somewhere new because its app came forward. Apps report passing states on the way, such as
    /// Safari focusing its window right after its address field, so where it ended up is for the owner to ask.
    case focus
    /// The text or the selection of `element` changed.
    case text(AXUIElement)
    /// In-app UI structure, selection, or popovers changed, which often updates the Touch Bar.
    case uiChanged
  }

  private let onEvent: @MainActor (Event) -> Void
  private var observer: AXObserver?
  /// Making the observer of the app now in front, which waits for that app, until another app comes forward.
  private var registration: Task<Void, Never>?
  private var notifications: [Task<Void, Never>] = []
  /// The apps whose Accessibility trees are on, which `stop` turns off again.
  private var followed: Set<pid_t> = []
  /// Each app's last write to its Accessibility tree. The next write waits for it, so the last write made is the one that
  /// stands, even when an app takes long to answer one of them.
  private var treeWrites: [pid_t: Task<Void, Never>] = [:]

  public init(onEvent: @escaping @MainActor (Event) -> Void) {
    self.onEvent = onEvent
  }

  isolated deinit {
    stopObserving()
  }

  /// Starts reporting, from the frontmost app on.
  public func start() {
    // An app comes forward before it has finished launching, when Accessibility can't observe it yet and its first window
    // may not be open. Its finished launch counts as coming forward again.
    notifications = [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didLaunchApplicationNotification].map { name in
      Task { [weak self] in
        for await _ in NSWorkspace.shared.notificationCenter.notifications(named: name) {
          guard let self else { return }
          watch(TargetApp.frontmost?.processIdentifier)
          onEvent(.app)
        }
      }
    }
    watch(TargetApp.frontmost?.processIdentifier)
  }

  /// Stops reporting, and turns the apps' Accessibility trees off again: an Electron app keeps building its tree while on.
  /// VoiceOver and Switch Control read those trees, and turning one off takes it from them too, so with either running the
  /// trees stay on and the apps stay followed, to be turned off by the first stop that finds neither running. The returned
  /// task finishes once the trees are off.
  public func stop() -> Task<Void, Never> {
    notifications.forEach { $0.cancel() }
    stopObserving()
    guard !(NSWorkspace.shared.isVoiceOverEnabled || NSWorkspace.shared.isSwitchControlEnabled) else { return Task {} }
    let writes = followed.map { turnTree(of: $0, on: false) }
    followed = []
    return Task { for write in writes { await write.value } }
  }

  /// Follows `processIdentifier`, the app now in front, instead of the one before. Registering with it waits for the app,
  /// so that runs off the main actor, and the observer joins the main run loop, where its callbacks come, once it is made.
  private func watch(_ processIdentifier: pid_t?) {
    stopObserving()
    guard let processIdentifier else { return }
    followed.insert(processIdentifier)
    // Written on every watch, since an app still launching may not take it the first time.
    turnTree(of: processIdentifier, on: true)
    // Accessibility reports focus moving from now on, not where it already is when the app comes forward, so it is read now.
    onEvent(.focus)
    // A C function pointer that captures nothing, which the main run loop calls, where `assumeIsolated` checks it is.
    nonisolated(unsafe) let callback: AXObserverCallback = { _, element, notification, context in
      guard let context else { return }
      MainActor.assumeIsolated {
        let watcher = Unmanaged<FocusWatcher>.fromOpaque(context).takeUnretainedValue()
        switch notification as String {
        case kAXTitleChangedNotification:
          watcher.onEvent(.title)
        case kAXFocusedUIElementChangedNotification:
          watcher.onEvent(.focus)
        case kAXValueChangedNotification, kAXSelectedTextChangedNotification:
          watcher.onEvent(.text(element))
        case kAXLayoutChangedNotification, kAXSelectedChildrenChangedNotification, kAXUIElementDestroyedNotification:
          watcher.onEvent(.uiChanged)
        default:
          watcher.onEvent(.window)
        }
      }
    }
    let context = WatcherContext(watcher: self)
    registration = Task {
      guard let created = await makeObserver(of: processIdentifier, callback: callback, context: context), !Task.isCancelled
      else { return }
      observer = created
      CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .defaultMode)
      // Focus may have moved while the observer was being made, which it could not report: where it is now is read.
      onEvent(.focus)
    }
  }

  private func stopObserving() {
    registration?.cancel()
    registration = nil
    guard let observer else { return }
    CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
    self.observer = nil
  }

  /// Turns `processIdentifier`'s Accessibility tree on or off, after the writes made to it before.
  @discardableResult
  private func turnTree(of processIdentifier: pid_t, on: Bool) -> Task<Void, Never> {
    let previous = treeWrites[processIdentifier]
    let write = Task {
      await previous?.value
      await setManualAccessibility(of: processIdentifier, to: on)
    }
    treeWrites[processIdentifier] = write
    return write
  }
}

/// A FocusWatcher's address for the callbacks of observers made off the main actor. The watcher outlives them: it stops
/// its observer before it goes.
private struct WatcherContext: @unchecked Sendable {
  let pointer: UnsafeMutableRawPointer

  init(watcher: FocusWatcher) {
    pointer = Unmanaged.passUnretained(watcher).toOpaque()
  }
}

/// Creates `processIdentifier`'s observer and registers the notifications FocusWatcher reports, each call waiting for the app.
@concurrent
private func makeObserver(
  of processIdentifier: pid_t, callback: AXObserverCallback, context: WatcherContext
) async -> AXObserver? {
  var created: AXObserver?
  guard AXObserverCreate(processIdentifier, callback, &created) == .success, let created else { return nil }
  let app = AXUIElementCreateApplication(processIdentifier)
  // A cold-launched app's first window may arrive already focused, so its creation counts too.
  [
    kAXFocusedWindowChangedNotification, kAXWindowCreatedNotification, kAXTitleChangedNotification,
    kAXFocusedUIElementChangedNotification, kAXValueChangedNotification, kAXSelectedTextChangedNotification,
    kAXLayoutChangedNotification, kAXSelectedChildrenChangedNotification, kAXUIElementDestroyedNotification,
  ].forEach {
    AXObserverAddNotification(created, app, $0 as CFString, context.pointer)
  }
  return created
}

/// Turns `processIdentifier`'s Accessibility tree on or off. Chromium and Electron apps build their whole tree only for a
/// client that asks, text inputs included. Native apps don't implement this and ignore it, where AXEnhancedUserInterface
/// would change how they animate the window moves the host makes.
@concurrent
private func setManualAccessibility(of processIdentifier: pid_t, to on: Bool) async {
  AXUIElementCreateApplication(processIdentifier).set("AXManualAccessibility", on ? kCFBooleanTrue : kCFBooleanFalse)
}
