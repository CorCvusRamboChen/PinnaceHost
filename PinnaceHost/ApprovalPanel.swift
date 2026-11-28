import AppKit
import SwiftUI

/// Asks the person at the Mac whether to let in a phone the Mac doesn't know, showing the pairing code the phone shows
/// too, before the phone may give the login password.
final class ApprovalPanel {
  private var panel: NSPanel?
  private var continuation: CheckedContinuation<Bool, Never>?

  /// Waits for an answer; none within two minutes counts as no, and so does the task's cancellation, as when the phone
  /// goes away, which closes the panel.
  static func ask(deviceName: String, source: String, code: String) async -> Bool {
    let request = ApprovalPanel()
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        request.continuation = continuation
        request.show(deviceName: deviceName, source: source, code: code)
      }
    } onCancel: {
      Task { @MainActor in request.answer(false) }
    }
  }

  private func show(deviceName: String, source: String, code: String) {
    let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
    panel.titleVisibility = .hidden
    panel.titlebarAppearsTransparent = true
    panel.isReleasedWhenClosed = false
    // Above other apps' windows, since the host has none of its own to come up with.
    panel.level = .floating
    panel.contentViewController = NSHostingController(
      rootView: ApprovalView(deviceName: deviceName, source: source, code: code) { [self] in answer($0) }
    )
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
  let source: String
  let code: String
  let answer: (Bool) -> Void

  var body: some View {
    VStack(spacing: 12) {
      Image(systemName: "iphone")
        .font(.system(size: 40))
        .foregroundStyle(.tint)
      Text("允许「\(deviceName)」连接这台 Mac？")
        .font(.headline)
        .multilineTextAlignment(.center)
      Text(code)
        .font(.system(size: 34, weight: .semibold, design: .monospaced))
      Text("来自 \(source)。只有它显示的配对码与上面一致时才允许；不一致，或不是你在连接，就拒绝。允许后它还要给出这台 Mac 的登录密码，之后可以直接连接，并能操作这台 Mac。")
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
