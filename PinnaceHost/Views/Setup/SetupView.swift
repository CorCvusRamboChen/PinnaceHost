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
      Text("没有弹出系统提示时，再点一次「授权」会打开「系统设置」里对应的一页，把旁边浮窗里的 Pinnace Host 拖进列表并打开即可。这里会自动更新。")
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
