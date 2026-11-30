import CoreGraphics
import Foundation
import IOKit.pwr_mgt

/// The Mac's lock screen: whether it is up, and unlocking it. macOS has no interface to unlock it, so the password is
/// typed into it as someone at the Mac would, the way BLEUnlock does.
public enum ScreenLock {
  /// Posted on the distributed center as the screen locks.
  public static let didLock = Notification.Name("com.apple.screenIsLocked")
  /// Posted on the distributed center as the screen unlocks.
  public static let didUnlock = Notification.Name("com.apple.screenIsUnlocked")

  public static var isLocked: Bool {
    (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
  }

  /// Wakes the display, types `password` into the lock screen with Return, and waits for the screen to unlock;
  /// returns whether it did. Typing needs the Accessibility permission.
  public static func unlock(typing password: String) async -> Bool {
    guard isLocked else { return true }
    var activity: IOPMAssertionID = 0
    IOPMAssertionDeclareUserActivity("Pinnace" as CFString, kIOPMUserActiveLocal, &activity)
    let source = CGEventSource(stateID: .hidSystemState)
    // Shift ends the screen saver and brings up the password field without typing anything into it.
    [CGEventFlags.maskShift, []].forEach { flags in
      let event = CGEvent(keyboardEventSource: source, virtualKey: 0x38, keyDown: !flags.isEmpty)
      event?.type = .flagsChanged
      event?.flags = flags
      event?.post(tap: .cghidEventTap)
    }
    try? await Task.sleep(for: .milliseconds(500))
    // Touch ID or a Watch may have unlocked it meanwhile, and then the password would go into the app in front.
    guard isLocked else { return true }
    // As the characters themselves, so the password comes out the same whatever keyboard layout the lock screen has.
    password.forEach { character in
      let units = Array(String(character).utf16)
      [true, false].forEach { down in
        let event = CGEvent(keyboardEventSource: source, virtualKey: 0x31, keyDown: down)
        event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        event?.post(tap: .cghidEventTap)
      }
    }
    [true, false].forEach { CGEvent(keyboardEventSource: source, virtualKey: 0x24, keyDown: $0)?.post(tap: .cghidEventTap) }
    // The lock screen takes a moment to check the password and fade out.
    for _ in 0..<30 {
      try? await Task.sleep(for: .milliseconds(100))
      if !isLocked { return true }
    }
    return false
  }
}
