import CGVirtualDisplay
import CoreGraphics
import Foundation
import PinnaceProtocol

/// A HiDPI HDR display that exists only for the phone, made with CoreGraphics' private virtual display API.
///
/// It goes away when this object does, except while the Mac's own displays sleep: WindowServer then puts off removing
/// it until they wake. So the host keeps one for a while after a session ends, for the phone to come back to.
@MainActor
public final class VirtualDisplay {
  private let display: CGVirtualDisplay
  public private(set) var geometry: DisplayGeometry

  public var id: CGDirectDisplayID { display.displayID }

  public init?(_ geometry: DisplayGeometry) async {
    let descriptor = CGVirtualDisplayDescriptor()
    descriptor.queue = .main
    descriptor.name = "Pinnace"
    descriptor.maxPixelsWide = 4096
    descriptor.maxPixelsHigh = 4096
    descriptor.sizeInMillimeters = CGSize(width: 70, height: 150)
    descriptor.vendorID = 0x5049
    descriptor.productID = 0x4E41
    // A serial a lingering display still holds is refused.
    descriptor.serialNum = UInt32.random(in: 1...UInt32.max)
    // Display P3, an iPhone screen's gamut.
    descriptor.redPrimary = CGPoint(x: 0.680, y: 0.320)
    descriptor.greenPrimary = CGPoint(x: 0.265, y: 0.690)
    descriptor.bluePrimary = CGPoint(x: 0.150, y: 0.060)
    descriptor.whitePoint = CGPoint(x: 0.3127, y: 0.3290)
    descriptor.terminationHandler = { _, _ in }
    guard let display = CGVirtualDisplay(descriptor: descriptor) else { return nil }
    self.display = display
    self.geometry = geometry
    // The first mode a new display gets is its 1x one, however HiDPI its settings; only a later change picks the
    // HiDPI mode. So it starts a point wider and then takes its real size.
    apply(DisplayGeometry(pixelWidth: geometry.pixelWidth + 2, pixelHeight: geometry.pixelHeight))
    await settle { $0.pixelWidth == geometry.pixelWidth + 2 }
    await resize(to: geometry)
  }

  /// Gives the display a new size, and returns once it has it.
  public func resize(to geometry: DisplayGeometry) async {
    self.geometry = geometry
    apply(geometry)
    await settle { $0 == geometry }
  }

  /// The mode's transfer function that makes the display HDR, with five times SDR white's headroom, so apps draw
  /// highlights brighter than white on it; 0 is SDR. Found by trying: the private API names neither.
  private static let perceptualQuantizer: UInt32 = 1

  private func apply(_ geometry: DisplayGeometry) {
    let settings = CGVirtualDisplaySettings()
    settings.hiDPI = 1
    settings.modes = [
      CGVirtualDisplayMode(
        width: UInt(geometry.pixelWidth / 2), height: UInt(geometry.pixelHeight / 2), refreshRate: 60,
        transferFunction: Self.perceptualQuantizer
      )
    ]
    display.apply(settings)
  }

  /// Waits up to two seconds for the display's mode to match.
  private func settle(until matches: (DisplayGeometry) -> Bool) async {
    for _ in 0..<40 {
      if let mode = CGDisplayCopyDisplayMode(id),
         matches(DisplayGeometry(pixelWidth: mode.pixelWidth, pixelHeight: mode.pixelHeight)) {
        return
      }
      try? await Task.sleep(for: .milliseconds(50))
    }
  }
}
