import AVFoundation
import CoreMedia
import Foundation
import os
import PinnaceProtocol
@preconcurrency import ScreenCaptureKit
import VideoToolbox

private let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "PinnaceHost", category: "ScreenStreamer")

/// Streams one display to a phone: captures it with ScreenCaptureKit, without the pointer, encodes it as low-latency
/// HEVC, and follows the network with the bitrate.
///
/// The bitrate is what the link is believed to carry, not what the picture needs now, so a sudden scroll is sent as
/// sharp as the link allows. It starts at the most the phone allows: the first keyframe, large as it is, shows how fast
/// the link really is, and the bitrate goes straight there. It holds while the screen is still, drops in one step to the
/// link's measured speed once frames queue, and rises whenever a large frame, such as a still screen's sharper passes,
/// shows room. The frame rate follows the bitrate; the video's size and chroma only step down once it has stayed low. For a phone with an HDR screen the video is HDR10, 10-bit Display P3 with PQ, as
/// ScreenCaptureKit's canonical HDR capture gives it. Everything runs on `queue`, the session's own, which callers
/// must be on too.
public final class ScreenStreamer: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
  private static let minimumBitrate = 400_000

  private let displayID: CGDirectDisplayID
  /// The menu bar at the display's top, which the stream leaves out; see `VirtualDisplay.menuBarHeight`. The strip at
  /// the bottom is left out too, see `VirtualDisplay.dockStrip`.
  private let menuBarHeight: Int
  private let queue: DispatchQueue
  private let send: (RelayChannel, Data) -> Void
  private let onQuality: (StreamQuality) -> Void
  /// Video bytes the session has yet to hand to the network.
  private let backlog: () -> Int
  private var stream: SCStream?
  /// `stop()` was called, maybe before the capture had started.
  private var isStopped = false
  private var geometry: DisplayGeometry
  private var maxBitrate: Int
  /// The most frames a second the phone wants, at most the capture's 60.
  private let maxFrameRate: Int
  /// Send only what the picture needs; see `SessionOptions.fitsContent`.
  private var fitsContent: Bool
  /// The picture has been using all the bitrate allows, as a video or a game does, so it gets 30 frames a second, each
  /// with twice the bits, rather than 60. Text and scrolling need far less and keep 60.
  private var busy = false
  /// The video sent since `start`, which tells whether the picture needs all the bitrate.
  private var sent = (start: ContinuousClock.now, bytes: 0)
  /// The phone decodes 4:4:4.
  private let fullChromaAllowed: Bool
  private let highDynamicRange: Bool
  private var quality: StreamQuality
  private var encoder: VTCompressionSession?
  private var encoderFormat: (width: Int, height: Int, pixelFormat: OSType)?
  private var audio: AudioEncoder?
  /// The newest captured frame not yet encoded, held back while the network catches up.
  private var pending: CVPixelBuffer?
  /// The last frame encoded, encoded again a few times once the screen stops changing, each pass sharper than the
  /// one before at the same bitrate.
  private var last: (frame: CVPixelBuffer, time: ContinuousClock.Instant, passes: Int)?
  private var encoding = 0
  /// When the last frame went to the encoder. Capture always runs at 60 frames a second, and a lower rate is kept by
  /// skipping frames here: changing the capture's rate stalls its queue, which is the session's, for up to 100 ms.
  private var lastEncode = ContinuousClock.now - .seconds(1)
  private var needsKeyframe = true
  private var lastCut = ContinuousClock.now - .seconds(10)
  /// When the video's size or chroma last changed. Each change restarts the capture, which holds frames up for a moment.
  private var lastReshape = ContinuousClock.now
  /// When the bitrate last allowed the current size and chroma; they step down only once it hasn't for a while.
  private var shapeAllowed = ContinuousClock.now
  /// Whether the phone has reported how fast the link is. Until then the size and chroma follow the bitrate at once.
  private var measured = false
  /// The queue delays of the last two reports that carried video, newest last.
  private var delays = (0, 0)
  private var timer: DispatchSourceTimer?

  public init(
    displayID: CGDirectDisplayID,
    menuBarHeight: Int,
    geometry: DisplayGeometry,
    maxBitrate: Int,
    maxFrameRate: Int,
    fitsContent: Bool,
    fullChromaAllowed: Bool,
    highDynamicRange: Bool,
    queue: DispatchQueue,
    send: @escaping (RelayChannel, Data) -> Void,
    onQuality: @escaping (StreamQuality) -> Void,
    backlog: @escaping () -> Int
  ) {
    self.displayID = displayID
    self.menuBarHeight = menuBarHeight
    self.geometry = geometry
    self.maxBitrate = maxBitrate
    self.maxFrameRate = min(max(maxFrameRate, 1), 60)
    self.fitsContent = fitsContent
    self.fullChromaAllowed = fullChromaAllowed
    self.highDynamicRange = highDynamicRange
    self.queue = queue
    self.send = send
    self.onQuality = onQuality
    self.backlog = backlog
    quality = StreamQuality(
      bitrate: maxBitrate, framesPerSecond: 30, fullChroma: false, scale: 1, highDynamicRange: highDynamicRange
    )
    super.init()
    quality = ladder(for: maxBitrate)
  }

  /// Starts capturing. A display just made takes a moment to be shareable, so this waits up to two seconds for it.
  public func start() async throws {
    var shared: (content: SCShareableContent, display: SCDisplay)?
    for _ in 0..<20 where shared == nil {
      let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
      shared = content.displays.first { $0.displayID == displayID }.map { (content, $0) }
      if shared == nil { try await Task.sleep(for: .milliseconds(100)) }
    }
    guard let shared else { throw StreamerError.displayNotShareable }
    // The wallpaper's apps are left out, so windows sit on black, which the video carries for almost nothing. Leaving out apps rather
    // than windows covers the wallpaper windows a display change makes anew, and keeps the capture a full display's:
    // a capture of chosen windows would put a "being viewed" badge in place of every window's buttons.
    let wallpaper = shared.content.applications.filter {
      ["com.apple.WindowManager", "com.apple.wallpaper.agent"].contains($0.bundleIdentifier)
    }
    let stream = SCStream(
      filter: SCContentFilter(display: shared.display, excludingApplications: wallpaper, exceptingWindows: []),
      configuration: configuration(), delegate: self
    )
    try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
    try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
    try await stream.startCapture()
    queue.async { [self] in
      // The phone went while the capture started: nothing else would stop it, and the Mac would go on recording.
      guard !isStopped else { return stream.stopCapture { _ in } }
      self.stream = stream
      audio = AudioEncoder()
      onQuality(quality)
      let timer = DispatchSource.makeTimerSource(queue: queue)
      timer.schedule(deadline: .now() + .milliseconds(16), repeating: .milliseconds(16))
      timer.setEventHandler { [weak self] in self?.tick() }
      timer.resume()
      self.timer = timer
    }
    log.info("Capturing display \(self.displayID) at \(self.geometry.pixelWidth)x\(self.geometry.pixelHeight)")
  }

  public func stop() {
    isStopped = true
    timer?.cancel()
    timer = nil
    stream?.stopCapture { _ in }
    stream = nil
    encoder.map(VTCompressionSessionInvalidate)
    encoder = nil
  }

  /// Follows the display to its new size.
  public func displayResized(to geometry: DisplayGeometry) {
    self.geometry = geometry
    reconfigure()
  }

  /// Follows the display's points changing, which crops a different area of it.
  public func displayChanged() {
    reconfigure()
  }

  public func requestKeyframe() {
    needsKeyframe = true
  }

  /// Starts again from `bitrate`, the new most the phone allows, as a new session does.
  public func setMaxBitrate(_ bitrate: Int) {
    maxBitrate = bitrate
    change(bitrate: bitrate)
  }

  /// Changes `SessionOptions.fitsContent`. The encoder is made anew, starting from a keyframe, as its quality floor
  /// can't be lifted once set.
  public func setFitsContent(_ fits: Bool) {
    guard fits != fitsContent else { return }
    fitsContent = fits
    busy = busy && fits
    encoder.map(VTCompressionSessionInvalidate)
    encoder = nil
    change(bitrate: quality.bitrate)
  }

  /// Moves the bitrate with the phone's latest report, every quarter second.
  ///
  /// The network queues only when the video outruns it, and then each report finds frames later than the one before
  /// did; lowering the bitrate drains it again. A delay that stays put, such as Wi-Fi adds while it saves power between
  /// sparse frames, is no queue however long it is, and lowering the bitrate for it would never end.
  ///
  /// A large frame's speed across the link overstates what it carries steadily, as Wi-Fi sends in bursts, so the
  /// bitrate keeps to 70% of it.
  public func report(_ report: ReceiverReport) {
    let now = ContinuousClock.now
    let link = report.capacity.map { $0 * 7 / 10 }
    // The frames the capture's restart held up arrive late without the network being at fault, and a few small frames
    // held up by a busy phone or Mac come late without any queue, which would hold more than they do.
    guard now - lastReshape > .seconds(1), report.receivedBytes >= 16_000 else { return change(bitrate: quality.bitrate) }
    let delay = report.queueDelay
    let rise = delay - delays.1
    // A lone late frame is a Wi-Fi hiccup rather than a queue, so a long delay has to hold for two reports.
    let growing = delay >= 40 && rise >= 5 && delays.1 - delays.0 >= 5 || delay >= 200 && delays.1 >= 200 && rise >= 0
    delays = (delays.1, delay)
    if growing {
      lastCut = now
      // Frames queued behind one another arrive at the link's own speed, which the bitrate goes straight to. A large
      // frame after a pause can also be held back by TCP starting slowly again and seem slower than the link, so one
      // report never takes more than half. Without a frame large enough to tell, it steps down by a little.
      change(bitrate: min(max(link ?? quality.bitrate, quality.bitrate / 2), quality.bitrate * 85 / 100))
      measured = true
      return
    }
    guard rise < 10, now - lastCut > .seconds(2) else { return change(bitrate: quality.bitrate) }
    // Motion that kept arriving without a queue building shows room too, though not how much: a link too fast for any
    // frame to take measurably long, as on a LAN, shows it only this way.
    let flowing = report.receivedBytes * 8000 / max(report.milliseconds, 1) >= quality.bitrate / 8
    let target = link ?? (flowing ? quality.bitrate * 5 / 4 : quality.bitrate)
    change(bitrate: measured ? max(target, quality.bitrate) : target)
    measured = measured || link != nil
  }

  // MARK: SCStreamOutput

  public func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
    switch type {
    case .screen:
      let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
        as? [[SCStreamFrameInfo: Any]]
      // Frames that only say nothing changed carry no picture.
      guard attachments?.first?[.status] as? Int == SCFrameStatus.complete.rawValue, let frame = sample.imageBuffer
      else { return }
      pending = frame
      encodePending()
    case .audio:
      audio?.encode(sample).forEach { send(.audio, $0) }
    default:
      break
    }
  }

  public func stream(_ stream: SCStream, didStopWithError error: any Error) {
    log.error("Capture stopped: \(error.localizedDescription, privacy: .public)")
  }

  // MARK: Encoding

  private func tick() {
    // Once a second: a picture that used 90% of the bitrate turns busy, and one that used under half no longer is.
    let now = ContinuousClock.now
    let elapsed = (now - sent.start) / .seconds(1)
    if elapsed >= 1 {
      let share = Double(sent.bytes * 8) / (Double(quality.bitrate) * elapsed)
      sent = (now, 0)
      let next = fitsContent && share >= (busy ? 0.5 : 0.9)
      if next != busy {
        busy = next
        change(bitrate: quality.bitrate)
      }
    }
    if pending == nil, let last, last.passes < 3, ContinuousClock.now - last.time > .milliseconds(200) {
      self.last?.passes += 1
      self.last?.time = .now
      pending = last.frame
    }
    encodePending()
  }

  /// Encodes the newest frame unless the network is behind: then frames are skipped, never queued, so what the phone
  /// sees stays current.
  private func encodePending() {
    let now = ContinuousClock.now
    guard let frame = pending, encoding < 2, backlog() < max(64 << 10, quality.bitrate / 80),
          now - lastEncode >= .seconds(0.8 / Double(quality.framesPerSecond))
    else { return }
    pending = nil
    lastEncode = now
    if last?.frame !== frame { last = (frame, .now, 0) }
    guard let encoder = encoder(for: frame) else { return }
    let keyframe = needsKeyframe
    needsKeyframe = false
    encoding += 1
    VTCompressionSessionEncodeFrame(
      encoder, imageBuffer: frame, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
      duration: .invalid, frameProperties: keyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil,
      infoFlagsOut: nil
    ) { [weak self] status, _, sample in
      let packet = sample.flatMap(Self.packet)
      // The encoder drops a frame, without an error, when it can't fit the bitrate.
      let dropped = status == noErr && sample == nil
      self?.queue.async { [weak self] in
        guard let self else { return }
        encoding -= 1
        guard !dropped else {
          needsKeyframe = needsKeyframe || keyframe
          return
        }
        guard status == noErr, let packet else {
          log.error("Encoding failed: \(status)")
          needsKeyframe = true
          return
        }
        let encoded = packet.encode()
        sent.bytes += encoded.count
        send(.video, encoded)
      }
    }
  }

  /// The encoder for frames like `frame`, made anew when their size or format changes; the new one starts with a
  /// keyframe that carries the new parameter sets.
  private func encoder(for frame: CVPixelBuffer) -> VTCompressionSession? {
    let format = (CVPixelBufferGetWidth(frame), CVPixelBufferGetHeight(frame), CVPixelBufferGetPixelFormatType(frame))
    if let encoder, let encoderFormat, encoderFormat == format { return encoder }
    encoder.map(VTCompressionSessionInvalidate)
    encoder = nil
    var session: VTCompressionSession?
    let status = VTCompressionSessionCreate(
      allocator: nil, width: Int32(format.0), height: Int32(format.1), codecType: kCMVideoCodecType_HEVC,
      encoderSpecification: [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary,
      imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
      compressionSessionOut: &session
    )
    guard status == noErr, let session else {
      log.error("VTCompressionSessionCreate failed: \(status)")
      return nil
    }
    let fullChroma = format.2 == kCVPixelFormatType_444YpCbCr10BiPlanarFullRange
    [
      kVTCompressionPropertyKey_RealTime: true,
      kVTCompressionPropertyKey_AllowFrameReordering: false,
      // Main 4:4:4 10 has no constant; anything else encodes 4:4:4 frames as 4:2:0.
      kVTCompressionPropertyKey_ProfileLevel: fullChroma ? "HEVC_Main44410_AutoLevel" as CFString
        : highDynamicRange ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel,
      kVTCompressionPropertyKey_MaxKeyFrameInterval: 36_000,
      kVTCompressionPropertyKey_ExpectedFrameRate: quality.framesPerSecond,
      kVTCompressionPropertyKey_AverageBitRate: quality.bitrate,
      kVTCompressionPropertyKey_DataRateLimits: Self.burstLimit(quality.bitrate),
      kVTCompressionPropertyKey_ColorPrimaries: highDynamicRange
        ? kCVImageBufferColorPrimaries_P3_D65 : kCVImageBufferColorPrimaries_ITU_R_709_2,
      kVTCompressionPropertyKey_TransferFunction: highDynamicRange
        ? kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ : kCVImageBufferTransferFunction_ITU_R_709_2,
      kVTCompressionPropertyKey_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
    ].forEach { VTSessionSetProperty(session, key: $0.key, value: $0.value as CFTypeRef) }
    // Text at QP 22 already looks right; below it the encoder only spends more. On a still screen and on scrolling text
    // this saved 12 to 17% of the bits, and nothing on a picture changing all over, which needs all it gets anyway.
    if fitsContent { VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MinAllowedFrameQP, value: 22 as CFNumber) }
    VTCompressionSessionPrepareToEncodeFrames(session)
    log.info(
      "Encoder \(format.0)x\(format.1) \(fullChroma ? "4:4:4" : "4:2:0") \(self.highDynamicRange ? "HDR" : "SDR") at \(self.quality.bitrate) bps\(self.fitsContent ? ", fitting content" : "")"
    )
    encoder = session
    encoderFormat = format
    needsKeyframe = true
    return session
  }

  private static func packet(_ sample: CMSampleBuffer) -> VideoPacket? {
    guard let data = try? sample.dataBuffer?.dataBytes(), let format = sample.formatDescription else { return nil }
    let keyframe = sample.sampleAttachments.first?[.notSync] as? Bool != true
    var nalUnits = Data()
    if keyframe {
      var count = 0
      CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
        format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
        parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil
      )
      for index in 0..<count {
        var pointer: UnsafePointer<UInt8>?
        var size = 0
        CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
          format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
          parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
        )
        guard let pointer else { continue }
        withUnsafeBytes(of: UInt32(size).bigEndian) { nalUnits.append(contentsOf: $0) }
        nalUnits.append(pointer, count: size)
      }
    }
    return VideoPacket(
      isKeyframe: keyframe, sentAt: clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000, nalUnits: nalUnits + data
    )
  }

  // MARK: Quality

  private func change(bitrate: Int) {
    let now = ContinuousClock.now
    var next = ladder(for: min(max(bitrate, Self.minimumBitrate), max(maxBitrate, Self.minimumBitrate)))
    // A smaller picture or 4:2:0 restarts the capture and looks worse for longer than a short dip in the network, so
    // they wait until the bitrate has stayed low for five seconds. Going back up is at once.
    if next.scale >= quality.scale && (next.fullChroma || !quality.fullChroma) { shapeAllowed = now }
    if measured && now - shapeAllowed < .seconds(5) {
      next.scale = max(next.scale, quality.scale)
      next.fullChroma = next.fullChroma || quality.fullChroma
    }
    guard next != quality else { return }
    let reshaped = (next.fullChroma, next.scale) != (quality.fullChroma, quality.scale)
    if reshaped { lastReshape = .now }
    quality = next
    if let encoder {
      VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_AverageBitRate, value: next.bitrate as CFNumber)
      VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_DataRateLimits, value: Self.burstLimit(next.bitrate))
      VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: next.framesPerSecond as CFNumber)
    }
    if reshaped { reconfigure() }
    onQuality(next)
  }

  /// Lets a burst of motion, such as the first frames of a scroll, take half as much again as `bitrate` for a moment
  /// instead of blurring to fit it; frames are still skipped once the network falls behind.
  private static func burstLimit(_ bitrate: Int) -> CFArray {
    [NSNumber(value: bitrate * 3 / 2 / 8 / 4), NSNumber(value: 0.25)] as CFArray
  }

  /// What to send at `bitrate`: below about 3 Mbps, or while the picture is busy, 30 frames a second, below 1.5 Mbps a smaller picture, and from
  /// 16 Mbps full chroma. Each step down comes a little below its step up, so the stream doesn't flicker between them.
  private func ladder(for bitrate: Int) -> StreamQuality {
    let fast = bitrate >= (quality.framesPerSecond == 60 ? 2_500_000 : 3_000_000)
    let scale = switch bitrate {
    case (quality.scale == 1 ? 1_500_000 : 2_000_000)...: 1.0
    case (quality.scale >= 0.75 ? 700_000 : 1_000_000)...: 0.75
    default: 0.5
    }
    let fullChroma = fullChromaAllowed && bitrate >= (quality.fullChroma ? 10_000_000 : 16_000_000)
    return StreamQuality(
      bitrate: bitrate, framesPerSecond: min(fast && !busy ? 60 : 30, maxFrameRate), fullChroma: fullChroma, scale: scale,
      highDynamicRange: highDynamicRange
    )
  }

  private func reconfigure() {
    guard let stream else { return }
    let configuration = configuration()
    Task { try? await stream.updateConfiguration(configuration) }
  }

  private func configuration() -> SCStreamConfiguration {
    let configuration = SCStreamConfiguration()
    // Even sizes, which 4:2:0 needs.
    configuration.width = Int(Double(geometry.pixelWidth) * quality.scale) & ~1
    configuration.height = Int(Double(geometry.pixelHeight) * quality.scale) & ~1
    // Everything but the menu bar and the Dock strip, which the phone doesn't show, in the display's points.
    let points = CGDisplayBounds(displayID).size
    let menuBar = CGFloat(menuBarHeight)
    configuration.sourceRect = CGRect(
      x: 0, y: menuBar, width: points.width, height: points.height - menuBar - CGFloat(VirtualDisplay.dockStrip)
    )
    configuration.minimumFrameInterval = CMTime(value: 1, timescale: 60)
    configuration.pixelFormat = switch (quality.fullChroma, highDynamicRange) {
    case (true, _): kCVPixelFormatType_444YpCbCr10BiPlanarFullRange
    case (false, true): kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
    case (false, false): kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    }
    configuration.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
    configuration.colorSpaceName = highDynamicRange ? CGColorSpace.displayP3_PQ : CGColorSpace.sRGB
    if highDynamicRange { configuration.captureDynamicRange = .hdrCanonicalDisplay }
    // ScreenCaptureKit draws the pointer by default; the video never has it, the phone drawing its own where needed.
    configuration.showsCursor = false
    configuration.queueDepth = 5
    configuration.capturesAudio = true
    configuration.excludesCurrentProcessAudio = true
    configuration.sampleRate = 48000
    configuration.channelCount = 2
    return configuration
  }
}

public enum StreamerError: Error, CustomStringConvertible {
  case displayNotShareable

  public var description: String {
    switch self {
    case .displayNotShareable: "无法录制虚拟显示器，请在「系统设置 → 隐私与安全性 → 录屏与系统录音」中允许 Pinnace Host"
    }
  }
}

/// Encodes the Mac's sound as the phone plays it: AAC-ELD, 48 kHz stereo, 480 samples a packet.
private final class AudioEncoder {
  private let output: AVAudioFormat
  private var converter: AVAudioConverter?
  private var waiting: [AVAudioPCMBuffer] = []

  init?() {
    var description = AudioStreamBasicDescription(
      mSampleRate: 48000, mFormatID: kAudioFormatMPEG4AAC_ELD, mFormatFlags: 0, mBytesPerPacket: 0,
      mFramesPerPacket: 480, mBytesPerFrame: 0, mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
    guard let output = AVAudioFormat(streamDescription: &description) else { return nil }
    self.output = output
  }

  /// The packets `sample`'s sound completes.
  func encode(_ sample: CMSampleBuffer) -> [Data] {
    guard let pcm = Self.pcm(sample) else { return [] }
    if converter == nil {
      converter = AVAudioConverter(from: pcm.format, to: output)
      converter?.bitRate = 128_000
    }
    guard let converter else { return [] }
    waiting.append(pcm)
    var packets: [Data] = []
    while true {
      let packet = AVAudioCompressedBuffer(
        format: output, packetCapacity: 1, maximumPacketSize: max(converter.maximumOutputPacketSize, 1536)
      )
      let status = converter.convert(to: packet, error: nil) { _, inputStatus in
        guard !self.waiting.isEmpty else {
          inputStatus.pointee = .noDataNow
          return nil
        }
        inputStatus.pointee = .haveData
        return self.waiting.removeFirst()
      }
      guard status == .haveData, packet.packetCount > 0 else { return packets }
      packets.append(Data(bytes: packet.data, count: Int(packet.byteLength)))
    }
  }

  /// A copy of `sample`'s sound, which ScreenCaptureKit delivers as non-interleaved 32-bit float.
  private static func pcm(_ sample: CMSampleBuffer) -> AVAudioPCMBuffer? {
    guard let description = sample.formatDescription else { return nil }
    let format = AVAudioFormat(cmAudioFormatDescription: description)
    let copied = try? sample.withAudioBufferList { list, _ -> AVAudioPCMBuffer? in
      guard let shared = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: list.unsafePointer),
            let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: shared.frameLength)
      else { return nil }
      copy.frameLength = shared.frameLength
      (0..<Int(format.channelCount)).forEach { channel in
        copy.floatChannelData?[channel].update(from: shared.floatChannelData![channel], count: Int(shared.frameLength))
      }
      return copy
    }
    return copied ?? nil
  }
}
