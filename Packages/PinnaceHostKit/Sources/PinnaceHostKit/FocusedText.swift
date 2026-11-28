import ApplicationServices
import CoreGraphics
import Foundation

/// The text input keyboard focus is in, found through Accessibility, so the phone knows to bring up its keyboard and
/// where to keep clear of it. What is typed reaches the input as keys.
public struct FocusedText {
  public struct Location: Equatable {
    /// The input, in global points with a top-left origin.
    public var frame: CGRect
    /// The insertion point, likewise, when the input tells where it is.
    public var caret: CGRect?
  }

  public let element: AXUIElement

  /// The text input keyboard focus is in now, in whichever app, or nil when it isn't in one.
  public static func current() -> FocusedText? {
    AXUIElementCreateSystemWide().value(kAXFocusedUIElementAttribute)
      .flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? FocusedText($0 as! AXUIElement) : nil }
  }

  /// Nil when typing doesn't go into `element`: only a text input lets its insertion point be moved.
  public init?(_ element: AXUIElement) {
    guard element.isSettable(kAXSelectedTextRangeAttribute) else { return nil }
    self.element = element
  }

  public func locate() -> Location? {
    guard let frame = element.frame else { return nil }
    let selection = element.range(kAXSelectedTextRangeAttribute) ?? CFRange(location: 0, length: 0)
    // Some fields, Safari's address field among them, report the insertion point somewhere outside themselves.
    let caret = element.bounds(of: CFRange(location: selection.location + selection.length, length: 0))
      .flatMap { frame.contains(CGPoint(x: $0.midX, y: $0.midY)) ? $0 : nil }
    return Location(frame: frame, caret: caret)
  }
}

extension AXUIElement {
  fileprivate func value(_ name: String) -> CFTypeRef? {
    var raw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(self, name as CFString, &raw) == .success else { return nil }
    return raw
  }

  fileprivate func isSettable(_ name: String) -> Bool {
    var settable = DarwinBoolean(false)
    return AXUIElementIsAttributeSettable(self, name as CFString, &settable) == .success && settable.boolValue
  }

  fileprivate func range(_ name: String) -> CFRange? {
    guard let raw = value(name), CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
    var range = CFRange()
    return AXValueGetValue(raw as! AXValue, .cfRange, &range) ? range : nil
  }

  fileprivate var frame: CGRect? {
    guard let position = value(kAXPositionAttribute), let size = value(kAXSizeAttribute) else { return nil }
    var origin = CGPoint.zero
    var extent = CGSize.zero
    guard AXValueGetValue(position as! AXValue, .cgPoint, &origin), AXValueGetValue(size as! AXValue, .cgSize, &extent)
    else { return nil }
    return CGRect(origin: origin, size: extent)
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
