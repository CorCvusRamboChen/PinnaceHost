import Foundation

/// Multiplexed channels carried over the single-port 5988 relay.
public enum RelayChannel: UInt8, Sendable, Equatable {
  /// JSON-encoded `ControlRequest` / `ControlResponse` messages.
  case control = 1
  /// One `VideoPacket` per frame.
  case video = 2
  /// One AAC-ELD packet: 48 kHz stereo, 480 samples.
  case audio = 3
}

public enum RelayFrameError: Error, Equatable, CustomStringConvertible {
  case unknownChannel(UInt8)
  case frameTooLarge(Int)

  public var description: String {
    switch self {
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
    var length = UInt32(payload.count).bigEndian
    Swift.withUnsafeBytes(of: &length) { buffer.append(contentsOf: $0) }
    buffer.append(contentsOf: payload)
  }

  public static func control(_ message: some Encodable) throws -> Data {
    let payload = try JSONEncoder().encode(message)
    return RelayFrame(channel: .control, payload: payload).encode()
  }
}

/// Incrementally parses `RelayFrame`s from arbitrary TCP stream chunks.
public struct RelayFrameParser: Sendable {
  private var buffer = Data()
  private var offset = 0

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

  /// Bytes of a frame that has begun to arrive but is not complete yet.
  public var pendingBytes: Int { buffer.count - offset }

  public mutating func next() throws(RelayFrameError) -> RelayFrame? {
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
    if offset == buffer.count {
      buffer.removeAll(keepingCapacity: true)
      offset = 0
    } else if offset >= 65_536 && offset * 2 >= buffer.count {
      buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + offset))
      offset = 0
    }
    return RelayFrame(channel: channel, payload: payload)
  }
}
