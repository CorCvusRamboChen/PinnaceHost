/// What `ControlResponse.captureWanted` asks of the phone's camera: the size its apps see, which the host fits the
/// pictures into whatever their shape.
public struct CameraWant: Codable, Hashable, Sendable {
  public var width: UInt32
  public var height: UInt32
  public var fps: UInt32
  /// Most preferred first.
  public var codecs: [VideoCodec]

  public init(width: UInt32, height: UInt32, fps: UInt32, codecs: [VideoCodec]) {
    self.width = width
    self.height = height
    self.fps = fps
    self.codecs = codecs
  }

  enum CodingKeys: Int, CodingKey {
    case width, height, fps, codecs
  }
}

/// What the phone's camera sends, as `ControlRequest.captureState` tells it: the size of its pictures, tall when the
/// phone is held upright.
public struct CameraState: Codable, Hashable, Sendable {
  public var codec: VideoCodec
  public var width: UInt32
  public var height: UInt32
  public var fps: UInt32
  public var facing: CameraFacing

  public init(codec: VideoCodec, width: UInt32, height: UInt32, fps: UInt32, facing: CameraFacing) {
    self.codec = codec
    self.width = width
    self.height = height
    self.fps = fps
    self.facing = facing
  }

  enum CodingKeys: Int, CodingKey {
    case codec, width, height, fps, facing
  }
}

public enum CameraFacing: Int, Codable, Hashable, Sendable {
  case back, front
}

/// Why the phone sends nothing of what `captureWanted` asks.
public enum CaptureFailure: Int, Codable, Hashable, Sendable {
  /// The person didn't let the app use the camera.
  case denied
  /// The app is in the background, where it can't capture.
  case background
  /// Another app holds the camera.
  case busy
  /// The phone is too hot to capture.
  case thermal
}
