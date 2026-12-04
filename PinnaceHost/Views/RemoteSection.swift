import PinnaceCloudflare
import SwiftUI

/// Cloudflare remote relay controls, OAuth permission breakdown, and quota meters shared by `HostPanel` and `SetupNetworkStep`.
struct RemoteSection: View {
  @Bindable var remote: RemoteAccess

  var body: some View {
    VStack(alignment: .leading, spacing: 7) {
      switch remote.phase {
      case .off:
        HStack {
          Spacer()
          Button("登录") {
            withAnimation(.snappy(duration: 0.2, extraBounce: 0)) {
              remote.confirm()
            }
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
        }
      case .confirming:
        disclosure
      case .signingIn:
        progress("等待浏览器授权…", cancellable: true)
      case .settingUp:
        progress("正在初始化资源…", cancellable: false)
      case .on(let account):
        usage
          .task { remote.refreshUsage() }
        HStack {
          Toggle("账户已开通 Workers 付费版", isOn: $remote.paysForWorkers)
            .toggleStyle(.checkbox)
            .controlSize(.small)
            .font(.caption)
          Spacer()
          Menu("关闭…") {
            Button("关闭") { remote.turnOff(deletingDatabase: false) }
            Button("关闭，并清空相关数据", role: .destructive) {
              remote.turnOff(deletingDatabase: true)
            }
          }
          .controlSize(.small)
          .fixedSize()
        }
        .help(account.account.name)
      case .turningOff:
        progress("正在关闭…", cancellable: false)
      }
      if let failure = remote.failure {
        Text(failure)
          .font(.caption)
          .foregroundStyle(.orange)
          .fixedSize(horizontal: false, vertical: true)
          .textSelection(.enabled)
      }
    }
  }

  private var disclosure: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Pinnace 将获取以下权限")
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(.secondary)

      VStack(alignment: .leading, spacing: 6) {
        ForEach(CloudflareOAuth.permissions, id: \.title) { item in
          HStack(alignment: .top, spacing: 7) {
            Image(systemName: item.symbol)
              .font(.system(size: 11.5, weight: .medium))
              .foregroundStyle(.secondary)
              .frame(width: 14, alignment: .center)
              .padding(.top, 1.5)
            VStack(alignment: .leading, spacing: 1.5) {
              Text(item.title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.primary)
              Text(item.detail)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
          }
        }
      }

      Divider()

      HStack(alignment: .top, spacing: 7) {
        Image(systemName: "checkmark.shield")
          .font(.system(size: 11.5, weight: .medium))
          .foregroundStyle(.green)
          .frame(width: 14, alignment: .center)
          .padding(.top, 1)
        Text(CloudflareOAuth.freeTierSummary)
          .font(.system(size: 10.5))
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }

      HStack {
        Button("取消") {
          withAnimation(.snappy(duration: 0.2, extraBounce: 0)) {
            remote.cancel()
          }
        }
        .controlSize(.small)
        Spacer()
        Button("继续登录") { remote.turnOn() }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
          .keyboardShortcut(.defaultAction)
      }
      .padding(.top, 1)
    }
    .font(.caption)
  }

  @ViewBuilder private var usage: some View {
    switch remote.usage {
    case nil:
      Text("正在读取用量…")
        .font(.caption)
        .foregroundStyle(.secondary)
    case .failure(let error):
      Text("读取用量失败：\(error.localizedDescription)")
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    case .success(let usage):
      VStack(alignment: .leading, spacing: 6) {
        ForEach(usage.meters(paysForWorkers: remote.paysForWorkers), id: \.title) { item in
          VStack(alignment: .leading, spacing: 3) {
            HStack {
              Text(item.title).foregroundStyle(.secondary)
              Spacer()
              Text(item.summaryText)
                .monospacedDigit()
                .foregroundStyle(.tertiary)
            }
            ProgressView(value: item.fraction)
              .controlSize(.mini)
              .tint(item.fraction >= 0.8 ? .orange : .accentColor)
          }
          .help(item.detailTooltip)
        }
      }
      .font(.caption)
    }
  }

  private func progress(_ text: String, cancellable: Bool) -> some View {
    HStack(spacing: 8) {
      ProgressView().controlSize(.small)
      Text(text)
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      Spacer()
      if cancellable {
        Button("取消") { remote.cancel() }
          .controlSize(.small)
      }
    }
  }
}
