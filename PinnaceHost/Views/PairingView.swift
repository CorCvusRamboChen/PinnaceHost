import PinnaceProtocol
import SwiftUI

/// A small card in place of 添加新设备 while the pairing window is open: the code to type, which changes every 30
/// seconds, and, once a code passed, that the phone is asked for the password.
struct PairingView: View {
  let trust: DeviceTrust
  let window: DeviceTrust.PairingWindow

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text("添加新设备").font(.headline)
        Spacer()
        Text(timerInterval: Date.now...max(window.end, .now), countsDown: true)
          .monospacedDigit()
          .foregroundStyle(.secondary)
        Button("停止", systemImage: "xmark.circle.fill") { trust.closePairingWindow() }
          .labelStyle(.iconOnly)
          .buttonStyle(.borderless)
          .foregroundStyle(.secondary)
          .help("停止添加")
      }
      let device = window.typingDevice.map { "「\($0)」" } ?? "客户端"
      if let checking = trust.awaitingPassword.last {
        HStack(spacing: 8) {
          ProgressView().controlSize(.small)
          Text("正在验证「\(checking.name)」的密码…")
        }
        .frame(maxWidth: .infinity, minHeight: 64)
      } else if window.codePassed {
        Label("在\(device)上输入这台 Mac 的登录密码", systemImage: "lock.iphone")
          .frame(maxWidth: .infinity, minHeight: 64)
      } else {
        CodeView(codes: window.codes)
        Text("在\(device)上轻点「添加设备」，选择这台 Mac，输入以上数字。数字每 30 秒更换一次。")
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding(12)
    .background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 12))
  }
}

/// The code to type, a digit to a tile in two groups of three, over a bar that empties until it changes.
private struct CodeView: View {
  let codes: Pairing.CodeSchedule

  var body: some View {
    TimelineView(.periodic(from: .now, by: 0.1)) { context in
      let current = codes.current(at: context.date)
      let left = max(0, current.until.timeIntervalSince(context.date))
      VStack(spacing: 10) {
        HStack(spacing: 6) {
          ForEach(Array(current.code.enumerated()), id: \.offset) { index, digit in
            Text(String(digit))
              .font(.system(size: 26, weight: .semibold, design: .rounded))
              .monospacedDigit()
              .contentTransition(.numericText())
              .frame(width: 36, height: 44)
              .background(.background, in: .rect(cornerRadius: 8))
              .padding(.leading, index == 3 ? 10 : 0)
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
