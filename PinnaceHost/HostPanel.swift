import PinnaceProtocol
import SwiftUI

struct HostPanel: View {
  let model: HostModel

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(model.appName ?? "切换到任意应用以读取它的 Touch Bar")
        .font(.headline)
      if let failure = model.failure {
        Text(failure).foregroundStyle(.red)
      }
      if let snapshot = model.snapshot, snapshot.elements.isEmpty {
        Text("该应用没有 Touch Bar 内容").foregroundStyle(.secondary)
      }
      ForEach(Array(rows(model.snapshot?.elements ?? []).enumerated()), id: \.offset) { _, row in
        HStack {
          Text(row.element.role.replacing("AX", with: "", maxReplacements: 1))
            .foregroundStyle(.secondary)
            .monospaced()
          Text(row.element.title ?? row.element.label ?? "")
          Spacer()
          Text(row.element.value ?? "").foregroundStyle(.secondary)
        }
        .padding(.leading, CGFloat(row.depth) * 12)
      }
      Divider()
      privacyScreen
      Divider()
      HStack {
        Button("刷新") { model.refresh() }
        Spacer()
        Button("退出") { NSApplication.shared.terminate(nil) }
      }
    }
    .padding()
    .frame(width: 360)
  }

  @ViewBuilder private var privacyScreen: some View {
    HStack {
      Text("配对码")
      Text(model.pairingCode)
        .font(.title2.monospacedDigit().weight(.semibold))
        .textSelection(.enabled)
      Spacer()
      Button("更换") { model.changePairingCode() }
    }
    Toggle("允许 iPhone 不遮挡屏幕", isOn: Bindable(model).allowsVisibleScreen)
    Text(model.allowsVisibleScreen ? "iPhone 可以选择连接期间不遮挡屏幕" : "连接期间 Mac 屏幕会被遮挡")
      .font(.caption)
      .foregroundStyle(.secondary)
    if let failure = model.controlFailure {
      Text(failure).foregroundStyle(.red)
    } else if model.activeSessionCount > 0 {
      Text("已连接 \(model.activeSessionCount) 台设备")
        .font(.caption)
        .foregroundStyle(.secondary)
    } else if let port = model.controlPort {
      Text("等待 iPhone 连接（端口 \(port)）")
        .font(.caption)
        .foregroundStyle(.secondary)
    }
  }

  private func rows(_ elements: [TouchBarElement], depth: Int = 0) -> [(depth: Int, element: TouchBarElement)] {
    elements.flatMap { [(depth, $0)] + rows($0.children, depth: depth + 1) }
  }
}
