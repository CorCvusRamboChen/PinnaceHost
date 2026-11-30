import SwiftUI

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
