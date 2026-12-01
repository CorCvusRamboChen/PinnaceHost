import AppKit

/// Keeps setup going across a quit for a permission: macOS gives Screen Recording only to a new process, so System
/// Settings offers 退出并重新打开 once it is allowed, and the setup window comes back where it was.
final class HostAppDelegate: NSObject, NSApplicationDelegate {
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    guard NSApp.windows.contains(where: { SetupView.isSetupWindow($0) && $0.isVisible }) else { return .terminateNow }
    UserDefaults.standard.set(true, forKey: SetupView.resumesKey)
    // System Settings opens the app again only after a quit it asked for; this also covers it not doing so.
    let sender = NSAppleEventManager.shared().currentAppleEvent?.attributeDescriptor(forKeyword: keySenderPIDAttr)
    if let pid = sender?.int32Value,
       NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.systempreferences" {
      HostPermissions.reopenAfterQuit()
    }
    return .terminateNow
  }
}
