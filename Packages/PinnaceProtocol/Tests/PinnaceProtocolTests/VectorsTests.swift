import CryptoKit
import Foundation
import PinnaceProtocol
import Testing

/// The shared vectors, `Host/Protocol/vectors/v1.json`: one encoded example of each wire form in `v1.md`, which the Rust
/// core checks too. Regenerate after a deliberate protocol change with `PINNACE_WRITE_VECTORS=1 swift test`.
private let vectorsFile = URL(filePath: #filePath)
  .deletingLastPathComponent()
  .appending(path: "../../../../Protocol/vectors/v1.json")
  .standardizedFileURL

@Test func vectorsFileIsWhatTheSwiftEncodersWrite() throws {
  let expected = try Vectors.make()
  let encoder = JSONEncoder()
  encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
  if ProcessInfo.processInfo.environment["PINNACE_WRITE_VECTORS"] != nil {
    try encoder.encode(expected).write(to: vectorsFile)
  }
  #expect(try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: vectorsFile)) == expected)
}

@Test func vectorsDecodeAndEncodeAgainInSwift() throws {
  let stored = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: vectorsFile))
  #expect(stored.version == 1)
  #expect(hex(Relay.preamble) == stored.preamble)

  for frame in stored.frames {
    let raw = try bytes(frame.frame)
    var parser = RelayFrameParser()
    parser.append(Relay.preamble + raw)
    let decoded = try #require(try parser.next())
    #expect(String(describing: decoded.channel) == frame.channel)
    #expect(RelayFrame(channel: decoded.channel, payload: decoded.payload).encode() == raw)
  }

  for message in stored.messages {
    let json = Data(message.json.utf8)
    switch message.direction {
    case "request":
      #expect(try canonical(JSONDecoder().decode(ControlRequest.self, from: json)) == message.json)
    case "response":
      #expect(try canonical(JSONDecoder().decode(ControlResponse.self, from: json)) == message.json)
    default:
      Issue.record("unknown direction \(message.direction)")
    }
  }

  for input in stored.inputs {
    let payload = try bytes(input.payload)
    #expect(try InputEvent(payload).encode() == payload)
  }
  for blob in stored.blobs {
    let payload = try bytes(blob.payload)
    #expect(try Blob(payload).encode() == payload)
  }
  for packet in stored.videoPackets {
    let payload = try bytes(packet.payload)
    #expect(try #require(VideoPacket(payload)).encode() == payload)
  }

  for identity in stored.identities {
    let point = try bytes(identity.point)
    #expect(hex(Data(SHA256.hash(data: point))) == identity.key)
  }

  let secret = try bytes(stored.pairing.secret)
  for code in stored.pairing.codes {
    #expect(Pairing.code(secret: secret, index: code.index) == code.code)
  }
  for commitment in stored.pairing.commitments {
    let role = try #require(Passkey.Role(rawValue: commitment.role))
    let nonce = try bytes(commitment.nonce)
    let computed = Passkey.commitment(
      role: role, ownKey: commitment.ownKey, peerKey: commitment.peerKey, round: commitment.round,
      nonce: nonce, bit: commitment.bit
    )
    #expect(hex(computed) == commitment.commitment)
  }
}

private struct Vectors: Codable, Equatable {
  struct Frame: Codable, Equatable {
    var channel: String
    var frame: String
  }

  struct Message: Codable, Equatable {
    var direction: String
    var json: String
  }

  struct Payload: Codable, Equatable {
    var payload: String
  }

  struct Identity: Codable, Equatable {
    var point: String
    var key: String
  }

  struct Code: Codable, Equatable {
    var index: UInt64
    var code: String
  }

  struct PairingCommitment: Codable, Equatable {
    var role: UInt8
    var ownKey: String
    var peerKey: String
    var round: Int
    var bit: UInt8
    var nonce: String
    var commitment: String
  }

  struct PairingVectors: Codable, Equatable {
    var secret: String
    var codes: [Code]
    var commitments: [PairingCommitment]
  }

  var version: Int
  var preamble: String
  var frames: [Frame]
  var messages: [Message]
  var inputs: [Payload]
  var blobs: [Payload]
  var videoPackets: [Payload]
  var identities: [Identity]
  var pairing: PairingVectors

  static func make() throws -> Vectors {
    let secret = Data((0..<32).map { UInt8($0) })
    let nonce = Data(repeating: 0x11, count: 16)
    let phoneKey = String(repeating: "cd", count: 32)
    let hostKey = String(repeating: "ab", count: 32)
    let code = "042917"
    // A real P-256 public key, as the 65-byte uncompressed point the Keychain gives: 04, X, Y.
    let point = try P256.Signing.PrivateKey(rawRepresentation: Data((1...32).map { UInt8($0) }))
      .publicKey.x963Representation
    let keyframe = VideoPacket(
      isKeyframe: true, sentAt: 0x0102_0304_0506_0708,
      nalUnits: nalUnit(Data([0x40, 0x01, 0x0C])) + nalUnit(Data([0x26, 0x01, 0xAF, 0x09]))
    )
    let delta = VideoPacket(isKeyframe: false, sentAt: 42, nalUnits: nalUnit(Data([0x02, 0x01, 0xD0])))

    let frames: [RelayFrame] = [
      RelayFrame(channel: .control, payload: Data(try canonical(ControlResponse.hello(capabilities: HostCapabilities(
        computerName: "Studio", platform: .macos, features: [.launcher, .menuBar], controller: nil
      ))).utf8)),
      RelayFrame(channel: .video, payload: keyframe.encode()),
      RelayFrame(channel: .audio, payload: Data(repeating: 0x7A, count: 12)),
      RelayFrame(channel: .input, payload: InputEvent.key(keysym: Keysym.commandLeft, down: true).encode()),
      RelayFrame(channel: .blob, payload: Blob.preview(jpeg: Data([0xFF, 0xD8, 0xFF])).encode()),
      RelayFrame(channel: .ping, payload: Data([0, 0, 0, 0, 0, 0, 0, 1])),
      RelayFrame(channel: .pong, payload: Data([0, 0, 0, 0, 0, 0, 0, 1])),
      RelayFrame(channel: .bottle, payload: Data(Relay.bottleText.utf8)),
    ]

    let requests: [ControlRequest] = [
      .takeControl,
      .beginSession(options: SessionOptions(
        display: DisplayGeometry(pixelWidth: 1180, pixelHeight: 2556), maxBitrate: 20_000_000,
        decodesFullChroma: true, highDynamicRange: false, maxFrameRate: nil, fitsContent: true,
        videoCodecs: [.hevc, .h264], audioCodecs: [.aacELD, .opus]
      ), role: .control),
      .passkeyCommit(round: 0, commitment: Data(repeating: 0xAB, count: 32)),
      .unlock(password: "pw"),
    ]
    let responses: [ControlResponse] = [
      .sessionReady(display: DisplayGeometry(pixelWidth: 1180, pixelHeight: 2556), videoCodec: .hevc, audioCodec: .aacELD),
      .textInputFocus(state: nil),
      .controller(controller: .other(name: "iPad"), showsWindow: false),
      .screenLocked(user: MacUser(name: "Ann", picture: nil, computerName: "Studio")),
      .unlockFailed(reason: .wrongPassword),
    ]
    let messages = try requests.map { Message(direction: "request", json: try canonical($0)) }
      + responses.map { Message(direction: "response", json: try canonical($0)) }

    let inputs: [InputEvent] = [
      .pointer(x: 0.25, y: 1, buttons: PointerButtons.left.rawValue),
      .scroll(x: 0.5, y: 0.5, dx: 0, dy: -0.125, phase: .changed),
      .scroll(x: 0.5, y: 0.5, dx: 0, dy: 0.5, phase: .momentumBegan),
      .magnify(x: 0.5, y: 0.5, amount: -0.5, phase: .ended),
      .key(keysym: Keysym.returnKey, down: false),
    ]
    let blobs: [Blob] = [
      .appIcon(path: "/System/Applications/Notes.app", png: Data([0x89, 0x50, 0x4E, 0x47])),
      .windowThumbnail(id: 4242, jpeg: Data([0xFF, 0xD8])),
      .preview(jpeg: Data()),
      .touchBarPreview(title: "新标签页", jpeg: Data([0xFF])),
    ]

    let codes = [0, 1, 1_000_000].map { UInt64($0) }
    let commitments = try [0, 19].map { round in
      let bit = try #require(Passkey.bit(round, of: code))
      return PairingCommitment(
        role: Passkey.Role.phone.rawValue, ownKey: phoneKey, peerKey: hostKey, round: round, bit: bit,
        nonce: hex(nonce), commitment: hex(Passkey.commitment(
          role: .phone, ownKey: phoneKey, peerKey: hostKey, round: round, nonce: nonce, bit: bit
        ))
      )
    }

    return Vectors(
      version: 1,
      preamble: hex(Relay.preamble),
      frames: frames.map { Frame(channel: String(describing: $0.channel), frame: hex($0.encode())) },
      messages: messages,
      inputs: inputs.map { Payload(payload: hex($0.encode())) },
      blobs: blobs.map { Payload(payload: hex($0.encode())) },
      videoPackets: [keyframe, delta].map { Payload(payload: hex($0.encode())) },
      identities: [Identity(point: hex(point), key: hex(Data(SHA256.hash(data: point))))],
      pairing: PairingVectors(
        secret: hex(secret),
        codes: codes.map { Code(index: $0, code: Pairing.code(secret: secret, index: $0)) },
        commitments: commitments
      )
    )
  }
}

private func nalUnit(_ unit: Data) -> Data {
  var data = Data()
  withUnsafeBytes(of: UInt32(unit.count).bigEndian) { data.append(contentsOf: $0) }
  data.append(unit)
  return data
}

private func canonical(_ value: some Encodable) throws -> String {
  let encoder = JSONEncoder()
  encoder.outputFormatting = .sortedKeys
  return String(decoding: try encoder.encode(value), as: UTF8.self)
}

private func hex(_ data: Data) -> String {
  data.map { String(format: "%02x", $0) }.joined()
}

private func bytes(_ hex: String) throws -> Data {
  let values = try stride(from: 0, to: hex.count, by: 2).map { offset in
    let start = hex.index(hex.startIndex, offsetBy: offset)
    return try #require(UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16))
  }
  return Data(values)
}
