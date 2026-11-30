import Foundation

/// An attachment, sent on the blob channel as `[kind: u8][key: u16 length, UTF-8][data]` (`Host/Protocol/v1.md`,
/// section 8). Large and sent once, so they stay off the control channel.
public enum Blob: Hashable, Sendable {
  /// An app's icon as PNG, keyed by its bundle path.
  case appIcon(path: String, png: Data)
  /// A window's contents as JPEG, keyed by its window ID.
  case windowThumbnail(id: UInt32, jpeg: Data)
  /// The Mac's main display as JPEG, empty when it can't be captured.
  case preview(jpeg: Data)
  /// A tab of a Touch Bar tab scrubber as JPEG, keyed by its title.
  case touchBarPreview(title: String, jpeg: Data)

  public func encode() -> Data {
    let (kind, key, data): (UInt8, String, Data) = switch self {
    case .appIcon(let path, let png): (1, path, png)
    case .windowThumbnail(let id, let jpeg): (2, String(id), jpeg)
    case .preview(let jpeg): (3, "", jpeg)
    case .touchBarPreview(let title, let jpeg): (4, title, jpeg)
    }
    let keyBytes = Data(key.utf8)
    var payload = Data([kind])
    payload.appendBigEndian(UInt16(keyBytes.count))
    payload.append(keyBytes)
    payload.append(data)
    return payload
  }

  public init(_ payload: Data) throws(WireError) {
    var reader = WireReader(payload, channel: .blob)
    let kind = try reader.unsigned(UInt8.self)
    let keyLength = try reader.unsigned(UInt16.self)
    let key = try reader.utf8(Int(keyLength))
    let data = Data(reader.rest())
    switch kind {
    case 1:
      self = .appIcon(path: key, png: data)
    case 2:
      // One form only: `UInt32("+5")` and `UInt32("007")` would read too.
      guard let id = UInt32(key), String(id) == key else { throw .malformed(.blob) }
      self = .windowThumbnail(id: id, jpeg: data)
    case 3:
      guard key.isEmpty else { throw .malformed(.blob) }
      self = .preview(jpeg: data)
    case 4:
      self = .touchBarPreview(title: key, jpeg: data)
    default:
      throw .malformed(.blob)
    }
  }
}
