import PinnaceProtocol
import SwiftUI
import SystemConfiguration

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
    if let trust = model.trust { devices(trust) }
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

  @ViewBuilder private func devices(_ trust: DeviceTrust) -> some View {
    if let name = SCDynamicStoreCopyLocalHostName(nil) as String? {
      HStack {
        Text("地址")
        Text(name + ".local")
          .monospaced()
          .textSelection(.enabled)
      }
    }
    let phones = trust.accountDevices.filter { $0.role == .client }.count
    Text(trust.accountFailure ?? "同一 iCloud 账户的 \(phones) 台设备可直接连接。其他设备要先点「连接新设备」，在两分钟内用 iPhone 扫描这台 Mac 上显示的二维码（无法扫描时输入显示的数字），再输入这台 Mac 的登录密码")
      .font(.caption)
      .foregroundStyle(trust.accountFailure == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
      .fixedSize(horizontal: false, vertical: true)
    if trust.isPairingOpen, let end = trust.pairingWindowEnd {
      HStack {
        Image(systemName: "dot.radiowaves.left.and.right")
        Button("等待新设备") { PairingPanel.show(trust: trust) }
          .buttonStyle(.plain)
        Text(timerInterval: Date.now...max(end, .now), countsDown: true)
          .monospacedDigit()
          .foregroundStyle(.secondary)
        Spacer()
        Button("停止") { trust.closePairingWindow() }
      }
    } else {
      // Until this is pressed, a phone the Mac doesn't know is turned away and the Mac isn't advertised.
      Button("连接新设备") { trust.openPairingWindow() }
    }
    ForEach(trust.awaitingPassword) { device in
      HStack {
        Image(systemName: "iphone")
        Text(device.name)
        Spacer()
        Text("正在验证密码").foregroundStyle(.secondary)
      }
    }
    ForEach(trust.approved) { device in
      HStack {
        Image(systemName: "iphone")
        Text(device.name)
        Spacer()
        Button("移除") { trust.remove(device.key) }
      }
    }
  }

  private func rows(_ elements: [TouchBarElement], depth: Int = 0) -> [(depth: Int, element: TouchBarElement)] {
    elements.flatMap { [(depth, $0)] + rows($0.children, depth: depth + 1) }
  }
}
