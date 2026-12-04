import SwiftUI

/// How phones find this Mac: the addresses on its own network, of which the person keeps those phones are given, and
/// signing in to Cloudflare for phones elsewhere.
struct SetupNetworkStep: View {
  let model: HostModel
  @State private var hidden = LocalMac.hiddenIPs

  var body: some View {
    VStack(alignment: .leading, spacing: 20) {
      SetupHeader(title: "配置连接方式", detail: "告诉 Pinnace 如何帮助客户端找到这台设备。")
      SetupSection(title: "本地网络", footer: "客户端在同一网络中时，会通过本地网络名称或勾选的 IP 地址连接这台设备。") {
        // Addresses change as the Mac joins another network or gets a new lease.
        TimelineView(.periodic(from: .now, by: 2)) { _ in localNetwork }
      }
      if let tailscale = model.tailscale {
        SetupSection(title: "通过 Tailscale 组网直连") { tailscaleCard(tailscale) }
      }
      if let remote = model.remote {
        SetupSection(title: "通过 Cloudflare 增强连接体验") { cloudflare(remote) }
      }
    }
  }

  @ViewBuilder private var localNetwork: some View {
    if let failure = model.relayFailure {
      SetupRow { Label(failure, systemImage: "xmark.octagon.fill").foregroundStyle(.red) }
      Divider()
    }
    SetupRow {
      Text("本地网络名称")
      Spacer()
      if let name = LocalMac.localName { CopyableText(text: name) } else { Text("未设置").foregroundStyle(.secondary) }
    }
    let ips = LocalMac.ips
    ForEach(ips, id: \.self) { ip in
      Divider()
      SetupRow {
        Toggle(isOn: Binding(get: { !hidden.contains(ip) }, set: { hide(ip, !$0) })) {
          Text(ip).monospaced()
        }
        .toggleStyle(.checkbox)
        Spacer()
        Text("IP 地址").foregroundStyle(.secondary)
      }
    }
    if ips.isEmpty {
      Divider()
      SetupRow {
        Label("没有连接到 Wi‑Fi 或以太网", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
      }
    }
  }

  private func hide(_ ip: String, _ hides: Bool) {
    if hides { hidden.insert(ip) } else { hidden.remove(ip) }
    LocalMac.hiddenIPs = hidden
    // Phones get the change now rather than at the next listing.
    model.remote?.relist()
    if let trust = model.trust { Task { await trust.syncAccount() } }
  }

  @ViewBuilder private func tailscaleCard(_ tailscale: TailscaleAccess) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      if case .off = tailscale.phase {
        HStack(spacing: 14) {
          Image(systemName: "point.3.filled.connected.trianglepath.dotted")
            .font(.title2)
            .foregroundStyle(.blue)
          Text("内置轻量 Tailscale 节点，无需安装客户端或占用系统 VPN；支持打洞直连、自定义 DERP 与自建服务器。")
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
          Spacer(minLength: 12)
          Button("自定义服务器…") { tailscale.configure() }
          Button("登录 Tailscale") { tailscale.signIn(custom: false) }
            .buttonStyle(.borderedProminent)
        }
        if let failure = tailscale.failure {
          Text(failure)
            .font(.caption)
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
        }
      } else {
        TailscaleSection(tailscale: tailscale)
      }
    }
    .padding(14)
  }

  @ViewBuilder private func cloudflare(_ remote: RemoteAccess) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      if case .off = remote.phase {
        HStack(spacing: 14) {
          Image(systemName: "cloud.fill")
            .font(.title2)
            .foregroundStyle(.orange)
          Text(
            model.cloudKitChannel != nil
              ? "同一 iCloud 账号下的设备会自动通过 CloudKit 建立异地直连；登录 Cloudflare 还能支持跨账号连接，并在直连受阻时提供 TURN 中转。"
              : "借助 Cloudflare 提供的服务，让这台设备更便捷地在互联网上与客户端建立远程连接。"
          )
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
          Spacer(minLength: 12)
          Button("登录 Cloudflare") { remote.confirm() }
        }
        if let failure = remote.failure {
          Text(failure)
            .font(.caption)
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
        }
      } else {
        RemoteSection(remote: remote)
      }
    }
    .padding(14)
  }
}
