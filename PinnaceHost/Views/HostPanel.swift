import AppKit
import PinnaceCore
import PinnaceProtocol
import SwiftUI

/// The menu bar panel, laid out as the system's own menu bar menus are: whether phones can connect, where they reach
/// this Mac on its network, Cloudflare for reaching it from elsewhere, folded away with its usage, and which phones may.
struct HostPanel: View {
  let model: HostModel
  let permissions: HostPermissions
  let updater: HostUpdater
  @State private var showsTailscale = false
  @State private var showsCloudflare = false
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      header
      updateRow
      if !permissions.allGranted {
        PanelRow(symbol: "exclamationmark.triangle.fill", tint: .orange, title: "还差 \(permissions.missingCount) 项权限") { _ in
          Button("去授权") { showSetup() }
        }
      }
      if model.disconnectedDisplays > 0 {
        Text("ColorSync 记着 \(model.disconnectedDisplays) 个已断开的显示器，App 切到前台会卡住几秒。在仓库目录运行 sudo swift scripts/forget-displays.swift 清理，然后重开本 App")
          .font(.caption)
          .foregroundStyle(.orange)
          .fixedSize(horizontal: false, vertical: true)
          .textSelection(.enabled)
          .padding(.horizontal, 8)
      }
      Divider().padding(.horizontal, 8)
      section("本地网络") {
        ForEach(LocalMac.addresses, id: \.self) { address in
          CopyableText(text: address)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
        }
      }
      if model.cloudKitChannel != nil || model.tailscale != nil || model.remote != nil {
        Divider().padding(.horizontal, 8)
        section("远程连接") {
          if let cloudKit = model.cloudKitChannel {
            icloud(cloudKit)
          }
          if let tailscale = model.tailscale {
            tailscaleRow(tailscale)
          }
          if let remote = model.remote {
            cloudflare(remote, hasICloud: model.cloudKitChannel != nil)
          }
        }
      }
      if let trust = model.trust {
        Divider().padding(.horizontal, 8)
        section("设备") { devices(trust) }
      }
      Divider().padding(.horizontal, 8)
      footer
    }
    .padding(.horizontal, 6)
    .padding(.vertical, 12)
    .frame(width: 320)
    .task { await permissions.watch() }
  }

  @ViewBuilder private var updateRow: some View {
    switch updater.phase {
    case .idle:
      EmptyView()
    case .checking:
      PanelRow(symbol: "arrow.trianglehead.2.clockwise", title: "正在检查更新…") { _ in
        ProgressView().controlSize(.small)
      }
    case .upToDate:
      PanelRow(symbol: "checkmark.circle.fill", tint: .green, title: "已是最新版本", detail: "v\(updater.currentVersion)")
    case .available(let release):
      PanelRow(
        symbol: "arrow.down.circle.fill", tint: .accentColor,
        title: "发现新版本 \(release.version)", detail: "当前 v\(updater.currentVersion)"
      ) { _ in
        Button("更新") { updater.install(release) }
      }
    case .updating(let version):
      PanelRow(symbol: "arrow.down.circle", title: "正在更新到 \(version)…", detail: "校验完成后自动重启") { _ in
        ProgressView().controlSize(.small)
      }
    case .failed(let message):
      PanelRow(symbol: "exclamationmark.circle.fill", tint: .orange, title: "更新失败", detail: message) { _ in
        Button("重试") { updater.checkNow() }
      }
    }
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
    .padding(.horizontal, 8)
  }

  private var status: (text: String, color: Color) {
    if model.trust == nil { return ("无法读取这台 Mac 的密钥", .red) }
    if let failure = model.relayFailure { return (failure, .red) }
    if model.activeSessionCount > 0 { return ("\(model.activeSessionCount) 台设备正在使用", .green) }
    if model.relayPort == nil { return ("正在启动…", .secondary) }
    if !permissions.allGranted { return ("缺少权限", .orange) }
    return ("等待客户端连接", .green)
  }

  private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(title)
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .padding(.bottom, 2)
      content()
    }
  }

  @ViewBuilder private func icloud(_ cloudKit: CloudKitSignalChannel) -> some View {
    PanelRow(
      symbol: "icloud.fill",
      active: cloudKit.failure == nil && model.trust?.accountFailure == nil,
      title: "iCloud",
      detail: model.trust?.accountFailure ?? cloudKit.failure ?? "同账号设备自动直连"
    )
  }

  @ViewBuilder private func tailscaleRow(_ tailscale: TailscaleAccess) -> some View {
    switch tailscale.phase {
    case .off:
      PanelRow(
        symbol: "point.3.connected.trianglepath.dotted",
        title: "Tailscale",
        detail: "内置节点直连与自定义 DERP"
      ) { _ in
        Button("开启…") { tailscale.configure() }
      }
      if let failure = tailscale.failure {
        Text(failure)
          .font(.caption)
          .foregroundStyle(.orange)
          .fixedSize(horizontal: false, vertical: true)
          .textSelection(.enabled)
          .padding(.horizontal, 8)
      }
    case .on(let status):
      Button {
        withAnimation(.snappy) { showsTailscale.toggle() }
      } label: {
        PanelRow(
          symbol: "point.3.filled.connected.trianglepath.dotted",
          active: status.connected,
          title: "Tailscale",
          detail: !status.ipv4.isEmpty ? status.ipv4 : (status.connected ? "已开启" : "正在连接…")
        ) { _ in
          Image(systemName: "chevron.right")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .rotationEffect(.degrees(showsTailscale ? 90 : 0))
        }
      }
      .buttonStyle(.plain)
      if showsTailscale {
        TailscaleSection(tailscale: tailscale)
          .padding(.leading, 44)
          .padding(.trailing, 8)
          .padding(.vertical, 4)
      }
    default:
      TailscaleSection(tailscale: tailscale).padding(.horizontal, 8)
    }
  }

  /// One row, which folds out to the account and its usage once on; while being turned on or off, what it says.
  @ViewBuilder private func cloudflare(_ remote: RemoteAccess, hasICloud: Bool) -> some View {
    switch remote.phase {
    case .off:
      PanelRow(
        symbol: "cloud", title: "Cloudflare",
        detail: hasICloud ? "跨账号连接与中转兜底" : "不在同一网络时也能连接"
      ) { _ in
        Button("开启…") { remote.confirm() }
      }
      if let failure = remote.failure {
        Text(failure)
          .font(.caption)
          .foregroundStyle(.orange)
          .fixedSize(horizontal: false, vertical: true)
          .textSelection(.enabled)
          .padding(.horizontal, 8)
      }
    case .on:
      Button {
        withAnimation(.snappy) { showsCloudflare.toggle() }
      } label: {
        PanelRow(symbol: "cloud.fill", active: true, title: "Cloudflare", detail: "已开启") { _ in
          Image(systemName: "chevron.right")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .rotationEffect(.degrees(showsCloudflare ? 90 : 0))
        }
      }
      .buttonStyle(.plain)
      if showsCloudflare {
        RemoteSection(remote: remote)
          .padding(.leading, 44)
          .padding(.trailing, 8)
          .padding(.vertical, 4)
      }
    default:
      RemoteSection(remote: remote).padding(.horizontal, 8)
    }
  }

  @ViewBuilder private func devices(_ trust: DeviceTrust) -> some View {
    ForEach(trust.approved) { device in
      PanelRow(
        symbol: "iphone", title: device.name,
        detail: "添加于 \(device.addedAt.formatted(date: .abbreviated, time: .omitted))"
      ) { hovered in
        if hovered {
          Button("移除", systemImage: "minus.circle.fill") { trust.remove(device.key) }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help("移除「\(device.name)」，它下次连接时需要重新添加")
        }
      }
    }
    if trust.isPairingOpen, let window = trust.pairingWindow {
      PairingView(trust: trust, window: window)
        .padding(.horizontal, 2)
        .padding(.top, 4)
    } else {
      // Until this is pressed, a phone the Mac doesn't know is turned away.
      Button { trust.openPairingWindow() } label: {
        PanelRow(symbol: "plus", title: "添加新设备…")
      }
      .buttonStyle(.plain)
    }
  }

  private var footer: some View {
    HStack {
      Menu("更多", systemImage: "ellipsis.circle") {
        Button("检查更新…") { updater.checkNow() }
        Button("设置向导…") { showSetup() }
        Divider()
        Toggle("登录时打开", isOn: Binding(get: { permissions.launchesAtLogin }, set: permissions.setLaunchesAtLogin))
      }
      .menuStyle(.borderlessButton)
      .menuIndicator(.hidden)
      .fixedSize()
      Spacer()
      Text("v\(updater.currentVersion)")
        .font(.caption)
        .foregroundStyle(.tertiary)
      Button("退出") { NSApp.terminate(nil) }
        .buttonStyle(.borderless)
    }
    .padding(.horizontal, 8)
  }

  private func showSetup() {
    openWindow(id: SetupView.windowID)
    NSApp.activate()
  }
}
