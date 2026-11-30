import Foundation
import Network
import Security

public enum PinnaceRelay {
  public static let defaultPort: UInt16 = 5988
  public static let headerSize = 5
  /// A 4:4:4 keyframe of a large display at a LAN bitrate runs to a few megabytes.
  public static let maxFrameSize = 16 << 20

  /// How Pinnace Host advertises itself on the local network, only while its pairing window is open: a phone that
  /// saved it connects by address, so only one about to pair needs to find it. Its TXT record carries `txtKey` and
  /// `txtHost`.
  public static let bonjourType = "_pinnace._tcp"
  /// The host's key, as `DeviceIdentity.key`. Anyone on the network can advertise any key, so a phone takes it only as
  /// a hint of which Mac is which, never as a reason to trust one: only the Mac's own screen tells it the key, through
  /// `PinnacePairing`.
  public static let txtKey = "key"
  /// The host's local name, such as `studio.local`, to save as its address.
  public static let txtHost = "host"

  /// TCP wrapped in TLS 1.3 where each end presents its device's key, so the screen and keystrokes cross the network
  /// encrypted, to a peer known by its key. `acceptsPeer` decides on the other end's key during the handshake. A host
  /// takes every phone there and decides once connected, so it can tell a phone it doesn't know why: see
  /// `ControlResponse.pairingRequired`.
  public static func parameters(
    identity: DeviceIdentity,
    asHost: Bool = false,
    acceptsPeer: @escaping @Sendable (String) -> Bool = { _ in true }
  ) -> NWParameters {
    let tls = NWProtocolTLS.Options()
    let options = tls.securityProtocolOptions
    sec_protocol_options_set_local_identity(options, sec_identity_create(identity.identity)!)
    sec_protocol_options_set_min_tls_protocol_version(options, .TLSv13)
    if asHost { sec_protocol_options_set_peer_authentication_required(options, true) }
    // Self-signed, so the system's own evaluation would refuse every peer.
    sec_protocol_options_set_verify_block(options, { _, trust, complete in
      let leaf = (SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue()) as? [SecCertificate])?.first
      complete(leaf.flatMap(DeviceIdentity.key(of:)).map(acceptsPeer) ?? false)
    }, .global(qos: .userInitiated))
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    tcp.connectionTimeout = 10
    tcp.enableKeepalive = true
    tcp.keepaliveIdle = 10
    tcp.keepaliveInterval = 5
    tcp.keepaliveCount = 3
    return NWParameters(tls: tls, tcp: tcp)
  }

  /// The key the other end of `connection` presented, once it is ready.
  public static func peerKey(of connection: NWConnection) -> String? {
    guard let metadata = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else {
      return nil
    }
    var leaf: SecCertificate?
    _ = sec_protocol_metadata_access_peer_certificate_chain(metadata.securityProtocolMetadata) { certificate in
      if leaf == nil { leaf = sec_certificate_copy_ref(certificate).takeRetainedValue() }
    }
    return leaf.flatMap(DeviceIdentity.key(of:))
  }
}

/// Multiplexed channels carried over the single-port 5988 relay.
public enum RelayChannel: UInt8, Sendable, Equatable {
  /// JSON-encoded `ControlRequest` / `ControlResponse` messages.
  case control = 1
  /// One `VideoPacket` per frame.
  case video = 2
  /// One AAC-ELD packet: 48 kHz stereo, 480 samples.
  case audio = 3
}

/// One encoded HEVC picture: `[flags: u8][sentAt: u64 BE][NAL units, each after its u32 BE length]`. A keyframe
/// carries the VPS, SPS and PPS before its picture.
public struct VideoPacket: Sendable, Equatable {
  public var isKeyframe: Bool
  /// The host's clock when the picture left the encoder, in microseconds. The phone compares arrivals against it to
  /// see a queue build up; the two clocks need not agree.
  public var sentAt: UInt64
  public var nalUnits: Data

  public init(isKeyframe: Bool, sentAt: UInt64, nalUnits: Data) {
    self.isKeyframe = isKeyframe
    self.sentAt = sentAt
    self.nalUnits = nalUnits
  }

  public init?(_ payload: Data) {
    guard payload.count > 9 else { return nil }
    let bytes = [UInt8](payload.prefix(9))
    isKeyframe = bytes[0] & 1 != 0
    sentAt = bytes[1...].reduce(0) { $0 << 8 | UInt64($1) }
    nalUnits = payload.dropFirst(9)
  }

  public func encode() -> Data {
    var data = Data([isKeyframe ? 1 : 0])
    Swift.withUnsafeBytes(of: sentAt.bigEndian) { data.append(contentsOf: $0) }
    return data + nalUnits
  }

  /// The NAL units without their lengths.
  public var units: [Data] {
    var units: [Data] = []
    var index = nalUnits.startIndex
    while index + 4 <= nalUnits.endIndex {
      let length = nalUnits[index..<(index + 4)].reduce(0) { $0 << 8 | Int($1) }
      guard length > 0, index + 4 + length <= nalUnits.endIndex else { break }
      units.append(Data(nalUnits[(index + 4)..<(index + 4 + length)]))
      index += 4 + length
    }
    return units
  }
}

public enum RelayFrameError: Error, Equatable, CustomStringConvertible {
  case unknownChannel(UInt8)
  case frameTooLarge(Int)

  public var description: String {
    switch self {
    case .unknownChannel(let raw): "未知中继通道：\(raw)"
    case .frameTooLarge(let size): "中继帧过大（\(size) 字节）"
    }
  }
}

/// Wire format: `[channel: u8][length: u32 BE][payload: length bytes]`.
public struct RelayFrame: Sendable, Equatable {
  public var channel: RelayChannel
  public var payload: Data

  public init(channel: RelayChannel, payload: Data) {
    self.channel = channel
    self.payload = payload
  }

  public func encode() -> Data {
    var data = Data()
    data.reserveCapacity(PinnaceRelay.headerSize + payload.count)
    Self.append(channel: channel, payload: payload, to: &data)
    return data
  }

  public static func append(channel: RelayChannel, payload: some DataProtocol, to buffer: inout Data) {
    precondition(payload.count <= PinnaceRelay.maxFrameSize, "Relay frame payload exceeds maxFrameSize")
    buffer.append(channel.rawValue)
    var length = UInt32(payload.count).bigEndian
    Swift.withUnsafeBytes(of: &length) { buffer.append(contentsOf: $0) }
    buffer.append(contentsOf: payload)
  }

  public static func control(_ message: some Encodable) throws -> Data {
    let payload = try JSONEncoder().encode(message)
    return RelayFrame(channel: .control, payload: payload).encode()
  }
}

/// Incrementally parses `RelayFrame`s from arbitrary TCP stream chunks.
public struct RelayFrameParser: Sendable {
  private var buffer = Data()
  private var offset = 0

  public init() {}

  public mutating func append(_ data: Data) {
    guard !data.isEmpty else { return }
    if offset >= buffer.count {
      buffer = data
      offset = 0
    } else {
      buffer.append(data)
    }
  }

  /// Bytes of a frame that has begun to arrive but is not complete yet.
  public var pendingBytes: Int { buffer.count - offset }

  public mutating func next() throws(RelayFrameError) -> RelayFrame? {
    let available = buffer.count - offset
    guard available >= PinnaceRelay.headerSize else { return nil }
    let base = buffer.startIndex + offset
    let rawChannel = buffer[base]
    guard let channel = RelayChannel(rawValue: rawChannel) else {
      throw .unknownChannel(rawChannel)
    }
    let length = Int(
      UInt32(buffer[base + 1]) << 24
        | UInt32(buffer[base + 2]) << 16
        | UInt32(buffer[base + 3]) << 8
        | UInt32(buffer[base + 4])
    )
    guard length <= PinnaceRelay.maxFrameSize else {
      throw .frameTooLarge(length)
    }
    let frameSize = PinnaceRelay.headerSize + length
    guard available >= frameSize else { return nil }
    let payload = Data(buffer[(base + PinnaceRelay.headerSize)..<(base + frameSize)])
    offset += frameSize
    if offset == buffer.count {
      buffer.removeAll(keepingCapacity: true)
      offset = 0
    } else if offset >= 65_536 && offset * 2 >= buffer.count {
      buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + offset))
      offset = 0
    }
    return RelayFrame(channel: channel, payload: payload)
  }
}

/// Client → host control messages carried on `RelayChannel.control`.
/// Closing the relay connection ends the session.
public enum ControlRequest: Codable, Hashable, Sendable {
  /// Answers `pairingRequired`: the Mac shows a code to type, and answers `enterCode`. `deviceName` is what the Mac
  /// shows and lists the phone as. See `PinnacePairing`.
  case requestCode(deviceName: String)
  /// The phone's commitment to bit `round` of the code its person typed, after `enterCode` or `codeRejected`; round 0
  /// starts an attempt. See `PinnacePasskey`.
  case passkeyCommit(round: Int, commitment: Data)
  /// Opens the phone's commitment for `round`, once the Mac committed to its own.
  case passkeyReveal(round: Int, nonce: Data)
  /// Answers `passwordRequired` with the Mac's login password, which the phone keeps to unlock the Mac with. Sent only
  /// to a Mac the phone knows, by the key it saved for it or from its iCloud account, or one whose commitments opened
  /// to the code typed on the phone for every round in this connection. Answered with `hello`, or with
  /// `authenticationFailed`.
  case authenticate(password: String, deviceName: String)
  /// Asks a host that greeted with `hello` or `passwordRequired` to pair anyway, before `beginSession`: the phone
  /// doesn't know the Mac's key yet, as after the Mac's identity changed, so it can't tell the Mac from a device posing
  /// as it. Answered with `pairingRequired`, or `authenticationFailed(.pairingClosed)`.
  case requestPairing
  /// Asks for a small picture of the Mac's screen as it is now, answered with `preview`. Heard once the phone is let
  /// in, with or without a session, so a phone can show its Macs' screens in its list.
  case fetchPreview
  /// Starts the session. Every session shows the same display, made at the size of the first one's phone; `role` says
  /// whether this one operates the Mac or watches.
  case beginSession(SessionOptions, role: SessionRole)
  /// Makes this session the one that operates the Mac, the one that did watching from then on. Every session is told
  /// with `controller`.
  case takeControl
  /// Resizes the display, for example when the phone turns; only the operating session's is heard. Every session is
  /// sent `display`.
  case resizeDisplay(pixelWidth: Int, pixelHeight: Int)
  /// Asks for a keyframe, after the phone could not decode the stream.
  case requestKeyframe
  /// How the video arrived since the last report, sent every quarter second; the host's bitrate follows it.
  case receiverReport(ReceiverReport)
  /// Changes `SessionOptions.maxBitrate` while the session runs.
  case setMaxBitrate(Int)
  /// Changes `SessionOptions.fitsContent` while the session runs.
  case setFitsContent(Bool)
  /// Presses or releases the key for an X11 keysym (see `Keysym`). Modifiers stay held until released.
  case key(keysym: UInt32, down: Bool)
  /// Types `text` with the modifiers held, as if each character were typed on the Mac's keyboard.
  case text(String)
  /// Takes keyboard focus out of the text input it is in, as the phone puts its keyboard away. The Mac tells where focus
  /// went with `textInputFocus`, as for any move.
  case leaveTextInput
  /// Asks for the frontmost app's menu bar once the session is ready; the host answers with `menuBar` and pushes it
  /// again whenever another app comes forward.
  case fetchMenuBar
  /// Asks for the items of top-level menu `index`, answered with `menu`.
  case fetchMenu(processIdentifier: Int32, index: Int)
  /// Chooses the item at `path` (see `MenuItem`) as if clicked.
  case pressMenuItem(processIdentifier: Int32, path: [Int])
  /// Asks for the frontmost app's Touch Bar, answered with `touchBar`; the host pushes it again whenever another app
  /// comes forward.
  case fetchTouchBar
  /// Presses the Touch Bar item at `path`: an index into the top-level items, then into each one's children. Answered
  /// with the Touch Bar as it is afterwards, or `touchBarFailed`.
  case pressTouchBarItem(processIdentifier: Int32, path: [Int])
  /// Asks for the launcher, answered with `launcher`, then `appIcon` for every app whose path is not in
  /// `cachedIcons`, and `windowThumbnail` for every window.
  case fetchLauncher(cachedIcons: [String])
  /// Opens the app at `path` and puts its window full screen on the session's display. Answered with `launched` once
  /// it is there, or `launchFailed`.
  case openApp(path: String)
  /// Brings window `id` to the session's display and puts it full screen, like `openApp`.
  case showWindow(id: UInt32, processIdentifier: Int32)
  /// Closes window `id` as its close button does. Answered with `launcher` once it closed, or `closeFailed`.
  case closeWindow(id: UInt32, processIdentifier: Int32)
  /// Unlocks the Mac's screen with its login password, typed into the lock screen once the Mac checked it. Answered
  /// with `screenUnlocked`, or `unlockFailed`.
  case unlock(password: String)
  /// Moves the pointer on the session's virtual display and holds `buttons` (bit 0 left, bit 1 right, bit 2 middle).
  /// `x` and `y` run from 0 at the display's top-left to 1 at its bottom-right.
  case pointer(x: Double, y: Double, buttons: UInt8)
  /// Scrolls at a point given like `pointer`'s, the way a trackpad does: the content follows the fingers by `dx` and
  /// `dy`, fractions of the display's width and height, positive right and down. For `momentumBegan` they are the
  /// flick's velocity per second instead.
  case scroll(x: Double, y: Double, dx: Double, dy: Double, phase: ScrollGesturePhase)
  /// Pinches at a point given like `pointer`'s, the way a trackpad does: the content grows by `amount` since the last
  /// one, 0.1 for a tenth bigger, negative for smaller.
  case magnify(x: Double, y: Double, amount: Double, phase: MagnifyPhase)
}

/// Where a `scroll` falls in a trackpad-style gesture. Apps scroll smoothly and rubber-band only with phased events.
public enum ScrollGesturePhase: String, Codable, Hashable, Sendable {
  case began, changed, ended
  /// The glide after a flick. The phone sends only `momentumBegan`, with the velocity, and `momentumEnded` when a touch
  /// catches the glide; the host runs it in between, keeping 0.998 of the velocity every millisecond as UIScrollView does,
  /// and ends it once it slows to a stop.
  case momentumBegan, momentum, momentumEnded
}

/// Where a `magnify` falls in a pinch.
public enum MagnifyPhase: String, Codable, Hashable, Sendable {
  case began, changed, ended
}

public enum AuthenticationFailure: String, Codable, Hashable, Sendable {
  case wrongPassword
  /// The code passed too late, after the window or its attempt ended, or the phone is no longer on the Mac's iCloud
  /// account.
  case denied
  /// The host isn't taking pairings or passwords for now, after too many wrong ones, the last of which may be the one
  /// just given, or the window's codes ran out (`PinnacePairing.CodeSchedule.maxFailures`); the window is closed then.
  case tooManyAttempts
  /// The host doesn't know the client and its pairing window is closed: someone has to open it at the Mac first.
  /// Sent instead of `pairingRequired`, before anything else; nothing was shown at the Mac and no password checked.
  case pairingClosed
}

/// Whose login password `ControlResponse.passwordRequired` asks for, as the phone shows it.
public struct MacUser: Codable, Hashable, Sendable {
  /// The full name, else the account name.
  public var name: String
  /// The account picture as a small JPEG, if it has one.
  public var picture: Data?
  /// The Mac's name, as `HostCapabilities.computerName`, so the phone can say whose password it asks for before
  /// `hello`.
  public var computerName: String

  public init(name: String, picture: Data?, computerName: String) {
    self.name = name
    self.picture = picture
    self.computerName = computerName
  }
}

/// Why the Mac didn't take a typed code; the phone may try again with the code the Mac shows now.
public enum CodeRejection: String, Codable, Hashable, Sendable {
  /// A bit didn't match: the code was mistyped, or had already changed. The Mac shows a new one.
  case wrong
  /// Another attempt is running, or the last one began less than a second ago. Nothing was used up.
  case tooSoon
}

/// Why `ControlRequest.unlock` left the Mac locked.
public enum UnlockFailure: String, Codable, Hashable, Sendable {
  /// The password isn't the Mac's login password; nothing was typed.
  case wrongPassword
  /// The password was typed but the screen stayed locked, as when the lock screen didn't take the keystrokes.
  case stillLocked
}

/// Host → client control messages carried on `RelayChannel.control`.
public enum ControlResponse: Codable, Hashable, Sendable {
  /// Sent when a client the host approved connects, or once its password let it in. Nothing else comes before it but
  /// pairing and the password.
  case hello(HostCapabilities)
  /// Sent instead of `hello` to a client whose key the host doesn't know, neither from the same iCloud account nor
  /// from an earlier pairing, and in answer to `requestPairing`, while the host's pairing window is open; answered
  /// with `requestCode` (see `PinnacePairing`). With the window closed the host sends
  /// `authenticationFailed(.pairingClosed)` instead and closes the connection, as it does if the window closes before
  /// the pairing ends. The host ignores every request but the next step of pairing until it sends `hello`.
  case pairingRequired
  /// Asks for the login password of `user`, the Mac's: sent instead of `hello` to a phone on the Mac's iCloud account
  /// that hasn't given it yet, and after the last `passkeyReveal` of a code that passed. Answered with `authenticate`;
  /// a phone that can't tell this Mac from a device posing as it answers `requestPairing` instead.
  case passwordRequired(MacUser)
  /// The password `authenticate` gave was wrong; the Mac waits for another, as the login window does, and makes a
  /// phone that keeps getting it wrong wait longer before checking the next.
  case passwordRejected
  /// The Mac shows a code for the phone's person to type; answered with `passkeyCommit` for round 0.
  case enterCode
  /// The Mac's commitment to bit `round` of the code it shows. See `PinnacePasskey`.
  case passkeyCommit(round: Int, commitment: Data)
  /// Opens the Mac's commitment for `round`, once the phone's opened to the Mac's bit.
  case passkeyReveal(round: Int, nonce: Data)
  /// The attempt that began with `passkeyCommit` for round 0 didn't pass; the phone may start another.
  case codeRejected(CodeRejection)
  /// Pairing didn't let the client in; the connection closes after it.
  case authenticationFailed(AuthenticationFailure)
  /// The Mac's main display as a JPEG at most 640 pixels wide, answering `fetchPreview`; empty when it can't be
  /// captured, as without the Screen Recording permission.
  case preview(jpeg: Data)
  /// Sent once the session's display exists and its video is about to start.
  case sessionReady(display: DisplayGeometry)
  /// Which session operates the Mac: sent right after `sessionReady`, and to every session whenever it changes.
  /// `showsWindow` says whether the display shows a window, for a session that just came to operate the Mac.
  case controller(Controller, showsWindow: Bool)
  /// Sent if the host cannot start the session, for example without the Screen Recording permission.
  case sessionFailed(String)
  /// The display after the operating session's `resizeDisplay`, sent to every session.
  case display(DisplayGeometry)
  /// What the video is sent as now; it changes as the bitrate follows the network.
  case quality(StreamQuality)
  /// The frontmost app's menu bar, sent on `fetchMenuBar` and whenever the frontmost app changes.
  case menuBar(MenuBar)
  /// The items of one top-level menu, answering `fetchMenu`.
  case menu(processIdentifier: Int32, index: Int, items: [MenuItem])
  /// A menu request could not be served, for example without the Accessibility permission.
  case menuFailed(String)
  /// The launcher's windows and apps, answering `fetchLauncher`.
  case launcher(LauncherContents)
  /// An app's icon as PNG, keyed by its bundle path.
  case appIcon(path: String, png: Data)
  /// A window's current contents as JPEG.
  case windowThumbnail(id: UInt32, jpeg: Data)
  /// The window `openApp` or `showWindow` asked for is full screen on the phone's display, its animation over.
  case launched
  /// `openApp` or `showWindow` could not be done.
  case launchFailed(String)
  /// `appName` took focus from the window on the phone's display, and the window it opens is coming there in its place,
  /// answered like `showWindow` with `launched` or `launchFailed`, or with `noWindowOpened` when none comes in time.
  case awaitingWindow(appName: String)
  /// The app `awaitingWindow` announced opened no new window in time, or focus went back to the phone's window.
  case noWindowOpened
  /// The window on the phone's display closed, or its app quit, and the display shows nothing.
  case windowClosed
  /// `closeWindow` could not be done, or the window is still open, as when its app asks whether to save it.
  case closeFailed(String)
  /// App `processIdentifier`'s Touch Bar, empty when it has none or it can't be read.
  case touchBar(processIdentifier: Int32, snapshot: TouchBarSnapshot)
  /// A JPEG preview of the tab titled `title` in a tab scrubber, such as Safari's, sent apart from `touchBar` so many tabs
  /// never outgrow one frame.
  case touchBarPreview(title: String, jpeg: Data)
  /// A Touch Bar press could not be done.
  case touchBarFailed(String)
  /// Focus moved into a text input on the phone's display, or out of one with nil; also sent when another app comes
  /// forward.
  case textInputFocus(TextInputState?)
  /// The insertion point of the focused input moved, as typing or a click moves it.
  case textInputMoved(TextInputState)
  /// The Mac's screen is locked, and `user`'s password unlocks it: sent right after `sessionReady` if it is, and
  /// whenever it locks.
  case screenLocked(MacUser)
  /// The Mac's screen unlocked, at the Mac or answering `unlock`.
  case screenUnlocked
  /// `unlock` didn't unlock the screen.
  case unlockFailed(UnlockFailure)
}
