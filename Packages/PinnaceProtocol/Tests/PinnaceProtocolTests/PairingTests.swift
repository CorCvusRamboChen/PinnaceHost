import Foundation
import PinnaceProtocol
import Testing

private let hostKey = String(repeating: "ab", count: 32)
private let phoneKey = String(repeating: "cd", count: 32)

@Test func invitationNamesOnlyItsMac() {
  let invitation = PinnacePairing.Invitation.random(hostKey: hostKey)
  #expect(invitation.secret.count == PinnacePairing.Invitation.secretSize)
  #expect(invitation.fingerprint < 1 << 30)
  #expect(invitation.names(hostKey))
  #expect(!invitation.names(phoneKey))
}

@Test func invitationRoundTripsThroughTheFleet() {
  let invitation = PinnacePairing.Invitation.random(hostKey: hostKey)
  let read = PinnaceFleet.payload(of: invitation.symbols.map { Optional($0) })
  #expect(read.map { PinnacePairing.Invitation(fingerprint: $0.fingerprint, secret: $0.secret) } == invitation)
}

@Test func scanProofHoldsOnlyForTheSameSecretKeysAndEnd() {
  let secret = PinnacePairing.random(count: PinnacePairing.Invitation.secretSize)
  let proof = PinnacePairing.scanProof(by: .phone, secret: secret, hostKey: hostKey, clientKey: phoneKey)
  #expect(PinnacePairing.isValidScanProof(proof, by: .phone, secret: secret, hostKey: hostKey, clientKey: phoneKey))
  #expect(!PinnacePairing.isValidScanProof(
    proof, by: .phone, secret: PinnacePairing.random(count: 9), hostKey: hostKey, clientKey: phoneKey
  ))
  // The Mac can't answer with the phone's own proof.
  #expect(!PinnacePairing.isValidScanProof(proof, by: .host, secret: secret, hostKey: hostKey, clientKey: phoneKey))
  // A device in between presents its own key to each end.
  #expect(!PinnacePairing.isValidScanProof(proof, by: .phone, secret: secret, hostKey: hostKey, clientKey: "between"))
  #expect(!PinnacePairing.isValidScanProof(proof, by: .phone, secret: secret, hostKey: "between", clientKey: phoneKey))
}

@Test func codesAreSixDigitsAndDifferByIndex() {
  let secret = PinnacePairing.random()
  let codes = (0..<50).map { PinnacePairing.code(secret: secret, index: UInt64($0)) }
  #expect(codes.allSatisfy { $0.count == 6 && $0.allSatisfy(\.isNumber) })
  #expect(Set(codes).count > 45)
  #expect(PinnacePairing.code(secret: secret, index: 3) == PinnacePairing.code(secret: secret, index: 3))
  #expect(PinnacePairing.formatted("042917") == "042 917")
}

@Test func scheduleChangesTheCodeEveryThirtySeconds() {
  let start = Date(timeIntervalSinceReferenceDate: 1_000)
  let secret = PinnacePairing.random()
  let schedule = PinnacePairing.CodeSchedule(secret: secret, now: start)
  let first = schedule.current(at: start)
  #expect(first.code == PinnacePairing.code(secret: secret, index: 0))
  #expect(first.until == start.addingTimeInterval(30))
  #expect(schedule.current(at: start.addingTimeInterval(29)).code == first.code)
  let second = schedule.current(at: start.addingTimeInterval(30))
  #expect(second.code == PinnacePairing.code(secret: secret, index: 1))
  #expect(second.until == start.addingTimeInterval(60))
  #expect(schedule.current(at: start.addingTimeInterval(95)).until == start.addingTimeInterval(120))
}

@Test func scheduleGracesTheCodeJustReplacedForAMoment() {
  let start = Date(timeIntervalSinceReferenceDate: 1_000)
  var schedule = PinnacePairing.CodeSchedule(secret: PinnacePairing.random(), now: start)
  let old = schedule.current(at: start).code
  #expect(schedule.begin(owner: "a", at: start.addingTimeInterval(32)) == .check(code: old))
  schedule.succeed(owner: "a", at: start.addingTimeInterval(32))

  var later = PinnacePairing.CodeSchedule(secret: PinnacePairing.random(), now: start)
  let fresh = later.current(at: start.addingTimeInterval(34)).code
  #expect(later.begin(owner: "a", at: start.addingTimeInterval(34)) == .check(code: fresh))
}

@Test func scheduleTakesOneAttemptASecondAndOneAtATime() {
  let start = Date(timeIntervalSinceReferenceDate: 1_000)
  var schedule = PinnacePairing.CodeSchedule(secret: PinnacePairing.random(), now: start)
  guard case .check = schedule.begin(owner: "a", at: start) else { Issue.record("not started"); return }
  #expect(schedule.begin(owner: "b", at: start.addingTimeInterval(5)) == .tooSoon)
  schedule.fail(owner: "a", at: start.addingTimeInterval(0.2))
  #expect(schedule.begin(owner: "b", at: start.addingTimeInterval(0.5)) == .tooSoon)
  guard case .check = schedule.begin(owner: "b", at: start.addingTimeInterval(1.2)) else {
    Issue.record("not started after a second"); return
  }
}

@Test func scheduleUsesUpEveryCodeItChecks() {
  let start = Date(timeIntervalSinceReferenceDate: 1_000)
  var schedule = PinnacePairing.CodeSchedule(secret: PinnacePairing.random(), now: start)
  let shown = schedule.current(at: start).code
  #expect(schedule.begin(owner: "a", at: start) == .check(code: shown))
  schedule.fail(owner: "a", at: start.addingTimeInterval(0.1))
  let next = schedule.current(at: start.addingTimeInterval(0.1))
  #expect(schedule.index == 1)
  // A fresh code gets its whole time, and the used one is never graced.
  #expect(abs(next.until.timeIntervalSince(start) - 30.1) < 0.001)
  #expect(schedule.begin(owner: "a", at: start.addingTimeInterval(1.5)) == .check(code: next.code))
}

@Test func scheduleClosesAfterFiveFailures() {
  let start = Date(timeIntervalSinceReferenceDate: 1_000)
  var schedule = PinnacePairing.CodeSchedule(secret: PinnacePairing.random(), now: start)
  var exhausted = false
  for attempt in 0..<5 {
    let at = start.addingTimeInterval(Double(attempt) * 2)
    guard case .check = schedule.begin(owner: "x", at: at) else { Issue.record("refused \(attempt)"); return }
    exhausted = schedule.fail(owner: "x", at: at)
  }
  #expect(exhausted)
  #expect(schedule.begin(owner: "y", at: start.addingTimeInterval(60)) == .exhausted)
}

@Test func scheduleCountsAnAttemptThatNeverEnds() {
  let start = Date(timeIntervalSinceReferenceDate: 1_000)
  var schedule = PinnacePairing.CodeSchedule(secret: PinnacePairing.random(), now: start)
  _ = schedule.begin(owner: "a", at: start)
  guard case .check = schedule.begin(owner: "b", at: start.addingTimeInterval(16)) else {
    Issue.record("still blocked"); return
  }
  #expect(schedule.failures == 1)
}

@Test func passkeyRoundsPassOnlyWithTheSameCode() {
  func run(phoneCode: String, hostCode: String) -> Bool {
    for round in 0..<PinnacePasskey.rounds {
      let phoneNonce = PinnacePairing.random(count: 16)
      let hostNonce = PinnacePairing.random(count: 16)
      let phoneBit = PinnacePasskey.bit(round, of: phoneCode)!
      let hostBit = PinnacePasskey.bit(round, of: hostCode)!
      let phoneCommitment = PinnacePasskey.commitment(
        role: .phone, ownKey: phoneKey, peerKey: hostKey, round: round, nonce: phoneNonce, bit: phoneBit
      )
      let hostCommitment = PinnacePasskey.commitment(
        role: .host, ownKey: hostKey, peerKey: phoneKey, round: round, nonce: hostNonce, bit: hostBit
      )
      guard PinnacePasskey.opens(
        phoneCommitment, by: .phone, ownKey: hostKey, peerKey: phoneKey, round: round, nonce: phoneNonce, bit: hostBit
      ) else { return false }
      guard PinnacePasskey.opens(
        hostCommitment, by: .host, ownKey: phoneKey, peerKey: hostKey, round: round, nonce: hostNonce, bit: phoneBit
      ) else { return false }
    }
    return true
  }
  #expect(run(phoneCode: "042917", hostCode: "042917"))
  #expect(!run(phoneCode: "042916", hostCode: "042917"))
  #expect(!run(phoneCode: "999999", hostCode: "042917"))
}

@Test func passkeyCommitmentIsTiedToRoundRoleAndKeys() {
  let nonce = PinnacePairing.random(count: 16)
  let commitment = PinnacePasskey.commitment(role: .phone, ownKey: phoneKey, peerKey: hostKey, round: 3, nonce: nonce, bit: 1)
  #expect(PinnacePasskey.opens(commitment, by: .phone, ownKey: hostKey, peerKey: phoneKey, round: 3, nonce: nonce, bit: 1))
  #expect(!PinnacePasskey.opens(commitment, by: .phone, ownKey: hostKey, peerKey: phoneKey, round: 4, nonce: nonce, bit: 1))
  #expect(!PinnacePasskey.opens(commitment, by: .host, ownKey: hostKey, peerKey: phoneKey, round: 3, nonce: nonce, bit: 1))
  #expect(!PinnacePasskey.opens(commitment, by: .phone, ownKey: "between", peerKey: phoneKey, round: 3, nonce: nonce, bit: 1))
  #expect(PinnacePasskey.bit(0, of: "000001") == 1)
  #expect(PinnacePasskey.bit(1, of: "000001") == 0)
  #expect(PinnacePasskey.bit(19, of: "999999") == 1)
  #expect(PinnacePasskey.bit(19, of: "000001") == 0)
  #expect(PinnacePasskey.bit(0, of: "12345") == nil)
  #expect(PinnacePasskey.bit(0, of: "12a456") == nil)
}

@Test func pairingMessagesRoundTrip() throws {
  let requests: [ControlRequest] = [
    .pairScanned(proof: Data([1, 2, 3]), deviceName: "iPhone"), .requestCode(deviceName: "iPhone"),
    .passkeyCommit(round: 2, commitment: Data([4])), .passkeyReveal(round: 2, nonce: Data([5])),
    .authenticate(password: "pw", deviceName: "iPhone"), .requestPairing,
  ]
  for request in requests {
    #expect(try JSONDecoder().decode(ControlRequest.self, from: JSONEncoder().encode(request)) == request)
  }
  let responses: [ControlResponse] = [
    .pairingRequired, .scanAccepted(proof: Data([8])), .enterCode, .passkeyCommit(round: 0, commitment: Data([6])),
    .passkeyReveal(round: 19, nonce: Data([7])), .codeRejected(.wrong), .codeRejected(.tooSoon),
    .authenticationFailed(.tooManyAttempts), .authenticationFailed(.pairingClosed),
  ]
  for response in responses {
    #expect(try JSONDecoder().decode(ControlResponse.self, from: JSONEncoder().encode(response)) == response)
  }
}
