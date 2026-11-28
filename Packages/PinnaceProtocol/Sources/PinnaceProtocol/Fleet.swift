import Foundation

/// What the Mac shows for a phone to scan while its pairing window is open: a fleet of little sailboats crossing a
/// dark sea, all one way at one speed, wrapping around at the edges.
///
/// The data is in the colours of the sails and nowhere else. Every boat has a mainsail and a jib, each in one of eight
/// colours (`palette`), so a boat carries six bits; the first boat of each lane has white sails instead, which marks
/// where the lane's reading starts and shows the phone what white looks like through its camera. Four lanes of seven
/// coloured boats carry 28 six-bit symbols: 18 of data (`Invitation`'s fingerprint and secret) and 10 of Reed–Solomon
/// parity over GF(64), so five boats read wrong, or ten not read at all, still decode.
///
/// The boats keep their order and spacing as they sail, so where a boat is says nothing but its place in its lane. A
/// phone reads a frame by finding the sails, pairing each mainsail with its jib, which also shows which way the fleet
/// sails, sorting the boats into lanes and counting from each lane's white boat. It adds up several frames, since a
/// boat cut in two by the edge in one is whole in the next, and decodes once the votes agree with the parity.
public enum PinnaceFleet {
  // MARK: Layout, in points

  public static let lanes = 4
  /// Boats in each lane, the white one included.
  public static let boatsPerLane = 8
  static let dataBoatsPerLane = boatsPerLane - 1
  /// Six-bit symbols the fleet carries, one per coloured boat.
  public static let symbolCount = lanes * dataBoatsPerLane
  static let paritySymbols = 10
  static let dataSymbols = symbolCount - paritySymbols

  /// The sea's width, which is also how far a boat sails before it comes round again.
  public static let width: Double = 292
  public static let spacing = width / Double(boatsPerLane)
  public static let lanePitch: Double = 36
  /// The waterline of the top lane.
  public static let firstWaterline: Double = 28
  public static let height = firstWaterline + Double(lanes - 1) * lanePitch + 12
  public static let cornerRadius: Double = 12
  /// Points a second.
  public static let speed: Double = 12

  public struct Point: Hashable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
      self.x = x
      self.y = y
    }
  }

  // A boat's parts around the foot of its mast on the waterline, x toward the bow, which is the way it sails, and y
  // down. The mainsail is larger than the jib, which is how a phone tells them apart, and so which way is ahead.
  public static let mainSail = [Point(x: -1.5, y: -3), Point(x: -1.5, y: -20), Point(x: -12.5, y: -3)]
  public static let jib = [Point(x: 1.5, y: -3), Point(x: 1.5, y: -16), Point(x: 9.5, y: -3)]
  public static let hull = [Point(x: -13, y: -1.5), Point(x: 14, y: -1.5), Point(x: 9.5, y: 4.5), Point(x: -10, y: 4.5)]
  public static let mast = [Point(x: -0.6, y: -1.5), Point(x: 0.6, y: -1.5), Point(x: 0.6, y: -21), Point(x: -0.6, y: -21)]

  // MARK: Colours

  public struct RGB: Hashable, Sendable {
    public var red: Double
    public var green: Double
    public var blue: Double

    public init(red: Double, green: Double, blue: Double) {
      self.red = red
      self.green = green
      self.blue = blue
    }
  }

  /// Dark, as the hulls and masts are, so a phone finds the sails as the only bright things on it.
  public static let sea = RGB(red: 0.05, green: 0.09, blue: 0.18)
  public static let hullColor = RGB(red: 0.20, green: 0.24, blue: 0.32)
  public static let mastColor = RGB(red: 0.24, green: 0.28, blue: 0.36)
  public static let markerSail = RGB(red: 1, green: 1, blue: 1)
  /// Eight hues an eighth of the way round from each other, red first, as far apart as a camera can tell them.
  public static let palette: [RGB] = (0..<8).map { hsv(hue: Double($0) / 8, saturation: 0.9, value: 1) }

  static func hsv(hue: Double, saturation: Double, value: Double) -> RGB {
    let sector = hue * 6
    let index = Int(sector.rounded(.down)) % 6
    let fraction = sector - sector.rounded(.down)
    let p = value * (1 - saturation)
    let q = value * (1 - saturation * fraction)
    let t = value * (1 - saturation * (1 - fraction))
    switch index {
    case 0: return RGB(red: value, green: t, blue: p)
    case 1: return RGB(red: q, green: value, blue: p)
    case 2: return RGB(red: p, green: value, blue: t)
    case 3: return RGB(red: p, green: q, blue: value)
    case 4: return RGB(red: t, green: p, blue: value)
    default: return RGB(red: value, green: p, blue: q)
    }
  }

  // MARK: The fleet

  public struct Boat: Hashable, Sendable {
    public var lane: Int
    /// The foot of its mast, from 0 up to `width`; a boat near either end shows at both, cut by the edges.
    public var x: Double
    public var waterline: Double
    public var mainSail: RGB
    public var jib: RGB
  }

  /// Every boat, carrying `symbols`, once the fleet has sailed `distance` points. Odd lanes sail half a boat behind
  /// the others, which only looks better.
  public static func boats(carrying symbols: [UInt8], sailed distance: Double) -> [Boat] {
    precondition(symbols.count == symbolCount, "A fleet carries \(symbolCount) symbols")
    var boats: [Boat] = []
    for lane in 0..<lanes {
      let offset = lane.isMultiple(of: 2) ? 0 : spacing / 2
      for index in 0..<boatsPerLane {
        var x = (Double(index) * spacing + spacing / 2 + offset + distance).truncatingRemainder(dividingBy: width)
        if x < 0 { x += width }
        let colours: (RGB, RGB)
        if index == 0 {
          colours = (markerSail, markerSail)
        } else {
          let symbol = symbols[lane * dataBoatsPerLane + index - 1] & 63
          colours = (palette[Int(symbol >> 3)], palette[Int(symbol & 7)])
        }
        boats.append(Boat(
          lane: lane, x: x, waterline: firstWaterline + Double(lane) * lanePitch, mainSail: colours.0, jib: colours.1
        ))
      }
    }
    return boats
  }

  // MARK: Payload

  static let version: UInt128 = 1

  /// The 28 symbols for `fingerprint`, 30 bits, and `secret`, 9 bytes: six bits of version, then the two, then the
  /// parity.
  public static func symbols(fingerprint: UInt32, secret: Data) -> [UInt8] {
    precondition(fingerprint < 1 << 30 && secret.count == 9, "A fleet carries a 30-bit fingerprint and 9 bytes")
    var bits = version << 102 | UInt128(fingerprint) << 72
    var tail: UInt128 = 0
    for byte in secret { tail = tail << 8 | UInt128(byte) }
    bits |= tail
    let data = (0..<dataSymbols).map { UInt8(truncatingIfNeeded: bits >> (6 * (dataSymbols - 1 - $0)) & 63) }
    return ReedSolomon64.encode(data, parity: paritySymbols)
  }

  /// The fingerprint and secret in `symbols`, nil where a symbol couldn't be read; nil if they don't decode.
  public static func payload(of symbols: [UInt8?]) -> (fingerprint: UInt32, secret: Data)? {
    guard symbols.count == symbolCount, let codeword = ReedSolomon64.decode(symbols, parity: paritySymbols)
    else { return nil }
    var bits: UInt128 = 0
    for symbol in codeword.prefix(dataSymbols) { bits = bits << 6 | UInt128(symbol) }
    guard bits >> 102 == version else { return nil }
    let fingerprint = UInt32(truncatingIfNeeded: bits >> 72 & ((1 << 30) - 1))
    let secret = Data((0..<9).map { UInt8(truncatingIfNeeded: bits >> (8 * (8 - $0))) })
    return (fingerprint, secret)
  }
}

/// Reed–Solomon over GF(64), with x⁶ + x + 1 and roots α⁰…α^(parity−1), correcting errors and erasures together:
/// `2 × errors + erasures ≤ parity`.
enum ReedSolomon64 {
  private static let order = 63
  /// Powers of α, twice round so a sum of two logarithms needs no remainder, and the logarithm of each nonzero value.
  private static let tables: (exp: [UInt8], log: [Int]) = {
    var exp = [UInt8](repeating: 0, count: 2 * order)
    var log = [Int](repeating: 0, count: 64)
    var x = 1
    for power in 0..<order {
      exp[power] = UInt8(x)
      log[x] = power
      x <<= 1
      if x & 0x40 != 0 { x ^= 0x43 }
    }
    for power in order..<(2 * order) { exp[power] = exp[power - order] }
    return (exp, log)
  }()

  private static func mul(_ a: UInt8, _ b: UInt8) -> UInt8 {
    guard a != 0, b != 0 else { return 0 }
    return tables.exp[tables.log[Int(a)] + tables.log[Int(b)]]
  }

  private static func div(_ a: UInt8, _ b: UInt8) -> UInt8 {
    guard a != 0 else { return 0 }
    return tables.exp[(tables.log[Int(a)] - tables.log[Int(b)] + order) % order]
  }

  /// α to the `power`, which may be negative.
  private static func alpha(_ power: Int) -> UInt8 {
    tables.exp[((power % order) + order) % order]
  }

  /// `polynomial`, highest power first, at `x`.
  private static func evaluate(highestFirst polynomial: [UInt8], at x: UInt8) -> UInt8 {
    polynomial.dropFirst().reduce(polynomial.first ?? 0) { mul($0, x) ^ $1 }
  }

  /// `polynomial`, lowest power first, at `x`.
  private static func evaluate(lowestFirst polynomial: [UInt8], at x: UInt8) -> UInt8 {
    var sum: UInt8 = 0
    var power: UInt8 = 1
    for coefficient in polynomial {
      sum ^= mul(coefficient, power)
      power = mul(power, x)
    }
    return sum
  }

  /// Both lowest power first.
  private static func multiply(_ a: [UInt8], _ b: [UInt8]) -> [UInt8] {
    var product = [UInt8](repeating: 0, count: a.count + b.count - 1)
    for (i, x) in a.enumerated() {
      for (j, y) in b.enumerated() { product[i + j] ^= mul(x, y) }
    }
    return product
  }

  /// `data` followed by `parity` symbols.
  static func encode(_ data: [UInt8], parity: Int) -> [UInt8] {
    // The generator, highest power first: the product of (x − αⁱ).
    var generator: [UInt8] = [1]
    for power in 0..<parity {
      var next = [UInt8](repeating: 0, count: generator.count + 1)
      for (i, coefficient) in generator.enumerated() {
        next[i] ^= coefficient
        next[i + 1] ^= mul(coefficient, alpha(power))
      }
      generator = next
    }
    var remainder = data + [UInt8](repeating: 0, count: parity)
    for i in 0..<data.count where remainder[i] != 0 {
      let factor = remainder[i]
      for j in 1..<generator.count { remainder[i + j] ^= mul(generator[j], factor) }
    }
    return data + remainder[data.count...]
  }

  static func syndromes(_ codeword: [UInt8], parity: Int) -> [UInt8] {
    (0..<parity).map { evaluate(highestFirst: codeword, at: alpha($0)) }
  }

  /// The codeword nearest `received`, where nil marks a symbol that couldn't be read; nil if there are too many
  /// errors to tell.
  static func decode(_ received: [UInt8?], parity: Int) -> [UInt8]? {
    let n = received.count
    let erasures = received.indices.filter { received[$0] == nil }
    guard erasures.count <= parity, n <= order else { return nil }
    var codeword = received.map { $0 ?? 0 }
    let syndrome = syndromes(codeword, parity: parity)
    guard syndrome.contains(where: { $0 != 0 }) else { return codeword }

    // Berlekamp–Massey, started from the erasures' locator, so it only has to find the errors.
    var locator: [UInt8] = [1]
    for position in erasures { locator = multiply(locator, [1, alpha(n - 1 - position)]) }
    var previous = locator
    var length = erasures.count
    for r in erasures.count..<parity {
      var discrepancy: UInt8 = 0
      for j in locator.indices where r - j >= 0 { discrepancy ^= mul(locator[j], syndrome[r - j]) }
      previous.insert(0, at: 0)
      guard discrepancy != 0 else { continue }
      var next = locator + [UInt8](repeating: 0, count: max(0, previous.count - locator.count))
      for (i, coefficient) in previous.enumerated() { next[i] ^= mul(discrepancy, coefficient) }
      if 2 * length <= r + erasures.count {
        length = r + erasures.count + 1 - length
        previous = locator.map { div($0, discrepancy) }
      }
      locator = next
    }
    while locator.count > 1, locator.last == 0 { locator.removeLast() }
    let degree = locator.count - 1
    guard degree <= parity else { return nil }

    // Chien search: position i is wrong where the locator vanishes at α^−(n−1−i).
    let positions = (0..<n).filter { evaluate(lowestFirst: locator, at: alpha(-(n - 1 - $0))) == 0 }
    guard positions.count == degree else { return nil }

    // Forney: the error at Xᵢ is Xᵢ · Ω(Xᵢ⁻¹) / Λ′(Xᵢ⁻¹), the first root being α⁰.
    let evaluator = Array(multiply(syndrome, locator).prefix(parity))
    let derivative = (1..<max(1, locator.count)).map { $0 % 2 == 1 ? locator[$0] : 0 }
    for position in positions {
      let x = alpha(n - 1 - position)
      let inverse = alpha(-(n - 1 - position))
      let denominator = evaluate(lowestFirst: derivative, at: inverse)
      guard denominator != 0 else { return nil }
      codeword[position] ^= mul(x, div(evaluate(lowestFirst: evaluator, at: inverse), denominator))
    }
    guard !syndromes(codeword, parity: parity).contains(where: { $0 != 0 }) else { return nil }
    return codeword
  }
}
