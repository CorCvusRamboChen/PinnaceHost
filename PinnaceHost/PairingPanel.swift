import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import PinnaceProtocol
import SwiftUI

/// The window the Mac shows while its pairing window is open: a QR code for the phone to scan, or, once a phone asks
/// for one, the code to type, which changes every 30 seconds. It comes and goes with the pairing window.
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
          AnimatedQRCode(text: window.invitation.text)
            .frame(width: 260, height: 260)
          Text("用 iPhone 上的 Pinnace 扫描")
            .font(.headline)
          Text("在 Pinnace 里连接这台 Mac，按提示扫描上面的码。扫描后还要输入这台 Mac 的登录密码。不能扫描时，在 iPhone 上点「无法扫描」，这里会改为显示一组数字。")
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

/// A QR code drawn as dots that ripple outward from the middle, with sparks circling it, in the spirit of the
/// pattern an Apple Watch shows when it pairs, which is Apple's own and not something to copy. The modules come from
/// Core Image's QR generator; only how they are drawn moves, and every dark module stays a dark dot at least three
/// quarters of a module wide on white, so cameras read it as any QR code.
private struct AnimatedQRCode: View {
  let text: String
  @State private var matrix: QRMatrix?

  var body: some View {
    TimelineView(.animation) { timeline in
      let time = timeline.date.timeIntervalSinceReferenceDate
      Canvas { context, size in
        drawSparks(in: &context, size: size, time: time)
        guard let matrix else { return }
        drawCode(matrix, in: &context, size: size, time: time)
      }
    }
    .task(id: text) { matrix = QRMatrix(text) }
  }

  private func drawSparks(in context: inout GraphicsContext, size: CGSize, time: Double) {
    let center = CGPoint(x: size.width / 2, y: size.height / 2)
    let base = min(size.width, size.height) / 2
    for index in 0..<48 {
      let seed = Double(index)
      let speed = 0.25 + (seed.truncatingRemainder(dividingBy: 7)) * 0.04
      let angle = seed * 0.7854 * 1.618 + time * speed * (index.isMultiple(of: 2) ? 1 : -1)
      let radius = base * (0.9 + 0.08 * sin(time * 1.3 + seed))
      let point = CGPoint(x: center.x + cos(angle) * radius, y: center.y + sin(angle) * radius)
      let dot = 1.2 + 1.4 * (0.5 + 0.5 * sin(time * 2 + seed * 1.7))
      let hue = (seed / 48 + time * 0.03).truncatingRemainder(dividingBy: 1)
      context.fill(
        Path(ellipseIn: CGRect(x: point.x - dot, y: point.y - dot, width: dot * 2, height: dot * 2)),
        with: .color(Color(hue: hue, saturation: 0.6, brightness: 1).opacity(0.75))
      )
    }
  }

  private func drawCode(_ matrix: QRMatrix, in context: inout GraphicsContext, size: CGSize, time: Double) {
    let side = min(size.width, size.height) * 0.78
    let origin = CGPoint(x: (size.width - side) / 2, y: (size.height - side) / 2)
    // Two modules of white around the code, which is quiet zone enough for a phone held up to a screen.
    let quiet = 2.0
    let module = side / (Double(matrix.size) + quiet * 2)
    context.fill(
      Path(roundedRect: CGRect(origin: origin, size: CGSize(width: side, height: side)), cornerRadius: module * 2.5),
      with: .color(.white)
    )
    let middle = Double(matrix.size - 1) / 2
    for y in 0..<matrix.size {
      for x in 0..<matrix.size where matrix[x, y] && !matrix.isFinder(x, y) {
        let distance = hypot(Double(x) - middle, Double(y) - middle) / middle
        let wave = sin(time * 2.6 - distance * 7)
        let radius = module * (0.43 + 0.05 * wave)
        let center = CGPoint(
          x: origin.x + (Double(x) + quiet + 0.5) * module, y: origin.y + (Double(y) + quiet + 0.5) * module
        )
        let hue = (0.62 + 0.12 * distance + 0.05 * sin(time * 0.8)).truncatingRemainder(dividingBy: 1)
        context.fill(
          Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)),
          with: .color(Color(hue: hue, saturation: 0.75, brightness: 0.38 + 0.06 * wave))
        )
      }
    }
    // The three finder patterns stay square, as rounded rings around a block, since a scanner finds the code by them.
    for (fx, fy) in [(0, 0), (matrix.size - 7, 0), (0, matrix.size - 7)] {
      let outer = CGRect(
        x: origin.x + (Double(fx) + quiet) * module, y: origin.y + (Double(fy) + quiet) * module,
        width: module * 7, height: module * 7
      )
      let color = Color(hue: 0.62, saturation: 0.8, brightness: 0.32)
      context.stroke(
        Path(roundedRect: outer.insetBy(dx: module / 2, dy: module / 2), cornerRadius: module * 1.6),
        with: .color(color), lineWidth: module
      )
      context.fill(
        Path(roundedRect: outer.insetBy(dx: module * 2, dy: module * 2), cornerRadius: module),
        with: .color(color)
      )
    }
  }
}

/// The modules of a QR code, from Core Image's generator, true for dark.
private struct QRMatrix {
  let size: Int
  private let modules: [Bool]

  init?(_ text: String) {
    let filter = CIFilter.qrCodeGenerator()
    filter.message = Data(text.utf8)
    filter.correctionLevel = "M"
    guard let output = filter.outputImage,
          let image = CIContext().createCGImage(output, from: output.extent)
    else { return nil }
    // One pixel per module, read back as grey.
    let width = image.width
    let height = image.height
    var pixels = [UInt8](repeating: 255, count: width * height)
    let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
      guard let context = CGContext(
        data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
      ) else { return false }
      context.interpolationQuality = .none
      context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
      return true
    }
    guard drawn else { return nil }
    // The generator leaves a margin of its own; the code is the square the dark modules span.
    let dark = pixels.indices.filter { pixels[$0] < 128 }
    guard !dark.isEmpty else { return nil }
    let xs = dark.map { $0 % width }
    let ys = dark.map { $0 / width }
    let minX = xs.min()!, maxX = xs.max()!, minY = ys.min()!, maxY = ys.max()!
    let size = max(maxX - minX, maxY - minY) + 1
    guard size >= 21 else { return nil }
    self.size = size
    modules = (0..<size * size).map { index in
      let x = minX + index % size
      let y = minY + index / size
      return x < width && y < height && pixels[y * width + x] < 128
    }
  }

  subscript(x: Int, y: Int) -> Bool { modules[y * size + x] }

  func isFinder(_ x: Int, _ y: Int) -> Bool {
    (x < 7 && y < 7) || (x >= size - 7 && y < 7) || (x < 7 && y >= size - 7)
  }
}
