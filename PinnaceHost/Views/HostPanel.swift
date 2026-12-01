import AppKit
import PinnaceProtocol
import SwiftUI

/// The menu bar panel: whether phones can connect, where they reach this Mac, and which phones may.
struct HostPanel: View {
  let model: HostModel
  let permissions: HostPermissions
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      header
      if !permissions.allGranted { permissionWarning }
      if model.disconnectedDisplays > 0 {
        Text("ColorSync 记着 \(model.disconnectedDisplays) 个已断开的显示器，App 切到前台会卡住几秒。在仓库目录运行 sudo swift scripts/forget-displays.swift 清理，然后重开本 App")
          .font(.caption)
          .foregroundStyle(.orange)
          .fixedSize(horizontal: false, vertical: true)
          .textSelection(.enabled)
      }
      Divider()
      addresses
      Divider()
      if let remote = model.remote {
        RemoteSection(remote: remote)
        Divider()
      }
      if let trust = model.trust { devices(trust) }
      Divider()
      footer
    }
    .padding(14)
    .frame(width: 320)
    .task { await permissions.watch() }
  }

  private var header: some View {
    HStack(spacing: 10) {
      Image(systemName: "macbook")
        .font(.title2)
        .foregroundStyle(.secondary)
      VStack(alignment: .leading, spacing: 2) {
        Text(LocalMac.name).font(.headline)
        HStack(spacing: 5) {
          Circle().fill(status.color).frame(width: 7, height: 7)
          Text(status.text)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
      }
    }
  }

  private var status: (text: String, color: Color) {
    if model.trust == nil { return ("无法读取这台 Mac 的密钥", .red) }
    if let failure = model.relayFailure { return (failure, .red) }
    if model.activeSessionCount > 0 { return ("\(model.activeSessionCount) 台设备正在使用", .green) }
    if model.relayPort == nil { return ("正在启动…", .secondary) }
    if !permissions.allGranted { return ("缺少权限", .orange) }
    return ("等待 iPhone 连接", .green)
  }

  private var permissionWarning: some View {
    HStack {
      Label("还差 \(permissions.missingCount) 项权限", systemImage: "exclamationmark.triangle.fill")
        .foregroundStyle(.orange)
      Spacer()
      Button("去授权") { showSetup() }
    }
  }

  private var addresses: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text("地址").font(.caption).foregroundStyle(.secondary)
      ForEach(LocalMac.addresses, id: \.self) { CopyableText(text: $0) }
    }
  }

  @ViewBuilder private func devices(_ trust: DeviceTrust) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text("设备").font(.caption).foregroundStyle(.secondary)
      ForEach(trust.approved) { device in
        HStack {
          Image(systemName: "iphone").foregroundStyle(.secondary)
          Text(device.name)
          Spacer()
          Button("移除", systemImage: "minus.circle") { trust.remove(device.key) }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help("移除「\(device.name)」")
        }
      }
      if trust.isPairingOpen, let window = trust.pairingWindow {
        PairingView(trust: trust, window: window)
      } else {
        // Until this is pressed, a phone the Mac doesn't know is turned away.
        Button("连接新设备", systemImage: "plus") { trust.openPairingWindow() }
          .buttonStyle(.borderless)
      }
    }
  }

  private var footer: some View {
    HStack {
      Menu("更多", systemImage: "ellipsis.circle") {
        Button("设置向导…") { showSetup() }
        Toggle("登录时打开", isOn: Binding(get: { permissions.launchesAtLogin }, set: permissions.setLaunchesAtLogin))
      }
      .menuStyle(.borderlessButton)
      .menuIndicator(.hidden)
      .fixedSize()
      Spacer()
      Button("退出") { NSApp.terminate(nil) }
        .buttonStyle(.borderless)
    }
  }

  private func showSetup() {
    openWindow(id: SetupView.windowID)
    NSApp.activate()
  }
}
