/// What the host tells a client about itself when the client connects.
public struct HostCapabilities: Codable, Hashable, Sendable {
  /// The Mac's name, as in its Sharing settings, such as "Ann's MacBook Pro"; what a phone calls it unless its person
  /// named it.
  public var computerName: String
  /// The name of the device operating the Mac in another connection, which the phone asks its person about before
  /// `beginSession`: watch, or take over. Nil when no device operates it, or the one that does is this same device, as
  /// after a dropped connection.
  public var controller: String?

  public init(computerName: String, controller: String?) {
    self.computerName = computerName
    self.controller = controller
  }
}

/// How a session takes part. Only one session operates the Mac at a time; the others watch the same display.
public enum SessionRole: String, Codable, Hashable, Sendable {
  /// Operates the Mac, taking over from the session that did.
  case control
  /// Watches; pointer, keys, launches, presses and unlocking are ignored until it sends `takeControl`.
  case observe
}

/// Which session operates the Mac, as one session sees it.
public enum Controller: Codable, Hashable, Sendable {
  case you
  /// Another device, by the name it paired with.
  case other(name: String)
  /// None does: the one that did left. Any session may `takeControl`.
  case nobody
}

/// A client's choices for one session. The host always covers its own displays while a session runs.
public struct SessionOptions: Codable, Hashable, Sendable {
  /// The display the host makes for the phone.
  public var display: DisplayGeometry
  /// The most the video may use, in bits per second. The host starts well below it and climbs while the network keeps
  /// up.
  public var maxBitrate: Int
  /// The phone decodes 4:4:4 video in hardware, so the host may send it once the bitrate allows.
  public var decodesFullChroma: Bool
  /// The phone's screen shows HDR, so the host sends HDR10 video: what the Mac shows brighter than white stays so.
  public var highDynamicRange: Bool
  /// The most frames a second the video may have; nil leaves it to the host, which sends up to 60.
  public var maxFrameRate: Int?
  /// The host sends only what the picture needs rather than all the bitrate allows: text stops getting sharper once it
  /// looks right, and a picture changing all over, as a video does, gets 30 frames a second instead of 60.
  public var fitsContent: Bool

  public init(
    display: DisplayGeometry, maxBitrate: Int, decodesFullChroma: Bool, highDynamicRange: Bool, maxFrameRate: Int?,
    fitsContent: Bool
  ) {
    self.display = display
    self.maxBitrate = maxBitrate
    self.decodesFullChroma = decodesFullChroma
    self.highDynamicRange = highDynamicRange
    self.maxFrameRate = maxFrameRate
    self.fitsContent = fitsContent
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
