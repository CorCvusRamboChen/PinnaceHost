import Foundation

/// Where the text input focus is in on the Mac, so the phone can bring up its keyboard and keep the input clear of it.
/// Rects are on the phone's display, in fractions of its width and height from its top-left.
public struct TextInputState: Codable, Hashable, Sendable {
  public var frame: CGRect
  /// The insertion point, when the input tells where it is.
  public var caret: CGRect?

  public init(frame: CGRect, caret: CGRect?) {
    self.frame = frame
    self.caret = caret
  }
}
