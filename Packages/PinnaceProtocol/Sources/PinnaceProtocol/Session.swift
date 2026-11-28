/// What the host lets a client change, sent when a client connects.
public struct HostCapabilities: Codable, Hashable, Sendable {
  /// The Mac's owner allowed sessions that keep the physical displays on.
  public var canDisablePrivacyScreen: Bool
  /// The Mac's name, as in its Sharing settings, such as "Ann's MacBook Pro"; what a phone calls it unless its person
  /// named it. Nil from a host from before it was sent.
  public var computerName: String?

  public init(canDisablePrivacyScreen: Bool, computerName: String? = nil) {
    self.canDisablePrivacyScreen = canDisablePrivacyScreen
    self.computerName = computerName
  }
}

/// A client's choices for one session.
public struct SessionOptions: Codable, Hashable, Sendable {
  /// Cover the Mac's physical displays while the session runs.
  /// The host ignores `false` unless it advertised `HostCapabilities.canDisablePrivacyScreen`.
  public var privacyScreen: Bool
  /// The display the host makes for the phone.
  public var display: DisplayGeometry
  /// The most the video may use, in bits per second. The host starts well below it and climbs while the network keeps
  /// up.
  public var maxBitrate: Int
  /// The phone decodes 4:4:4 video in hardware, so the host may send it once the bitrate allows.
  public var decodesFullChroma: Bool
  /// The phone's screen shows HDR, so the host sends HDR10 video: what the Mac shows brighter than white stays so.
  public var highDynamicRange: Bool

  public init(
    privacyScreen: Bool, display: DisplayGeometry, maxBitrate: Int, decodesFullChroma: Bool, highDynamicRange: Bool
  ) {
    self.privacyScreen = privacyScreen
    self.display = display
    self.maxBitrate = maxBitrate
    self.decodesFullChroma = decodesFullChroma
    self.highDynamicRange = highDynamicRange
  }
}

/// A display in pixels. The host's displays are HiDPI, so half that in points.
public struct DisplayGeometry: Codable, Hashable, Sendable {
  public var pixelWidth: Int
  public var pixelHeight: Int

  public init(pixelWidth: Int, pixelHeight: Int) {
    self.pixelWidth = pixelWidth
    self.pixelHeight = pixelHeight
  }
}

/// The video as the host encodes it now.
public struct StreamQuality: Codable, Hashable, Sendable {
  /// The encoder's target, in bits per second.
  public var bitrate: Int
  public var framesPerSecond: Int
  /// 4:4:4, every pixel's own color, which keeps colored text sharp; otherwise 4:2:0.
  public var fullChroma: Bool
  /// The video's size as a fraction of the display's; the phone stretches it back.
  public var scale: Double
  /// HDR10: 10-bit Display P3 with the PQ transfer function; otherwise 8-bit SDR.
  public var highDynamicRange: Bool

  public init(bitrate: Int, framesPerSecond: Int, fullChroma: Bool, scale: Double, highDynamicRange: Bool) {
    self.bitrate = bitrate
    self.framesPerSecond = framesPerSecond
    self.fullChroma = fullChroma
    self.scale = scale
    self.highDynamicRange = highDynamicRange
  }
}

/// How video arrived over one reporting interval.
public struct ReceiverReport: Codable, Hashable, Sendable {
  public var receivedBytes: Int
  public var milliseconds: Int
  /// How much later than the quickest recent frame the quickest frame of the interval arrived, in milliseconds: the
  /// network's delay beyond the quickest it has been. A frame late on its own, held up by Wi-Fi or by the frame before
  /// it, is jitter that the next one makes up; a queue makes every frame late.
  public var queueDelay: Int
  /// The link's speed seen in the interval's largest frame, in bits per second: its bytes over the time they took to
  /// arrive once they had started. Nil without a frame large enough to tell.
  public var capacity: Int?

  public init(receivedBytes: Int, milliseconds: Int, queueDelay: Int, capacity: Int?) {
    self.receivedBytes = receivedBytes
    self.milliseconds = milliseconds
    self.queueDelay = queueDelay
    self.capacity = capacity
  }
}
