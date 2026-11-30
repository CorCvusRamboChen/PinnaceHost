import AppKit
import PinnaceProtocol
import SwiftUI

/// Walks someone at the Mac through what the host needs before a phone can use it: the permissions, the addresses a
/// phone reaches it at, and pairing the first phone. Shown by itself until finished once; the step reached is kept, so
/// a relaunch for the Screen Recording permission comes back to it.
struct SetupView: View {
  let model: HostModel
  let permissions: HostPermissions
  @AppStorage(Self.finishedKey) private var finished = false
  @AppStorage("setupStep") private var step = Step.welcome
  @Environment(\.dismissWindow) private var dismissWindow

  static let windowID = "setup"
  static let finishedKey = "setupFinished"

  enum Step: String, CaseIterable {
    case welcome, permissions, network, pair
  }

  var body: some View {
    VStack(spacing: 0) {
      Group {
        switch step {
        case .welcome: welcome
        case .permissions: permissionList
        case .network: SetupNetworkStep(model: model)
        case .pair: SetupPairStep(trust: model.trust, permissions: permissions)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
      .padding(.horizontal, 40)
      .padding(.top, 36)
      footer
    }
    .frame(width: 560, height: 540)
    .task { await permissions.watch() }
    // System Settings is where the permissions are given; the window comes back forward once each is.
    .onChange(of: permissions.accessibility) { if $1 == .granted { NSApp.activate() } }
    .onChange(of: permissions.screenRecording) { if $1 != .missing { NSApp.activate() } }
    // A Dock icon while the window shows, as Ice has, so it can be found again after a trip to System Settings.
    .onAppear {
      NSApp.setActivationPolicy(.regular)
      NSApp.activate()
    }
    .onDisappear { NSApp.setActivationPolicy(.accessory) }
  }

  private var welcome: some View {
    VStack(spacing: 14) {
      Image(nsImage: NSApp.applicationIconImage)
        .resizable()
        .frame(width: 112, height: 112)
      Text("欢迎使用 Pinnace Host")
        .font(.largeTitle.bold())
      Text("让 iPhone 拥有这台 Mac 的一块屏幕：打开 App、操作窗口、用 iPhone 的键盘打字。")
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
      VStack(alignment: .leading, spacing: 16) {
        feature("menubar.rectangle", "只在菜单栏运行", "没有窗口和 Dock 图标，随时从菜单栏查看连接状态。")
        feature("lock.shield", "只有你允许的 iPhone 能连接", "新 iPhone 要输入这台 Mac 显示的数字和登录密码。")
        feature("eye.slash", "连接期间遮挡 Mac 屏幕", "iPhone 上的操作不会被 Mac 前的人看到。")
      }
      .padding(.top, 18)
    }
  }

  private func feature(_ symbol: String, _ title: String, _ detail: String) -> some View {
    HStack(alignment: .top, spacing: 14) {
      Image(systemName: symbol)
        .font(.title2)
        .foregroundStyle(.tint)
        .frame(width: 32)
      VStack(alignment: .leading, spacing: 2) {
        Text(title).font(.headline)
        Text(detail).foregroundStyle(.secondary)
      }
    }
  }

  private var permissionList: some View {
    VStack(alignment: .leading, spacing: 18) {
      SetupHeader(
        title: "授予权限",
        detail: "Pinnace Host 需要这两项权限，才能把画面传到 iPhone，并在 Mac 上执行 iPhone 的操作。"
      )
      VStack(spacing: 0) {
        PermissionRow(
          symbol: "accessibility", title: "辅助功能",
          detail: "在 iPhone 上点按、滚动和打字，读取菜单栏，把窗口移到 iPhone 的屏幕上。",
          status: permissions.accessibility, request: permissions.requestAccessibility, relaunch: permissions.relaunch
        )
        Divider().padding(.leading, 56)
        PermissionRow(
          symbol: "rectangle.dashed.badge.record", title: "屏幕录制",
          detail: "把 iPhone 的那块屏幕实时传过去，并显示窗口的预览。",
          status: permissions.screenRecording, request: permissions.requestScreenRecording, relaunch: permissions.relaunch
        )
      }
      .background(.background.secondary, in: .rect(cornerRadius: 12))
      Text("没有弹出系统提示时，再点一次「授权」会打开「系统设置 → 隐私与安全性」，在列表中打开 Pinnace Host 即可。这里会自动更新。")
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private var footer: some View {
    HStack {
      HStack(spacing: 6) {
        ForEach(Step.allCases, id: \.self) { item in
          Circle()
            .fill(item == step ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary))
            .frame(width: 7, height: 7)
        }
      }
      Spacer()
      if let previous {
        Button("上一步") { withAnimation { step = previous } }
          .controlSize(.large)
      }
      if let next {
        Button(step == .permissions && !permissions.allGranted ? "稍后再说" : "继续") { withAnimation { step = next } }
          .controlSize(.large)
          .buttonStyle(.borderedProminent)
          .tint(step == .permissions && !permissions.allGranted ? .secondary : .accentColor)
          .keyboardShortcut(.defaultAction)
      } else {
        Button("完成") {
          finished = true
          step = .welcome
          dismissWindow(id: Self.windowID)
        }
        .controlSize(.large)
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.defaultAction)
      }
    }
    .padding(.horizontal, 24)
    .padding(.vertical, 18)
  }

  private var previous: Step? {
    Step.allCases.firstIndex(of: step).flatMap { $0 > 0 ? Step.allCases[$0 - 1] : nil }
  }

  private var next: Step? {
    Step.allCases.firstIndex(of: step).flatMap { $0 + 1 < Step.allCases.count ? Step.allCases[$0 + 1] : nil }
  }
}

struct SetupHeader: View {
  let title: String
  let detail: String

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(title).font(.largeTitle.bold())
      Text(detail)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
  }
}

/// One permission with what it is for, and a button that asks for it, or that it is given.
struct PermissionRow: View {
  let symbol: String
  let title: String
  let detail: String
  let status: HostPermissions.Status
  let request: () -> Void
  let relaunch: () -> Void

  var body: some View {
    HStack(spacing: 14) {
      Image(systemName: symbol)
        .font(.title2)
        .foregroundStyle(.white)
        .frame(width: 36, height: 36)
        .background(.tint, in: .rect(cornerRadius: 8))
      VStack(alignment: .leading, spacing: 2) {
        Text(title).font(.headline)
        Text(status == .needsRelaunch ? "已在系统设置中允许，重新打开 Pinnace Host 后生效。" : detail)
          .font(.callout)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      Spacer(minLength: 12)
      switch status {
      case .granted:
        Label("已允许", systemImage: "checkmark.circle.fill")
          .foregroundStyle(.green)
          .fontWeight(.medium)
      case .needsRelaunch:
        Button("重新打开", action: relaunch)
          .buttonStyle(.borderedProminent)
      case .missing:
        Button("授权", action: request)
          .buttonStyle(.borderedProminent)
      }
    }
    .padding(14)
  }
}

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
    let addresses = DeviceTrust.networkAddresses
    VStack(spacing: 0) {
      row("状态") {
        if let failure = model.controlFailure {
          Label(failure, systemImage: "xmark.octagon.fill").foregroundStyle(.red)
        } else if model.controlPort != nil {
          Label("正在等待连接", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        } else {
          Label("正在启动…", systemImage: "hourglass").foregroundStyle(.secondary)
        }
      }
      Divider()
      row("电脑名称") { Text(DeviceTrust.computerName) }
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
      row("端口") { CopyableText(text: String(PinnaceRelay.defaultPort)) }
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

/// Text that is copied to the pasteboard with a click, and says so for a moment.
struct CopyableText: View {
  let text: String
  @State private var copied = false

  var body: some View {
    Button {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(text, forType: .string)
      copied = true
      Task {
        try? await Task.sleep(for: .seconds(1.2))
        copied = false
      }
    } label: {
      HStack(spacing: 6) {
        Text(text).monospaced()
        Image(systemName: copied ? "checkmark" : "doc.on.doc")
          .foregroundStyle(copied ? AnyShapeStyle(.green) : AnyShapeStyle(.tertiary))
          .contentTransition(.symbolEffect(.replace))
      }
    }
    .buttonStyle(.plain)
    .help("拷贝")
  }
}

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
