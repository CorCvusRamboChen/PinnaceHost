import Foundation
import ImageIO
import OpenDirectory
import PinnaceHostKit
import PinnaceProtocol
import SystemConfiguration
import UniformTypeIdentifiers

/// What this Mac tells phones about itself: its name, its user, where it answers, and whether a password is its
/// user's login password.
nonisolated enum LocalMac {
  /// Checked the way the login window checks it, so it counts toward the account's failed attempts the same way.
  @concurrent static func isLoginPassword(_ password: String) async -> Bool {
    let node = try? ODNode(session: .default(), type: ODNodeType(kODNodeTypeAuthentication))
    let record = try? node?.record(withRecordType: kODRecordTypeUsers, name: NSUserName(), attributes: nil)
    return (try? record?.verifyPassword(password)) != nil
  }

  /// Whose password the phone is asked for: this Mac's user, with their account picture made small enough to send.
  @concurrent static func user() async -> MacUser {
    let node = try? ODNode(session: .default(), type: ODNodeType(kODNodeTypeAuthentication))
    let record = try? node?.record(
      withRecordType: kODRecordTypeUsers, name: NSUserName(),
      attributes: [kODAttributeTypeJPEGPhoto, kODAttributeTypePicture]
    )
    // The picture is kept in the record, despite the attribute's name not always as JPEG, or else as a file.
    let photo = (try? record?.values(forAttribute: kODAttributeTypeJPEGPhoto))?.first as? Data
    let path = (try? record?.values(forAttribute: kODAttributeTypePicture))?.first as? String
    let source = photo.flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }
      ?? path.flatMap { CGImageSourceCreateWithURL(URL(fileURLWithPath: $0) as CFURL, nil) }
    let thumbnail = source.flatMap {
      CGImageSourceCreateThumbnailAtIndex($0, 0, [
        kCGImageSourceThumbnailMaxPixelSize: 240,
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
      ] as CFDictionary)
    }
    let fullName = NSFullUserName()
    return MacUser(
      name: fullName.isEmpty ? NSUserName() : fullName, picture: thumbnail?.encoded(as: .jpeg, quality: 0.8), computerName: name
    )
  }

  /// This Mac's name, as in its Sharing settings.
  static var name: String {
    SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "Mac"
  }

  /// This Mac's name on its own network, such as `studio.local`, which follows it as its IP address changes.
  static var localName: String? {
    (SCDynamicStoreCopyLocalHostName(nil) as String?).map { $0 + ".local" }
  }

  /// Where phones on this Mac's network reach it, as they list it from iCloud: its local name, which follows it as its
  /// IP address changes, then the IPv4 addresses of its Wi-Fi and Ethernet, for a network that doesn't resolve local
  /// names. Three at most, as many as a phone keeps.
  static var addresses: [String] {
    var first: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&first) == 0 else { return localName.map { [$0] } ?? [] }
    defer { freeifaddrs(first) }
    let interfaces = sequence(first: first, next: { $0?.pointee.ifa_next }).compactMap { $0?.pointee }
    let ips = interfaces.compactMap { interface -> String? in
      let flags = Int32(interface.ifa_flags)
      guard let address = interface.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
            flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0,
            String(cString: interface.ifa_name).hasPrefix("en")
      else { return nil }
      var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
      guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0
      else { return nil }
      let ip = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
      // Self-assigned, when no network gave the Mac an address: no phone reaches it there.
      return ip.hasPrefix("169.254.") ? nil : ip
    }
    return Array(((localName.map { [$0] } ?? []) + ips).prefix(3))
  }
}
