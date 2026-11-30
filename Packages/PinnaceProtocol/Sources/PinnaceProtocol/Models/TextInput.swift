import CoreGraphics

/// Where the text input focus is in on the Mac, so the phone can bring up its keyboard and keep the input clear of it.
/// Rects are on the phone's display, in fractions of its width and height from its top-left.
public struct TextInputState: Hashable, Sendable {
  public var frame: CGRect
  /// The insertion point, when the input tells where it is.
  public var caret: CGRect?

  public init(frame: CGRect, caret: CGRect?) {
    self.frame = frame
    self.caret = caret
  }
}

extension TextInputState: Codable {
  private enum CodingKeys: String, CodingKey { case frame, caret }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    frame = try container.decode(WireRect.self, forKey: .frame).rect
    caret = try container.decodeIfPresent(WireRect.self, forKey: .caret)?.rect
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(WireRect(frame), forKey: .frame)
    try container.encodeIfPresent(caret.map(WireRect.init), forKey: .caret)
  }
}
