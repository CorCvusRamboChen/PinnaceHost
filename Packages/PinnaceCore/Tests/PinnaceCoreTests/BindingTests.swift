import Foundation
import PinnaceCore
import Testing

/// The Rust core as the apps will call it: a host listening on loopback, a client connecting by the host's key, and
/// frames crossing both ways from Swift's own executors.
struct BindingTests {
  @Test func framesCrossBothWays() async throws {
    let host = try Identity.generate()
    let client = try Identity.generate()
    let listener = try await Listener.bind(identity: host, port: 0)
    async let accepting = listener.accept()
    let connected = try await connect(identity: client, host: "localhost", port: listener.port(), hostKey: host.key())
    let accepted = try await accepting

    #expect(connected.carrier() == .quic)
    #expect(accepted.peerKey() == client.key())
    #expect(try await connected.recv().channel == .bottle)

    let request = Frame(channel: .control, payload: Data("hello from the phone".utf8))
    try await connected.send(frame: request)
    #expect(try await accepted.recv() == request)

    accepted.admit()
    let reply = Frame(channel: .control, payload: Data(repeating: 7, count: 300_000))
    try await accepted.send(frame: reply)
    #expect(try await connected.recv() == reply)

    async let waiting = accepted.recv()
    try await Task.sleep(for: .milliseconds(100))
    accepted.close()
    do {
      _ = try await waiting
      Issue.record("recv went on after close")
    } catch PinnaceError.Closed {}
    listener.close()
  }

  @Test func aWrongHostKeyIsRefused() async throws {
    let listener = try await Listener.bind(identity: Identity.generate(), port: 0)
    await #expect(throws: PinnaceError.self) {
      try await connect(
        identity: Identity.generate(), host: "127.0.0.1", port: listener.port(), hostKey: Identity.generate().key()
      )
    }
  }

  @Test func anIdentityComesBackFromDer() throws {
    let identity = try Identity.generate()
    let again = try Identity.fromDer(certificate: identity.certificate(), privateKey: identity.privateKey())
    #expect(again.key() == identity.key())
  }
}
