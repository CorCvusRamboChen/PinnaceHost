import AppKit
import SwiftUI

/// Asks the person at the Mac whether to let in a phone that gave the login password but that the Mac doesn't know.
final class ApprovalPanel {
  private var panel: NSPanel?
  private var continuation: CheckedContinuation<Bool, Never>?

  /// Waits for an answer; none within two minutes counts as no.
  static func ask(deviceName: String) async -> Bool {
    let request = ApprovalPanel()
    return await withCheckedContinuation { continuation in
      request.continuation = continuation
      request.show(deviceName: deviceName)
    }
  }

  private func show(deviceName: String) {
    let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
    panel.titleVisibility = .hidden
    panel.titlebarAppearsTransparent = true
    panel.isReleasedWhenClosed = false
    // Above other apps' windows, since the host has none of its own to come up with.
    panel.level = .floating
    panel.contentViewController = NSHostingController(rootView: ApprovalView(deviceName: deviceName) { [self] in
      answer($0)
    })
    panel.center()
    NSApp.activate()
    panel.makeKeyAndOrderFront(nil)
    self.panel = panel
    Task { [self] in
      try? await Task.sleep(for: .seconds(120))
      answer(false)
    }
  }

  private func answer(_ allowed: Bool) {
    panel?.close()
    panel = nil
    continuation?.resume(returning: allowed)
    continuation = nil
  }
}

private struct ApprovalView: View {
  let deviceName: String
  let answer: (Bool) -> Void

  var body: some View {
    VStack(spacing: 12) {
      Image(systemName: "iphone")
        .font(.system(size: 40))
        .foregroundStyle(.tint)
      Text("允许「\(deviceName)」连接这台 Mac？")
        .font(.headline)
        .multilineTextAlignment(.center)
      Text("它输入了这台 Mac 的登录密码。允许后，它以后可以直接连接，并能操作这台 Mac。")
        .font(.callout)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
      HStack {
        // No default button: Return pressed in passing must not let anyone in.
        Button("拒绝") { answer(false) }
          .keyboardShortcut(.cancelAction)
        Button("允许") { answer(true) }
      }
      .controlSize(.large)
      .padding(.top, 4)
    }
    .padding(24)
    .frame(width: 340)
  }
}
