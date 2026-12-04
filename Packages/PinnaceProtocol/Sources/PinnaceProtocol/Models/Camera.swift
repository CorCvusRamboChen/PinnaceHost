/// What `ControlResponse.captureWanted` asks of the client's camera: the size its apps see, which the host fits the
/// pictures into whatever their shape.
public struct CameraWant: Codable, Hashable, Sendable {
  public var size: DisplaySize
  public var fps: UInt32
  /// Most preferred first.
  public var codecs: [VideoCodec]

  public init(size: DisplaySize, fps: UInt32, codecs: [VideoCodec]) {
    self.size = size
    self.fps = fps
    self.codecs = codecs
  }

  enum CodingKeys: Int, CodingKey {
    case size, fps, codecs
  }
}

/// Why the client sends nothing of what `captureWanted` asks.
public enum CaptureFailure: Int, Codable, Hashable, Sendable {
  /// The person didn't let the app use the camera.
  case denied
  /// The app is in the background, where it can't capture.
  case background
  /// Another app holds the camera.
  case busy
  /// The device is too hot to capture.
  case thermal
  /// The person turned the camera off in the app.
  case off
}
