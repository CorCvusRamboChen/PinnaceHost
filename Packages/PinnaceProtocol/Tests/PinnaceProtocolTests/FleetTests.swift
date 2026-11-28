import Foundation
@testable import PinnaceProtocol
import Testing

/// The same numbers every run.
private struct Dice {
  var state: UInt64

  mutating func next(_ bound: Int) -> Int {
    state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
    return Int((state >> 33) % UInt64(bound))
  }

  mutating func unit() -> Double { Double(next(1 << 20)) / Double(1 << 20) }
}

@Test func reedSolomonCorrectsErrorsAndErasuresTogether() {
  var dice = Dice(state: 7)
  for _ in 0..<300 {
    let data = (0..<PinnaceFleet.dataSymbols).map { _ in UInt8(dice.next(64)) }
    let codeword = ReedSolomon64.encode(data, parity: PinnaceFleet.paritySymbols)
    #expect(codeword.count == PinnaceFleet.symbolCount)
    #expect(ReedSolomon64.syndromes(codeword, parity: PinnaceFleet.paritySymbols).allSatisfy { $0 == 0 })
    let errors = dice.next(6)
    let erasures = dice.next(PinnaceFleet.paritySymbols - 2 * errors + 1)
    var received = codeword.map { Optional($0) }
    var positions = Array(codeword.indices)
    for count in 0..<(errors + erasures) {
      let position = positions.remove(at: dice.next(positions.count))
      received[position] = count < errors ? codeword[position] ^ UInt8(1 + dice.next(63)) : nil
    }
    #expect(ReedSolomon64.decode(received, parity: PinnaceFleet.paritySymbols) == codeword, "\(errors) errors, \(erasures) erasures")
  }
}

@Test func fleetKeepsItsOrderAndSpacing() {
  let symbols = (0..<PinnaceFleet.symbolCount).map { UInt8($0 * 2) }
  let boats = PinnaceFleet.boats(carrying: symbols, sailed: 1000)
  #expect(boats.count == PinnaceFleet.lanes * PinnaceFleet.boatsPerLane)
  #expect(boats.allSatisfy { (0..<PinnaceFleet.width).contains($0.x) })
  for lane in 0..<PinnaceFleet.lanes {
    let inLane = boats.filter { $0.lane == lane }
    #expect(inLane[0].mainSail == PinnaceFleet.markerSail && inLane[0].jib == PinnaceFleet.markerSail)
    let symbol = symbols[lane * PinnaceFleet.dataBoatsPerLane]
    #expect(inLane[1].mainSail == PinnaceFleet.palette[Int(symbol >> 3)])
    #expect(inLane[1].jib == PinnaceFleet.palette[Int(symbol & 7)])
    for index in 1..<inLane.count {
      var gap = (inLane[index].x - inLane[index - 1].x).truncatingRemainder(dividingBy: PinnaceFleet.width)
      if gap < 0 { gap += PinnaceFleet.width }
      #expect(abs(gap - PinnaceFleet.spacing) < 1e-9)
    }
  }
}

@Test func fleetReadsOffACameraFrame() throws {
  let invitation = PinnacePairing.Invitation.random(hostKey: String(repeating: "ab", count: 32))
  var dice = Dice(state: 11)
  var reader = PinnaceFleet.Reader()
  var read: (fingerprint: UInt32, secret: Data)?
  for frame in 0..<4 where read == nil {
    let camera = Camera(scale: 1.7, angle: 0.3, cast: (1.1, 0.95, 0.8))
    var pixels = camera.photograph(invitation.symbols, sailed: 40 + Double(frame) * 1.2, dice: &dice)
    read = pixels.withUnsafeMutableBytes { buffer in
      reader.read(
        bgra: UnsafeRawBufferPointer(buffer), width: camera.width, height: camera.height, bytesPerRow: camera.width * 4
      )
    }
  }
  let found = try #require(read)
  #expect(PinnacePairing.Invitation(fingerprint: found.fingerprint, secret: found.secret) == invitation)
}

@Test(arguments: [0.0, Double.pi / 2, Double.pi, -0.25])
func fleetReadsHoweverThePhoneIsTurned(angle: Double) {
  let symbols = PinnacePairing.Invitation.random(hostKey: "key").symbols
  var dice = Dice(state: 3)
  let camera = Camera(scale: 1.4, angle: angle, cast: (0.9, 1, 1.1))
  let pixels = camera.photograph(symbols, sailed: 25, dice: &dice)
  let read = PinnaceFleet.symbols(in: camera.image(pixels))
  let seen = read.map { zip($0, symbols).filter { $0.0 == $0.1 }.count } ?? 0
  let wrong = read.map { zip($0, symbols).filter { $0.0 != nil && $0.0 != $0.1 }.count } ?? 0
  // Only boats cut by the edge go unread.
  #expect(seen >= PinnaceFleet.symbolCount - 4)
  #expect(wrong == 0)
}

@Test func laneWhoseWhiteBoatIsCutByTheEdgeStillReads() {
  let symbols = PinnacePairing.Invitation.random(hostKey: "key").symbols
  var dice = Dice(state: 5)
  let camera = Camera(scale: 1.8, angle: 0, cast: (1, 1, 1))
  // The first lane's white boat sits on the edge, where the lane comes round.
  let sailed = PinnaceFleet.width - PinnaceFleet.spacing / 2
  let read = PinnaceFleet.symbols(in: camera.image(camera.photograph(symbols, sailed: sailed, dice: &dice)))
  let firstLane = Array(symbols.prefix(PinnaceFleet.dataBoatsPerLane)).map { Optional($0) }
  #expect(read.map { Array($0.prefix(PinnaceFleet.dataBoatsPerLane)) } == firstLane)
}

/// A camera looking at the Mac's pairing panel: the sea with a light margin round it, on a dark screen, turned by
/// `angle`, `scale` pixels to a point, with a colour cast and a little noise.
private struct Camera {
  var scale: Double
  var angle: Double
  var cast: (Double, Double, Double)
  let width = 640
  let height = 480

  func photograph(_ symbols: [UInt8], sailed: Double, dice: inout Dice) -> [UInt8] {
    let boats = PinnaceFleet.boats(carrying: symbols, sailed: sailed)
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    let cosine = cos(-angle), sine = sin(-angle)
    for py in 0..<height {
      for px in 0..<width {
        let dx = (Double(px) + 0.5 - Double(width) / 2) / scale
        let dy = (Double(py) + 0.5 - Double(height) / 2) / scale
        let point = PinnaceFleet.Point(
          x: cosine * dx - sine * dy + PinnaceFleet.width / 2, y: sine * dx + cosine * dy + PinnaceFleet.height / 2
        )
        let color = Self.color(at: point, boats: boats)
        func noise() -> Double { (dice.unit() - 0.5) * 0.06 }
        let channels = [color.red * cast.0 + noise(), color.green * cast.1 + noise(), color.blue * cast.2 + noise()]
        let offset = (py * width + px) * 4
        pixels[offset] = UInt8(max(0, min(255, channels[2] * 255)))
        pixels[offset + 1] = UInt8(max(0, min(255, channels[1] * 255)))
        pixels[offset + 2] = UInt8(max(0, min(255, channels[0] * 255)))
        pixels[offset + 3] = 255
      }
    }
    return pixels
  }

  func image(_ pixels: [UInt8]) -> FleetImage {
    pixels.withUnsafeBytes { FleetImage(bgra: $0, width: width, height: height, bytesPerRow: width * 4) }
  }

  private static func color(at point: PinnaceFleet.Point, boats: [PinnaceFleet.Boat]) -> PinnaceFleet.RGB {
    let margin = 24.0
    guard (0...PinnaceFleet.width).contains(point.x), (0...PinnaceFleet.height).contains(point.y) else {
      let onPanel = (-margin...PinnaceFleet.width + margin).contains(point.x)
        && (-margin...PinnaceFleet.height + margin).contains(point.y)
      return onPanel ? PinnaceFleet.RGB(red: 0.92, green: 0.92, blue: 0.92) : PinnaceFleet.RGB(red: 0.15, green: 0.2, blue: 0.3)
    }
    for boat in boats where abs(point.y - boat.waterline) < 25 {
      for x in [boat.x - PinnaceFleet.width, boat.x, boat.x + PinnaceFleet.width] where abs(point.x - x) < 16 {
        let local = PinnaceFleet.Point(x: point.x - x, y: point.y - boat.waterline)
        if inside(local, PinnaceFleet.jib) { return boat.jib }
        if inside(local, PinnaceFleet.mainSail) { return boat.mainSail }
        if inside(local, PinnaceFleet.mast) { return PinnaceFleet.mastColor }
        if inside(local, PinnaceFleet.hull) { return PinnaceFleet.hullColor }
      }
    }
    return PinnaceFleet.sea
  }

  /// Inside a convex polygon, either way round.
  private static func inside(_ point: PinnaceFleet.Point, _ polygon: [PinnaceFleet.Point]) -> Bool {
    var sign = 0.0
    for index in polygon.indices {
      let a = polygon[index], b = polygon[(index + 1) % polygon.count]
      let cross = (b.x - a.x) * (point.y - a.y) - (b.y - a.y) * (point.x - a.x)
      if cross == 0 { continue }
      if sign == 0 { sign = cross } else if (sign > 0) != (cross > 0) { return false }
    }
    return true
  }
}
