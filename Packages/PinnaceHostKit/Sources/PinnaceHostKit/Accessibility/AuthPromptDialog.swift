import AppKit
import ApplicationServices

/// The Mac's authentication prompt, as Touch ID and Safari's autofill raise it: the system's own dialog, or the sheet
/// autofill puts over the app's window. Found by the identifiers the system gives it, which are the same in every language,
/// so a phone can answer it. The password typed is the one the phone checked; nothing here reads or keeps it.
public enum AuthPromptDialog {
  /// What the prompt in front asks, its first line; nil when none is up. The lines below it say how the Mac's own Touch ID
  /// or password answers it, which a phone answering it says its own way.
  @concurrent
  public static func text() async -> String? {
    promptParts().map { parts in
      parts.lazy.filter { $0.value(kAXRoleAttribute) as? String == kAXStaticTextRole }
        .compactMap { $0.value(kAXValueAttribute) as? String }
        .first ?? ""
    }
  }

  /// Types `password` into the prompt's password field, after offering the field in place of Touch ID. Typed only once a
  /// password field of the prompt has focus, so never into a web page's; false when none does within two seconds, as once
  /// the prompt has gone.
  @concurrent
  public static func enterPassword(_ password: String) async -> Bool {
    guard let parts = promptParts() else { return false }
    // The first button offers the password: Cancel comes last, and Accessibility names neither. Not with Cancel alone, nor
    // once the password field shows, whose buttons are others.
    let buttons = parts.filter { $0.value(kAXRoleAttribute) as? String == kAXButtonRole }
    if buttons.count > 1, !parts.contains(where: isPasswordField) {
      AXUIElementPerformAction(buttons[0], kAXPressAction as CFString)
    }
    for _ in 0..<40 {
      // Looked for again: the system's dialog shows its password field in a window of its own.
      if promptParts()?.contains(where: { isPasswordField($0) && $0.value(kAXFocusedAttribute) as? Bool == true }) == true {
        PasswordTyping.submit(password)
        return true
      }
      try? await Task.sleep(for: .milliseconds(50))
    }
    return false
  }

  /// The parts of the prompt in the frontmost app, which the system's dialog is while it is up.
  private static func promptParts() -> [AXUIElement]? {
    guard let app = TargetApp.frontmost else { return nil }
    let windows = AXUIElementCreateApplication(app.processIdentifier).value(kAXWindowsAttribute) as? [AXUIElement] ?? []
    let prompt = windows.lazy.compactMap { window -> AXUIElement? in
      // The system names the window, the sheet over it, or the group that fills it.
      guard let named = ([window] + window.descendants(depth: 1)).first(where: isNamed) else { return nil }
      return named.value(kAXRoleAttribute) as? String == kAXSheetRole ? named : window
    }.first
    return prompt?.descendants(depth: 4)
  }

  /// Named as the system names its prompts: the Touch ID stage of its dialog, the password window that stage hands over to,
  /// and autofill's sheet.
  private static func isNamed(_ element: AXUIElement) -> Bool {
    ["authentication_ui", "com.apple.LocalAuthentication.PasscodeDialog", "AutoFillAuthenticationSheet"]
      .contains(element.value(kAXIdentifierAttribute) as? String)
  }

  private static func isPasswordField(_ element: AXUIElement) -> Bool {
    element.value(kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole
  }
}
