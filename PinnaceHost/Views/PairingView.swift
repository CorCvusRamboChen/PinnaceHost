import PinnaceProtocol
import SwiftUI

/// Inline 6-digit pairing code box shown while the pairing window is open.
struct PairingView: View {
  let trust: DeviceTrust
  let window: DeviceTrust.PairingWindow
  var showsHeader = true

  var body: some View {
    VStack(spacing: 8) {
      if showsHeader {
        HStack {
          Text("添加新设备").font(.subheadline.weight(.semibold))
          Spacer()
          Text(timerInterval: Date.now...max(window.end, .now), countsDown: true)
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(.secondary)
          Button("取消", systemImage: "xmark.circle.fill") { trust.closePairingWindow() }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
        }
      }
      let device = window.typingClient.map { "「\($0.name)」" }
      if let checking = trust.awaitingPassword.last {
        HStack(spacing: 8) {
          ProgressView().controlSize(.small)
          Text("正在验证「\(checking.name)」…")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 52)
      } else if window.codePassed {
        Label(
          device.map { "在\($0)上输入本机登录密码" } ?? "在客户端输入本机登录密码",
          systemImage: "lock.iphone"
        )
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, minHeight: 52)
      } else {
        CodeView(codes: window.codes)
        Text(device.map { "\($0) 正在输入…" } ?? "在客户端输入配对码")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
  }
}

/// Six digits in two groups of three over a 30-second countdown bar.
private struct CodeView: View {
  let codes: Pairing.CodeSchedule

  var body: some View {
    TimelineView(.periodic(from: .now, by: 0.1)) { context in
      let current = codes.current(at: context.date)
      let left = max(0, current.until.timeIntervalSince(context.date))
      VStack(spacing: 7) {
        HStack(spacing: 5) {
          ForEach(Array(current.code.enumerated()), id: \.offset) { index, digit in
            Text(String(digit))
              .font(.system(size: 21, weight: .semibold, design: .monospaced))
              .monospacedDigit()
              .contentTransition(.numericText())
              .frame(width: 32, height: 38)
              .background(.background.opacity(0.85), in: .rect(cornerRadius: 7))
              .padding(.leading, index == 3 ? 8 : 0)
          }
        }
        .animation(.snappy, value: current.code)
        .frame(maxWidth: .infinity)
        ProgressView(value: left / Pairing.CodeSchedule.interval)
          .controlSize(.mini)
          .tint(left < 5 ? .orange : .accentColor)
          .animation(.linear(duration: 0.1), value: left)
      }
    }
  }
}
