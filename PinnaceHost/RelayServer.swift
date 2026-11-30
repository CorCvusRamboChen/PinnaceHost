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
/// `trust` doesn't know has to pair first: see `PinnacePairing` and `DeviceTrust`.
final class RelayServer {
  struct SessionStart: Sendable {
    var displayID: CGDirectDisplayID
    var menuBarHeight: Int
    var display: DisplayGeometry
    /// The display shows HDR, which a phone that shows HDR is then sent.
    var highDynamicRange: Bool
    var controller: Controller
    var showsWindow: Bool
  }

  private let listener: NWListener
  private let queue = DispatchQueue(label: "PinnaceHost.relay.listener")
  private let trust: DeviceTrust
  /// What the host tells the client with `key`.
  private let capabilities: @MainActor @Sendable (String) -> HostCapabilities
  /// Begins a session with a role, for the client with the key given.
  private let onBeginSession: @MainActor (UUID, SessionOptions, SessionRole, String) async throws -> SessionStart
  /// Resizes the display; `displayResized(to:)` tells every session.
  private let onResize: @MainActor (UUID, DisplayGeometry) async -> Void
  private let onEndSession: @MainActor (UUID) async -> Void
  private let onControl: @MainActor (UUID, ControlRequest, @escaping @Sendable (ControlResponse) -> Void) async -> Void
  private let onStateChange: (UInt16?, String?) -> Void
  private var sessions: [UUID: RelaySession] = [:]

  init(
    trust: DeviceTrust,
    capabilities: @escaping @MainActor @Sendable (String) -> HostCapabilities,
    onBeginSession: @escaping @MainActor (UUID, SessionOptions, SessionRole, String) async throws -> SessionStart,
    onResize: @escaping @MainActor (UUID, DisplayGeometry) async -> Void,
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

  /// Tells every stream that the display's points changed, so it crops the display anew.
  func displayChanged() {
    sessions.values.forEach { $0.displayChanged() }
  }

  /// Tells every stream, and every client, the display's new size.
  func displayResized(to geometry: DisplayGeometry) {
    sessions.values.forEach { $0.displayResized(to: geometry) }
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
      trust: trust,
      capabilities: capabilities,
      onBeginSession: { [weak self] options, role, key in
        guard let self else { throw CancellationError() }
        return try await self.onBeginSession(id, options, role, key)
      },
      onResize: { [weak self] geometry in await self?.onResize(id, geometry) },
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
  /// How far the phone is in being let in. Nothing but the next step of pairing is heard before `admitted`, and
  /// `checking` hears nothing while the Mac decides what comes next.
  private enum Admission {
    case checking
    /// `pairingRequired` went out; waiting for `requestCode`.
    case pairingOffered
    /// `enterCode` or `codeRejected` went out; waiting for the first `passkeyCommit` of an attempt.
    case awaitingCode
    /// In round `round` of an attempt at `code` (see `PinnacePasskey`), with the phone's commitment and the Mac's
    /// random value once they exist.
    case passkey(code: String, round: Int, phoneCommitment: Data?, hostNonce: Data?)
    /// `passwordRequired` went out, after the typed code passed when `paired`, else to a phone on the iCloud account;
    /// waiting for `authenticate`.
    case awaitingPassword(paired: Bool)
    /// The password is being checked.
    case finishing
    case admitted
  }

  /// The client's address, which pairing refusals are counted by.
  private let source: String
  /// This Mac's key, which goes into the pairing commitments.
  private let hostKey: String
  private let capabilities: @MainActor @Sendable (String) -> HostCapabilities
  /// Which phones may connect, and pairing with the ones that may not yet.
  private let trust: DeviceTrust
  private let onBeginSession: @MainActor @Sendable (SessionOptions, SessionRole, String) async throws -> RelayServer.SessionStart
  private let onResize: @MainActor @Sendable (DisplayGeometry) async -> Void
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
    trust: DeviceTrust,
    capabilities: @escaping @MainActor @Sendable (String) -> HostCapabilities,
    onBeginSession: @escaping @MainActor @Sendable (SessionOptions, SessionRole, String) async throws -> RelayServer.SessionStart,
    onResize: @escaping @MainActor @Sendable (DisplayGeometry) async -> Void,
    onControl: @escaping @MainActor @Sendable (ControlRequest, @escaping @Sendable (ControlResponse) -> Void) async -> Void,
    onFinished: @escaping @Sendable (Bool) -> Void
  ) {
    self.id = id
    queue = DispatchQueue(label: "PinnaceHost.relay.\(id.uuidString.prefix(8))", qos: .userInteractive)
    self.client = client
    self.source = source
    self.hostKey = hostKey
    self.capabilities = capabilities
    self.trust = trust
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
          Task { [weak self, trust, capabilities] in
            let standing = await trust.standing(of: key)
            let mayPair = await trust.isPairingOpen
            let told = await capabilities(key)
            self?.queue.async { [weak self] in self?.greet(standing: standing, mayPair: mayPair, capabilities: told) }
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

  func displayChanged() {
    queue.async { [self] in streamer?.displayChanged() }
  }

  func displayResized(to geometry: DisplayGeometry) {
    queue.async { [self] in
      guard sessionReady else { return }
      streamer?.displayResized(to: geometry)
      sendControl(.display(geometry))
    }
  }

  /// Ends a pairing still going in this connection, since its window closed: by itself, at the Mac, or because another
  /// phone paired. A phone whose password is being checked already finishes, and one on the iCloud account needs no
  /// window.
  func pairingWindowClosed() {
    queue.async { [self] in
      switch admission {
      case .pairingOffered, .awaitingCode, .passkey, .awaitingPassword(paired: true):
        // Nothing more is heard while the refusal goes out.
        admission = .checking
        sendControl(.authenticationFailed(.pairingClosed), closesAfter: true)
      case .checking, .awaitingPassword(paired: false), .finishing, .admitted:
        break
      }
    }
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
    guard frame.channel == .control, let request = try? JSONDecoder().decode(ControlRequest.self, from: frame.payload)
    else {
      log.error("Unreadable frame from \(self.id.uuidString, privacy: .public) (\(frame.payload.count) bytes)")
      return stop()
    }
    switch admission {
    case .checking, .finishing:
      return
    case .pairingOffered:
      guard case .requestCode(let deviceName) = request else { return }
      return offerCode(deviceName: deviceName)
    case .awaitingCode:
      guard case .passkeyCommit(0, let commitment) = request else { return }
      return beginCodeAttempt(phoneCommitment: commitment)
    case .passkey(let code, let round, let phoneCommitment, let hostNonce):
      return passkeyRound(request, code: code, round: round, phoneCommitment: phoneCommitment, hostNonce: hostNonce)
    case .awaitingPassword(let paired):
      switch request {
      case .authenticate(let password, let deviceName):
        return admit(password: password, deviceName: deviceName, paired: paired)
      case .requestPairing where !paired:
        return pairAnyway()
      default:
        return
      }
    case .admitted:
      break
    }
    if case .requestPairing = request, !sessionStarted { return pairAnyway() }
    if case .beginSession(let options, let role) = request { return beginSession(options, role: role) }
    if case .fetchPreview = request {
      Task { [weak self] in
        let jpeg = await ScreenPreview.capture()
        self?.queue.async { [weak self] in self?.sendControl(.preview(jpeg: jpeg)) }
      }
      return
    }
    guard sessionReady else { return }
    switch request {
    case .resizeDisplay(let pixelWidth, let pixelHeight):
      Task { [onResize] in await onResize(DisplayGeometry(pixelWidth: pixelWidth, pixelHeight: pixelHeight)) }
    case .requestKeyframe:
      streamer?.requestKeyframe()
    case .receiverReport(let report):
      streamer?.report(report)
    case .setMaxBitrate(let bitrate):
      streamer?.setMaxBitrate(bitrate)
    case .setFitsContent(let fits):
      streamer?.setFitsContent(fits)
    case .pointer, .scroll, .magnify, .key, .text:
      input.yield(request)
    default:
      Task { [weak self, onControl] in
        await onControl(request) { [weak self] in self?.send($0) }
      }
    }
  }

  private func greet(standing: DeviceTrust.Standing, mayPair: Bool, capabilities: HostCapabilities) {
    guard !stopped else { return }
    switch standing {
    case .approved:
      admission = .admitted
      sendControl(.hello(capabilities))
    case .onAccount:
      askPassword(paired: false)
    case .unknown:
      // Turned away before pairing starts, so nothing shows at the Mac and no password is heard.
      guard mayPair else { return sendControl(.authenticationFailed(.pairingClosed), closesAfter: true) }
      offerPairing()
    }
  }

  private func offerPairing() {
    admission = .pairingOffered
    sendControl(.pairingRequired)
  }

  /// A phone that doesn't know this Mac's key yet asks to pair though the Mac knows it, which needs the window too.
  private func pairAnyway() {
    admission = .checking
    Task { [weak self, trust] in
      let open = await trust.isPairingOpen
      self?.queue.async { [weak self] in
        guard let self, !stopped else { return }
        if open { return offerPairing() }
        sendControl(.authenticationFailed(.pairingClosed), closesAfter: true)
      }
    }
  }

  /// Asks for the login password, naming whose it is, so the phone can show the user's name and picture.
  private func askPassword(paired: Bool) {
    admission = .checking
    Task { [weak self] in
      let user = await DeviceTrust.currentUser()
      self?.queue.async { [weak self] in
        guard let self, !stopped, case .checking = admission else { return }
        admission = .awaitingPassword(paired: paired)
        sendControl(.passwordRequired(user))
      }
    }
  }

  /// The phone asked to pair: the Mac shows the code to type.
  private func offerCode(deviceName: String) {
    admission = .checking
    log.info("Client \(self.id.uuidString, privacy: .public) typing a code as \(deviceName, privacy: .public) from \(self.source, privacy: .public)")
    Task { [weak self, trust] in
      let failure = await trust.requestCode(deviceName: deviceName)
      self?.queue.async { [weak self] in
        guard let self, !stopped, case .checking = admission else { return }
        if let failure { return sendControl(.authenticationFailed(failure), closesAfter: true) }
        admission = .awaitingCode
        sendControl(.enterCode)
      }
    }
  }

  /// Round 0 of an attempt at the code: the Mac picks the code to check, which the attempt uses up, and commits to its
  /// first bit.
  private func beginCodeAttempt(phoneCommitment: Data) {
    admission = .checking
    Task { [weak self, trust, id] in
      let attempt = await trust.beginCodeAttempt(connection: id)
      self?.queue.async { [weak self] in
        guard let self else { return }
        guard !stopped, case .checking = admission else {
          // Gone, or the window closed meanwhile: the attempt is given up.
          if case .check = attempt { Task { [trust, id] in _ = await trust.codeAttemptFailed(connection: id) } }
          return
        }
        switch attempt {
        case .check(let code):
          commit(code: code, round: 0, phoneCommitment: phoneCommitment)
        case .tooSoon:
          admission = .awaitingCode
          sendControl(.codeRejected(.tooSoon))
        case .closed:
          sendControl(.authenticationFailed(.pairingClosed), closesAfter: true)
        case .exhausted:
          sendControl(.authenticationFailed(.tooManyAttempts), closesAfter: true)
        }
      }
    }
  }

  private func commit(code: String, round: Int, phoneCommitment: Data) {
    guard let key = peerKey, let bit = PinnacePasskey.bit(round, of: code) else { return failCodeAttempt() }
    let nonce = PinnacePairing.random(count: 16)
    admission = .passkey(code: code, round: round, phoneCommitment: phoneCommitment, hostNonce: nonce)
    sendControl(.passkeyCommit(
      round: round,
      commitment: PinnacePasskey.commitment(role: .host, ownKey: hostKey, peerKey: key, round: round, nonce: nonce, bit: bit)
    ))
  }

  /// One step of `PinnacePasskey`: the phone's commitment for `round`, or its reveal, which the Mac checks before it
  /// reveals its own. Anything else gives the attempt up.
  private func passkeyRound(
    _ request: ControlRequest, code: String, round: Int, phoneCommitment: Data?, hostNonce: Data?
  ) {
    switch request {
    case .passkeyCommit(round, let commitment) where phoneCommitment == nil:
      commit(code: code, round: round, phoneCommitment: commitment)
    case .passkeyReveal(round, let nonce):
      guard let phoneCommitment, let hostNonce, let key = peerKey, let bit = PinnacePasskey.bit(round, of: code),
            PinnacePasskey.opens(
              phoneCommitment, by: .phone, ownKey: hostKey, peerKey: key, round: round, nonce: nonce, bit: bit
            )
      else { return failCodeAttempt() }
      guard round + 1 == PinnacePasskey.rounds else {
        sendControl(.passkeyReveal(round: round, nonce: hostNonce))
        admission = .passkey(code: code, round: round + 1, phoneCommitment: nil, hostNonce: nil)
        return
      }
      // The last reveal goes out only if this is still the attempt the Mac is running: one that ran out of time was
      // counted as failed, and its code may not let anyone in.
      admission = .checking
      Task { [weak self, trust, id] in
        let passed = await trust.codeAttemptPassed(connection: id)
        self?.queue.async { [weak self] in
          guard let self, !stopped, case .checking = admission else { return }
          guard passed else { return sendControl(.authenticationFailed(.denied), closesAfter: true) }
          sendControl(.passkeyReveal(round: round, nonce: hostNonce))
          askPassword(paired: true)
        }
      }
    default:
      failCodeAttempt()
    }
  }

  /// The attempt didn't pass: its code is used up, and the phone may try the next one, unless that was the last.
  private func failCodeAttempt() {
    admission = .checking
    Task { [weak self, trust, id] in
      let exhausted = await trust.codeAttemptFailed(connection: id)
      self?.queue.async { [weak self] in
        guard let self, !stopped, case .checking = admission else { return }
        if exhausted { return sendControl(.authenticationFailed(.tooManyAttempts), closesAfter: true) }
        admission = .awaitingCode
        sendControl(.codeRejected(.wrong))
      }
    }
  }

  /// Checks the password the phone gave, and lets it in, asks again after a wrong one, or closes the connection.
  private func admit(password: String, deviceName: String, paired: Bool) {
    guard let key = peerKey else { return stop() }
    admission = .finishing
    log.info("Client \(self.id.uuidString, privacy: .public) gave the password as \(deviceName, privacy: .public) from \(self.source, privacy: .public)")
    pairingTask = Task { [weak self, trust, source, capabilities] in
      let failure = await trust.admit(
        key: key, source: source, deviceName: deviceName, password: password, paired: paired
      )
      let told = await capabilities(key)
      self?.queue.async { [weak self] in
        guard let self, !stopped else { return }
        pairingTask = nil
        switch failure {
        case nil:
          admission = .admitted
          sendControl(.hello(told))
        case .wrongPassword:
          admission = .awaitingPassword(paired: paired)
          sendControl(.passwordRejected)
        case let failure?:
          // The panel shows the codes again, for the next phone.
          if paired { Task { [trust] in await trust.passwordAbandoned() } }
          sendControl(.authenticationFailed(failure), closesAfter: true)
        }
      }
    }
  }

  private func beginSession(_ options: SessionOptions, role: SessionRole) {
    guard !sessionStarted, let key = peerKey else { return }
    sessionStarted = true
    log.info("beginSession(\(self.id.uuidString, privacy: .public)) \(options.display.pixelWidth)x\(options.display.pixelHeight) max \(options.maxBitrate) bps, \(options.maxFrameRate ?? 60) fps, 4:4:4 \(options.decodesFullChroma), HDR \(options.highDynamicRange), fits content \(options.fitsContent), \(role.rawValue, privacy: .public)")
    Task { [weak self, onBeginSession] in
      do {
        let start = try await onBeginSession(options, role, key)
        self?.queue.async { [weak self] in self?.startStreaming(start, options: options) }
      } catch {
        self?.queue.async { [weak self] in self?.sendControl(.sessionFailed("\(error)"), closesAfter: true) }
      }
    }
  }

  private func startStreaming(_ start: RelayServer.SessionStart, options: SessionOptions) {
    guard !stopped else { return }
    sessionReady = true
    sendControl(.sessionReady(display: start.display))
    sendControl(.controller(start.controller, showsWindow: start.showsWindow))
    if ScreenLock.isLocked {
      Task { [weak self] in
        let user = await DeviceTrust.currentUser()
        // Unlocked meanwhile, its `screenUnlocked` may be out already.
        self?.queue.async { [weak self] in if ScreenLock.isLocked { self?.sendControl(.screenLocked(user)) } }
      }
    }
    let streamer = ScreenStreamer(
      displayID: start.displayID,
      menuBarHeight: start.menuBarHeight,
      geometry: start.display,
      maxBitrate: options.maxBitrate,
      maxFrameRate: options.maxFrameRate ?? 60,
      fitsContent: options.fitsContent,
      fullChromaAllowed: options.decodesFullChroma,
      highDynamicRange: options.highDynamicRange && start.highDynamicRange,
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
    pairingTask = nil
    // An attempt at the code given up halfway uses its code up like a wrong one.
    if case .passkey = admission { Task { [trust, id] in _ = await trust.codeAttemptFailed(connection: id) } }
    if case .checking = admission { Task { [trust, id] in _ = await trust.codeAttemptFailed(connection: id) } }
    if case .awaitingPassword(paired: true) = admission { Task { [trust] in await trust.passwordAbandoned() } }
    streamer?.stop()
    streamer = nil
    client.stateUpdateHandler = nil
    client.cancel()
    onFinished(sessionStarted)
  }
}
