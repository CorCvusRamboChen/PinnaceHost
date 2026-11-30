import Foundation

/// One encoded HEVC picture: `[flags: u8][sentAt: u64 BE][NAL units, each after its u32 BE length]`. A keyframe
/// carries the VPS, SPS and PPS before its picture.
public struct VideoPacket: Sendable, Equatable {
  public var isKeyframe: Bool
  /// The host's clock when the picture left the encoder, in microseconds. The phone compares arrivals against it to
  /// see a queue build up; the two clocks need not agree.
  public var sentAt: UInt64
  public var nalUnits: Data

  public init(isKeyframe: Bool, sentAt: UInt64, nalUnits: Data) {
    self.isKeyframe = isKeyframe
    self.sentAt = sentAt
    self.nalUnits = nalUnits
  }

  public init?(_ payload: Data) {
    guard payload.count > 9 else { return nil }
    let bytes = [UInt8](payload.prefix(9))
    isKeyframe = bytes[0] & 1 != 0
    sentAt = bytes[1...].reduce(0) { $0 << 8 | UInt64($1) }
    nalUnits = payload.dropFirst(9)
  }

  public func encode() -> Data {
    var data = Data([isKeyframe ? 1 : 0])
    Swift.withUnsafeBytes(of: sentAt.bigEndian) { data.append(contentsOf: $0) }
    return data + nalUnits
  }

  /// The NAL units without their lengths.
  public var units: [Data] {
    var units: [Data] = []
    var index = nalUnits.startIndex
    while index + 4 <= nalUnits.endIndex {
      let length = nalUnits[index..<(index + 4)].reduce(0) { $0 << 8 | Int($1) }
      guard length > 0, index + 4 + length <= nalUnits.endIndex else { break }
      units.append(Data(nalUnits[(index + 4)..<(index + 4 + length)]))
      index += 4 + length
    }
    return units
  }
}
