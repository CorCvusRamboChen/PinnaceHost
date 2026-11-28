/// What the phone's launcher shows: the Mac's open windows, then every app that can be opened. Icons and window
/// thumbnails follow as separate `appIcon` and `windowThumbnail` messages, so the list appears at once.
public struct LauncherContents: Codable, Hashable, Sendable {
  /// Front to back.
  public var windows: [LauncherWindow]
  /// Sorted by name.
  public var apps: [LauncherApp]
  /// Why the list is incomplete, for example when the host may not see other apps' windows.
  public var notice: String?

  public init(windows: [LauncherWindow], apps: [LauncherApp], notice: String? = nil) {
    self.windows = windows
    self.apps = apps
    self.notice = notice
  }
}

public struct LauncherWindow: Codable, Hashable, Sendable, Identifiable {
  /// The CGWindowID.
  public var id: UInt32
  public var processIdentifier: Int32
  public var title: String
  public var appName: String
  /// The owning app's bundle path, which keys its icon.
  public var appPath: String?

  public init(id: UInt32, processIdentifier: Int32, title: String, appName: String, appPath: String?) {
    self.id = id
    self.processIdentifier = processIdentifier
    self.title = title
    self.appName = appName
    self.appPath = appPath
  }
}

public struct LauncherApp: Codable, Hashable, Sendable, Identifiable {
  /// The bundle path, for example "/System/Applications/Notes.app".
  public var path: String
  /// The name Finder shows, in the Mac's language.
  public var name: String
  /// The bundle's file name without ".app", usually English, so "notes" also finds 备忘录.
  public var fileName: String
  public var isRunning: Bool

  public var id: String { path }

  public init(path: String, name: String, fileName: String, isRunning: Bool) {
    self.path = path
    self.name = name
    self.fileName = fileName
    self.isRunning = isRunning
  }
}
