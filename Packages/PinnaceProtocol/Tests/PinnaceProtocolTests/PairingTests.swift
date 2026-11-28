import Foundation
import PinnaceProtocol
import Testing

@Test func pairingCodeIsSixDigitsAndTheSameAtBothEnds() {
  let hostNonce = PinnacePairing.nonce()
  let clientNonce = PinnacePairing.nonce()
  let atHost = PinnacePairing.code(hostKey: "host", clientKey: "phone", hostNonce: hostNonce, clientNonce: clientNonce)
  let atPhone = PinnacePairing.code(hostKey: "host", clientKey: "phone", hostNonce: hostNonce, clientNonce: clientNonce)
  #expect(atHost == atPhone)
  #expect(atHost.count == 7)
  #expect(atHost.filter(\.isNumber).count == 6)
}

@Test func pairingCodeChangesWithEitherKey() {
  let hostNonce = Data(repeating: 1, count: 32)
  let clientNonce = Data(repeating: 2, count: 32)
  let code = { (host: String, client: String) in
    PinnacePairing.code(hostKey: host, clientKey: client, hostNonce: hostNonce, clientNonce: clientNonce)
  }
  // A device in between presents its own key to each end, so the two ends see different pairs of keys.
  #expect(code("real-mac", "device-between") != code("device-between", "phone"))
  #expect(code("a", "bc") != code("ab", "c"))
}

@Test func pairingCommitmentMatchesOnlyItsNonce() {
  let nonce = PinnacePairing.nonce()
  #expect(PinnacePairing.commitment(to: nonce) == PinnacePairing.commitment(to: nonce))
  #expect(PinnacePairing.commitment(to: nonce) != PinnacePairing.commitment(to: PinnacePairing.nonce()))
  #expect(nonce.count == 32)
}

@Test func pairingMessagesRoundTrip() throws {
  let requests: [ControlRequest] = [.pair(nonce: Data([1, 2, 3]), deviceName: "iPhone"), .requestPairing]
  for request in requests {
    #expect(try JSONDecoder().decode(ControlRequest.self, from: JSONEncoder().encode(request)) == request)
  }
  let responses: [ControlResponse] = [
    .pairingRequired(commitment: Data([4, 5])), .pairingNonce(Data([6])), .authenticationFailed(.tooManyAttempts),
    .authenticationFailed(.pairingClosed),
  ]
  for response in responses {
    #expect(try JSONDecoder().decode(ControlResponse.self, from: JSONEncoder().encode(response)) == response)
  }
}
