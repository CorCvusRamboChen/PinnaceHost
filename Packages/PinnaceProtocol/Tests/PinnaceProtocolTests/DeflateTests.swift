import Foundation
import Testing
@testable import PinnaceProtocol

@Suite struct DeflateTests {
  @Test func compressibleControlFramesAreDeflatedAndRoundTrip() throws {
    let payload = Data(repeating: 0x61, count: 300)
    var wire = Data()
    RelayFrame.append(channel: .control, payload: payload, to: &wire)
    #expect(wire[0] == 0x01 | Relay.deflateFlag)
    #expect(wire.count < Relay.headerSize + payload.count)
    var parser = RelayFrameParser(from: .host)
    parser.append(Relay.preamble + wire)
    let frame = try #require(try parser.next())
    #expect(frame == RelayFrame(channel: .control, payload: payload))
  }

  @Test func smallControlFramesStayPlain() {
    var wire = Data()
    RelayFrame.append(channel: .control, payload: Data(repeating: 0x61, count: 255), to: &wire)
    #expect(wire[0] == 0x01)
  }

  @Test func otherChannelsStayPlain() {
    var wire = Data()
    RelayFrame.append(channel: .video, payload: Data(repeating: 0, count: 1000), to: &wire)
    #expect(wire[0] == 0x02)
  }

  @Test func deflatedPayloadsMustInflate() {
    var parser = RelayFrameParser(from: .host)
    parser.append(Relay.preamble + Data([0x81, 0, 0, 0, 3, 0xFF, 0xFF, 0xFF]))
    #expect(throws: RelayFrameError.malformedDeflate) {
      try parser.next()
    }
  }
}
