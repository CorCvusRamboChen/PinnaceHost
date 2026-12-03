import PinnaceCore
import SwiftUI

/// Embedded Tailscale / Headscale configuration and status view shared by `HostPanel` and `SetupNetworkStep`.
struct TailscaleSection: View {
  @Bindable var tailscale: TailscaleAccess
  @State private var showsAdvanced = false

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      switch tailscale.phase {
      case .off:
        EmptyView()
      case .configuring:
        configuration
      case .signingIn:
        HStack {
          ProgressView().controlSize(.small)
          Text(tailscale.hasAuthURL ? "请在浏览器中完成 Tailscale 授权…" : "正在连接控制服务器…")
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
          Spacer()
          if tailscale.hasAuthURL {
            Button("重开网页") { tailscale.reopenAuthURL() }
          }
          Button("取消") { tailscale.cancel() }
        }
      case .on(let status):
        Label(status.account.isEmpty ? "已登录" : status.account, systemImage: "person.crop.circle")
          .lineLimit(1)
        if !status.ipv4.isEmpty {
          HStack(spacing: 6) {
            Text("节点 IP").font(.caption).foregroundStyle(.secondary)
            CopyableText(text: status.ipv4)
          }
        } else {
          Text("正在同步组网地址…")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        Text(
          status.connected
            ? "在线 · 同网段 \(status.peerCount) 台对端设备\(status.preferredDerp > 0 ? " · DERP #\(status.preferredDerp)" : "")"
            : "正在重连控制平面…"
        )
        .font(.caption)
        .foregroundStyle(.secondary)
        Button("退出 Tailscale…", role: .destructive) {
          tailscale.signOut()
        }
        .buttonStyle(.plain)
        .foregroundStyle(.red)
        .padding(.top, 2)
      }
      if let failure = tailscale.failure {
        Text(failure)
          .font(.caption)
          .foregroundStyle(.orange)
          .fixedSize(horizontal: false, vertical: true)
          .textSelection(.enabled)
      }
    }
  }

  private var configuration: some View {
    let usesAuthKey = !tailscale.authKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    return VStack(alignment: .leading, spacing: 8) {
      Text("将在应用内置入独立的轻量 Tailscale 节点，不创建系统虚拟网卡、不改变其他应用的网络出口，并自动使用你在后台配置的自定义 DERP。")
        .foregroundStyle(.secondary)
      DisclosureGroup("Headscale / Auth Key（可选）", isExpanded: $showsAdvanced) {
        VStack(alignment: .leading, spacing: 6) {
          TextField("控制服务器 URL（留空使用 Tailscale 官方）", text: $tailscale.customControlURL)
            .textFieldStyle(.roundedBorder)
          SecureField("Auth Key（tskey-auth-…，留空则浏览器登录）", text: $tailscale.authKey)
            .textFieldStyle(.roundedBorder)
        }
        .padding(.top, 4)
      }
      HStack {
        Button("取消") { tailscale.cancel() }
        Spacer()
        Button(usesAuthKey ? "使用密钥接入" : "浏览器登录") { tailscale.signIn() }
          .keyboardShortcut(.defaultAction)
      }
    }
    .font(.caption)
    .fixedSize(horizontal: false, vertical: true)
  }
}
