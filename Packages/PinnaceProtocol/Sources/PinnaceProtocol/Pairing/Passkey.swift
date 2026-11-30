import CryptoKit
import Foundation

/// Proves that both ends hold the same six-digit code without sending it, as Bluetooth LE Secure Connections passkey
/// entry does, with SHA-256 commitments over both TLS keys in place of its AES-CMAC over both public keys.
///
/// For each of the code's 20 bits, lowest first: the phone commits to its bit (`ControlRequest.passkeyCommit`), the Mac
/// commits to its own (`ControlResponse.passkeyCommit`), the phone reveals its random value and the Mac checks the
/// phone's commitment against its own bit, then the Mac reveals and the phone checks. Neither end reveals before the
/// other has committed, so a device in between, which can't know a bit before an end reveals it, has to guess it,
/// and is found out the first time it guesses wrong.
///
/// One code must never be checked twice, or a device in between could learn a few more of its bits each time: the Mac
/// uses each code up after one attempt (see `Pairing.CodeSchedule`), and a phone that caught the other end out
/// won't use that code again.
public enum Passkey {
  public static let rounds = 20
  /// How long the random value in a commitment is, and the commitment itself.
  public static let nonceLength = 16
  public static let commitmentLength = 32

  public enum Role: UInt8, Sendable {
    case phone = 1
    case host = 2
  }

  /// Bit `round` of `code`, lowest first; nil for anything but six digits.
  public static func bit(_ round: Int, of code: String) -> UInt8? {
    guard code.utf8.count == 6, code.utf8.allSatisfy({ (0x30...0x39).contains($0) }), let value = UInt32(code),
          (0..<rounds).contains(round)
    else { return nil }
    return UInt8((value >> UInt32(round)) & 1)
  }

  /// One end's commitment to its bit for `round`, with `ownKey` and `peerKey` as that end sees them.
  public static func commitment(
    role: Role, ownKey: String, peerKey: String, round: Int, nonce: Data, bit: UInt8
  ) -> Data {
    let input = Pairing.framed(
      "pinnace-passkey-v1",
      [Data([role.rawValue]), Data(ownKey.utf8), Data(peerKey.utf8), Data([UInt8(round), bit]), nonce]
    )
    return Data(SHA256.hash(data: input))
  }

  /// Whether the other end's `nonce` opens its `commitment` to `bit`. `ownKey` and `peerKey` are as this end sees them,
  /// and `role` is the other end's. A commitment or a nonce of another length than theirs opens nothing.
  public static func opens(
    _ commitment: Data, by role: Role, ownKey: String, peerKey: String, round: Int, nonce: Data, bit: UInt8
  ) -> Bool {
    guard commitment.count == commitmentLength, nonce.count == nonceLength else { return false }
    // The committer's own key is this end's peer.
    let expected = Self.commitment(role: role, ownKey: peerKey, peerKey: ownKey, round: round, nonce: nonce, bit: bit)
    return zip(expected, commitment).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
  }
}
