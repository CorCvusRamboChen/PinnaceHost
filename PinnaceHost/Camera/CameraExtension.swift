import Foundation
import OSLog
import PinnaceHostKit
import SystemExtensions

nonisolated private let log = Logger.host("Camera")

/// Activates the camera extension inside the app, which puts "Pinnace 摄像头" among the Mac's cameras. The first time,
/// macOS asks the user to allow it in System Settings; afterwards, a build with a new version replaces the running one.
/// Activation needs the app in /Applications and the system extension install entitlement.
nonisolated final class CameraExtension: NSObject, OSSystemExtensionRequestDelegate {
  func activate() {
    let request = OSSystemExtensionRequest.activationRequest(
      forExtensionWithIdentifier: (Bundle.main.bundleIdentifier ?? "") + ".camera", queue: .main)
    request.delegate = self
    OSSystemExtensionManager.shared.submitRequest(request)
  }

  func request(
    _ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties,
    withExtension ext: OSSystemExtensionProperties
  ) -> OSSystemExtensionRequest.ReplacementAction {
    log.info(
      "Replacing camera extension \(existing.bundleVersion, privacy: .public) with \(ext.bundleVersion, privacy: .public)"
    )
    return .replace
  }

  func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
    log.notice("The camera extension waits for the user's approval in System Settings")
  }

  func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
    log.notice("Camera extension activated, result \(result.rawValue, privacy: .public)")
  }

  func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
    log.error("Couldn't activate the camera extension: \(error, privacy: .public)")
  }
}
