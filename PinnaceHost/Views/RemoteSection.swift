import PinnaceCloudflare
import SwiftUI

/// Connecting from afar through the person's Cloudflare account, in the panel and in setup. What turning it on makes in the account
/// is shown before the sign-in, for the person to agree to.
struct RemoteSection: View {
  @Bindable var remote: RemoteAccess

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      switch remote.phase {
      case .off:
        HStack {
          Text("不在同一网络时，通过你的 Cloudflare 账号连接").font(.callout)
          Spacer()
          Button("开启…") { remote.confirm() }
        }
      case .confirming:
        disclosure
      case .signingIn:
        progress("在浏览器中允许 Pinnace 访问你的 Cloudflare 账号…", cancellable: true)
      case .settingUp:
        progress("正在你的账号中创建资源…", cancellable: false)
      case .on(let account):
        Label(account.account.name, systemImage: "person.crop.circle")
          .lineLimit(1)
          // On the row, not on `usage`: SwiftUI never runs a task on the EmptyView it is before the first read.
          .task { remote.refreshUsage() }
        usage
          .padding(.vertical, 4)
        Toggle("已开通 Workers 付费版", isOn: $remote.paysForWorkers)
          .toggleStyle(.checkbox)
          .help("Cloudflare 不向第三方应用透露账号的套餐，所以按你开通的套餐计算额度")
        Menu {
          Button("关闭，保留数据库") { remote.turnOff(deletingDatabase: false) }
          Button("关闭并删除数据库「\(Mailbox.databaseName)」", role: .destructive) {
            remote.turnOff(deletingDatabase: true)
          }
        } label: {
          Text("关闭远程连接…").foregroundStyle(.red)
        }
        // A plain button keeps the label's colour and the column's left edge, which a borderless menu loses.
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
      case .turningOff:
        progress("正在删除资源并退出登录…", cancellable: false)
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
      Text("将在浏览器中登录 Cloudflare，授权 Pinnace 读取账号信息和用量统计、读写 D1 和 Realtime，并在你的账号中创建：")
      resource(
        "D1 数据库「\(Mailbox.databaseName)」",
        "列出开启了远程连接的 Mac，供登录同一账号的手机发现；也是设备之间交换连接地址的信箱，每次连接写入约 2 行，读完即删。这台 Mac 开着时每 2 秒查看一次，有设备连接时每 30 秒，"
          + "约占 Cloudflare API 每 5 分钟 1200 次限额中的 150 次。在 D1 免费额度内（每天 500 万行读取、10 万行写入）。"
      )
      resource(
        "Realtime TURN 密钥（每台 Mac 一个）",
        "只在直连和打洞都失败时中转画面。每月前 1000 GB 流量免费，超出后每 GB 0.05 美元。"
      )
      Text("关闭远程连接时会删除这台 Mac 的 TURN 密钥，也可以一并删除数据库。")
        .foregroundStyle(.secondary)
      HStack {
        Button("取消") { remote.cancel() }
        Spacer()
        Button("登录 Cloudflare 并创建") { remote.turnOn() }
          .keyboardShortcut(.defaultAction)
      }
    }
    .font(.caption)
    .fixedSize(horizontal: false, vertical: true)
  }

  /// What the account used of its plan's allowance, each as a quota that starts over: D1 rows for the free plan's day
  /// or the paid plan's month, and TURN egress for the month, which is free up to 1000 GB on either.
  @ViewBuilder private var usage: some View {
    switch remote.usage {
    case nil:
      Text("正在读取用量…").font(.caption).foregroundStyle(.secondary)
    case .failure(let error):
      Text("读取用量失败：\(error.localizedDescription)")
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    case .success(let usage):
      let allowance = remote.paysForWorkers ? CloudflareUsage.Allowance.workersPaid : .free
      let d1Resets = nextUTCStart(of: allowance.daily ? .day : .month)
      VStack(alignment: .leading, spacing: 8) {
        meter(
          "D1 读取", allowance.daily ? usage.rowsReadToday : usage.rowsReadThisMonth, of: allowance.rowsRead, rows: true,
          resets: d1Resets
        )
        meter(
          "D1 写入", allowance.daily ? usage.rowsWrittenToday : usage.rowsWrittenThisMonth, of: allowance.rowsWritten,
          rows: true, resets: d1Resets
        )
        meter(
          "TURN 流量", usage.turnEgressThisMonth, of: CloudflareUsage.turnFreeBytes, rows: false,
          resets: nextUTCStart(of: .month)
        )
      }
      .font(.caption)
    }
  }

  /// A quota: how much of `limit` is used, turning orange past 80% as a free plan's D1 stops answering at its limit,
  /// and when it starts over.
  private func meter(_ title: String, _ used: Int, of limit: Int, rows: Bool, resets: Date) -> some View {
    let format = { (value: Int) in
      rows ? value.formatted(.number.notation(.compactName)) : Int64(value).formatted(.byteCount(style: .decimal))
    }
    let fraction = min(Double(used) / Double(limit), 1)
    let percent = used > 0 && fraction < 0.01 ? "<1%" : fraction.formatted(.percent.precision(.fractionLength(0)))
    return VStack(alignment: .leading, spacing: 4) {
      HStack {
        Text(title).fontWeight(.medium)
        Spacer()
        Text(
          "已用 \(percent) · \(resets.timeIntervalSinceNow < 86_400 ? resets.formatted(date: .omitted, time: .shortened) : resets.formatted(.dateTime.month().day())) 重置"
        )
        .monospacedDigit()
        .foregroundStyle(.secondary)
      }
      ProgressView(value: fraction)
        .controlSize(.small)
        .tint(fraction >= 0.8 ? .orange : .accentColor)
    }
    .help("\(format(used)) / \(format(limit))")
  }

  /// When the current UTC day or month ends: Cloudflare counts D1's and TURN's allowances by UTC.
  private func nextUTCStart(of component: Calendar.Component) -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    return calendar.dateInterval(of: component, for: .now)!.end
  }

  private func resource(_ name: String, _ detail: String) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(name).fontWeight(.medium)
      Text(detail).foregroundStyle(.secondary)
    }
  }

  private func progress(_ text: String, cancellable: Bool) -> some View {
    HStack {
      ProgressView().controlSize(.small)
      Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
      Spacer()
      if cancellable { Button("取消") { remote.cancel() } }
    }
  }
}
