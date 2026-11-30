import AppKit
import PinnaceProtocol
import SwiftUI

/// The addresses a phone reaches this Mac at, for checking it is on the network, and for typing on a phone that
/// doesn't find it by itself.
struct SetupNetworkStep: View {
  let model: HostModel

  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      SetupHeader(
        title: "确认网络",
        detail: "iPhone 和这台 Mac 需要在同一个 Wi‑Fi 或局域网中。配对时 iPhone 会自动找到这台 Mac。"
      )
      // Addresses change as the Mac joins another network or gets a new lease.
      TimelineView(.periodic(from: .now, by: 2)) { _ in
        NetworkSummary(model: model)
      }
      Text("iPhone 没有自动找到这台 Mac 时，在 iPhone 上点「添加 Mac」，输入上面任一地址；端口留空即可。")
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
  }
}

/// The relay's state, this Mac's name and its addresses, each copied with a click.
struct NetworkSummary: View {
  let model: HostModel

  var body: some View {
    let addresses = LocalMac.addresses
    VStack(spacing: 0) {
      row("状态") {
        if let failure = model.relayFailure {
          Label(failure, systemImage: "xmark.octagon.fill").foregroundStyle(.red)
        } else if model.relayPort != nil {
          Label("正在等待连接", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        } else {
          Label("正在启动…", systemImage: "hourglass").foregroundStyle(.secondary)
        }
      }
      Divider()
      row("电脑名称") { Text(LocalMac.name) }
      ForEach(addresses, id: \.self) { address in
        Divider()
        row(address.hasSuffix(".local") ? "本地名称" : "IP 地址") { CopyableText(text: address) }
      }
      if !addresses.contains(where: { !$0.hasSuffix(".local") }) {
        Divider()
        row("IP 地址") {
          Label("没有连接到 Wi‑Fi 或以太网", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
      }
      Divider()
      row("端口") { CopyableText(text: String(Relay.defaultPort)) }
    }
    .background(.background.secondary, in: .rect(cornerRadius: 12))
  }

  private func row(_ title: String, @ViewBuilder content: () -> some View) -> some View {
    HStack {
      Text(title).foregroundStyle(.secondary)
      Spacer()
      content()
    }
    .padding(.horizontal, 14)
    .frame(minHeight: 36)
  }
}
