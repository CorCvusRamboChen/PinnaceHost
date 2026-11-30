import AppKit
import Dispatch
import Foundation
import Network
import os
import PinnaceHostKit
import PinnaceProtocol

private nonisolated let log = Logger.host("RelayServer")

/// What the phone sends the Mac as input, in the order it was sent.
nonisolated enum RelayInput: Sendable {
  case event(InputEvent)
  case text(String)
}

/// How an answer to a request reaches the phone: as a control message, or as a blob, which carries a picture.
nonisolated struct Reply: Sendable {
  let control: @Sendable (ControlResponse) -> Void
  let blob: @Sendable (Blob) -> Void

  func callAsFunction(_ response: ControlResponse) { control(response) }
}

/// Queue-confined relay for one connected client.
nonisolated final class RelaySession: @unchecked Sendable {
  private enum Kind: Int, Comparable {
    case pong, control, audio, video

    static func < (lhs: Kind, rhs: Kind) -> Bool { lhs.rawValue < rhs.rawValue }
  }

  private let id: UUID
  private let queue: DispatchQueue
  private let client: NWConnection
  /// How far the phone is in being let in. Nothing but the next step of pairing is heard before `admitted`, and
  /// `checking` hears nothing while the Mac decides what comes next: a request then is a violation.
  private enum Admission {
    case checking
    /// `pairingRequired` went out; waiting for `requestCode`.
    case pairingOffered
    /// `enterCode` or `codeRejected` went out; waiting for the first `passkeyCommit` of an attempt.
    case awaitingCode
    /// In round `round` of an attempt at `code` (see `Passkey`), with the phone's commitment and the Mac's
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
  private let capabilities: @MainActor @Sendable (String) async -> HostInfo
  /// Which phones may connect, and pairing with the ones that may not yet.
  private let trust: DeviceTrust
  private let onBeginSession: @MainActor @Sendable (SessionOptions, SessionRole, String) async throws -> RelayServer.SessionStart
  private let onResize: @MainActor @Sendable (DisplaySize) async -> Void
  /// Handles a request after the session is ready; replies may come any number of times, and are dropped once the
  /// client has gone.
  private let onControl: @MainActor @Sendable (ControlRequest, Reply) async -> Void
  /// Called once the phone is let in, when it stops counting toward `Relay.maxUnadmitted`.
  private let onAdmitted: @Sendable () -> Void
  private let onFinished: @Sendable (Bool) -> Void
  /// Input is handed on by a single task, in the order it came, so a press never overtakes the move before it, nor an
  /// edit the one before it; a slow request like the launcher's never holds it up.
  private let input: AsyncStream<RelayInput>.Continuation

  private var parser = RelayFrameParser(from: .client)
  private var stopped = false
  private var admission = Admission.checking
  /// The key the client presented, once connected.
  private var peerKey: String?
  private var pairingTask: Task<Void, Never>?
  private var sessionStarted = false
  /// Set once `sessionReady` is sent: the client reads the handshake strictly in order, so nothing else may come first.
  private var sessionReady = false
  /// When a refusal that closes the connection was queued: what the phone sends after it is ignored, and the
  /// connection closes `Relay.closingTimeout` later even if the phone never takes the refusal.
  private var closingSince: ContinuousClock.Instant?
  private var streamer: ScreenStreamer?

  /// Outbound frames waiting for the connection. One is handed over at a time, control before sound before video, so
  /// a reply never waits behind the video backlog.
  private var outbox: [(data: Data, kind: Kind, closesAfter: Bool)] = []
  private var outboxBusy = false
  private var pendingVideoBytes = 0

  /// When the connection came in, which its handshake and its being let in are timed from.
  private let began = ContinuousClock.now
  /// When a frame last came in, and when one was last queued to go out, for the liveness pings (`Relay.pingAfter`).
  private var lastHeard = ContinuousClock.now
  private var lastSent = ContinuousClock.now
  private var heartbeat: DispatchSourceTimer?

  init(
    id: UUID,
    client: NWConnection,
    source: String,
    hostKey: String,
    trust: DeviceTrust,
    capabilities: @escaping @MainActor @Sendable (String) async -> HostInfo,
    onBeginSession: @escaping @MainActor @Sendable (SessionOptions, SessionRole, String) async throws -> RelayServer.SessionStart,
    onResize: @escaping @MainActor @Sendable (DisplaySize) async -> Void,
    onInput: @escaping @MainActor @Sendable (RelayInput) async -> Void,
    onControl: @escaping @MainActor @Sendable (ControlRequest, Reply) async -> Void,
    onAdmitted: @escaping @Sendable () -> Void,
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
    self.onAdmitted = onAdmitted
    self.onFinished = onFinished
    let (inputs, input) = AsyncStream.makeStream(of: RelayInput.self)
    self.input = input
    Task {
      for await item in inputs { await onInput(item) }
    }
  }

  func start() {
    queue.async { [self] in
      client.stateUpdateHandler = { [weak self] state in
        guard let self else { return }
        switch state {
        case .ready:
          // Required by the listener's TLS, so only a broken handshake leaves it out.
          guard let key = Relay.peerKey(of: client) else { return stop() }
          peerKey = key
          // First in the outbox, so ahead of the greeting: the preamble, then the bottle (`Host/Protocol/v1.md`, 3 and 4).
          enqueue(
            Relay.preamble + RelayFrame(channel: .bottle, payload: Data(Relay.bottleText.utf8)).encode(), kind: .control
          )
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
      // From the start, so a connection that never finishes its handshake is timed too.
      startHeartbeat()
    }
  }

  func send(_ response: ControlResponse) {
    queue.async { [self] in
      guard sessionReady else { return }
      sendControl(response)
    }
  }

  /// Sends a picture, once the phone may hear from the session.
  func send(_ blob: Blob) {
    queue.async { [self] in
      guard sessionReady else { return }
      sendBlob(blob)
    }
  }

  func cancel() {
    queue.async { [self] in stop() }
  }

  func displayChanged() {
    queue.async { [self] in streamer?.displayChanged() }
  }

  func displayResized(to geometry: DisplaySize) {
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
        sendControl(.authenticationFailed(reason: .pairingClosed), closesAfter: true)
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
          // Nothing more is handled once a frame ended the connection, though it came in the same read.
          while !stopped, let frame = try parser.next() {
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
    lastHeard = ContinuousClock.now
    switch frame.channel {
    case .control:
      guard let request = try? ControlRequest.decode(frame.payload) else {
        return unreadable(frame)
      }
      return handleControl(request)
    case .input:
      // Before `sessionReady` there is no screen to act on, so it is a protocol error (`Host/Protocol/v1.md`, section 4).
      guard sessionReady, let event = try? InputEvent(frame.payload) else { return unreadable(frame) }
      input.yield(.event(event))
    case .report:
      guard sessionReady, let report = try? ReceiverReport(frame.payload) else { return unreadable(frame) }
      streamer?.report(report)
    case .ping:
      // One pong waits at most, so a phone that pings without reading can't pile them up.
      let pong = RelayFrame(channel: .pong, payload: frame.payload).encode()
      guard let waiting = outbox.firstIndex(where: { $0.kind == .pong }) else { return enqueue(pong, kind: .pong) }
      outbox[waiting].data = pong
    case .pong, .bottle:
      return
    case .video, .videoPart, .audio, .blob:
      // The parser refuses these from a phone.
      return unreadable(frame)
    }
  }

  /// Pings the phone when nothing has gone out for `Relay.pingAfter`, and closes the connection when nothing has come in
  /// for `Relay.deadAfter`: the phone answers each ping with a pong, so a silent phone is gone. Both are shorter once
  /// the session is ready. It also ends a connection that outstays a limit (`Host/Protocol/v1.md`, section 6).
  private func startHeartbeat() {
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now() + 1, repeating: 1)
    timer.setEventHandler { [weak self] in self?.heartbeatTick() }
    timer.resume()
    heartbeat = timer
  }

  private func heartbeatTick() {
    let now = ContinuousClock.now
    guard peerKey != nil else {
      guard began.duration(to: now) >= .seconds(Relay.handshakeTimeout) else { return }
      log.info("Client \(self.id.uuidString, privacy: .public) didn't finish its handshake; closing")
      return stop()
    }
    if let closingSince, closingSince.duration(to: now) >= .seconds(Relay.closingTimeout) { return stop() }
    if phase == .admission, began.duration(to: now) >= .seconds(Relay.admissionTimeout) {
      log.info("Client \(self.id.uuidString, privacy: .public) wasn't let in in time; closing")
      return stop()
    }
    let deadAfter = sessionReady ? Relay.sessionDeadAfter : Relay.deadAfter
    if lastHeard.duration(to: now) >= .seconds(deadAfter) {
      log.info("Client \(self.id.uuidString, privacy: .public) silent for \(deadAfter) s; closing")
      return stop()
    }
    if lastSent.duration(to: now) >= .seconds(sessionReady ? Relay.sessionPingAfter : Relay.pingAfter) {
      enqueue(RelayFrame(channel: .ping, payload: Pairing.random(count: 8)).encode(), kind: .control)
    }
  }

  private func unreadable(_ frame: RelayFrame) {
    log.error("Unexpected or unreadable frame from \(self.id.uuidString, privacy: .public) (\(frame.payload.count) bytes)")
    stop()
  }

  /// The phase the connection is in (`Host/Protocol/v1.md`, section 6).
  private var phase: RelayPhase {
    switch admission {
    case .admitted where sessionReady: .session
    case .admitted where sessionStarted: .starting
    case .admitted: .admitted
    case .checking, .pairingOffered, .awaitingCode, .passkey, .awaitingPassword, .finishing: .admission
    }
  }

  /// A request the phase or the order of the exchange doesn't allow: the connection ends. Only the case's name is
  /// logged, since an `authenticate` carries a password.
  private func violation(_ request: ControlRequest) {
    let name = String(describing: request).prefix { $0 != "(" }
    log.error("Protocol violation from \(self.id.uuidString, privacy: .public): \(String(name), privacy: .public) in \(String(describing: self.phase), privacy: .public)")
    stop()
  }

  private func handleControl(_ request: ControlRequest) {
    // Heard after a refusal went out: ignored, so a request already on its way doesn't cut the refusal off.
    guard closingSince == nil else { return }
    guard request.phases.contains(phase) else { return violation(request) }
    switch admission {
    case .checking, .finishing:
      return violation(request)
    case .pairingOffered:
      guard case .requestCode(let deviceName) = request, Pairing.deviceName(deviceName) == deviceName else {
        return violation(request)
      }
      return offerCode(deviceName: deviceName)
    case .awaitingCode:
      guard case .passkeyCommit(0, let commitment) = request else { return violation(request) }
      return beginCodeAttempt(phoneCommitment: commitment)
    case .passkey(let code, let round, let phoneCommitment, let hostNonce):
      return passkeyRound(request, code: code, round: round, phoneCommitment: phoneCommitment, hostNonce: hostNonce)
    case .awaitingPassword(let paired):
      switch request {
      case .authenticate(let password, let deviceName) where Pairing.deviceName(deviceName) == deviceName:
        return admit(password: password, deviceName: deviceName, paired: paired)
      case .requestPairing where !paired:
        return pairAnyway()
      default:
        return violation(request)
      }
    case .admitted:
      break
    }
    if case .requestPairing = request { return pairAnyway() }
    if case .beginSession(let options, let role) = request { return beginSession(options, role: role) }
    if case .fetchPreview = request {
      Task { [weak self] in
        let jpeg = await ScreenPreview.capture()
        self?.queue.async { [weak self] in self?.sendBlob(.preview(jpeg: jpeg)) }
      }
      return
    }
    switch request {
    case .resizeDisplay(let pixelWidth, let pixelHeight):
      Task { [onResize] in await onResize(DisplaySize(width: pixelWidth, height: pixelHeight)) }
    case .requestKeyframe:
      streamer?.requestKeyframe()
    case .setMaxBitrate(let bitrate):
      streamer?.setMaxBitrate(bitrate)
    case .setFitsContent(let fits):
      streamer?.setFitsContent(fits)
    case .setAudio(let on):
      streamer?.setAudio(on)
    case .text(let text):
      input.yield(.text(text))
    default:
      let reply = Reply(control: { [weak self] in self?.send($0) }, blob: { [weak self] in self?.send($0) })
      Task { [onControl] in await onControl(request, reply) }
    }
  }

  private func greet(standing: DeviceTrust.Standing, mayPair: Bool, capabilities: HostInfo) {
    guard !stopped else { return }
    switch standing {
    case .approved:
      letIn(capabilities)
    case .onAccount:
      askPassword(paired: false)
    case .unknown:
      // Turned away before pairing starts, so nothing shows at the Mac and no password is heard.
      guard mayPair else { return sendControl(.authenticationFailed(reason: .pairingClosed), closesAfter: true) }
      offerPairing()
    }
  }

  /// Says `hello`: from here on the phone may send the longer requests of a session, and no longer counts as a
  /// connection the Mac hasn't let in.
  private func letIn(_ capabilities: HostInfo) {
    admission = .admitted
    parser.controlLimit = Relay.clientControlLimit
    onAdmitted()
    sendControl(.hello(host: capabilities))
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
        sendControl(.authenticationFailed(reason: .pairingClosed), closesAfter: true)
      }
    }
  }

  /// Asks for the login password, naming whose it is, so the phone can show the user's name and picture.
  private func askPassword(paired: Bool) {
    admission = .checking
    Task { [weak self] in
      let user = await LocalMac.user()
      self?.queue.async { [weak self] in
        guard let self, !stopped, case .checking = admission else { return }
        admission = .awaitingPassword(paired: paired)
        sendControl(.passwordRequired(user: user))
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
        if let failure { return sendControl(.authenticationFailed(reason: failure), closesAfter: true) }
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
          sendControl(.codeRejected(reason: .tooSoon))
        case .closed:
          sendControl(.authenticationFailed(reason: .pairingClosed), closesAfter: true)
        case .exhausted:
          sendControl(.authenticationFailed(reason: .tooManyAttempts), closesAfter: true)
        }
      }
    }
  }

  private func commit(code: String, round: Int, phoneCommitment: Data) {
    guard let key = peerKey, let bit = Passkey.bit(round, of: code) else {
      return failCodeAttempt("no key or bit for round \(round)")
    }
    let nonce = Pairing.random(count: Passkey.nonceLength)
    admission = .passkey(code: code, round: round, phoneCommitment: phoneCommitment, hostNonce: nonce)
    sendControl(.passkeyCommit(
      round: round,
      commitment: Passkey.commitment(role: .host, ownKey: hostKey, peerKey: key, round: round, nonce: nonce, bit: bit)
    ))
  }

  /// One step of `Passkey`: the phone's commitment for `round`, or its reveal, which the Mac checks before it
  /// reveals its own. A reveal that doesn't open its commitment is a wrong code; anything out of order is a violation.
  private func passkeyRound(
    _ request: ControlRequest, code: String, round: Int, phoneCommitment: Data?, hostNonce: Data?
  ) {
    switch request {
    case .passkeyCommit(round, let commitment) where phoneCommitment == nil:
      commit(code: code, round: round, phoneCommitment: commitment)
    case .passkeyReveal(round, let nonce) where phoneCommitment != nil:
      guard let phoneCommitment, let hostNonce, let key = peerKey, let bit = Passkey.bit(round, of: code),
            Passkey.opens(
              phoneCommitment, by: .phone, ownKey: hostKey, peerKey: key, round: round, nonce: nonce, bit: bit
            )
      else { return failCodeAttempt("the phone's commitment for round \(round) didn't open") }
      guard round + 1 == Passkey.rounds else {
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
          guard passed else { return sendControl(.authenticationFailed(reason: .denied), closesAfter: true) }
          sendControl(.passkeyReveal(round: round, nonce: hostNonce))
          askPassword(paired: true)
        }
      }
    default:
      violation(request)
    }
  }

  /// The attempt didn't pass: its code is used up, and the phone may try the next one, unless that was the last.
  private func failCodeAttempt(_ why: String) {
    log.notice("Client \(self.id.uuidString, privacy: .public) failed its code attempt: \(why, privacy: .public)")
    admission = .checking
    Task { [weak self, trust, id] in
      let exhausted = await trust.codeAttemptFailed(connection: id)
      self?.queue.async { [weak self] in
        guard let self, !stopped, case .checking = admission else { return }
        if exhausted { return sendControl(.authenticationFailed(reason: .tooManyAttempts), closesAfter: true) }
        admission = .awaitingCode
        sendControl(.codeRejected(reason: .wrong))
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
          letIn(told)
        case .wrongPassword:
          admission = .awaitingPassword(paired: paired)
          sendControl(.passwordRejected)
        case let failure?:
          // The panel shows the codes again, for the next phone.
          if paired { Task { [trust] in await trust.passwordAbandoned() } }
          sendControl(.authenticationFailed(reason: failure), closesAfter: true)
        }
      }
    }
  }

  private func beginSession(_ options: SessionOptions, role: SessionRole) {
    guard let key = peerKey else { return }
    sessionStarted = true
    // What the decoders here play: HEVC video and AAC-ELD sound, the only codecs this Mac encodes.
    guard options.videoCodecs.contains(.hevc), options.audioCodecs.contains(.aacELD) else {
      return sendControl(.sessionFailed(message: "这台设备不能解码 HEVC 视频和 AAC-ELD 声音"), closesAfter: true)
    }
    log.info("beginSession(\(self.id.uuidString, privacy: .public)) \(options.display.width)x\(options.display.height) max \(options.maxBitrate) bps, \(options.maxFPS ?? 60) fps, 4:4:4 \(options.fullChroma), HDR \(options.hdr), fits content \(options.fitsContent), audio \(options.audio), \(String(describing: role), privacy: .public)")
    Task { [weak self, onBeginSession] in
      do {
        let start = try await onBeginSession(options, role, key)
        self?.queue.async { [weak self] in self?.startStreaming(start, options: options) }
      } catch {
        self?.queue.async { [weak self] in self?.sendControl(.sessionFailed(message: "\(error)"), closesAfter: true) }
      }
    }
  }

  private func startStreaming(_ start: RelayServer.SessionStart, options: SessionOptions) {
    guard !stopped else { return }
    sessionReady = true
    sendControl(.sessionReady(display: start.display, videoCodec: .hevc, audioCodec: .aacELD))
    sendControl(.controller(start.controller, showsWindow: start.showsWindow))
    // `hello` said whether the screen was locked; a change since then wasn't sent (`Host/Protocol/v1.md`, 5.2).
    if ScreenLock.isLocked {
      Task { [weak self] in
        let user = await LocalMac.user()
        // Unlocked meanwhile, its `screenUnlocked` may be out already.
        self?.queue.async { [weak self] in if ScreenLock.isLocked { self?.sendControl(.screenLocked(user: user)) } }
      }
    } else {
      sendControl(.screenUnlocked)
    }
    let streamer = ScreenStreamer(
      displayID: start.displayID,
      menuBarHeight: start.menuBarHeight,
      geometry: start.display,
      maxBitrate: options.maxBitrate,
      maxFrameRate: options.maxFPS ?? 60,
      fitsContent: options.fitsContent,
      fullChromaAllowed: options.fullChroma,
      highDynamicRange: options.hdr && start.highDynamicRange,
      audio: options.audio,
      queue: queue,
      send: { [weak self] channel, data in
        guard let self else { return }
        // A picture goes out in parts, so sound and replies go between them rather than after a whole keyframe.
        guard channel == .video else { return enqueue(RelayFrame(channel: channel, payload: data).encode(), kind: .audio) }
        RelayFrame.video(data).forEach { enqueue($0, kind: .video) }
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
        self?.queue.async { [weak self] in self?.sendControl(.sessionFailed(message: "\(error)"), closesAfter: true) }
      }
    }
  }

  private func sendControl(_ response: ControlResponse, closesAfter: Bool = false) {
    guard let encoded = try? RelayFrame.control(response) else { return }
    if closesAfter, closingSince == nil { closingSince = .now }
    enqueue(encoded, kind: .control, closesAfter: closesAfter)
  }

  /// Blobs ride the control lane, so a picture never waits behind the video backlog.
  private func sendBlob(_ blob: Blob) {
    enqueue(RelayFrame(channel: .blob, payload: blob.encode()).encode(), kind: .control)
  }

  private func enqueue(_ data: Data, kind: Kind, closesAfter: Bool = false) {
    guard !stopped else { return }
    lastSent = ContinuousClock.now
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
    if case .passkey(_, let round, _, _) = admission {
      log.notice("Client \(self.id.uuidString, privacy: .public) went away in round \(round) of its code attempt")
    }
    if case .passkey = admission { Task { [trust, id] in _ = await trust.codeAttemptFailed(connection: id) } }
    if case .checking = admission { Task { [trust, id] in _ = await trust.codeAttemptFailed(connection: id) } }
    if case .awaitingPassword(paired: true) = admission { Task { [trust] in await trust.passwordAbandoned() } }
    heartbeat?.cancel()
    heartbeat = nil
    streamer?.stop()
    streamer = nil
    client.stateUpdateHandler = nil
    client.cancel()
    onFinished(sessionStarted)
  }
}
