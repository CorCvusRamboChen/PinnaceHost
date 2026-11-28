import AppKit
import PinnaceProtocol
import SwiftUI

/// The window the Mac shows while its pairing window is open: a fleet of boats for the phone to scan, or, once a phone
/// asks for one, the code to type, which changes every 30 seconds. It comes and goes with the pairing window.
enum PairingPanel {
  private static var panel: NSPanel?

  static func show(trust: DeviceTrust) {
    if let panel {
      panel.makeKeyAndOrderFront(nil)
      return
    }
    let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
    panel.titleVisibility = .hidden
    panel.titlebarAppearsTransparent = true
    panel.isReleasedWhenClosed = false
    panel.isMovableByWindowBackground = true
    // Above other apps' windows, since the host has none of its own to come up with.
    panel.level = .floating
    panel.contentViewController = NSHostingController(rootView: PairingView(trust: trust))
    panel.center()
    NSApp.activate()
    panel.makeKeyAndOrderFront(nil)
    self.panel = panel
  }

  static func close() {
    panel?.close()
    panel = nil
  }
}

private struct PairingView: View {
  let trust: DeviceTrust

  var body: some View {
    VStack(spacing: 14) {
      if let window = trust.pairingWindow {
        if let checking = trust.awaitingPassword.last {
          ProgressView()
            .controlSize(.large)
            .frame(width: 260, height: 260)
          Text("正在验证「\(checking.name)」…")
            .font(.headline)
        } else if let device = window.typingDevice {
          CodeView(codes: window.codes)
            .frame(width: 260, height: 260)
          Text("在「\(device)」上输入这组数字")
            .font(.headline)
          Text("每 30 秒换一组。输错会立即换一组，同一窗口内最多试 \(PinnacePairing.CodeSchedule.maxFailures) 次。")
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        } else {
          FleetView(invitation: window.invitation)
          Text("用 iPhone 上的 Pinnace 扫描船队")
            .font(.headline)
          Text("在 Pinnace 里连接这台 Mac，把手机对准上面的船队，一两秒就能读出。之后还要输入这台 Mac 的登录密码。不能扫描时，在 iPhone 上点「无法扫描」，这里会改为显示一组数字。")
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        }
        HStack {
          Text(timerInterval: Date.now...max(window.end, .now), countsDown: true)
            .monospacedDigit()
            .foregroundStyle(.secondary)
          Spacer()
          Button("停止") { trust.closePairingWindow() }
            .keyboardShortcut(.cancelAction)
        }
        .padding(.top, 4)
      }
    }
    .padding(24)
    .frame(width: 340)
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
            .font(.system(size: 40, weight: .semibold, design: .monospaced))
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

/// The fleet of boats that carries the invitation (see `PinnaceFleet`), sailing to the right, round and round. Only the
/// sail colours carry anything, so the motion is for show: with Reduce Motion the fleet stands still, and reads the
/// same.
private struct FleetView: View {
  let invitation: PinnacePairing.Invitation
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let symbols = invitation.symbols
    TimelineView(.animation(minimumInterval: nil, paused: reduceMotion)) { timeline in
      let sailed = reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate * PinnaceFleet.speed
      Canvas { context, size in
        draw(symbols: symbols, sailed: sailed, in: &context, size: size)
      }
    }
    .frame(width: PinnaceFleet.width, height: PinnaceFleet.height)
    .accessibilityLabel("配对用的船队")
  }

  private func draw(symbols: [UInt8], sailed: Double, in context: inout GraphicsContext, size: CGSize) {
    let sea = Path(
      roundedRect: CGRect(x: 0, y: 0, width: PinnaceFleet.width, height: PinnaceFleet.height),
      cornerRadius: PinnaceFleet.cornerRadius
    )
    context.fill(sea, with: .color(color(PinnaceFleet.sea)))
    context.clip(to: sea)
    drawWaves(sailed: sailed, in: &context)
    for boat in PinnaceFleet.boats(carrying: symbols, sailed: sailed) {
      // A boat near an edge shows at both, cut where the sea ends, as it comes round.
      for x in [boat.x - PinnaceFleet.width, boat.x, boat.x + PinnaceFleet.width]
      where x > -20 && x < PinnaceFleet.width + 20 {
        let origin = CGPoint(x: x, y: boat.waterline)
        context.fill(shape(PinnaceFleet.hull, at: origin), with: .color(color(PinnaceFleet.hullColor)))
        context.fill(shape(PinnaceFleet.mast, at: origin), with: .color(color(PinnaceFleet.mastColor)))
        context.fill(shape(PinnaceFleet.mainSail, at: origin), with: .color(color(boat.mainSail)))
        context.fill(shape(PinnaceFleet.jib, at: origin), with: .color(color(boat.jib)))
      }
    }
  }

  /// Faint ripples between the lanes, drifting slower than the boats; too dark to be mistaken for a sail.
  private func drawWaves(sailed: Double, in context: inout GraphicsContext) {
    var waves = Path()
    for lane in 0..<PinnaceFleet.lanes {
      let y = PinnaceFleet.firstWaterline + Double(lane) * PinnaceFleet.lanePitch + 9
      let drift = (sailed * 0.4).truncatingRemainder(dividingBy: 24)
      var x = -24 + drift + (lane.isMultiple(of: 2) ? 0 : 12)
      while x < PinnaceFleet.width {
        waves.move(to: CGPoint(x: x, y: y))
        waves.addQuadCurve(to: CGPoint(x: x + 8, y: y), control: CGPoint(x: x + 4, y: y - 2))
        x += 24
      }
    }
    context.stroke(waves, with: .color(.white.opacity(0.08)), style: StrokeStyle(lineWidth: 1, lineCap: .round))
  }

  private func shape(_ points: [PinnaceFleet.Point], at origin: CGPoint) -> Path {
    var path = Path()
    path.addLines(points.map { CGPoint(x: origin.x + $0.x, y: origin.y + $0.y) })
    path.closeSubpath()
    return path
  }

  private func color(_ rgb: PinnaceFleet.RGB) -> Color {
    Color(.sRGB, red: rgb.red, green: rgb.green, blue: rgb.blue)
  }
}
