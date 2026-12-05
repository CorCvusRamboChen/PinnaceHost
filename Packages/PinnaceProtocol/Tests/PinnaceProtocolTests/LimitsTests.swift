import Foundation
@testable import PinnaceProtocol
import Testing

/// What a reader refuses (`Host/Protocol/v1.md`, sections 4 and 5). The core checks the framing itself.
@Suite struct LimitsTests {
  /// An array that claims a million items but holds none is refused at once, without room set aside for them.
  @Test func arraysTakeNoRoomForItemsThatNeverCome() {
    let payload = Data([0xA1, 0x0C, 0xA1, 0x00, 0x9A, 0x00, 0x0F, 0x42, 0x40])
    #expect(throws: WireError.malformed(.control)) { try ControlRequest.decode(payload) }
    let zeros = Data([0xA1, 0x13, 0xA1, 0x00, 0x9A, 0x00, 0x03, 0xFF, 0xF0]) + Data(count: 0x3FFF0)
    #expect(throws: WireError.malformed(.control)) { try ControlRequest.decode(zeros) }
  }

  @Test func deviceNamesAreShortAndPlain() {
    #expect(Pairing.deviceName("时光的 iPhone") == "时光的 iPhone")
    #expect(Pairing.deviceName("iPad\n已验证\u{7}") == "iPad已验证")
    let long = Pairing.deviceName(String(repeating: "鸡", count: 40))
    #expect(long == String(repeating: "鸡", count: 16))
    #expect(Pairing.deviceName(String(repeating: "a", count: 100)).utf8.count == Pairing.maxDeviceNameBytes)
    // Shortened by whole characters, never through one.
    #expect(Pairing.deviceName(String(repeating: "a", count: 46) + "👨‍👩‍👧") == String(repeating: "a", count: 46))
  }

  @Test func commitmentsOpenOnlyAtTheirLengths() {
    let nonce = Data(repeating: 9, count: Passkey.nonceLength)
    let short = Data(repeating: 9, count: 8)
    let commitment = Passkey.commitment(role: .phone, ownKey: "a", peerKey: "b", round: 0, nonce: nonce, bit: 1)
    #expect(Passkey.opens(commitment, by: .phone, ownKey: "b", peerKey: "a", round: 0, nonce: nonce, bit: 1))
    let weak = Passkey.commitment(role: .phone, ownKey: "a", peerKey: "b", round: 0, nonce: short, bit: 1)
    #expect(!Passkey.opens(weak, by: .phone, ownKey: "b", peerKey: "a", round: 0, nonce: short, bit: 1))
    #expect(!Passkey.opens(commitment.prefix(31), by: .phone, ownKey: "b", peerKey: "a", round: 0, nonce: nonce, bit: 1))
  }
}
