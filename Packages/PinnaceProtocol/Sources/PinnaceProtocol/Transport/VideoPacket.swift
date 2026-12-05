import Foundation
import PinnaceCore

extension VideoPacket {
  /// Reads a packet, failing unless one or more NAL units, none empty, fill it exactly.
  public init(_ payload: Data) throws(WireError) {
    guard let packet = decodeVideoPacket(payload: payload) else { throw .malformed(.video) }
    self = packet
  }

  /// `[flags: u8][sequence: u32 BE][sentAt: u64 BE][NAL units, each after its u32 BE length]`.
  public func encode() -> Data { encodeVideoPacket(packet: self) }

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
