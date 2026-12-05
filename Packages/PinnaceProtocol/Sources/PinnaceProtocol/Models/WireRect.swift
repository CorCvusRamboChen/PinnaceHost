public import CoreGraphics

/// A rectangle on the wire: x, y, width and height as fields 0 to 3. CGRect's own Codable writes its origin and size
/// instead, so the models that carry rectangles encode through this.
public struct WireRect: Codable, Hashable, Sendable {
  public var x: CGFloat
  public var y: CGFloat
  public var width: CGFloat
  public var height: CGFloat

  public init(_ rect: CGRect) {
    x = rect.minX
    y = rect.minY
    width = rect.width
    height = rect.height
  }

  public var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }

  enum CodingKeys: Int, CodingKey {
    case x, y, width, height
  }
}
