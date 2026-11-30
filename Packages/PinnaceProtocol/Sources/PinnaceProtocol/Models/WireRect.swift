import CoreGraphics

/// A rectangle on the wire: x, y, width and height as fields 0 to 3. CGRect's own Codable writes its origin and size
/// instead, so the models that carry rectangles encode through this.
struct WireRect: Codable, Hashable, Sendable {
  var x: CGFloat
  var y: CGFloat
  var width: CGFloat
  var height: CGFloat

  init(_ rect: CGRect) {
    x = rect.minX
    y = rect.minY
    width = rect.width
    height = rect.height
  }

  var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }

  enum CodingKeys: Int, CodingKey {
    case x, y, width, height
  }
}
