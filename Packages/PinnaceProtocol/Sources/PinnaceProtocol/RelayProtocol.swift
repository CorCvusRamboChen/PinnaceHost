import CryptoKit
import Foundation
import Network

public enum PinnaceRelay {
  public static let defaultPort: UInt16 = 5988
  public static let headerSize = 5
  /// A 4:4:4 keyframe of a large display at a LAN bitrate runs to a few megabytes.
  public static let maxFrameSize = 16 << 20

  /// TCP wrapped in TLS keyed by the host's pairing code, so only a phone that knows the code gets through, and the
  /// screen and keystrokes cross the network encrypted.
  public static func parameters(pairingCode: String) -> NWParameters {
    let tls = NWProtocolTLS.Options()
    let key = HMAC<SHA256>.authenticationCode(for: Data("Pinnace".utf8), using: SymmetricKey(data: Data(pairingCode.utf8)))
    sec_protocol_options_add_pre_shared_key(
      tls.securityProtocolOptions,
      key.withUnsafeBytes { DispatchData(bytes: $0) } as __DispatchData,
      Data("Pinnace".utf8).withUnsafeBytes { DispatchData(bytes: $0) } as __DispatchData
    )
    sec_protocol_options_append_tls_ciphersuite(
      tls.securityProtocolOptions, tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!
    )
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    tcp.connectionTimeout = 10
    tcp.enableKeepalive = true
    tcp.keepaliveIdle = 10
    tcp.keepaliveInterval = 5
    tcp.keepaliveCount = 3
    return NWParameters(tls: tls, tcp: tcp)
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
  case beginSession(SessionOptions)
  /// Resizes the session's display, for example when the phone turns. Answered with `display`.
  case resizeDisplay(pixelWidth: Int, pixelHeight: Int)
  /// Asks for a keyframe, after the phone could not decode the stream.
  case requestKeyframe
  /// How the video arrived since the last report, sent every quarter second; the host's bitrate follows it.
  case receiverReport(ReceiverReport)
  /// Changes `SessionOptions.maxBitrate` while the session runs.
  case setMaxBitrate(Int)
  /// Presses or releases the key for an X11 keysym (see `Keysym`). Modifiers stay held until released.
  case key(keysym: UInt32, down: Bool)
  /// Types `text` with the modifiers held, as if each character were typed on the Mac's keyboard.
  case text(String)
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
  /// Moves the pointer on the session's virtual display and holds `buttons` (bit 0 left, bit 1 right, bit 2 middle).
  /// `x` and `y` run from 0 at the display's top-left to 1 at its bottom-right.
  case pointer(x: Double, y: Double, buttons: UInt8)
  /// Scrolls at a point given like `pointer`'s, the way a trackpad does: the content follows the fingers by `dx` and
  /// `dy`, fractions of the display's width and height, positive right and down. For `momentumBegan` they are the
  /// flick's velocity per second instead.
  case scroll(x: Double, y: Double, dx: Double, dy: Double, phase: ScrollGesturePhase)
  /// Chooses the item at `path` in the menu `contextMenu` announced, an index into it, then into each submenu; with nil
  /// closes it without choosing.
  case closeContextMenu(path: [Int]?)
}

/// Where a `scroll` falls in a trackpad-style gesture. Apps scroll smoothly and rubber-band only with phased events.
public enum ScrollGesturePhase: String, Codable, Hashable, Sendable {
  case began, changed, ended
  /// The glide after a flick. The phone sends only `momentumBegan`, with the velocity, and `momentumEnded` when a touch
  /// catches the glide; the host runs it in between, keeping 0.998 of the velocity every millisecond as UIScrollView does,
  /// and ends it once it slows to a stop.
  case momentumBegan, momentum, momentumEnded
}

/// Host → client control messages carried on `RelayChannel.control`.
public enum ControlResponse: Codable, Hashable, Sendable {
  /// Sent immediately when the client connects.
  case hello(HostCapabilities)
  /// Sent once the session's display exists and its video is about to start.
  case sessionReady(appliedPrivacyScreen: Bool, display: DisplayGeometry)
  /// Sent if the host cannot start the session, for example without the Screen Recording permission.
  case sessionFailed(String)
  /// The session's display after `resizeDisplay`.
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
  /// A menu opened on the phone's display, such as a context menu or a pop-up button's, with its top-left corner at
  /// `x`, `y` in fractions of the display. Answered with `closeContextMenu`.
  case contextMenu(items: [MenuItem], x: Double, y: Double)
  /// The menu `contextMenu` announced closed on the Mac.
  case contextMenuClosed
}
