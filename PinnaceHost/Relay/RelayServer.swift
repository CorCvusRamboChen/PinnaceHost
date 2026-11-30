import AppKit
import Dispatch
import Foundation
import Network
import os
import PinnaceHostKit
import PinnaceProtocol

private nonisolated let log = Logger.host("RelayServer")

/// Listens on TCP 5988, behind TLS with this Mac's key and the phone's, advertised over Bonjour, and runs one session
/// per connected phone: control messages both ways, and the session display's video and the Mac's sound out. A phone
/// `trust` doesn't know has to pair first: see `Pairing` and `DeviceTrust`.
final class RelayServer {
  struct SessionStart: Sendable {
    var displayID: CGDirectDisplayID
    var menuBarHeight: Int
    var display: DisplaySize
    /// The display shows HDR, which a phone that shows HDR is then sent.
    var highDynamicRange: Bool
    var controller: Controller
    var showsWindow: Bool
  }

  private let listener: NWListener
  private let queue = DispatchQueue(label: "PinnaceHost.relay.listener")
  private let trust: DeviceTrust
  /// What the host tells the client with `key`.
  private let capabilities: @MainActor @Sendable (String) async -> HostInfo
  /// Begins a session with a role, for the client with the key given.
  private let onBeginSession: @MainActor (UUID, SessionOptions, SessionRole, String) async throws -> SessionStart
  /// Resizes the display; `displayResized(to:)` tells every session.
  private let onResize: @MainActor (UUID, DisplaySize) async -> Void
  private let onEndSession: @MainActor (UUID) async -> Void
  private let onInput: @MainActor (UUID, RelayInput) async -> Void
  private let onControl: @MainActor (UUID, ControlRequest, Reply) async -> Void
  private let onStateChange: (UInt16?, String?) -> Void
  private var sessions: [UUID: RelaySession] = [:]
  /// The connections not let in yet, oldest first, and where each came from: see `accept(_:)`.
  private var unadmitted: [(id: UUID, source: String)] = []

  init(
    trust: DeviceTrust,
    capabilities: @escaping @MainActor @Sendable (String) async -> HostInfo,
    onBeginSession: @escaping @MainActor (UUID, SessionOptions, SessionRole, String) async throws -> SessionStart,
    onResize: @escaping @MainActor (UUID, DisplaySize) async -> Void,
    onEndSession: @escaping @MainActor (UUID) async -> Void,
    onInput: @escaping @MainActor (UUID, RelayInput) async -> Void,
    onControl: @escaping @MainActor (UUID, ControlRequest, Reply) async -> Void,
    onStateChange: @escaping (UInt16?, String?) -> Void
  ) throws {
    listener = try NWListener(
      using: Relay.parameters(identity: trust.identity, asHost: true),
      on: NWEndpoint.Port(rawValue: Relay.defaultPort)!
    )
    self.trust = trust
    self.capabilities = capabilities
    self.onBeginSession = onBeginSession
    self.onResize = onResize
    self.onEndSession = onEndSession
    self.onInput = onInput
    self.onControl = onControl
    self.onStateChange = onStateChange
  }

  func start() {
    advertise(pairing: trust.isPairingOpen)
    trust.onPairingWindowChanged = { [weak self] isOpen in
      self?.advertise(pairing: isOpen)
      if !isOpen { self?.sessions.values.forEach { $0.pairingWindowClosed() } }
    }
    listener.stateUpdateHandler = { [weak self] state in
      Task { @MainActor [weak self] in
        guard let self else { return }
        switch state {
        case .ready:
          let port = self.listener.port?.rawValue
          log.info("Relay listener ready on port \(port ?? 0, privacy: .public)")
          self.onStateChange(port, nil)
        case .failed(let error), .waiting(let error):
          log.error("Relay listener: \(error.localizedDescription, privacy: .public)")
          self.onStateChange(nil, error.localizedDescription)
        case .cancelled:
          self.onStateChange(nil, nil)
        default:
          break
        }
      }
    }
    listener.newConnectionHandler = { [weak self] incoming in
      Task { @MainActor [weak self] in self?.accept(incoming) }
    }
    listener.start(queue: queue)
  }

  func stop() {
    trust.onPairingWindowChanged = nil
    listener.stateUpdateHandler = nil
    listener.newConnectionHandler = nil
    listener.cancel()
    sessions.values.forEach { $0.cancel() }
    sessions.removeAll()
  }

  /// Advertises this Mac over Bonjour while its pairing window is open, and stops when it closes: phones that saved it
  /// connect by address, so only a phone about to pair lists it. The key tells Macs apart in a phone's list, though a
  /// phone trusts it only once it paired; the name is what it saves as the address.
  private func advertise(pairing: Bool) {
    guard pairing else {
      listener.service = nil
      return
    }
    listener.service = NWListener.Service(
      type: Relay.bonjourType,
      txtRecord: NWTXTRecord(
        [Relay.txtKey: trust.identity.key, Relay.txtHost: LocalMac.localName].compactMapValues { $0 }
      )
    )
  }

  /// Sends a control message to every client whose session is ready.
  func broadcast(_ response: ControlResponse) {
    sessions.values.forEach { $0.send(response) }
  }

  /// Sends a picture to every client whose session is ready.
  func broadcast(_ blob: Blob) {
    sessions.values.forEach { $0.send(blob) }
  }

  /// Sends a control message to session `id`'s client, if it is still connected.
  func send(_ response: ControlResponse, to id: UUID) {
    sessions[id]?.send(response)
  }

  /// Tells every stream that the display's points changed, so it crops the display anew.
  func displayChanged() {
    sessions.values.forEach { $0.displayChanged() }
  }

  /// Tells every stream, and every client, the display's new size.
  func displayResized(to geometry: DisplaySize) {
    sessions.values.forEach { $0.displayResized(to: geometry) }
  }

  private func accept(_ incoming: NWConnection) {
    let id = UUID()
    // The address without the port, which changes with every connection, so refusals from one machine add up.
    let source: String
    if case .hostPort(let host, _) = incoming.endpoint { source = "\(host)" } else { source = "\(incoming.endpoint)" }
    log.info("Accepted relay connection \(id.uuidString, privacy: .public) from \(source, privacy: .public)")
    // Anyone who reaches the port can open connections, so those not let in are few, and the oldest makes room for a
    // new one: a phone this Mac knows is let in at once and is never the one closed (`Host/Protocol/v1.md`, section 6).
    let fromSource = unadmitted.filter { $0.source == source }
    let crowded = fromSource.count >= Relay.maxUnadmittedPerSource ? fromSource.first
      : unadmitted.count >= Relay.maxUnadmitted ? unadmitted.first : nil
    if let crowded {
      log.notice("Closing unadmitted connection \(crowded.id.uuidString, privacy: .public) to make room")
      sessions[crowded.id]?.cancel()
      unadmitted.removeAll { $0.id == crowded.id }
    }
    unadmitted.append((id, source))
    let session = RelaySession(
      id: id,
      client: incoming,
      source: source,
      hostKey: trust.identity.key,
      trust: trust,
      capabilities: capabilities,
      onBeginSession: { [weak self] options, role, key in
        guard let self else { throw CancellationError() }
        return try await self.onBeginSession(id, options, role, key)
      },
      onResize: { [weak self] geometry in await self?.onResize(id, geometry) },
      onInput: { [weak self] input in await self?.onInput(id, input) },
      onControl: { [weak self] request, reply in await self?.onControl(id, request, reply) },
      onAdmitted: { [weak self] in
        Task { @MainActor [weak self] in self?.unadmitted.removeAll { $0.id == id } }
      },
      onFinished: { [weak self] started in
        Task { @MainActor [weak self] in
          guard let self else { return }
          self.unadmitted.removeAll { $0.id == id }
          self.sessions.removeValue(forKey: id)
          if started { await self.onEndSession(id) }
        }
      }
    )
    sessions[id] = session
    session.start()
  }
}
