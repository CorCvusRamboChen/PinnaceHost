import CryptoKit
import Foundation
import Security

/// Pairing lets a phone and a Mac that don't know each other's keys yet make sure they are talking to each other, and
/// not to a third device between them or posing as the Mac, before the phone gives the Mac's login password.
///
/// Both ends show a six-digit code computed from both keys and a random value from each end, and the person checks
/// that the two screens agree: at the Mac by allowing the phone in, at the phone by confirming. The host commits to its
/// value before it sees the phone's, and the phone sends its own before the host reveals its, so neither end, nor a
/// device in between, can steer the code towards one it wants; a device in between gets one chance in a million.
///
/// 1. Host: `ControlResponse.pairingRequired(commitment:)`, the SHA-256 of its random value.
/// 2. Phone: `ControlRequest.pair(nonce:deviceName:)` with its own.
/// 3. Host: `ControlResponse.pairingNonce(_:)` with its value, which the phone checks against the commitment; both
///    ends show `code(...)`. The host then asks the person at the Mac, after `awaitingApproval`.
/// 4. Phone, once its person confirms the code: `ControlRequest.authenticate(password:deviceName:)`. The host checks
///    the password only after the person at the Mac allowed the phone, so a phone nobody let in can't make the Mac
///    count failed password attempts.
public enum PinnacePairing {
  /// A fresh random value for one pairing.
  public static func nonce() -> Data {
    var bytes = [UInt8](repeating: 0, count: 32)
    let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    precondition(status == errSecSuccess, "No random bytes for pairing")
    return Data(bytes)
  }

  /// What the host sends before revealing `nonce`.
  public static func commitment(to nonce: Data) -> Data {
    Data(SHA256.hash(data: nonce))
  }

  /// The code both ends show, as six digits in two groups of three, such as `042 917`.
  public static func code(hostKey: String, clientKey: String, hostNonce: Data, clientNonce: Data) -> String {
    var input = Data("pinnace-pairing-v1".utf8)
    for part in [Data(hostKey.utf8), Data(clientKey.utf8), hostNonce, clientNonce] {
      // Each part with its length first, so no two different sets of parts read the same.
      withUnsafeBytes(of: UInt32(part.count).bigEndian) { input.append(contentsOf: $0) }
      input.append(part)
    }
    let digest = Array(SHA256.hash(data: input))
    let value = digest.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) } % 1_000_000
    let digits = String(format: "%06llu", value)
    return "\(digits.prefix(3)) \(digits.suffix(3))"
  }
}
