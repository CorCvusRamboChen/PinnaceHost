import Foundation

/// One encoded picture: `[flags: u8][sequence: u32 BE][sentAt: u64 BE][NAL units, each after its u32 BE length]`.
/// A keyframe carries its parameter sets before its picture.
public struct VideoPacket: Sendable, Equatable {
  public var keyframe: Bool
  /// 0 for the first packet a sender sends and one more for each after it, wrapping; the camera starts again at 0 at
  /// each `captureWanted` that asks for it. A stream delivers packets in this order anyway; over QUIC, where each takes
  /// its own stream, it is how the receiver puts them back in order.
  public var sequence: UInt32
  /// The sender's clock when the picture left the encoder, in microseconds. The receiver compares arrivals against it to
  /// see a queue build up; the two clocks need not agree.
  public var sentAt: UInt64
  public var nalUnits: Data

  public init(keyframe: Bool, sequence: UInt32, sentAt: UInt64, nalUnits: Data) {
    self.keyframe = keyframe
    self.sequence = sequence
    self.sentAt = sentAt
    self.nalUnits = nalUnits
  }

  /// Reads a packet, failing unless one or more NAL units, none empty, fill it exactly.
  public init(_ payload: Data) throws(WireError) {
    var reader = WireReader(payload, channel: .video)
    keyframe = try reader.unsigned(UInt8.self) & 1 != 0
    sequence = try reader.unsigned(UInt32.self)
    sentAt = try reader.unsigned(UInt64.self)
    repeat {
      let length = Int(try reader.unsigned(UInt32.self))
      guard length > 0 else { throw .malformed(.video) }
      try reader.skip(length)
    } while !reader.isAtEnd
    nalUnits = payload.dropFirst(13)
  }

  public func encode() -> Data {
    var data = Data([keyframe ? 1 : 0])
    data.appendBigEndian(sequence)
    data.appendBigEndian(sentAt)
    return data + nalUnits
  }

  /// The NAL units without their lengths, as a decoded packet has checked they parse.
  public var units: [Data] {
    var units: [Data] = []
    var index = nalUnits.startIndex
    while index < nalUnits.endIndex {
      let length = nalUnits[index..<(index + 4)].reduce(0) { $0 << 8 | Int($1) }
      units.append(Data(nalUnits[(index + 4)..<(index + 4 + length)]))
      index += 4 + length
    }
    return units
  }
}
