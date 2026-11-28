import Foundation

extension PinnaceFleet {
  /// Reads the fleet from camera frames, adding each frame's reading to the ones before until they decode. Feed it
  /// frames one at a time, from one queue.
  public struct Reader: Sendable {
    /// Votes for each symbol's value, over the frames read so far.
    private var votes = [[UInt16]](repeating: [UInt16](repeating: 0, count: 64), count: symbolCount)
    /// Frames in which a fleet was found.
    public private(set) var framesRead = 0
    /// After this many frames without a decode, the votes start over, as when the phone moved to another Mac.
    static let patience = 45

    public init() {}

    /// Reads one frame of 8-bit BGRA pixels, rows `bytesPerRow` apart. Returns the fingerprint and secret once the
    /// frames read so far decode.
    public mutating func read(
      bgra pixels: UnsafeRawBufferPointer, width: Int, height: Int, bytesPerRow: Int
    ) -> (fingerprint: UInt32, secret: Data)? {
      let image = FleetImage(bgra: pixels, width: width, height: height, bytesPerRow: bytesPerRow)
      return add(PinnaceFleet.symbols(in: image))
    }

    /// Adds one frame's symbols, nil where a boat wasn't read, or nil for a frame without a fleet in it.
    mutating func add(_ symbols: [UInt8?]?) -> (fingerprint: UInt32, secret: Data)? {
      guard let symbols else { return nil }
      if framesRead >= Self.patience { self = Reader() }
      framesRead += 1
      for (position, symbol) in symbols.enumerated() {
        guard let symbol else { continue }
        votes[position][Int(symbol & 63)] &+= 1
      }
      let leading: [UInt8?] = votes.map { counts in
        guard let best = counts.indices.max(by: { counts[$0] < counts[$1] }), counts[best] > 0 else { return nil }
        return UInt8(best)
      }
      return PinnaceFleet.payload(of: leading)
    }
  }

  /// The symbols one frame shows, nil for a boat that couldn't be read; nil for a frame where no fleet was found.
  static func symbols(in image: FleetImage) -> [UInt8?]? {
    let pixelCount = image.width * image.height
    guard pixelCount > 0 else { return nil }

    // Sails are what is bright: a threshold halfway to the brightest few percent of the frame.
    var histogram = [Int](repeating: 0, count: 256)
    for value in image.value { histogram[min(255, max(0, Int(value * 255)))] += 1 }
    var seen = 0
    var bright: Float = 1
    for (bin, count) in histogram.enumerated() {
      seen += count
      if seen * 100 >= pixelCount * 95 {
        bright = Float(bin) / 255
        break
      }
    }
    let threshold = max(0.15, 0.5 * bright)
    let coreThreshold = 0.65 * bright

    let blobs = FleetImage.blobs(in: image, threshold: threshold, coreThreshold: coreThreshold)
      .filter { blob in
        let fill = Double(blob.area) / Double(blob.boxArea)
        return blob.area >= 8 && Double(blob.area) <= 0.02 * Double(pixelCount) && (0.2...0.85).contains(fill)
          && blob.coreCount >= 3
      }
    guard blobs.count >= 4 else { return nil }

    // A boat is a mainsail and its jib, each the other's nearest sail; the larger is the mainsail.
    var nearest = [Int](repeating: -1, count: blobs.count)
    var nearestDistance = [Double](repeating: .infinity, count: blobs.count)
    for i in blobs.indices {
      for j in blobs.indices where j != i {
        let distance = hypot(blobs[i].x - blobs[j].x, blobs[i].y - blobs[j].y)
        if distance < nearestDistance[i] {
          nearestDistance[i] = distance
          nearest[i] = j
        }
      }
    }
    var boats: [SeenBoat] = []
    for i in blobs.indices {
      let j = nearest[i]
      guard j > i, nearest[j] == i else { continue }
      let (main, jib) = blobs[i].area >= blobs[j].area ? (blobs[i], blobs[j]) : (blobs[j], blobs[i])
      let ratio = Double(main.area) / Double(jib.area)
      let distance = nearestDistance[i]
      guard (1.2...3.5).contains(ratio), distance > 0, distance <= 1.6 * Double(main.area).squareRoot() else { continue }
      boats.append(SeenBoat(main: main, jib: jib, size: distance, heading: ((jib.x - main.x) / distance, (jib.y - main.y) / distance)))
    }
    let fewest = 8
    guard boats.count >= fewest else { return nil }
    let size = median(boats.map(\.size))
    let mainArea = median(boats.map { Double($0.main.area) })
    boats.removeAll { !(0.7 * size...1.4 * size).contains($0.size) || !(0.5 * mainArea...2 * mainArea).contains(Double($0.main.area)) }
    guard boats.count >= fewest else { return nil }

    // Which way the fleet sails: the mainsail-to-jib direction, turned back by the slant between the two sails' middles.
    var heading = boats.reduce((0.0, 0.0)) { ($0.0 + $1.heading.0, $0.1 + $1.heading.1) }
    let headingLength = hypot(heading.0, heading.1)
    guard headingLength > 0 else { return nil }
    heading = (heading.0 / headingLength, heading.1 / headingLength)
    let cosine = cos(-sailSlant), sine = sin(-sailSlant)
    let ahead = (cosine * heading.0 - sine * heading.1, sine * heading.0 + cosine * heading.1)
    boats.removeAll { $0.heading.0 * heading.0 + $0.heading.1 * heading.1 < cos(25 * Double.pi / 180) }
    guard !boats.isEmpty else { return nil }
    // Down the sea, from the first lane to the last; the camera doesn't mirror, so it is always this side of ahead.
    let down = (-ahead.1, ahead.0)
    for index in boats.indices {
      let x = (boats[index].main.x + boats[index].jib.x) / 2
      let y = (boats[index].main.y + boats[index].jib.y) / 2
      boats[index].along = x * ahead.0 + y * ahead.1
      boats[index].across = x * down.0 + y * down.1
    }

    // Lanes are far apart next to the gaps between boats of one lane.
    boats.sort { $0.across < $1.across }
    var lanes: [[SeenBoat]] = [[boats[0]]]
    for boat in boats.dropFirst() {
      if boat.across - lanes[lanes.count - 1].last!.across > 2 * size {
        lanes.append([boat])
      } else {
        lanes[lanes.count - 1].append(boat)
      }
    }
    guard lanes.count == PinnaceFleet.lanes else { return nil }

    // White balance from the white boats, then each sail's hue.
    for lane in lanes.indices {
      for index in lanes[lane].indices {
        let boat = lanes[lane][index]
        lanes[lane][index].isMarker = boat.main.saturation < 0.3 && boat.jib.saturation < 0.3
      }
    }
    let whites = lanes.joined().filter(\.isMarker).flatMap { [$0.main.color, $0.jib.color] }
    guard !whites.isEmpty else { return nil }
    let white = whites.reduce((0.0, 0.0, 0.0)) { ($0.0 + $1.0, $0.1 + $1.1, $0.2 + $1.2) }
    let gray = (white.0 + white.1 + white.2) / 3
    let gain = (gray / max(white.0, 1e-6), gray / max(white.1, 1e-6), gray / max(white.2, 1e-6))
    var hues: [Double] = []
    for lane in lanes.indices {
      for index in lanes[lane].indices where !lanes[lane][index].isMarker {
        for part in 0..<2 {
          let color = part == 0 ? lanes[lane][index].main.color : lanes[lane][index].jib.color
          let (hue, saturation) = hueAndSaturation(color.0 * gain.0, color.1 * gain.1, color.2 * gain.2)
          guard saturation >= 0.25 else { continue }
          lanes[lane][index].hues[part] = hues.count
          hues.append(hue)
        }
      }
    }
    let colours = classify(hues)

    // Count each lane from its white boat, the way it sails, coming round at the end.
    var symbols = [UInt8?](repeating: nil, count: symbolCount)
    func symbol(of boat: SeenBoat) -> UInt8? {
      guard !boat.isMarker, let main = boat.hues[0], let jib = boat.hues[1] else { return nil }
      return UInt8(colours[main] << 3 | colours[jib])
    }
    for (laneIndex, unsorted) in lanes.enumerated() {
      let lane = unsorted.sorted { $0.along < $1.along }
      let gaps = zip(lane, lane.dropFirst()).map { $1.along - $0.along }
      let expected = size * spacing / sailDistance
      var step = gaps.count >= 3 ? median(gaps) : expected
      if !(0.6 * expected...1.5 * expected).contains(step) { step = expected }
      let markers = lane.indices.filter { lane[$0].isMarker }
      if markers.isEmpty, lane.count == dataBoatsPerLane, gaps.allSatisfy({ ($0 / step).rounded() == 1 }) {
        // The white boat is cut in two where the lane comes round, so the rest show in order.
        for (index, boat) in lane.enumerated() {
          symbols[laneIndex * dataBoatsPerLane + index] = symbol(of: boat)
        }
        continue
      }
      guard markers.count == 1 else { continue }
      let marker = markers[0]
      for direction in [1, -1] {
        var place = 0
        var previous = lane[marker].along
        var index = marker + direction
        while lane.indices.contains(index) {
          let steps = Int((abs(lane[index].along - previous) / step).rounded())
          guard steps >= 1 else { break }
          place += steps
          previous = lane[index].along
          let slot = ((direction * place) % boatsPerLane + boatsPerLane) % boatsPerLane
          if slot != 0, let value = symbol(of: lane[index]) { symbols[laneIndex * dataBoatsPerLane + slot - 1] = value }
          index += direction
        }
      }
    }
    return symbols
  }

  /// The middles of a boat's two sails, in points, which is how far apart a phone finds them.
  private static let sailMiddles = (centroid(mainSail), centroid(jib))
  static let sailDistance = hypot(sailMiddles.1.x - sailMiddles.0.x, sailMiddles.1.y - sailMiddles.0.y)
  /// How far the line from the mainsail's middle to the jib's dips from the way the boat sails.
  static let sailSlant = atan2(sailMiddles.1.y - sailMiddles.0.y, sailMiddles.1.x - sailMiddles.0.x)

  private static func centroid(_ triangle: [Point]) -> Point {
    Point(x: triangle.map(\.x).reduce(0, +) / 3, y: triangle.map(\.y).reduce(0, +) / 3)
  }

  /// Hue from 0 up to 1, and saturation.
  static func hueAndSaturation(_ red: Double, _ green: Double, _ blue: Double) -> (hue: Double, saturation: Double) {
    let maximum = max(red, green, blue)
    let minimum = min(red, green, blue)
    guard maximum > 0, maximum > minimum else { return (0, 0) }
    let chroma = maximum - minimum
    var hue: Double
    if maximum == red {
      hue = ((green - blue) / chroma).truncatingRemainder(dividingBy: 6)
      if hue < 0 { hue += 6 }
    } else if maximum == green {
      hue = (blue - red) / chroma + 2
    } else {
      hue = (red - green) / chroma + 4
    }
    return (hue / 6, chroma / maximum)
  }

  /// Which of the eight colours each hue is: the nearest, with the eight moved a little toward the hues seen, since a
  /// camera shifts some colours more than others. A colour never moves more than halfway to the next.
  static func classify(_ hues: [Double]) -> [Int] {
    func apart(_ a: Double, _ b: Double) -> Double {
      let difference = abs(a - b).truncatingRemainder(dividingBy: 1)
      return min(difference, 1 - difference)
    }
    var centres = (0..<8).map { Double($0) / 8 }
    var classes = [Int](repeating: 0, count: hues.count)
    for pass in 0..<3 {
      for (index, hue) in hues.enumerated() {
        classes[index] = centres.indices.min { apart(hue, centres[$0]) < apart(hue, centres[$1]) }!
      }
      guard pass < 2 else { break }
      for colour in centres.indices {
        let members = hues.indices.filter { classes[$0] == colour }.map { 2 * Double.pi * hues[$0] }
        guard !members.isEmpty else { continue }
        var mean = atan2(members.map(sin).reduce(0, +), members.map(cos).reduce(0, +)) / (2 * Double.pi)
        if mean < 0 { mean += 1 }
        if apart(mean, Double(colour) / 8) < 0.5 / 8 { centres[colour] = mean }
      }
    }
    return classes
  }

  static func median(_ values: [Double]) -> Double {
    let sorted = values.sorted()
    guard !sorted.isEmpty else { return 0 }
    let middle = sorted.count / 2
    return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
  }

  private struct SeenBoat {
    var main: FleetImage.Blob
    var jib: FleetImage.Blob
    /// From the mainsail's middle to the jib's.
    var size: Double
    var heading: (Double, Double)
    var along = 0.0
    var across = 0.0
    var isMarker = false
    /// Where each sail's hue is in the frame's list of hues; nil for a sail too grey to tell.
    var hues: [Int?] = [nil, nil]
  }
}

/// A camera frame made smaller, as brightness and colour from 0 to 1.
struct FleetImage {
  let width: Int
  let height: Int
  var red: [Float]
  var green: [Float]
  var blue: [Float]
  /// The brightest of the three, per pixel.
  var value: [Float]

  init(width: Int, height: Int, red: [Float], green: [Float], blue: [Float]) {
    self.width = width
    self.height = height
    self.red = red
    self.green = green
    self.blue = blue
    value = zip(zip(red, green), blue).map { max($0.0, $0.1, $1) }
  }

  /// Averages blocks of pixels so the shorter side is about 540, which keeps sails some ten pixels across from as far
  /// as a phone can read them, and leaves out a thin border.
  init(bgra pixels: UnsafeRawBufferPointer, width sourceWidth: Int, height sourceHeight: Int, bytesPerRow: Int) {
    let step = max(1, min(sourceWidth, sourceHeight) / 540)
    let insetX = sourceWidth / 20
    let insetY = sourceHeight / 20
    let width = max(0, (sourceWidth - 2 * insetX) / step)
    let height = max(0, (sourceHeight - 2 * insetY) / step)
    var red = [Float](repeating: 0, count: width * height)
    var green = red
    var blue = red
    let scale = 1 / (255 * Float(step * step))
    for y in 0..<height {
      for x in 0..<width {
        var sums: (Int, Int, Int) = (0, 0, 0)
        for dy in 0..<step {
          let row = (insetY + y * step + dy) * bytesPerRow
          for dx in 0..<step {
            let offset = row + (insetX + x * step + dx) * 4
            guard offset + 3 < pixels.count else { continue }
            sums.0 += Int(pixels[offset + 2])
            sums.1 += Int(pixels[offset + 1])
            sums.2 += Int(pixels[offset])
          }
        }
        let index = y * width + x
        red[index] = Float(sums.0) * scale
        green[index] = Float(sums.1) * scale
        blue[index] = Float(sums.2) * scale
      }
    }
    self.init(width: width, height: height, red: red, green: green, blue: blue)
  }

  struct Blob {
    var area = 0
    var x = 0.0
    var y = 0.0
    var boxArea = 1
    var coreCount = 0
    /// The mean colour of its brightest pixels, away from its blurred edge.
    var color = (0.0, 0.0, 0.0)
    var saturation: Double { PinnaceFleet.hueAndSaturation(color.0, color.1, color.2).saturation }
  }

  /// The patches brighter than `threshold`, each joined along its pixels' sides.
  static func blobs(in image: FleetImage, threshold: Float, coreThreshold: Float) -> [Blob] {
    let width = image.width
    let height = image.height
    var labels = [Int32](repeating: -1, count: width * height)
    var parent: [Int32] = []
    func root(_ label: Int32) -> Int32 {
      var label = label
      while parent[Int(label)] != label {
        parent[Int(label)] = parent[Int(parent[Int(label)])]
        label = parent[Int(label)]
      }
      return label
    }
    for y in 0..<height {
      for x in 0..<width {
        let index = y * width + x
        guard image.value[index] > threshold else { continue }
        let left = x > 0 ? labels[index - 1] : -1
        let up = y > 0 ? labels[index - width] : -1
        switch (left >= 0, up >= 0) {
        case (false, false):
          labels[index] = Int32(parent.count)
          parent.append(Int32(parent.count))
        case (true, false):
          labels[index] = left
        case (false, true):
          labels[index] = up
        case (true, true):
          let a = root(left)
          let b = root(up)
          labels[index] = min(a, b)
          parent[Int(max(a, b))] = min(a, b)
        }
      }
    }
    var blobIndex = [Int](repeating: -1, count: parent.count)
    var blobs: [Blob] = []
    var boxes: [(minX: Int, minY: Int, maxX: Int, maxY: Int)] = []
    var cores: [(Double, Double, Double)] = []
    for y in 0..<height {
      for x in 0..<width {
        let index = y * width + x
        guard labels[index] >= 0 else { continue }
        let label = Int(root(labels[index]))
        if blobIndex[label] < 0 {
          blobIndex[label] = blobs.count
          blobs.append(Blob())
          boxes.append((x, y, x, y))
          cores.append((0, 0, 0))
        }
        let blob = blobIndex[label]
        blobs[blob].area += 1
        blobs[blob].x += Double(x)
        blobs[blob].y += Double(y)
        boxes[blob] = (min(boxes[blob].minX, x), min(boxes[blob].minY, y), max(boxes[blob].maxX, x), max(boxes[blob].maxY, y))
        if image.value[index] > coreThreshold {
          blobs[blob].coreCount += 1
          cores[blob].0 += Double(image.red[index])
          cores[blob].1 += Double(image.green[index])
          cores[blob].2 += Double(image.blue[index])
        }
      }
    }
    for index in blobs.indices {
      let area = Double(blobs[index].area)
      blobs[index].x /= area
      blobs[index].y /= area
      blobs[index].boxArea = (boxes[index].maxX - boxes[index].minX + 1) * (boxes[index].maxY - boxes[index].minY + 1)
      let core = Double(max(1, blobs[index].coreCount))
      blobs[index].color = (cores[index].0 / core, cores[index].1 / core, cores[index].2 / core)
    }
    return blobs
  }
}
