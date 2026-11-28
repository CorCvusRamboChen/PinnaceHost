import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// A small picture of this Mac's screen, which phones show in their list of Macs.
nonisolated enum ScreenPreview {
  /// The main display as a JPEG at most 640 pixels wide, or empty when it can't be captured, as without the Screen
  /// Recording permission.
  @concurrent static func capture() async -> Data {
    guard
      let display = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true).displays
        .first(where: { $0.displayID == CGMainDisplayID() })
    else { return Data() }
    let configuration = SCStreamConfiguration()
    let scale = min(1, 640 / Double(display.width))
    configuration.width = Int(Double(display.width) * scale)
    configuration.height = Int(Double(display.height) * scale)
    configuration.showsCursor = false
    guard
      let image = try? await SCScreenshotManager.captureImage(
        contentFilter: SCContentFilter(display: display, excludingWindows: []), configuration: configuration
      )
    else { return Data() }
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
      return Data()
    }
    CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
    return CGImageDestinationFinalize(destination) ? data as Data : Data()
  }
}
