import Foundation

/// The channels of a connection, numbered as `Host/Protocol/v1.md` section 4 has them.
public enum RelayChannel: UInt8, Sendable, Equatable {
  /// One JSON `ControlRequest` or `ControlResponse`.
  case control = 0x01
  /// One `VideoPacket`.
  case video = 0x02
  /// One audio packet.
  case audio = 0x03
  /// One `InputEvent`.
  case input = 0x04
  /// One `Blob`.
  case blob = 0x05
  /// Eight bytes the sender chooses; the other end answers with `pong` carrying the same bytes.
  case ping = 0x06
  case pong = 0x07
  /// Text one end may send at any time and the other never has to act on: see `Relay.bottleText`.
  case bottle = 0x42
}

public enum RelayFrameError: Error, Equatable, CustomStringConvertible {
  case badPreamble
  case unsupportedVersion(UInt8)
  case unknownChannel(UInt8)
  case frameTooLarge(Int)

  public var description: String {
    switch self {
    case .badPreamble: "对方不是 Pinnace，或前导无效"
    case .unsupportedVersion(let version): "协议版本不支持：\(version)"
    case .unknownChannel(let raw): "未知中继通道：\(raw)"
    case .frameTooLarge(let size): "中继帧过大（\(size) 字节）"
    }
  }
}

/// Wire format: `[channel: u8][length: u32 BE][payload: length bytes]`.
public struct RelayFrame: Sendable, Equatable {
  public var channel: RelayChannel
  public var payload: Data

  public init(channel: RelayChannel, payload: Data) {
    self.channel = channel
    self.payload = payload
  }

  public func encode() -> Data {
    var data = Data()
    data.reserveCapacity(Relay.headerSize + payload.count)
    Self.append(channel: channel, payload: payload, to: &data)
    return data
  }

  public static func append(channel: RelayChannel, payload: some DataProtocol, to buffer: inout Data) {
    precondition(payload.count <= Relay.maxFrameSize, "Relay frame payload exceeds maxFrameSize")
    buffer.append(channel.rawValue)
    buffer.appendBigEndian(UInt32(payload.count))
    buffer.append(contentsOf: payload)
  }

  /// A control frame carrying `message` as JSON, with keys sorted so the same message always has the same bytes.
  public static func control(_ message: some Encodable) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return RelayFrame(channel: .control, payload: try encoder.encode(message)).encode()
  }
}

/// Incrementally parses `RelayFrame`s from arbitrary stream chunks. The first `next()` checks the peer's preamble
/// (`Relay.preamble`), and nothing else is returned before it.
public struct RelayFrameParser: Sendable {
  private var buffer = Data()
  private var offset = 0
  private var greeted = false

  public init() {}

  public mutating func append(_ data: Data) {
    guard !data.isEmpty else { return }
    if offset >= buffer.count {
      buffer = data
      offset = 0
    } else {
      buffer.append(data)
    }
  }

  /// Bytes that have arrived but do not make a complete frame yet.
  public var pendingBytes: Int { buffer.count - offset }

  public mutating func next() throws(RelayFrameError) -> RelayFrame? {
    if !greeted {
      guard try readPreamble() else { return nil }
    }
    let available = buffer.count - offset
    guard available >= Relay.headerSize else { return nil }
    let base = buffer.startIndex + offset
    let rawChannel = buffer[base]
    guard let channel = RelayChannel(rawValue: rawChannel) else {
      throw .unknownChannel(rawChannel)
    }
    let length = Int(
      UInt32(buffer[base + 1]) << 24
        | UInt32(buffer[base + 2]) << 16
        | UInt32(buffer[base + 3]) << 8
        | UInt32(buffer[base + 4])
    )
    guard length <= Relay.maxFrameSize else {
      throw .frameTooLarge(length)
    }
    let frameSize = Relay.headerSize + length
    guard available >= frameSize else { return nil }
    let payload = Data(buffer[(base + Relay.headerSize)..<(base + frameSize)])
    offset += frameSize
    compact()
    return RelayFrame(channel: channel, payload: payload)
  }

  /// Consumes the preamble once it has arrived. Returns false while it is incomplete.
  private mutating func readPreamble() throws(RelayFrameError) -> Bool {
    let size = Relay.preamble.count
    guard buffer.count - offset >= size else { return false }
    let base = buffer.startIndex + offset
    let head = [UInt8](buffer[base..<(base + size)])
    guard head[0] == Relay.preamble[0], head[1] == Relay.preamble[1], head[3] == Relay.preamble[3] else {
      throw .badPreamble
    }
    guard head[2] == Relay.protocolVersion else { throw .unsupportedVersion(head[2]) }
    offset += size
    greeted = true
    compact()
    return true
  }

  private mutating func compact() {
    if offset == buffer.count {
      buffer.removeAll(keepingCapacity: true)
      offset = 0
    } else if offset >= 65_536 && offset * 2 >= buffer.count {
      buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + offset))
      offset = 0
    }
  }
}
