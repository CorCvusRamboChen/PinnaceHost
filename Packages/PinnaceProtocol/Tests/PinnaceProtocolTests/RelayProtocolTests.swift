import CoreGraphics
import Foundation
import PinnaceProtocol
import Testing

@Test func relayFrameRoundTripAndBatching() throws {
  var bytes = Relay.preamble
  RelayFrame.append(channel: .control, payload: Data("{}".utf8), to: &bytes)
  RelayFrame.append(channel: .video, payload: Data([0x80, 0x60, 0x00, 0x01]), to: &bytes)
  RelayFrame.append(channel: .ping, payload: Data(repeating: 1, count: 8), to: &bytes)

  var parser = RelayFrameParser()
  parser.append(bytes)

  #expect(try parser.next() == RelayFrame(channel: .control, payload: Data("{}".utf8)))
  #expect(try parser.next() == RelayFrame(channel: .video, payload: Data([0x80, 0x60, 0x00, 0x01])))
  #expect(try parser.next() == RelayFrame(channel: .ping, payload: Data(repeating: 1, count: 8)))
  #expect(try parser.next() == nil)
  #expect(parser.pendingBytes == 0)
}

@Test func relayFrameParserHandlesFragmentedInput() throws {
  let hello = ControlResponse.hello(capabilities: HostCapabilities(
    computerName: "Mac", platform: .macos, features: [.launcher, .menuBar], controller: nil
  ))
  let encoded = try Relay.preamble
    + RelayFrame.control(hello)
    + RelayFrame(channel: .video, payload: Data(repeating: 0xAB, count: 1200)).encode()

  var parser = RelayFrameParser()
  var frames: [RelayFrame] = []
  var index = encoded.startIndex
  while index < encoded.endIndex {
    let nextIndex = encoded.index(index, offsetBy: min(7, encoded.distance(from: index, to: encoded.endIndex)))
    parser.append(encoded[index..<nextIndex])
    while let frame = try parser.next() {
      frames.append(frame)
    }
    index = nextIndex
  }

  #expect(frames.count == 2)
  #expect(frames[0].channel == .control)
  #expect(try JSONDecoder().decode(ControlResponse.self, from: frames[0].payload) == hello)
  #expect(frames[1] == RelayFrame(channel: .video, payload: Data(repeating: 0xAB, count: 1200)))
}

@Test func relayParserWaitsForThePreambleAndChecksIt() throws {
  var partial = RelayFrameParser()
  partial.append(Data([0x42, 0x4E]))
  #expect(try partial.next() == nil)

  var unsupported = RelayFrameParser()
  unsupported.append(Data([0x42, 0x4E, 0x02, 0]))
  #expect(throws: RelayFrameError.unsupportedVersion(2)) {
    _ = try unsupported.next()
  }

  var flagged = RelayFrameParser()
  flagged.append(Data([0x42, 0x4E, 0x01, 0x80]))
  #expect(throws: RelayFrameError.badPreamble) {
    _ = try flagged.next()
  }

  var notPinnace = RelayFrameParser()
  notPinnace.append(Data("HTTP".utf8))
  #expect(throws: RelayFrameError.badPreamble) {
    _ = try notPinnace.next()
  }
}

@Test func relayFrameParserRejectsInvalidHeaders() {
  var unknown = RelayFrameParser()
  unknown.append(Relay.preamble + Data([99, 0, 0, 0, 0]))
  #expect(throws: RelayFrameError.unknownChannel(99)) {
    _ = try unknown.next()
  }

  var oversized = RelayFrameParser()
  let tooBig = UInt32(Relay.maxFrameSize + 1)
  var header = Relay.preamble + Data([RelayChannel.video.rawValue])
  withUnsafeBytes(of: tooBig.bigEndian) { header.append(contentsOf: $0) }
  oversized.append(header)
  #expect(throws: RelayFrameError.frameTooLarge(Relay.maxFrameSize + 1)) {
    _ = try oversized.next()
  }
}

@Test func controlMessageCodableRoundTrip() throws {
  let encoder = JSONEncoder()
  let decoder = JSONDecoder()

  let options = SessionOptions(
    display: DisplayGeometry(pixelWidth: 1200, pixelHeight: 2622), maxBitrate: 20_000_000,
    decodesFullChroma: true, highDynamicRange: true, maxFrameRate: 30, fitsContent: true,
    videoCodecs: [.hevc, .h264], audioCodecs: [.aacELD, .opus]
  )
  let requests: [ControlRequest] = [
    .beginSession(options: options, role: .observe),
    .takeControl,
    .resizeDisplay(pixelWidth: 2622, pixelHeight: 1200),
    .requestKeyframe,
    .receiverReport(report: ReceiverReport(receivedBytes: 120_000, milliseconds: 250, queueDelay: 4, capacity: 180_000_000)),
    .setMaxBitrate(bitrate: 3_000_000),
    .setFitsContent(fits: true),
    .text(text: "你好"),
    .leaveTextInput,
    .fetchMenuBar,
    .fetchMenu(processIdentifier: 501, index: 2),
    .pressMenuItem(processIdentifier: 501, path: [2, 4, 0]),
    .fetchTouchBar,
    .pressTouchBarItem(processIdentifier: 501, path: [1, 0]),
    .fetchLauncher(cachedIcons: ["/System/Applications/Notes.app"]),
    .openApp(path: "/System/Applications/Notes.app"),
    .showWindow(id: 4242, processIdentifier: 501),
    .closeWindow(id: 4242, processIdentifier: 501),
    .unlock(password: "pw"),
  ]
  for request in requests {
    #expect(try decoder.decode(ControlRequest.self, from: encoder.encode(request)) == request)
  }

  let items = [
    MenuItem(title: "新建窗口", shortcut: "⌘N"),
    MenuItem(title: "", isEnabled: false),
    MenuItem(title: "打开最近使用", submenu: [MenuItem(title: "清除菜单", isEnabled: false)]),
    MenuItem(title: "显示边栏", mark: "✓", shortcut: "⌃⌘S"),
  ]
  let responses: [ControlResponse] = [
    .hello(capabilities: HostCapabilities(computerName: "Mac", platform: .macos, features: [.launcher], controller: nil)),
    .hello(capabilities: HostCapabilities(
      computerName: "苹果盒子", platform: .windows, features: [.touchBar, .textInput, .unlock, .audio], controller: "Ann 的 iPhone"
    )),
    .sessionReady(display: DisplayGeometry(pixelWidth: 1200, pixelHeight: 2622), videoCodec: .hevc, audioCodec: .aacELD),
    .controller(controller: .you, showsWindow: true),
    .controller(controller: .other(name: "Ann 的 iPhone"), showsWindow: false),
    .controller(controller: .nobody, showsWindow: false),
    .sessionFailed(message: "需要录屏权限"),
    .display(display: DisplayGeometry(pixelWidth: 2622, pixelHeight: 1200)),
    .quality(quality: StreamQuality(bitrate: 16_000_000, framesPerSecond: 60, fullChroma: true, scale: 1, highDynamicRange: true)),
    .menuBar(menuBar: MenuBar(processIdentifier: 501, appName: "访达", titles: ["Apple", "访达", "文件"])),
    .menu(processIdentifier: 501, index: 2, items: items),
    .menuFailed(message: "需要辅助功能权限"),
    .launcher(contents: LauncherContents(
      windows: [LauncherWindow(id: 4242, processIdentifier: 501, title: "下载", appName: "访达", appPath: "/System/Library/CoreServices/Finder.app", width: 920, height: 436)],
      dock: [LauncherApp(path: "/System/Applications/Mail.app", name: "邮件", fileName: "Mail", isRunning: true, badge: "447")],
      apps: [LauncherApp(path: "/System/Applications/Notes.app", name: "备忘录", fileName: "Notes", isRunning: false)],
      notice: "需要屏幕录制权限才能显示窗口"
    )),
    .launched,
    .launchFailed(message: "找不到 Pinnace 显示器"),
    .awaitingWindow(appName: "Safari"),
    .noWindowOpened,
    .windowClosed,
    .closeFailed(message: "App 没有关闭这个窗口"),
    .touchBar(processIdentifier: 501, snapshot: TouchBarSnapshot(bundleIdentifier: "com.apple.Safari", elements: [
      TouchBarElement(role: "AXButton", title: "上一个", label: "上一个", symbol: "backward.end.fill", isPressable: true,
        isEnabled: false, frame: CGRect(x: 79, y: -1, width: 66, height: 32)),
    ])),
    .touchBarFailed(message: "这个按钮已经消失"),
    .textInputFocus(state: TextInputState(frame: CGRect(x: 0, y: 0.5, width: 1, height: 0.1), caret: nil)),
    .textInputFocus(state: nil),
    .textInputMoved(state: TextInputState(frame: CGRect(x: 0, y: 0.5, width: 1, height: 0.1), caret: CGRect(x: 0.2, y: 0.55, width: 0, height: 0.04))),
    .screenLocked(user: MacUser(name: "Ann", picture: nil, computerName: "Studio")),
    .screenUnlocked,
    .unlockFailed(reason: .stillLocked),
  ]
  for response in responses {
    #expect(try decoder.decode(ControlResponse.self, from: encoder.encode(response)) == response)
  }
  #expect(items.map(\.isSeparator) == [false, true, false, false])
}

@Test func controlWireShapesFollowTheSpec() throws {
  let encoder = JSONEncoder()
  encoder.outputFormatting = .sortedKeys
  func json(_ value: some Encodable) throws -> String {
    String(decoding: try encoder.encode(value), as: UTF8.self)
  }

  #expect(try json(ControlRequest.takeControl) == #"{"takeControl":{}}"#)
  #expect(try json(ControlResponse.screenUnlocked) == #"{"screenUnlocked":{}}"#)
  #expect(try json(ControlResponse.controller(controller: .nobody, showsWindow: false))
    == #"{"controller":{"controller":"nobody","showsWindow":false}}"#)
  #expect(try json(ControlResponse.controller(controller: .other(name: "iPad"), showsWindow: true))
    == #"{"controller":{"controller":{"other":{"name":"iPad"}},"showsWindow":true}}"#)
  #expect(try json(ControlResponse.textInputFocus(state: nil)) == #"{"textInputFocus":{}}"#)
  #expect(try json(ControlRequest.resizeDisplay(pixelWidth: 1180, pixelHeight: 2556))
    == #"{"resizeDisplay":{"pixelHeight":2556,"pixelWidth":1180}}"#)

  let capabilities = HostCapabilities(computerName: "Studio", platform: .macos, features: [.launcher, .menuBar], controller: nil)
  #expect(try json(ControlResponse.hello(capabilities: capabilities))
    == #"{"hello":{"capabilities":{"computerName":"Studio","features":["launcher","menuBar"],"platform":"macos"}}}"#)

  let rect = try json(ControlResponse.textInputMoved(state: TextInputState(
    frame: CGRect(x: 0, y: 0.5, width: 1, height: 0.1), caret: nil
  )))
  #expect(rect == #"{"textInputMoved":{"state":{"frame":{"height":0.1,"width":1,"x":0,"y":0.5}}}}"#)

  let options = SessionOptions(
    display: DisplayGeometry(pixelWidth: 1, pixelHeight: 2), maxBitrate: 3, decodesFullChroma: false,
    highDynamicRange: false, maxFrameRate: nil, fitsContent: false, videoCodecs: [.h264], audioCodecs: [.opus]
  )
  let optionsJSON = try json(options)
  #expect(!optionsJSON.contains("maxFrameRate"))
  #expect(optionsJSON.contains(#""videoCodecs":["h264"]"#))
  #expect(optionsJSON.contains(#""audioCodecs":["opus"]"#))
  #expect(try json(AudioCodec.aacELD) == #""aac-eld""#)
}

@Test func inputEventsRoundTripAndHaveTheirBytes() throws {
  let events: [InputEvent] = [
    .pointer(x: 0.25, y: 1, buttons: PointerButtons.left.rawValue),
    .scroll(x: 0.5, y: 0.5, dx: 0, dy: -0.125, phase: .changed),
    .scroll(x: 0.5, y: 0.5, dx: 0, dy: 0.5, phase: .momentumBegan),
    .magnify(x: 0.5, y: 0.5, amount: -0.5, phase: .ended),
    .key(keysym: Keysym.commandLeft, down: true),
  ]
  for event in events {
    #expect(try InputEvent(event.encode()) == event)
  }

  #expect(InputEvent.key(keysym: Keysym.commandLeft, down: true).encode() == Data([4, 0, 0, 0xFF, 0xEB, 1]))
  #expect(InputEvent.pointer(x: 0, y: 0, buttons: 0).encode() == Data([1, 0, 0, 0, 0, 0, 0, 0, 0, 0]))
  #expect(throws: WireError.malformed(.input)) {
    _ = try InputEvent(Data([9]))
  }
  #expect(throws: WireError.malformed(.input)) {
    _ = try InputEvent(Data([4, 0, 0, 0xFF, 0xEB, 2]))
  }
  #expect(throws: WireError.malformed(.input)) {
    _ = try InputEvent(Data([2, 0, 0, 0, 0]))
  }
}

@Test func blobsRoundTripAndHaveTheirBytes() throws {
  let blobs: [Blob] = [
    .appIcon(path: "/System/Applications/Notes.app", png: Data([0x89, 0x50])),
    .windowThumbnail(id: 4242, jpeg: Data([0xFF, 0xD8])),
    .preview(jpeg: Data()),
    .touchBarPreview(title: "新标签页", jpeg: Data([0xFF])),
  ]
  for blob in blobs {
    #expect(try Blob(blob.encode()) == blob)
  }

  #expect(Blob.preview(jpeg: Data([0xFF])).encode() == Data([3, 0, 0, 0xFF]))
  #expect(Blob.windowThumbnail(id: 7, jpeg: Data()).encode() == Data([2, 0, 1, 0x37]))
  #expect(throws: WireError.malformed(.blob)) {
    _ = try Blob(Data([3, 0, 1, 0x41]))
  }
  #expect(throws: WireError.malformed(.blob)) {
    _ = try Blob(Data([9, 0, 0]))
  }
  #expect(throws: WireError.malformed(.blob)) {
    _ = try Blob(Data([1, 0, 9, 0x41]))
  }
}

@Test func videoPacketRoundTrip() throws {
  let units = [Data([0x40, 0x01, 0x0C]), Data([0x42, 0x01, 0x01, 0x60]), Data([0x26, 0x01, 0xAF, 0x09])]
  let nalUnits = units.reduce(into: Data()) { data, unit in
    withUnsafeBytes(of: UInt32(unit.count).bigEndian) { data.append(contentsOf: $0) }
    data.append(unit)
  }
  let packet = VideoPacket(isKeyframe: true, sentAt: 0x0102_0304_0506_0708, nalUnits: nalUnits)
  let decoded = try #require(VideoPacket(packet.encode()))
  #expect(decoded == packet)
  #expect(decoded.units == units)
  #expect(VideoPacket(Data([1, 2, 3])) == nil)
}
