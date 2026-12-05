import AppKit
import Darwin

/// Which processes and app bundles remote sessions may inspect, list, and put on stage.
///
/// Excluding the host process (`hostPID`) is also a thread-safety invariant: `HIServices` routes `AXUIElement` and
/// `AXObserver` calls to other PIDs over Mach IPC (executing on the target app's main RunLoop), whereas calls targeting
/// `getpid()` bypass IPC and enter `AppKit` synchronously on the caller's background thread.
public enum TargetApp {
  private static let hostPID = getpid()
  private static let hostURL = Bundle.main.bundleURL.standardizedFileURL
  /// Bundles omitted from the phone's launcher, Dock, and stage: the host itself and macOS's own app-grid shells.
  private static let excludedBundles: Set<String> = Set(
    [Bundle.main.bundleIdentifier, "com.apple.apps.launcher", "com.apple.launchpad.launcher"].compactMap { $0 }
  )

  public static func allows(pid: pid_t) -> Bool {
    pid > 0 && pid != hostPID
  }

  public static func allows(_ app: NSRunningApplication) -> Bool {
    allows(pid: app.processIdentifier) && app.bundleIdentifier.map { !excludedBundles.contains($0) } != false
  }

  public static func allows(url: URL, bundleIdentifier: String? = nil) -> Bool {
    guard url.standardizedFileURL != hostURL else { return false }
    let identifier = bundleIdentifier ?? Bundle(url: url)?.bundleIdentifier
    return identifier.map { !excludedBundles.contains($0) } ?? true
  }

  /// The frontmost Mac app when it is a targetable guest app (`nil` while `PinnaceHost` itself is active).
  public static var frontmost: NSRunningApplication? {
    guard let app = NSWorkspace.shared.frontmostApplication, allows(app) else { return nil }
    return app
  }
}
