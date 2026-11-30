/// The frontmost Mac app's menu bar: only the top-level titles. A menu's items are fetched when the phone opens it,
/// so enabled states and checkmarks are as fresh as on the Mac.
public struct MenuBar: Codable, Hashable, Sendable {
  /// The app the menus belong to; requests carry it back so a press never lands in an app that came forward since.
  public var pid: Int32
  public var appName: String?
  /// Top-level menus in order, starting with the Apple menu ("Apple") and the app menu.
  public var titles: [String]

  public init(pid: Int32, appName: String?, titles: [String]) {
    self.pid = pid
    self.appName = appName
    self.titles = titles
  }

  enum CodingKeys: Int, CodingKey {
    case pid, appName, titles
  }
}

/// One menu item. Items are addressed by their index path: the top-level menu's index, then the item's index in
/// each menu on the way down, separators included.
public struct MenuItem: Codable, Hashable, Sendable {
  public var title: String
  public var isEnabled: Bool
  /// The checkmark or other mark shown before the title (AXMenuItemMarkChar).
  public var mark: String?
  /// The key equivalent as macOS shows it, for example "⌥⌘N".
  public var shortcut: String?
  /// Nil for a leaf item.
  public var submenu: [MenuItem]?

  public init(title: String, isEnabled: Bool = true, mark: String? = nil, shortcut: String? = nil, submenu: [MenuItem]? = nil) {
    self.title = title
    self.isEnabled = isEnabled
    self.mark = mark
    self.shortcut = shortcut
    self.submenu = submenu
  }

  enum CodingKeys: Int, CodingKey {
    case title, isEnabled, mark, shortcut, submenu
  }

  /// AppKit exposes separators as untitled, disabled items.
  public var isSeparator: Bool {
    title.isEmpty && !isEnabled && submenu == nil
  }
}
