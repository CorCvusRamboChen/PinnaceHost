import SwiftUI

/// The optional camera extension: installed on asking here, then allowed once in System Settings.
struct CameraExtensionRow: View {
  let camera: CameraExtension

  var body: some View {
    HStack(spacing: 14) {
      Image(systemName: "video")
        .font(.title2)
        .foregroundStyle(.white)
        .frame(width: 36, height: 36)
        .background(.tint, in: .rect(cornerRadius: 8))
      VStack(alignment: .leading, spacing: 2) {
        Text("摄像头").font(.headline)
        Text(detail)
          .font(.callout)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      Spacer(minLength: 12)
      control
    }
    .padding(14)
  }

  private var detail: String {
    switch camera.status {
    case .unknown, .installing: "正在检查安装状态。"
    case .notInstalled: "需要安装一个系统扩展，并在系统设置中允许一次。"
    case .awaitingApproval: "请在「系统设置」›「通用」›「登录项与扩展」中允许「Pinnace 摄像头」。"
    case .installed: "Mac 上的应用可以使用 iPhone 的摄像头。"
    case .failed: "没有装上，可以再试一次。"
    }
  }

  @ViewBuilder private var control: some View {
    switch camera.status {
    case .unknown, .installing:
      ProgressView().controlSize(.small)
    case .notInstalled, .failed:
      Button(camera.status == .failed ? "重试" : "安装", action: camera.install)
        .buttonStyle(.borderedProminent)
    case .awaitingApproval:
      Button("打开系统设置", action: camera.openSettings)
        .buttonStyle(.borderedProminent)
    case .installed:
      Label("已安装", systemImage: "checkmark.circle.fill")
        .foregroundStyle(.green)
        .fontWeight(.medium)
    }
  }
}
