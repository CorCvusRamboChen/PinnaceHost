import PinnaceProtocol
import SwiftUI

/// What the menu bar panel shows in place of 连接新设备 while the pairing window is open: the code to type, which
/// changes every 30 seconds, and, once a code passed, that the phone is asked for the password.
struct PairingView: View {
  let trust: DeviceTrust
  let window: DeviceTrust.PairingWindow

  var body: some View {
    VStack(spacing: 10) {
      let device = window.typingDevice ?? "iPhone"
      if let checking = trust.awaitingPassword.last {
        ProgressView()
          .padding(.vertical, 8)
        Text("正在验证「\(checking.name)」的密码…")
          .font(.headline)
      } else if window.codePassed {
        Image(systemName: "lock.iphone")
          .font(.system(size: 40))
          .foregroundStyle(.tint)
          .padding(.vertical, 8)
        Text("在「\(device)」上输入这台 Mac 的登录密码")
          .font(.headline)
          .multilineTextAlignment(.center)
      } else {
        CodeView(codes: window.codes)
          .frame(width: 180, height: 180)
        Text("在「\(device)」上输入这组数字")
          .font(.headline)
        caption("每 30 秒换一组，输错会立即换一组，最多试 \(PinnacePairing.CodeSchedule.maxFailures) 次。之后在 iPhone 上输入这台 Mac 的登录密码。")
      }
      HStack {
        Text(timerInterval: Date.now...max(window.end, .now), countsDown: true)
          .monospacedDigit()
          .foregroundStyle(.secondary)
        Spacer()
        Button("停止") { trust.closePairingWindow() }
      }
    }
    .frame(maxWidth: .infinity)
  }

  private func caption(_ text: String) -> some View {
    Text(text)
      .font(.caption)
      .foregroundStyle(.secondary)
      .multilineTextAlignment(.center)
      .fixedSize(horizontal: false, vertical: true)
  }
}

/// The code to type, in two groups of three, with a ring that empties until it changes.
private struct CodeView: View {
  let codes: PinnacePairing.CodeSchedule

  var body: some View {
    TimelineView(.periodic(from: .now, by: 0.1)) { context in
      let current = codes.current(at: context.date)
      let left = max(0, current.until.timeIntervalSince(context.date))
      ZStack {
        Circle()
          .stroke(.quaternary, lineWidth: 6)
        Circle()
          .trim(from: 0, to: left / PinnacePairing.CodeSchedule.interval)
          .stroke(left < 5 ? AnyShapeStyle(.orange) : AnyShapeStyle(.tint), style: StrokeStyle(lineWidth: 6, lineCap: .round))
          .rotationEffect(.degrees(-90))
          .animation(.linear(duration: 0.1), value: left)
        VStack(spacing: 6) {
          Text(PinnacePairing.formatted(current.code))
            .font(.system(size: 32, weight: .semibold, design: .monospaced))
            .contentTransition(.numericText())
            .animation(.snappy, value: current.code)
          Text("\(Int(left.rounded(.up))) 秒")
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(.secondary)
        }
      }
      .padding(8)
    }
  }
}
