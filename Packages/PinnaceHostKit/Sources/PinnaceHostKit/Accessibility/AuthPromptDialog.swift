import AppKit
import ApplicationServices
import Foundation

/// The Mac's authentication prompt, as Safari's autofill and Touch ID raise it: the sheet or window that offers the login
/// password in place of Touch ID, or the password field it goes on to. Found through Accessibility in the frontmost app, so a
/// phone can answer it. The password typed is the one the phone checked; nothing here reads or keeps it.
public struct AuthPromptDialog: @unchecked Sendable {
  /// What the prompt says, its lines joined by newlines.
  public let text: String
  /// The sheet or window the prompt is in.
  private let root: AXUIElement
  /// The app the prompt is in, whose keyboard focus is where a password goes.
  private let application: AXUIElement

  /// The prompt in the frontmost app, when it shows one. Web content is left out: its password fields are not the Mac's.
  @concurrent
  public static func find() async -> AuthPromptDialog? {
    guard let app = TargetApp.frontmost else { return nil }
    let application = AXUIElementCreateApplication(app.processIdentifier)
    let windows = application.value(kAXWindowsAttribute) as? [AXUIElement] ?? []
    guard let anchor = windows.lazy.flatMap({ [$0] + $0.descendants(depth: 3) }).first(where: isAnchor) else { return nil }
    let root = root(of: anchor)
    let text = root.descendants(depth: 4)
      .filter { $0.value(kAXRoleAttribute) as? String == kAXStaticTextRole }
      .compactMap { $0.value(kAXValueAttribute) as? String }
      .joined(separator: "\n")
    return AuthPromptDialog(text: text, root: root, application: application)
  }

  /// Types `password` into the prompt's password field, after pressing the button that offers the field in place of Touch ID.
  /// Typed only into a password field of this prompt, so it never goes into a web page's field. False when no such field
  /// takes keyboard focus, which is what the prompt has once it has gone.
  @concurrent
  public static func enterPassword(_ password: String) async -> Bool {
    guard let first = await find() else { return false }
    first.press(usePasswordLabels)
    for _ in 0..<40 {
      if let prompt = await find(), prompt.hasFocusedPasswordField {
        PasswordTyping.submit(password)
        return true
      }
      try? await Task.sleep(for: .milliseconds(50))
    }
    return false
  }

  /// The Mac labels these buttons in its language; English and Chinese are the ones it has.
  private static let usePasswordLabels = ["使用密码…", "Use Password…"]
  /// The window of the password dialog that Touch ID's stage hands over to.
  private static let passcodeDialog = "com.apple.LocalAuthentication.PasscodeDialog"

  /// The passcode dialog itself, or the button offering the password in place of Touch ID.
  private static func isAnchor(_ element: AXUIElement) -> Bool {
    element.value(kAXIdentifierAttribute) as? String == passcodeDialog || isButton(element, labeled: usePasswordLabels)
  }

  private static func isButton(_ element: AXUIElement, labeled labels: [String]) -> Bool {
    element.value(kAXRoleAttribute) as? String == kAXButtonRole
      && labels.contains(element.value(kAXDescriptionAttribute) as? String ?? "")
  }

  /// The sheet or window `element` sits in: the prompt, since its parts are all inside it.
  private static func root(of element: AXUIElement) -> AXUIElement {
    let role = element.value(kAXRoleAttribute) as? String
    guard role != kAXSheetRole, role != kAXWindowRole, let parent = element.element(kAXParentAttribute) else { return element }
    return root(of: parent)
  }

  private func press(_ labels: [String]) {
    guard let button = root.descendants(depth: 4).first(where: { Self.isButton($0, labeled: labels) }) else { return }
    AXUIElementPerformAction(button, kAXPressAction as CFString)
  }

  /// Whether keyboard focus is in a password field of this prompt, looked for in the app that focus is in.
  private var hasFocusedPasswordField: Bool {
    guard let focused = application.element(kAXFocusedUIElementAttribute),
      focused.value(kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole
    else { return false }
    return root.descendants(depth: 5).contains { CFEqual($0, focused) }
  }
}
