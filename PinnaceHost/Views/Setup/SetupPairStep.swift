import SwiftUI

/// Pairs the first phone, or shows those already let in, and offers to open at login.
struct SetupPairStep: View {
  let trust: DeviceTrust?
  let permissions: HostPermissions

  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      SetupHeader(
        title: "连接 iPhone",
        detail: "在 iPhone 上打开 Pinnace，点「添加 Mac」并选择这台 Mac，再输入这里显示的数字和这台 Mac 的登录密码。"
      )
      if let trust {
        if trust.isPairingOpen, let window = trust.pairingWindow {
          PairingView(trust: trust, window: window)
            .padding(.vertical, 8)
        } else {
          VStack(spacing: 0) {
            ForEach(trust.approved) { device in
              HStack {
                Image(systemName: "iphone").foregroundStyle(.secondary)
                Text(device.name)
                Spacer()
                Label("已允许", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
              }
              .padding(.horizontal, 14)
              .frame(minHeight: 36)
              Divider()
            }
            Button("连接新设备", systemImage: "plus") { trust.openPairingWindow() }
              .buttonStyle(.borderless)
              .frame(maxWidth: .infinity, minHeight: 40)
          }
          .background(.background.secondary, in: .rect(cornerRadius: 12))
          if trust.accountFailure == nil {
            Text("与这台 Mac 登录同一 iCloud 账户的 iPhone 会自动列出这台 Mac，无需输入数字，第一次连接时输入登录密码即可。")
              .font(.callout)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
      } else {
        Label("无法在钥匙串中读取或创建这台 Mac 的密钥，iPhone 暂时无法连接。", systemImage: "xmark.octagon.fill")
          .foregroundStyle(.red)
      }
      Spacer()
      Toggle("登录时自动打开 Pinnace Host", isOn: Binding(get: { permissions.launchesAtLogin }, set: permissions.setLaunchesAtLogin))
    }
  }
}
