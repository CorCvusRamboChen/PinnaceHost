import Foundation
import PinnaceProtocol
import Testing

@Test func relayFrameRoundTripAndBatching() throws {
  var wire = Data()
  RelayFrame.append(channel: .control, payload: Data("{}".utf8), to: &wire)
  RelayFrame.append(channel: .video, payload: Data([0x80, 0x60, 0x00, 0x01]), to: &wire)
  RelayFrame.append(channel: .audio, payload: Data(), to: &wire)

  var parser = RelayFrameParser()
  parser.append(wire)

  #expect(try parser.next() == RelayFrame(channel: .control, payload: Data("{}".utf8)))
  #expect(try parser.next() == RelayFrame(channel: .video, payload: Data([0x80, 0x60, 0x00, 0x01])))
  #expect(try parser.next() == RelayFrame(channel: .audio, payload: Data()))
  #expect(try parser.next() == nil)
}

@Test func relayFrameParserHandlesFragmentedInput() throws {
  let encoded = try RelayFrame.control(ControlResponse.hello(HostCapabilities(computerName: "Mac", controller: nil)))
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
  let response = try JSONDecoder().decode(ControlResponse.self, from: frames[0].payload)
  #expect(response == .hello(HostCapabilities(computerName: "Mac", controller: nil)))
  #expect(frames[1] == RelayFrame(channel: .video, payload: Data(repeating: 0xAB, count: 1200)))
}

@Test func relayFrameParserRejectsInvalidHeaders() {
  var unknown = RelayFrameParser()
  unknown.append(Data([99, 0, 0, 0, 0]))
  #expect(throws: RelayFrameError.unknownChannel(99)) {
    _ = try unknown.next()
  }

  var oversized = RelayFrameParser()
  let tooBig = UInt32(PinnaceRelay.maxFrameSize + 1)
  var header = Data([RelayChannel.video.rawValue])
  withUnsafeBytes(of: tooBig.bigEndian) { header.append(contentsOf: $0) }
  oversized.append(header)
  #expect(throws: RelayFrameError.frameTooLarge(PinnaceRelay.maxFrameSize + 1)) {
    _ = try oversized.next()
  }
}

@Test func controlMessageCodableRoundTrip() throws {
  let encoder = JSONEncoder()
  let decoder = JSONDecoder()

  let requests: [ControlRequest] = [
    .beginSession(SessionOptions(
      display: DisplayGeometry(pixelWidth: 1200, pixelHeight: 2622), maxBitrate: 20_000_000,
      decodesFullChroma: true, highDynamicRange: true, maxFrameRate: 30, fitsContent: true
    ), role: .observe),
    .takeControl,
    .resizeDisplay(pixelWidth: 2622, pixelHeight: 1200),
    .requestKeyframe,
    .receiverReport(ReceiverReport(receivedBytes: 120_000, milliseconds: 250, queueDelay: 4, capacity: 180_000_000)),
    .setMaxBitrate(3_000_000),
    .setFitsContent(true),
    .key(keysym: Keysym.commandLeft, down: true),
    .text("你好"),
    .fetchMenuBar,
    .fetchMenu(processIdentifier: 501, index: 2),
    .pressMenuItem(processIdentifier: 501, path: [2, 4, 0]),
    .fetchLauncher(cachedIcons: ["/System/Applications/Notes.app"]),
    .openApp(path: "/System/Applications/Notes.app"),
    .showWindow(id: 4242, processIdentifier: 501),
    .closeWindow(id: 4242, processIdentifier: 501),
    .pointer(x: 0.25, y: 1, buttons: 1),
    .scroll(x: 0.5, y: 0.5, dx: 0, dy: -0.0125, phase: .changed),
    .magnify(x: 0.5, y: 0.5, amount: -0.04, phase: .changed),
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
    .hello(HostCapabilities(computerName: "Mac", controller: nil)),
    .hello(HostCapabilities(computerName: "苹果盒子", controller: "Ann 的 iPhone")),
    .sessionReady(display: DisplayGeometry(pixelWidth: 1200, pixelHeight: 2622)),
    .controller(.you, showsWindow: true),
    .controller(.other(name: "Ann 的 iPhone"), showsWindow: false),
    .controller(.nobody, showsWindow: false),
    .sessionFailed("需要录屏权限"),
    .display(DisplayGeometry(pixelWidth: 2622, pixelHeight: 1200)),
    .quality(StreamQuality(bitrate: 16_000_000, framesPerSecond: 60, fullChroma: true, scale: 1, highDynamicRange: true)),
    .menuBar(MenuBar(processIdentifier: 501, appName: "访达", titles: ["Apple", "访达", "文件"])),
    .menu(processIdentifier: 501, index: 2, items: items),
    .menuFailed("需要辅助功能权限"),
    .launcher(LauncherContents(
      windows: [LauncherWindow(id: 4242, processIdentifier: 501, title: "下载", appName: "访达", appPath: "/System/Library/CoreServices/Finder.app", width: 920, height: 436)],
      dock: [LauncherApp(path: "/System/Applications/Mail.app", name: "邮件", fileName: "Mail", isRunning: true, badge: "447")],
      apps: [LauncherApp(path: "/System/Applications/Notes.app", name: "备忘录", fileName: "Notes", isRunning: false)],
      notice: "需要屏幕录制权限才能显示窗口"
    )),
    .appIcon(path: "/System/Applications/Notes.app", png: Data([0x89, 0x50, 0x4E, 0x47])),
    .windowThumbnail(id: 4242, jpeg: Data([0xFF, 0xD8, 0xFF])),
    .launchFailed("找不到 Pinnace 显示器"),
    .windowClosed,
    .closeFailed("App 没有关闭这个窗口"),
  ]
  for response in responses {
    #expect(try decoder.decode(ControlResponse.self, from: encoder.encode(response)) == response)
  }
  #expect(items.map(\.isSeparator) == [false, true, false, false])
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
