import Foundation

/// What the account used of what its plan includes, from Cloudflare's GraphQL Analytics API, which the
/// `account-analytics.read` scope opens. Cloudflare tells neither what is left of an allowance nor, to an OAuth client,
/// which plan the account is on, so the person says whether they pay for Workers and what is left is that plan's
/// allowance less this. Counts run a few minutes behind.
public struct CloudflareUsage: Sendable {
  /// D1 rows across the account's databases, today and this month. Both start over at midnight UTC, the free plan's
  /// day; a paid plan's month is taken as the calendar month, near enough to its billing period.
  public let rowsReadToday: Int
  public let rowsWrittenToday: Int
  public let rowsReadThisMonth: Int
  public let rowsWrittenThisMonth: Int
  /// TURN bytes Cloudflare sent this month: Realtime bills egress only.
  public let turnEgressThisMonth: Int

  /// What a Workers plan includes of D1: a day's rows on the free plan, a month's on the paid one.
  public struct Allowance: Sendable {
    public let rowsRead: Int
    public let rowsWritten: Int
    public let daily: Bool

    public static let free = Allowance(rowsRead: 5_000_000, rowsWritten: 100_000, daily: true)
    public static let workersPaid = Allowance(rowsRead: 25_000_000_000, rowsWritten: 50_000_000, daily: false)
  }

  /// TURN egress free each month, on every plan.
  public static let turnFreeBytes = 1_000_000_000_000

  public struct Meter: Sendable {
    public let title: LocalizedStringResource
    public let used: Int
    public let limit: Int
    public let isRows: Bool
    public let resets: Date

    public var fraction: Double { min(Double(used) / Double(limit), 1) }

    /// How much is used and when it starts over: "12% used · resets Dec 6", or the time when that is within a day.
    public var summaryText: LocalizedStringResource {
      let percentStyle: FloatingPointFormatStyle<Double>.Percent = .percent.precision(.fractionLength(0))
      let percent = used > 0 && fraction < 0.01 ? "<\(0.01.formatted(percentStyle))" : fraction.formatted(percentStyle)
      let reset = resets.timeIntervalSinceNow < 86_400
        ? resets.formatted(date: .omitted, time: .shortened)
        : resets.formatted(.dateTime.month().day())
      return .Cloudflare.usageSummary(percent: percent, reset: reset)
    }

    public var detailTooltip: String {
      let format = { (value: Int) in
        isRows ? value.formatted(.number.notation(.compactName)) : Int64(value).formatted(.byteCount(style: .decimal))
      }
      return "\(format(used)) / \(format(limit))"
    }
  }

  public func meters(paysForWorkers: Bool, now: Date = .now) -> [Meter] {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    let allowance = paysForWorkers ? Allowance.workersPaid : .free
    let d1Resets = calendar.dateInterval(of: allowance.daily ? .day : .month, for: now)!.end
    let monthResets = calendar.dateInterval(of: .month, for: now)!.end
    return [
      Meter(
        title: .Cloudflare.usageD1Reads,
        used: allowance.daily ? rowsReadToday : rowsReadThisMonth,
        limit: allowance.rowsRead,
        isRows: true,
        resets: d1Resets
      ),
      Meter(
        title: .Cloudflare.usageD1Writes,
        used: allowance.daily ? rowsWrittenToday : rowsWrittenThisMonth,
        limit: allowance.rowsWritten,
        isRows: true,
        resets: d1Resets
      ),
      Meter(
        title: .Cloudflare.usageTurnTraffic,
        used: turnEgressThisMonth,
        limit: Self.turnFreeBytes,
        isRows: false,
        resets: monthResets
      ),
    ]
  }

  public static func fetch(in account: CloudflareAPI.Account, api: CloudflareAPI, now: Date = .now) async throws
    -> CloudflareUsage
  {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    let day = Date.ISO8601FormatStyle().year().month().day()
    let reply: Reply = try await api.graphQL(query, variables: [
      "account": account.id,
      "today": now.formatted(day),
      "monthStart": calendar.dateInterval(of: .month, for: now)!.start.formatted(day),
    ])
    guard let groups = reply.viewer.accounts.first else { throw CloudflareError.noAccount }
    return CloudflareUsage(
      rowsReadToday: groups.today.reduce(0) { $0 + $1.sum.rowsRead },
      rowsWrittenToday: groups.today.reduce(0) { $0 + $1.sum.rowsWritten },
      rowsReadThisMonth: groups.month.reduce(0) { $0 + $1.sum.rowsRead },
      rowsWrittenThisMonth: groups.month.reduce(0) { $0 + $1.sum.rowsWritten },
      turnEgressThisMonth: groups.turn.reduce(0) { $0 + $1.sum.egressBytes }
    )
  }

  static let query = """
    query ($account: string!, $today: Date!, $monthStart: Date!) {
      viewer {
        accounts(filter: { accountTag: $account }) {
          today: d1AnalyticsAdaptiveGroups(limit: 1, filter: { date_geq: $today, date_leq: $today }) {
            sum { rowsRead rowsWritten }
          }
          month: d1AnalyticsAdaptiveGroups(limit: 1, filter: { date_geq: $monthStart, date_leq: $today }) {
            sum { rowsRead rowsWritten }
          }
          turn: callsTurnUsageAdaptiveGroups(limit: 1, filter: { date_geq: $monthStart, date_leq: $today }) {
            sum { egressBytes }
          }
        }
      }
    }
    """

  struct Reply: Decodable {
    let viewer: Viewer

    struct Viewer: Decodable {
      let accounts: [Groups]
    }

    /// Each list is empty when nothing was used, and has one group otherwise, as none is broken down.
    struct Groups: Decodable {
      let today: [Rows]
      let month: [Rows]
      let turn: [Turn]
    }

    struct Rows: Decodable {
      let sum: Sum

      struct Sum: Decodable {
        let rowsRead: Int
        let rowsWritten: Int
      }
    }

    struct Turn: Decodable {
      let sum: Sum

      struct Sum: Decodable {
        let egressBytes: Int
      }
    }
  }
}
