import CoreImage.CIFilterBuiltins
import PinnaceProtocol
import SwiftUI

/// Getting the first phone in: where to download the client, the phones on this Mac's accounts and those already let
/// in, and adding one by hand. Offers to open at login.
struct SetupClientsStep: View {
  let trust: DeviceTrust?
  let remote: RemoteAccess?
  let permissions: HostPermissions

  var body: some View {
    VStack(alignment: .leading, spacing: 20) {
      SetupHeader(title: "添加客户端", detail: "在手机上安装 Pinnace 客户端，即可随时连接这台设备。")
      download
      if let trust {
        clients(trust)
      } else {
        Label("无法在钥匙串中读取或创建这台设备的密钥，客户端暂时无法连接。", systemImage: "xmark.octagon.fill")
          .foregroundStyle(.red)
      }
      Spacer(minLength: 0)
      Toggle("登录时自动打开 Pinnace Host", isOn: Binding(get: { permissions.launchesAtLogin }, set: permissions.setLaunchesAtLogin))
    }
  }

  private var download: some View {
    HStack(spacing: 16) {
      if let code = Self.downloadCode {
        Image(nsImage: code)
          .interpolation(.none)
          .resizable()
          .frame(width: 84, height: 84)
          .padding(6)
          .background(.white, in: .rect(cornerRadius: 8))
      }
      VStack(alignment: .leading, spacing: 4) {
        Text("下载客户端").font(.headline)
        Text("用手机扫描二维码，或在浏览器中访问 **pinnace.app**。")
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      Spacer(minLength: 0)
    }
    .padding(14)
    .background(.background.secondary, in: .rect(cornerRadius: 12))
  }

  private func clients(_ trust: DeviceTrust) -> some View {
    let onAccount = trust.accountDevices.filter { entry in
      entry.role == .client && !trust.approved.contains { $0.key == entry.key }
    }
    return SetupSection(title: "客户端", footer: manualGuide) {
      ForEach(trust.approved) { device in
        client(trust.displayName(for: device.key, fallback: device.name), kind: device.kind, state: "已允许")
        Divider()
      }
      ForEach(onAccount, id: \.key) { entry in
        client(trust.displayName(for: entry.key, fallback: entry.name), kind: entry.kind, state: "同一 iCloud 账户")
        Divider()
      }
      if trust.approved.isEmpty, onAccount.isEmpty {
        SetupRow {
          ProgressView().controlSize(.small)
          Text(accountNote(trust))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 6)
        Divider()
      }
      if trust.isPairingOpen, let window = trust.pairingWindow {
        PairingView(trust: trust, window: window)
          .padding(14)
      } else {
        Button("添加新设备", systemImage: "plus") { trust.openPairingWindow() }
          .buttonStyle(.borderless)
          .frame(maxWidth: .infinity, minHeight: 40)
      }
    }
    // A phone that joined the account since shows up here within seconds: setup is shown seldom and briefly, so the
    // frequent looks cost little.
    .task {
      while !Task.isCancelled {
        await trust.syncAccount()
        try? await Task.sleep(for: .seconds(3))
      }
    }
  }

  private func client(_ name: String, kind: DeviceKind, state: String) -> some View {
    SetupRow {
      DeviceIcon(kind: kind)
        .foregroundStyle(.secondary)
        .frame(width: 18, height: 18)
      Text(name)
      Spacer()
      Label(state, systemImage: "checkmark.circle.fill")
        .foregroundStyle(.green)
    }
  }

  private func accountNote(_ trust: DeviceTrust) -> String {
    if let failure = trust.accountFailure { return failure }
    if case .on = remote?.phase { return "与这台设备登录了相同 iCloud 或 Cloudflare 账户的客户端很快就会出现在这里。" }
    return "与这台设备登录了相同 iCloud 账户的客户端很快就会出现在这里。"
  }

  /// What to type on a phone that finds this Mac neither on its account nor on the network.
  private var manualGuide: String {
    let ip = LocalMac.addresses.first { !$0.hasSuffix(".local") } ?? LocalMac.localName ?? "这台设备的 IP 地址"
    return "其他客户端：在客户端上轻点「添加设备」，再点击上方的「添加新设备」，按提示输入数字和这台设备的登录密码。"
      + "若客户端没有找到这台设备，请选择「手动输入详细信息」，地址填写 \(ip)，端口留空。"
  }

  /// The download page as a QR code, drawn once.
  private static let downloadCode: NSImage? = {
    let filter = CIFilter.qrCodeGenerator()
    filter.message = Data("https://pinnace.app".utf8)
    filter.correctionLevel = "M"
    guard let output = filter.outputImage,
          let image = CIContext().createCGImage(output, from: output.extent)
    else { return nil }
    return NSImage(cgImage: image, size: output.extent.size)
  }()
}
