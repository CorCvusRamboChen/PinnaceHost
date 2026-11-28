import AppKit
import SwiftUI

/// Covers the Mac's own displays while a phone uses it, so no one at the Mac sees the session: a window above
/// everything, the menu bar and the Dock included, on every display but the phone's, saying what is going on.
///
/// The windows belong to this app, so they go when it quits or crashes.
@MainActor
public final class PrivacyScreen {
  private var windows: [CGDirectDisplayID: NSWindow] = [:]

  public init() {}

  /// Covers every display but `kept`, and follows displays that came, went or changed size since the last call.
  public func cover(keeping kept: Set<CGDirectDisplayID>) {
    let screens = Dictionary(
      NSScreen.screens.compactMap { screen in
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { ($0.uint32Value, screen) }
      }.filter { !kept.contains($0.0) },
      uniquingKeysWith: { first, _ in first }
    )
    windows.filter { screens[$0.key] == nil }.forEach {
      $0.value.orderOut(nil)
      windows[$0.key] = nil
    }
    screens.forEach { id, screen in
      let window = windows[id] ?? Self.window()
      window.setFrame(screen.frame, display: true)
      window.orderFrontRegardless()
      windows[id] = window
    }
  }

  public func uncover() {
    windows.values.forEach { $0.orderOut(nil) }
    windows.removeAll()
  }

  private static func window() -> NSWindow {
    let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
    window.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
    window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
    window.backgroundColor = .black
    window.isOpaque = true
    window.isReleasedWhenClosed = false
    window.animationBehavior = .none
    window.contentView = NSHostingView(rootView: Cover())
    return window
  }
}

private struct Cover: View {
  var body: some View {
    VStack(spacing: 18) {
      Image(systemName: "iphone.gen3.radiowaves.left.and.right")
        .font(.system(size: 64, weight: .light))
        .foregroundStyle(.white.opacity(0.85))
      Text("这台 Mac 正在由 iPhone 远程使用")
        .font(.title.weight(.semibold))
        .foregroundStyle(.white)
      Text("为保护隐私，屏幕内容已隐藏。iPhone 断开连接后自动恢复。")
        .font(.body)
        .foregroundStyle(.white.opacity(0.6))
    }
    .multilineTextAlignment(.center)
    .padding(40)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(.black)
  }
}
