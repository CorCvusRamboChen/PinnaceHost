import Foundation

/// One logical item or group on the frontmost app's Touch Bar, ordered left to right (`Host/Protocol/v1.md`, section 5.3).
public enum TouchBarItem: Codable, Hashable, Sendable, Identifiable {
  /// One button or a segmented cluster sharing a capsule.
  case buttons([TouchBarButton])
  /// A horizontal scrubber strip (such as Safari tabs or a color swatch palette).
  case scrubber(id: [Int], items: [TouchBarButton])
  /// A continuous slider normalized to `0...1`.
  case slider(TouchBarSlider)

  public var id: [Int] {
    switch self {
    case .buttons(let items): items[0].path
    case .scrubber(let id, _): id
    case .slider(let item): item.path
    }
  }

  private enum CodingKeys: Int, CodingKey { case buttons, scrubber, slider }
  private enum ButtonsCodingKeys: Int, CodingKey { case _0 }
  private enum ScrubberCodingKeys: Int, CodingKey { case id, items }
  private enum SliderCodingKeys: Int, CodingKey { case _0 }
}

/// One pressable Touch Bar control, segment, or scrubber choice.
public struct TouchBarButton: Codable, Hashable, Sendable, Identifiable {
  /// Raw index path into `AXFunctionRowTopLevelElements` and `AXChildren` on the host.
  public var path: [Int]
  public var title: String?
  public var symbol: String?
  /// Optional 24-bit sRGB color (`0xRRGGBB`), for color swatches and color wells.
  public var color: UInt32?
  public var isEnabled: Bool
  public var isSelected: Bool

  public var id: [Int] { path }

  public init(
    path: [Int],
    title: String? = nil,
    symbol: String? = nil,
    color: UInt32? = nil,
    isEnabled: Bool = true,
    isSelected: Bool = false
  ) {
    self.path = path
    self.title = title
    self.symbol = symbol
    self.color = color
    self.isEnabled = isEnabled
    self.isSelected = isSelected
  }

  private enum CodingKeys: Int, CodingKey {
    case path, title, symbol, color, isEnabled, isSelected
  }
}

/// A continuous value slider on the Touch Bar, normalized to `0...1`.
public struct TouchBarSlider: Codable, Hashable, Sendable, Identifiable {
  public var path: [Int]
  public var title: String?
  public var symbol: String?
  public var value: Double
  /// Optional 24-bit sRGB channel tint (`0xRRGGBB`).
  public var color: UInt32?
  public var isEnabled: Bool

  public var id: [Int] { path }

  public init(
    path: [Int],
    title: String? = nil,
    symbol: String? = nil,
    value: Double,
    color: UInt32? = nil,
    isEnabled: Bool = true
  ) {
    self.path = path
    self.title = title
    self.symbol = symbol
    self.value = value
    self.color = color
    self.isEnabled = isEnabled
  }

  private enum CodingKeys: Int, CodingKey {
    case path, title, symbol, value, color, isEnabled
  }
}
