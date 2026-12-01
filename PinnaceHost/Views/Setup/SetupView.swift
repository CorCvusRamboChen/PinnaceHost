import AppKit
import PinnaceProtocol
import SwiftUI

/// Walks someone at the Mac through what the host needs before a phone can use it: the permissions, how phones find
/// it, and adding the first phone. Shown by itself until finished once; the step reached is kept, so
/// a relaunch for the Screen Recording permission comes back to it.
struct SetupView: View {
  let model: HostModel
  let permissions: HostPermissions
  @AppStorage(Self.finishedKey) private var finished = false
  @AppStorage("setupStep") private var step = Step.welcome
  @Environment(\.dismissWindow) private var dismissWindow
  @State private var welcomeShown = false

  static let windowID = "setup"
  static let finishedKey = "setupFinished"
  /// Set when the app quits with this window open, for the next launch to bring it back in place.
  static let resumesKey = "setupResumes"

  static func isSetupWindow(_ window: NSWindow) -> Bool {
    window.identifier?.rawValue.hasPrefix(windowID) == true
  }

  enum Step: String, CaseIterable {
    case welcome, permissions, network, clients
  }

  var body: some View {
    VStack(spacing: 0) {
      Group {
        switch step {
        case .welcome: welcome
        case .permissions: permissionList
        case .network: SetupNetworkStep(model: model)
        case .clients: SetupClientsStep(trust: model.trust, remote: model.remote, permissions: permissions)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
      .padding(.horizontal, 40)
      .padding(.top, 36)
      footer
    }
    .frame(width: 600, height: 620)
    .task { await permissions.watch() }
    // System Settings is where the permissions are given; the window comes back forward once each is.
    .onChange(of: permissions.accessibility) { if $1 == .granted { NSApp.activate() } }
    .onChange(of: permissions.screenRecording) { if $1 != .missing { NSApp.activate() } }
    // A Dock icon while the window shows, as Ice has, so it can be found again after a trip to System Settings.
    .onAppear {
      NSApp.setActivationPolicy(.regular)
      NSApp.activate()
      // Where it was last, and after a quit for a permission without the zoom in, so it reads as having stayed.
      if let window = NSApp.windows.first(where: Self.isSetupWindow) {
        window.setFrameAutosaveName("Setup")
        if UserDefaults.standard.bool(forKey: Self.resumesKey) { window.animationBehavior = .none }
      }
      UserDefaults.standard.set(false, forKey: Self.resumesKey)
    }
    .onDisappear { NSApp.setActivationPolicy(.accessory) }
  }

  private var welcome: some View {
    VStack(spacing: 14) {
      Image(nsImage: NSApp.applicationIconImage)
        .resizable()
        .frame(width: 128, height: 128)
      Group {
        Text("欢迎使用 Pinnace")
          .font(.largeTitle.bold())
        Text("专为掌上触控重塑的远程桌面")
          .font(.title3)
          .foregroundStyle(.secondary)
        VStack(alignment: .leading, spacing: 16) {
          feature("hand.tap", "专为移动设备设计", "Pinnace 经过精心打磨，为你带来优雅高效的远程桌面体验。")
          feature("point.3.connected.trianglepath.dotted", "稳健的连接体验", "定制的协议与高效的组网方案，让你无论身处何地都能轻松连接。")
          feature("lock.shield", "全面的隐私保护", "Pinnace 服务端完全开源，远程数据全程加密，也绝不与他人分享。")
        }
        .padding(.top, 18)
      }
      .opacity(welcomeShown ? 1 : 0)
      .offset(y: welcomeShown ? 0 : 12)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    .background {
      SailingBoats()
        .padding(.horizontal, -40)
        .padding(.top, -36)
    }
    .onAppear { withAnimation(.smooth(duration: 0.7).delay(0.15)) { welcomeShown = true } }
  }

  private func feature(_ symbol: String, _ title: String, _ detail: String) -> some View {
    HStack(alignment: .top, spacing: 14) {
      Image(systemName: symbol)
        .font(.title2)
        .foregroundStyle(.tint)
        .frame(width: 32)
      VStack(alignment: .leading, spacing: 2) {
        Text(title).font(.headline)
        Text(detail)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private var permissionList: some View {
    VStack(alignment: .leading, spacing: 18) {
      SetupHeader(title: "授予权限", detail: "Pinnace 需要以下权限才能正常运行。")
      VStack(spacing: 0) {
        PermissionRow(
          symbol: "accessibility", title: "辅助功能",
          detail: "用于在这台设备上点击、滚动与打字。",
          status: permissions.accessibility, request: permissions.requestAccessibility, relaunch: permissions.relaunch
        )
        Divider().padding(.leading, 64)
        PermissionRow(
          symbol: "rectangle.dashed.badge.record", title: "屏幕录制",
          detail: "用于向你实时展示这台设备的屏幕。",
          status: permissions.screenRecording, request: permissions.requestScreenRecording, relaunch: permissions.relaunch
        )
        Divider().padding(.leading, 64)
        PermissionRow(
          symbol: "waveform", title: "录制音频",
          detail: "用于将这台设备的声音传到客户端上。",
          status: permissions.audioCapture, request: permissions.requestAudioCapture, relaunch: permissions.relaunch
        )
      }
      .background(.background.secondary, in: .rect(cornerRadius: 12))
      Text("若未弹出授权窗口，请打开「系统设置」›「隐私与安全性」，在以上各项中手动添加 Pinnace Host。")
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      SetupSection(
        title: "可选",
        footer: "安装后，Mac 上的应用可以把 iPhone 当作「Pinnace 摄像头」使用；只有它们在使用时，iPhone 才会开启摄像头。"
      ) {
        CameraExtensionRow(camera: model.camera)
      }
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

/// A titled group of rows on a rounded card, with an optional note under it.
struct SetupSection<Content: View>: View {
  let title: String
  var footer: String?
  @ViewBuilder let content: Content

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(title).font(.headline)
      VStack(alignment: .leading, spacing: 0) { content }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: .rect(cornerRadius: 12))
      if let footer {
        Text(footer)
          .font(.callout)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }
}

/// One line of a `SetupSection`.
struct SetupRow<Content: View>: View {
  @ViewBuilder let content: Content

  var body: some View {
    HStack { content }
      .padding(.horizontal, 14)
      .frame(minHeight: 36)
  }
}
