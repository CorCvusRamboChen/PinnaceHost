/// What the phone's launcher shows: the Mac's open windows, the apps in its Dock, then every app that can be opened.
/// Icons and window thumbnails follow as `appIcon` and `windowThumbnail` blobs, so the list appears at once.
public struct LauncherContents: Codable, Hashable, Sendable {
  /// Front to back.
  public var windows: [LauncherWindow]
  /// In the Dock's order: the apps kept there, running or not, then those only running. Empty when the Dock can't be
  /// read.
  public var dock: [DockApp]
  /// Sorted by name.
  public var apps: [LauncherApp]
  /// Why the list is incomplete, for example when the host may not see other apps' windows.
  public var notice: String?

  public init(windows: [LauncherWindow], dock: [DockApp], apps: [LauncherApp], notice: String? = nil) {
    self.windows = windows
    self.dock = dock
    self.apps = apps
    self.notice = notice
  }

  enum CodingKeys: Int, CodingKey {
    case windows, dock, apps, notice
  }
}

public struct LauncherWindow: Codable, Hashable, Sendable, Identifiable {
  /// The CGWindowID.
  public var id: UInt32
  public var pid: Int32
  public var title: String
  public var appName: String
  /// The owning app's bundle path, which keys its icon.
  public var appPath: String?
  /// The window's size in points, which gives its card its shape before the preview arrives.
  public var width: Double
  public var height: Double

  public init(
    id: UInt32, pid: Int32, title: String, appName: String, appPath: String?, width: Double, height: Double
  ) {
    self.id = id
    self.pid = pid
    self.title = title
    self.appName = appName
    self.appPath = appPath
    self.width = width
    self.height = height
  }

  enum CodingKeys: Int, CodingKey {
    case id, pid, title, appName, appPath, width, height
  }
}

public struct DockApp: Codable, Hashable, Sendable, Identifiable {
  public var path: String
  public var name: String
  public var isRunning: Bool
  /// What the Dock's badge on the app says, such as an unread count.
  public var badge: String?

  public var id: String { path }

  public init(path: String, name: String, isRunning: Bool, badge: String? = nil) {
    self.path = path
    self.name = name
    self.isRunning = isRunning
    self.badge = badge
  }

  enum CodingKeys: Int, CodingKey {
    case path, name, isRunning, badge
  }
}

public struct LauncherApp: Codable, Hashable, Sendable, Identifiable {
  /// The bundle path, for example "/System/Applications/Notes.app".
  public var path: String
  /// The name Finder shows, in the Mac's language.
  public var name: String
  /// The bundle's file name without ".app", usually English, so "notes" also finds 备忘录.
  public var fileName: String

  public var id: String { path }

  public init(path: String, name: String, fileName: String) {
    self.path = path
    self.name = name
    self.fileName = fileName
  }

  enum CodingKeys: Int, CodingKey {
    case path, name, fileName
  }
}
