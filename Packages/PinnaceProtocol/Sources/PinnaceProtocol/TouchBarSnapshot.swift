import CoreGraphics

/// The Touch Bar an app currently shows, as read from its accessibility tree.
public struct TouchBarSnapshot: Codable, Hashable, Sendable {
  public var bundleIdentifier: String?
  public var elements: [TouchBarElement]

  public init(bundleIdentifier: String?, elements: [TouchBarElement]) {
    self.bundleIdentifier = bundleIdentifier
    self.elements = elements
  }
}

/// One Touch Bar item. `frame` is in Touch Bar coordinates (points, origin at the bar's left edge).
public struct TouchBarElement: Codable, Hashable, Sendable {
  public var role: String
  public var title: String?
  /// The accessibility description, which for an image-only item describes its image.
  public var label: String?
  public var value: String?
  /// The SF Symbol that draws like the item's image, when its description names one.
  public var symbol: String?
  /// Whether the item takes a press: the item itself, not a group of items or what an item draws inside.
  public var isPressable: Bool
  public var isEnabled: Bool
  public var isSelected: Bool
  public var frame: CGRect
  public var children: [TouchBarElement]

  public init(
    role: String,
    title: String? = nil,
    label: String? = nil,
    value: String? = nil,
    symbol: String? = nil,
    isPressable: Bool = false,
    isEnabled: Bool = true,
    isSelected: Bool = false,
    frame: CGRect,
    children: [TouchBarElement] = []
  ) {
    self.role = role
    self.title = title
    self.label = label
    self.value = value
    self.symbol = symbol
    self.isPressable = isPressable
    self.isEnabled = isEnabled
    self.isSelected = isSelected
    self.frame = frame
    self.children = children
  }
}
