import PinnaceCore
import SwiftUI

/// Embedded Tailscale / Headscale configuration and status view shared by `HostPanel` and `SetupNetworkStep`.
struct TailscaleSection: View {
  @Bindable var tailscale: TailscaleAccess
  var showsIPAddress = true

  var body: some View {
    VStack(alignment: .leading, spacing: 7) {
      switch tailscale.phase {
      case .off:
        HStack(spacing: 8) {
          Button("自定义服务器…") {
            withAnimation(.snappy(duration: 0.2, extraBounce: 0)) {
              tailscale.configure()
            }
          }
          .controlSize(.small)

          Spacer()

          Button("登录") { tailscale.signIn(custom: false) }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
      case .configuring:
        configuration
      case .signingIn:
        HStack(spacing: 8) {
          ProgressView().controlSize(.small)
          Text(tailscale.hasAuthURL ? "等待浏览器授权…" : "正在连接…")
            .font(.caption)
            .foregroundStyle(.secondary)
          Spacer()
          if tailscale.hasAuthURL {
            Button("重开网页") { tailscale.reopenAuthURL() }
              .controlSize(.small)
          }
          Button("取消") { tailscale.cancel() }
            .controlSize(.small)
        }
      case .on(let status):
        if showsIPAddress, !status.ipv4.isEmpty {
          HStack(spacing: 6) {
            Text("节点 IP").font(.caption).foregroundStyle(.secondary)
            CopyableText(text: status.ipv4)
          }
        }
        HStack(spacing: 8) {
          Text(statusSummary(status))
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
          Spacer()
          Button("退出") { tailscale.signOut() }
            .controlSize(.small)
        }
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

  private func statusSummary(_ status: TailnetStatus) -> String {
    if !status.connected { return "正在重连…" }
    if !status.account.isEmpty { return status.account }
    return "在线 · \(status.peerCount) 台对端设备"
  }

  private var configuration: some View {
    let usesAuthKey = !tailscale.authKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    return VStack(alignment: .leading, spacing: 6) {
      TextField("控制服务器 URL（留空使用官方）", text: $tailscale.customControlURL)
        .textFieldStyle(.roundedBorder)
        .controlSize(.small)
      SecureField("Auth Key（可选）", text: $tailscale.authKey)
        .textFieldStyle(.roundedBorder)
        .controlSize(.small)
      HStack {
        Button("返回") {
          withAnimation(.snappy(duration: 0.2, extraBounce: 0)) {
            tailscale.cancel()
          }
        }
        .controlSize(.small)
        Spacer()
        Button(usesAuthKey ? "密钥登录" : "登录") { tailscale.signIn(custom: true) }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
          .keyboardShortcut(.defaultAction)
      }
    }
    .font(.caption)
  }
}
