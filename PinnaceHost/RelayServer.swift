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
/// `trust` doesn't know has to pair first: see `PinnacePairing` and `DeviceTrust.pair`.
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
    self.trust = trust
    self.capabilities = capabilities
    self.onBeginSession = onBeginSession
    self.onResize = onResize
    self.onEndSession = onEndSession
    self.onControl = onControl
    self.onStateChange = onStateChange
  }

  func start() {
    // Advertised only while new phones may pair; see `DeviceTrust.openPairingWindow()`.
    setAdvertised(trust.isPairingOpen)
    trust.onPairingWindowChange = { [weak self] open in self?.setAdvertised(open) }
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
    trust.onPairingWindowChange = nil
    listener.stateUpdateHandler = nil
    listener.newConnectionHandler = nil
    listener.cancel()
    sessions.values.forEach { $0.cancel() }
    sessions.removeAll()
  }

  /// Starts or stops advertising this Mac over Bonjour, which a listener allows while it runs. The key tells Macs apart
  /// in a phone's list, though a phone trusts it only once it paired; the name is what it saves as the address.
  private func setAdvertised(_ advertised: Bool) {
    guard advertised else {
      listener.service = nil
      return
    }
    let localName = (SCDynamicStoreCopyLocalHostName(nil) as String?).map { $0 + ".local" }
    listener.service = NWListener.Service(
      type: PinnaceRelay.bonjourType,
      txtRecord: NWTXTRecord(
        [PinnaceRelay.txtKey: trust.identity.key, PinnaceRelay.txtHost: localName].compactMapValues { $0 }
      )
    )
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
    // The address without the port, which changes with every connection, so refusals from one machine add up.
    let source: String
    if case .hostPort(let host, _) = incoming.endpoint { source = "\(host)" } else { source = "\(incoming.endpoint)" }
    log.info("Accepted relay connection \(id.uuidString, privacy: .public) from \(source, privacy: .public)")
    let session = RelaySession(
      id: id,
      client: incoming,
      source: source,
      hostKey: trust.identity.key,
      capabilities: capabilities(),
      trusts: { [trust] key in await trust.trusts(key) },
      pairingOpen: { [trust] in trust.isPairingOpen },
      pair: { [trust] key, source, deviceName, code, onAsking, password in
        await trust.pair(
          key: key, source: source, deviceName: deviceName, code: code, onAsking: onAsking, password: password
        )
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
  /// How far the phone is in being let in. Nothing but the next step of pairing is heard before `admitted`.
  private enum Admission {
    case checking
    /// `pairingRequired` went out with the commitment to `nonce`; waiting for `pair`.
    case pairingOffered(nonce: Data)
    /// The person at the Mac is deciding, and the phone's person comparing the code, before its password is checked.
    case pairing
    case admitted
  }

  /// What `DeviceTrust.pair` is given: the phone's key, its address, its name, the code, and then what to do just
  /// before the Mac asks, and how to wait for the password.
  typealias Pair = @MainActor @Sendable (
    String, String, String, String, @escaping @Sendable () -> Void, @escaping @Sendable () async -> String?
  ) async -> AuthenticationFailure?

  /// The client's address, which pairing refusals are counted by.
  private let source: String
  /// This Mac's key, which goes into the pairing code.
  private let hostKey: String
  private let capabilities: HostCapabilities
  private let trusts: @MainActor @Sendable (String) async -> Bool
  /// Whether the person at the Mac opened the pairing window; a phone the Mac doesn't know is turned away otherwise.
  private let pairingOpen: @MainActor @Sendable () -> Bool
  private let pair: Pair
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
  /// The key the client presented, once connected.
  private var peerKey: String?
  private var pairingTask: Task<Void, Never>?
  /// The password the phone sent while pairing, until `DeviceTrust.pair` asks for it, or what is waiting for it.
  private var pendingPassword: String?
  private var passwordWaiter: CheckedContinuation<String?, Never>?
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
    source: String,
    hostKey: String,
    capabilities: HostCapabilities,
    trusts: @escaping @MainActor @Sendable (String) async -> Bool,
    pairingOpen: @escaping @MainActor @Sendable () -> Bool,
    pair: @escaping Pair,
    onBeginSession: @escaping @MainActor @Sendable (SessionOptions) async throws -> RelayServer.SessionStart,
    onResize: @escaping @MainActor @Sendable (DisplayGeometry) async -> DisplayGeometry,
    onControl: @escaping @MainActor @Sendable (ControlRequest, @escaping @Sendable (ControlResponse) -> Void) async -> Void,
    onFinished: @escaping @Sendable (Bool) -> Void
  ) {
    self.id = id
    queue = DispatchQueue(label: "PinnaceHost.relay.\(id.uuidString.prefix(8))", qos: .userInteractive)
    self.client = client
    self.source = source
    self.hostKey = hostKey
    self.capabilities = capabilities
    self.trusts = trusts
    self.pairingOpen = pairingOpen
    self.pair = pair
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
          peerKey = key
          receive()
          Task { [weak self, trusts, pairingOpen] in
            let trusted = await trusts(key)
            let mayPair = await pairingOpen()
            self?.queue.async { [weak self] in self?.greet(key: key, trusted: trusted, mayPair: mayPair) }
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
    switch admission {
    case .checking:
      return
    case .pairingOffered(let nonce):
      guard case .pair(let clientNonce, let deviceName) = request else { return }
      return beginPairing(hostNonce: nonce, clientNonce: clientNonce, deviceName: deviceName)
    case .pairing:
      guard case .authenticate(let password, _) = request else { return }
      return receivePassword(password)
    case .admitted:
      break
    }
    // A phone that doesn't know this Mac's key yet asks to pair though the Mac knows it, which needs the window too.
    if case .requestPairing = request, !sessionStarted {
      admission = .checking
      Task { [weak self, pairingOpen] in
        let open = await pairingOpen()
        self?.queue.async { [weak self] in
          guard let self, !stopped else { return }
          if open { return offerPairing() }
          sendControl(.authenticationFailed(.pairingClosed), closesAfter: true)
        }
      }
      return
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

  private func greet(key: String, trusted: Bool, mayPair: Bool) {
    guard !stopped else { return }
    guard trusted else {
      // Turned away before pairing starts, so nothing shows at the Mac and no password is heard.
      guard mayPair else { return sendControl(.authenticationFailed(.pairingClosed), closesAfter: true) }
      return offerPairing()
    }
    admission = .admitted
    sendControl(.hello(capabilities))
  }

  /// Step 1 of `PinnacePairing`.
  private func offerPairing() {
    let nonce = PinnacePairing.nonce()
    admission = .pairingOffered(nonce: nonce)
    sendControl(.pairingRequired(commitment: PinnacePairing.commitment(to: nonce)))
  }

  /// Step 3 of `PinnacePairing` and what follows, once per connection: any refusal closes it.
  private func beginPairing(hostNonce: Data, clientNonce: Data, deviceName: String) {
    guard let key = peerKey else { return stop() }
    admission = .pairing
    let code = PinnacePairing.code(hostKey: hostKey, clientKey: key, hostNonce: hostNonce, clientNonce: clientNonce)
    log.info("Client \(self.id.uuidString, privacy: .public) pairing as \(deviceName, privacy: .public) from \(self.source, privacy: .public)")
    pairingTask = Task { [weak self, pair, queue, source] in
      let failure = await pair(key, source, deviceName, code, { [weak self] in
        queue.async { [weak self] in self?.sendControl(.pairingNonce(hostNonce)) }
      }, { [weak self] in
        await self?.awaitPassword()
      })
      queue.async { [weak self] in
        guard let self, !stopped else { return }
        pairingTask = nil
        if let failure { return sendControl(.authenticationFailed(failure), closesAfter: true) }
        admission = .admitted
        sendControl(.hello(capabilities))
      }
    }
  }

  /// Only the first password counts: one try per connection.
  private func receivePassword(_ password: String) {
    if let passwordWaiter {
      self.passwordWaiter = nil
      passwordWaiter.resume(returning: password)
    } else {
      pendingPassword = pendingPassword ?? password
    }
  }

  /// The password the phone sends once its person confirmed the code; nil if the connection ends first, or after two
  /// minutes, so a phone that never answers doesn't hold up other pairings.
  private func awaitPassword() async -> String? {
    await withCheckedContinuation { continuation in
      queue.async { [self] in
        if stopped { return continuation.resume(returning: nil) }
        if let password = pendingPassword {
          pendingPassword = nil
          return continuation.resume(returning: password)
        }
        passwordWaiter = continuation
        queue.asyncAfter(deadline: .now() + 120) { [weak self] in
          guard let self, let passwordWaiter else { return }
          self.passwordWaiter = nil
          passwordWaiter.resume(returning: nil)
        }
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
    // Closes the Mac's question, if it is still up, and gives up waiting for the password.
    pairingTask?.cancel()
    pairingTask = nil
    passwordWaiter?.resume(returning: nil)
    passwordWaiter = nil
    pendingPassword = nil
    streamer?.stop()
    streamer = nil
    client.stateUpdateHandler = nil
    client.cancel()
    onFinished(sessionStarted)
  }
}
