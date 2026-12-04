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
        permissionRow(
          symbol: "cylinder.split.1x2",
          title: "D1 数据库读写",
          detail: "创建独立的数据库，用于在设备间交换通信地址以建立连接。"
        )
        permissionRow(
          symbol: "arrow.triangle.branch",
          title: "Realtime",
          detail: "生成 TURN 服务密钥，在 P2P 失败时用于端到端加密中转。"
        )
        permissionRow(
          symbol: "chart.bar",
          title: "账号信息及账单",
          detail: "识别所属账号并获取当前 D1 读写与 TURN 用量。"
        )
        permissionRow(
          symbol: "arrow.clockwise.circle",
          title: "保持登录状态",
          detail: "自动续期访问凭证，避免每小时重新授权。"
        )
      }

      Divider()

      HStack(alignment: .top, spacing: 7) {
        Image(systemName: "checkmark.shield")
          .font(.system(size: 11.5, weight: .medium))
          .foregroundStyle(.green)
          .frame(width: 14, alignment: .center)
          .padding(.top, 1)
        Text("Cloudflare 提供了充足的免费额度：D1 数据库每天享 500 万次读 / 10 万次写免费额度；TURN 中转服务每月前 1000 GB 流量免费，超额按 $0.05/GB 计费。您无需绑卡即可使用。")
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

  private func permissionRow(symbol: String, title: String, detail: String) -> some View {
    HStack(alignment: .top, spacing: 7) {
      Image(systemName: symbol)
        .font(.system(size: 11.5, weight: .medium))
        .foregroundStyle(.secondary)
        .frame(width: 14, alignment: .center)
        .padding(.top, 1.5)
      VStack(alignment: .leading, spacing: 1.5) {
        Text(title)
          .font(.system(size: 11.5, weight: .medium))
          .foregroundStyle(.primary)
        Text(detail)
          .font(.system(size: 10.5))
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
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
      let allowance = remote.paysForWorkers ? CloudflareUsage.Allowance.workersPaid : .free
      let d1Resets = nextUTCStart(of: allowance.daily ? .day : .month)
      VStack(alignment: .leading, spacing: 6) {
        meter(
          "D1 读取", allowance.daily ? usage.rowsReadToday : usage.rowsReadThisMonth,
          of: allowance.rowsRead, rows: true, resets: d1Resets
        )
        meter(
          "D1 写入", allowance.daily ? usage.rowsWrittenToday : usage.rowsWrittenThisMonth,
          of: allowance.rowsWritten, rows: true, resets: d1Resets
        )
        meter(
          "TURN 流量", usage.turnEgressThisMonth,
          of: CloudflareUsage.turnFreeBytes, rows: false, resets: nextUTCStart(of: .month)
        )
      }
      .font(.caption)
    }
  }

  private func meter(_ title: String, _ used: Int, of limit: Int, rows: Bool, resets: Date) -> some View {
    let format = { (value: Int) in
      rows ? value.formatted(.number.notation(.compactName)) : Int64(value).formatted(.byteCount(style: .decimal))
    }
    let fraction = min(Double(used) / Double(limit), 1)
    let percent = used > 0 && fraction < 0.01 ? "<1%" : fraction.formatted(.percent.precision(.fractionLength(0)))
    return VStack(alignment: .leading, spacing: 3) {
      HStack {
        Text(title).foregroundStyle(.secondary)
        Spacer()
        Text("已使用 \(percent) · \(resets.timeIntervalSinceNow < 86_400 ? resets.formatted(date: .omitted, time: .shortened) : resets.formatted(.dateTime.month().day()))重置")
          .monospacedDigit()
          .foregroundStyle(.tertiary)
      }
      ProgressView(value: fraction)
        .controlSize(.mini)
        .tint(fraction >= 0.8 ? .orange : .accentColor)
    }
    .help("\(format(used)) / \(format(limit))")
  }

  private func nextUTCStart(of component: Calendar.Component) -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    return calendar.dateInterval(of: component, for: .now)!.end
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
