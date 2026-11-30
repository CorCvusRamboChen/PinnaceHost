import CoreGraphics

/// The Touch Bar an app currently shows, as read from its accessibility tree.
public struct TouchBarSnapshot: Codable, Hashable, Sendable {
  public var bundleID: String?
  public var elements: [TouchBarElement]

  public init(bundleID: String?, elements: [TouchBarElement]) {
    self.bundleID = bundleID
    self.elements = elements
  }

  enum CodingKeys: Int, CodingKey {
    case bundleID, elements
  }
}

/// One Touch Bar item. `frame` is in Touch Bar coordinates (points, origin at the bar's left edge).
public struct TouchBarElement: Hashable, Sendable {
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

extension TouchBarElement: Codable {
  private enum CodingKeys: Int, CodingKey {
    case role, title, label, value, symbol, isPressable, isEnabled, isSelected, frame, children
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    role = try container.decode(String.self, forKey: .role)
    title = try container.decodeIfPresent(String.self, forKey: .title)
    label = try container.decodeIfPresent(String.self, forKey: .label)
    value = try container.decodeIfPresent(String.self, forKey: .value)
    symbol = try container.decodeIfPresent(String.self, forKey: .symbol)
    isPressable = try container.decode(Bool.self, forKey: .isPressable)
    isEnabled = try container.decode(Bool.self, forKey: .isEnabled)
    isSelected = try container.decode(Bool.self, forKey: .isSelected)
    frame = try container.decode(WireRect.self, forKey: .frame).rect
    children = try container.decode([TouchBarElement].self, forKey: .children)
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(role, forKey: .role)
    try container.encodeIfPresent(title, forKey: .title)
    try container.encodeIfPresent(label, forKey: .label)
    try container.encodeIfPresent(value, forKey: .value)
    try container.encodeIfPresent(symbol, forKey: .symbol)
    try container.encode(isPressable, forKey: .isPressable)
    try container.encode(isEnabled, forKey: .isEnabled)
    try container.encode(isSelected, forKey: .isSelected)
    try container.encode(WireRect(frame), forKey: .frame)
    try container.encode(children, forKey: .children)
  }
}
