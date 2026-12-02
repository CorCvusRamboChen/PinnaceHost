import ApplicationServices
import CoreGraphics

/// Where a window was before the launcher put it on the phone's display, so `AppLauncher.restore(_:to:)` can put it back.
public struct WindowPlacement: Sendable {
  public let processIdentifier: pid_t
  public let windowID: CGWindowID
  /// Its frame outside full screen; nil when Accessibility didn't give one.
  public let frame: CGRect?
  let wasFullScreen: Bool
  let wasMinimized: Bool
}

public enum LaunchError: Error, CustomStringConvertible {
  case notTrusted
  case displayNotFound(String)
  case openFailed(String)
  case noWindow
  case windowNotFound
  /// The window is there, but not among those Accessibility lists, as on a Space the Mac didn't switch to.
  case windowUnreachable
  /// The app didn't answer Accessibility, with this AXError.
  case notResponding(Int32)
  case cannotMove
  case cannotClose

  public var description: String {
    switch self {
    case .notTrusted: "Pinnace Host 需要辅助功能权限：系统设置 → 隐私与安全性 → 辅助功能"
    case .displayNotFound(let name): "Mac 上找不到名为「\(name)」的显示器"
    case .openFailed(let reason): "无法打开 App：\(reason)"
    case .noWindow: "App 没有可用窗口，可能是后台或状态栏应用"
    case .windowNotFound: "窗口已关闭"
    case .windowUnreachable: "够不到这个窗口：它可能在 Mac 的另一个桌面或全屏空间里"
    case .notResponding(let code): "App 没有响应辅助功能（\(code)）"
    case .cannotMove: "无法把窗口移到 iPhone 的屏幕上"
    case .cannotClose: "这个窗口没有关闭按钮"
    }
  }
}
