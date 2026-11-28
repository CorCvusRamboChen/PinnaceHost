import AppKit
import Dispatch
import Foundation
import Network
import os
import PinnaceHostKit
import PinnaceProtocol
import SystemConfiguration

private nonisolated let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "PinnaceHost", category: "RelayServer")

/// Listens on TCP 5988, behind TLS with this Mac's key and the phone's, advertised over Bonjour, and runs one session
/// per connected phone: control messages both ways, and the session display's video and the Mac's sound out. A phone
/// `trust` doesn't know has to give the Mac's login password first.
final class RelayServer {
  struct SessionStart: Sendable {
    var appliedPrivacyScreen: Bool
    var displayID: CGDirectDisplayID
    var display: DisplayGeometry
  }

  private let listener: NWListener
  private let queue = DispatchQueue(label: "PinnaceHost.relay.listener")
  private let trust: DeviceTrust
  private let capabilities: () -> HostCapabilities
  private let onBeginSession: @MainActor (UUID, SessionOptions) async throws -> SessionStart
  private let onResize: @MainActor (UUID, DisplayGeometry) async -> DisplayGeometry
  private let onEndSession: @MainActor (UUID) async -> Void
  private let onControl: @MainActor (UUID, ControlRequest, @escaping @Sendable (ControlResponse) -> Void) async -> Void
  private let onStateChange: (UInt16?, String?) -> Void
  private var sessions: [UUID: RelaySession] = [:]

  init(
    trust: DeviceTrust,
    capabilities: @escaping () -> HostCapabilities,
    onBeginSession: @escaping @MainActor (UUID, SessionOptions) async throws -> SessionStart,
    onResize: @escaping @MainActor (UUID, DisplayGeometry) async -> DisplayGeometry,
    onEndSession: @escaping @MainActor (UUID) async -> Void,
    onControl: @escaping @MainActor (UUID, ControlRequest, @escaping @Sendable (ControlResponse) -> Void) async -> Void,
    onStateChange: @escaping (UInt16?, String?) -> Void
  ) throws {
    listener = try NWListener(
      using: PinnaceRelay.parameters(identity: trust.identity, asHost: true),
      on: NWEndpoint.Port(rawValue: PinnaceRelay.defaultPort)!
    )
    // The key lets a phone that finds the Mac here know it before connecting; the name is what it saves as the address.
    let localName = (SCDynamicStoreCopyLocalHostName(nil) as String?).map { $0 + ".local" }
    listener.service = NWListener.Service(
      type: PinnaceRelay.bonjourType,
      txtRecord: NWTXTRecord([PinnaceRelay.txtKey: trust.identity.key, PinnaceRelay.txtHost: localName].compactMapValues { $0 })
    )
    self.trust = trust
    self.capabilities = capabilities
    self.onBeginSession = onBeginSession
    self.onResize = onResize
    self.onEndSession = onEndSession
    self.onControl = onControl
    self.onStateChange = onStateChange
  }

  func start() {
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
    listener.stateUpdateHandler = nil
    listener.newConnectionHandler = nil
    listener.cancel()
    sessions.values.forEach { $0.cancel() }
    sessions.removeAll()
  }

  /// Sends a control message to every client whose session is ready.
  func broadcast(_ response: ControlResponse) {
    sessions.values.forEach { $0.send(response) }
  }

  /// Sends a control message to session `id`'s client, if it is still connected.
  func send(_ response: ControlResponse, to id: UUID) {
    sessions[id]?.send(response)
  }

  private func accept(_ incoming: NWConnection) {
    let id = UUID()
    log.info("Accepted relay connection \(id.uuidString, privacy: .public)")
    let session = RelaySession(
      id: id,
      client: incoming,
      capabilities: capabilities(),
      trusts: { [trust] key in await trust.trusts(key) },
      admit: { [trust] key, password, deviceName, awaitingApproval in
        await trust.admit(key: key, password: password, deviceName: deviceName, awaitingApproval: awaitingApproval)
      },
      onBeginSession: { [weak self] options in
        guard let self else { throw CancellationError() }
        return try await self.onBeginSession(id, options)
      },
      onResize: { [weak self] geometry in await self?.onResize(id, geometry) ?? geometry },
      onControl: { [weak self] request, reply in await self?.onControl(id, request, reply) },
      onFinished: { [weak self] started in
        Task { @MainActor [weak self] in
          guard let self else { return }
          self.sessions.removeValue(forKey: id)
          if started { await self.onEndSession(id) }
        }
      }
    )
    sessions[id] = session
    session.start()
  }
}

/// Queue-confined relay for one connected client.
private nonisolated final class RelaySession: @unchecked Sendable {
  private enum Kind: Int, Comparable {
    case control, audio, video

    static func < (lhs: Kind, rhs: Kind) -> Bool { lhs.rawValue < rhs.rawValue }
  }

  private let id: UUID
  private let queue: DispatchQueue
  private let client: NWConnection
  /// How far the phone is in being let in. Nothing but `authenticate`, and only when asked for, is heard before
  /// `admitted`.
  private enum Admission {
    case checking
    case passwordRequired(key: String)
    case deciding
    case admitted
  }

  private let capabilities: HostCapabilities
  private let trusts: @MainActor @Sendable (String) async -> Bool
  private let admit: @MainActor @Sendable (String, String, String, @escaping @Sendable () -> Void) async
    -> AuthenticationFailure?
  private let onBeginSession: @MainActor @Sendable (SessionOptions) async throws -> RelayServer.SessionStart
  private let onResize: @MainActor @Sendable (DisplayGeometry) async -> DisplayGeometry
  /// Handles a request after the session is ready; replies may come any number of times, and are dropped once the
  /// client has gone.
  private let onControl: @MainActor @Sendable (ControlRequest, @escaping @Sendable (ControlResponse) -> Void) async -> Void
  private let onFinished: @Sendable (Bool) -> Void
  /// Pointer, scroll, key and text requests are handled one after another by a single task, so a press never overtakes
  /// the move before it, nor an edit the one before it, and a slow request like the launcher's never holds them up.
  private let input: AsyncStream<ControlRequest>.Continuation

  private var parser = RelayFrameParser()
  private var stopped = false
  private var admission = Admission.checking
  private var sessionStarted = false
  /// Set once `sessionReady` is sent: the client reads the handshake strictly in order, so nothing else may come first.
  private var sessionReady = false
  private var streamer: ScreenStreamer?

  /// Outbound frames waiting for the connection. One is handed over at a time, control before sound before video, so
  /// a reply never waits behind the video backlog.
  private var outbox: [(data: Data, kind: Kind, closesAfter: Bool)] = []
  private var outboxBusy = false
  private var pendingVideoBytes = 0

  init(
    id: UUID,
    client: NWConnection,
    capabilities: HostCapabilities,
    trusts: @escaping @MainActor @Sendable (String) async -> Bool,
    admit: @escaping @MainActor @Sendable (String, String, String, @escaping @Sendable () -> Void) async
      -> AuthenticationFailure?,
    onBeginSession: @escaping @MainActor @Sendable (SessionOptions) async throws -> RelayServer.SessionStart,
    onResize: @escaping @MainActor @Sendable (DisplayGeometry) async -> DisplayGeometry,
    onControl: @escaping @MainActor @Sendable (ControlRequest, @escaping @Sendable (ControlResponse) -> Void) async -> Void,
    onFinished: @escaping @Sendable (Bool) -> Void
  ) {
    self.id = id
    queue = DispatchQueue(label: "PinnaceHost.relay.\(id.uuidString.prefix(8))", qos: .userInteractive)
    self.client = client
    self.capabilities = capabilities
    self.trusts = trusts
    self.admit = admit
    self.onBeginSession = onBeginSession
    self.onResize = onResize
    self.onControl = onControl
    self.onFinished = onFinished
    let (requests, input) = AsyncStream.makeStream(of: ControlRequest.self)
    self.input = input
    Task { [weak self] in
      for await request in requests {
        await onControl(request) { [weak self] in self?.send($0) }
      }
    }
  }

  func start() {
    queue.async { [self] in
      client.stateUpdateHandler = { [weak self] state in
        guard let self else { return }
        switch state {
        case .ready:
          // Required by the listener's TLS, so only a broken handshake leaves it out.
          guard let key = PinnaceRelay.peerKey(of: client) else { return stop() }
          receive()
          Task { [weak self, trusts] in
            let trusted = await trusts(key)
            self?.queue.async { [weak self] in self?.greet(key: key, trusted: trusted) }
          }
        case .failed(let error):
          log.info("Client \(self.id.uuidString, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
          stop()
        case .cancelled:
          stop()
        default:
          break
        }
      }
      client.start(queue: queue)
    }
  }

  func send(_ response: ControlResponse) {
    queue.async { [self] in
      guard sessionReady else { return }
      sendControl(response)
    }
  }

  func cancel() {
    queue.async { [self] in stop() }
  }

  private func receive() {
    guard !stopped else { return }
    client.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self] data, _, isComplete, error in
      guard let self, !stopped else { return }
      if let data {
        parser.append(data)
        do throws(RelayFrameError) {
          while let frame = try parser.next() {
            handle(frame)
          }
        } catch {
          log.error("Relay frame error from \(self.id.uuidString, privacy: .public): \(error.description, privacy: .public)")
          return stop()
        }
      }
      if isComplete || error != nil { return stop() }
      receive()
    }
  }

  private func handle(_ frame: RelayFrame) {
    // Skipped rather than fatal, so a newer phone keeps working with an older host.
    guard frame.channel == .control, let request = try? JSONDecoder().decode(ControlRequest.self, from: frame.payload)
    else { return log.info("Ignoring unknown frame (\(frame.payload.count) bytes)") }
    guard case .admitted = admission else {
      guard case .passwordRequired(let key) = admission, case .authenticate(let password, let deviceName) = request
      else { return }
      return authenticate(key: key, password: password, deviceName: deviceName)
    }
    if case .beginSession(let options) = request { return beginSession(options) }
    guard sessionReady else { return }
    switch request {
    case .resizeDisplay(let pixelWidth, let pixelHeight):
      Task { [weak self, onResize] in
        let geometry = await onResize(DisplayGeometry(pixelWidth: pixelWidth, pixelHeight: pixelHeight))
        self?.queue.async { [weak self] in
          self?.streamer?.displayResized(to: geometry)
          self?.sendControl(.display(geometry))
        }
      }
    case .requestKeyframe:
      streamer?.requestKeyframe()
    case .receiverReport(let report):
      streamer?.report(report)
    case .setMaxBitrate(let bitrate):
      streamer?.setMaxBitrate(bitrate)
    case .pointer, .scroll, .key, .text, .closeContextMenu:
      input.yield(request)
    default:
      Task { [weak self, onControl] in
        await onControl(request) { [weak self] in self?.send($0) }
      }
    }
  }

  private func greet(key: String, trusted: Bool) {
    guard !stopped else { return }
    guard trusted else {
      admission = .passwordRequired(key: key)
      return sendControl(.authenticationRequired)
    }
    admission = .admitted
    sendControl(.hello(capabilities))
  }

  /// One try per connection: a wrong password closes it.
  private func authenticate(key: String, password: String, deviceName: String) {
    admission = .deciding
    log.info("Client \(self.id.uuidString, privacy: .public) authenticating as \(deviceName, privacy: .public)")
    Task { [weak self, admit, queue] in
      let failure = await admit(key, password, deviceName) { [weak self] in
        queue.async { [weak self] in self?.sendControl(.awaitingApproval) }
      }
      queue.async { [weak self] in
        guard let self, !stopped else { return }
        if let failure { return sendControl(.authenticationFailed(failure), closesAfter: true) }
        admission = .admitted
        sendControl(.hello(capabilities))
      }
    }
  }

  private func beginSession(_ options: SessionOptions) {
    guard !sessionStarted else { return }
    sessionStarted = true
    log.info("beginSession(\(self.id.uuidString, privacy: .public)) \(options.display.pixelWidth)x\(options.display.pixelHeight) max \(options.maxBitrate) bps, 4:4:4 \(options.decodesFullChroma), HDR \(options.highDynamicRange)")
    Task { [weak self, onBeginSession] in
      do {
        let start = try await onBeginSession(options)
        self?.queue.async { [weak self] in self?.startStreaming(start, options: options) }
      } catch {
        self?.queue.async { [weak self] in self?.sendControl(.sessionFailed("\(error)"), closesAfter: true) }
      }
    }
  }

  private func startStreaming(_ start: RelayServer.SessionStart, options: SessionOptions) {
    guard !stopped else { return }
    sessionReady = true
    sendControl(.sessionReady(appliedPrivacyScreen: start.appliedPrivacyScreen, display: start.display))
    let streamer = ScreenStreamer(
      displayID: start.displayID,
      geometry: start.display,
      maxBitrate: options.maxBitrate,
      fullChromaAllowed: options.decodesFullChroma,
      highDynamicRange: options.highDynamicRange,
      queue: queue,
      send: { [weak self] channel, data in
        self?.enqueue(RelayFrame(channel: channel, payload: data).encode(), kind: channel == .video ? .video : .audio)
      },
      onQuality: { [weak self] in self?.sendControl(.quality($0)) },
      backlog: { [weak self] in self?.pendingVideoBytes ?? 0 }
    )
    self.streamer = streamer
    Task { [weak self] in
      do {
        try await streamer.start()
      } catch {
        log.error("Capture failed: \(error, privacy: .public)")
        self?.queue.async { [weak self] in self?.sendControl(.sessionFailed("\(error)"), closesAfter: true) }
      }
    }
  }

  private func sendControl(_ response: ControlResponse, closesAfter: Bool = false) {
    guard let encoded = try? RelayFrame.control(response) else { return }
    enqueue(encoded, kind: .control, closesAfter: closesAfter)
  }

  private func enqueue(_ data: Data, kind: Kind, closesAfter: Bool = false) {
    guard !stopped else { return }
    if kind == .video { pendingVideoBytes += data.count }
    outbox.append((data, kind, closesAfter))
    pump()
  }

  private func pump() {
    guard !outboxBusy, !stopped,
          let index = outbox.indices.min(by: { outbox[$0].kind < outbox[$1].kind })
    else { return }
    let frame = outbox.remove(at: index)
    outboxBusy = true
    client.send(content: frame.data, completion: .contentProcessed { [weak self] error in
      guard let self else { return }
      outboxBusy = false
      if frame.kind == .video { pendingVideoBytes -= frame.data.count }
      if let error {
        log.info("Relay send failed: \(error.localizedDescription, privacy: .public)")
        return stop()
      }
      if frame.closesAfter { return stop() }
      pump()
    })
  }

  private func stop() {
    guard !stopped else { return }
    stopped = true
    input.finish()
    streamer?.stop()
    streamer = nil
    client.stateUpdateHandler = nil
    client.cancel()
    onFinished(sessionStarted)
  }
}
