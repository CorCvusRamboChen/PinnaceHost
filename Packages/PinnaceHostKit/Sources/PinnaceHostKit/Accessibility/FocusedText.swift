import ApplicationServices
import CoreGraphics
import Foundation

/// The text input keyboard focus is in, found through Accessibility, so the phone knows to bring up its keyboard and
/// where to keep clear of it. What is typed reaches the input as keys.
/// `element` is only read, through Accessibility calls, which work from any thread; the struct crosses back to the main actor.
public struct FocusedText: @unchecked Sendable {
  public struct Location: Equatable {
    /// The input, in global points with a top-left origin.
    public var frame: CGRect
    /// The insertion point, likewise, when the input tells where it is.
    public var caret: CGRect?
  }

  public let element: AXUIElement

  /// The text input keyboard focus is in now, in whichever app, or nil when it isn't in one.
  @concurrent
  public static func current() async -> FocusedText? {
    AXUIElementCreateSystemWide().element(kAXFocusedUIElementAttribute).flatMap(FocusedText.init)
  }

  /// Nil when typing doesn't go into `element`, or when `element` belongs to this host process itself.
  public init?(_ element: AXUIElement) {
    guard element.isGuestElement, element.isSettable(kAXSelectedTextRangeAttribute) == true else { return nil }
    self.element = element
  }

  @concurrent
  public func locate() async -> Location? {
    guard let frame = element.frame else { return nil }
    let selection = element.range(kAXSelectedTextRangeAttribute) ?? CFRange(location: 0, length: 0)
    // Some fields, Safari's address field among them, report the insertion point somewhere outside themselves.
    let caret = element.bounds(of: CFRange(location: selection.location + selection.length, length: 0))
      .flatMap { frame.contains(CGPoint(x: $0.midX, y: $0.midY)) ? $0 : nil }
    return Location(frame: frame, caret: caret)
  }

  /// Takes keyboard focus out of `element`. Few inputs let go when asked, Safari's address field among those that don't,
  /// so then focus goes to what fills the input's window instead, as a click there would: its page, or its main list.
  @concurrent
  public func leave() async {
    element.set(kAXFocusedAttribute, kCFBooleanFalse)
    guard element.value(kAXFocusedAttribute) as? Bool != false, let window = element.element(kAXWindowAttribute)
    else { return }
    // A page first: a web input lets go once its page has focus, and so does a browser's address field.
    let roles = ["AXWebArea", kAXTableRole, kAXOutlineRole, kAXListRole, kAXBrowserRole]
    let candidates = window.descendants(depth: 8).filter { $0.isSettable(kAXFocusedAttribute) == true }
    guard let target = roles.firstNonNil({ role in candidates.first { $0.value(kAXRoleAttribute) as? String == role } })
    else { return }
    target.set(kAXFocusedAttribute, kCFBooleanTrue)
  }
}

extension AXUIElement {
  /// What is inside, `depth` levels down; a page's insides are left out, being large and never what is looked for.
  fileprivate func descendants(depth: Int) -> [AXUIElement] {
    guard depth > 0, value(kAXRoleAttribute) as? String != "AXWebArea",
      let children = value(kAXChildrenAttribute) as? [AXUIElement]
    else { return [] }
    return children + children.flatMap { $0.descendants(depth: depth - 1) }
  }

  fileprivate func range(_ name: String) -> CFRange? {
    guard let raw = value(name), CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
    var range = CFRange()
    return AXValueGetValue(raw as! AXValue, .cfRange, &range) ? range : nil
  }

  fileprivate func bounds(of range: CFRange) -> CGRect? {
    guard let raw = parameterized(kAXBoundsForRangeParameterizedAttribute, range), CFGetTypeID(raw) == AXValueGetTypeID()
    else { return nil }
    var rect = CGRect.zero
    guard AXValueGetValue(raw as! AXValue, .cgRect, &rect), rect.height > 0 else { return nil }
    return rect
  }

  private func parameterized(_ name: String, _ range: CFRange) -> CFTypeRef? {
    var range = range
    guard let parameter = AXValueCreate(.cfRange, &range) else { return nil }
    var raw: CFTypeRef?
    guard AXUIElementCopyParameterizedAttributeValue(self, name as CFString, parameter, &raw) == .success else { return nil }
    return raw
  }
}
