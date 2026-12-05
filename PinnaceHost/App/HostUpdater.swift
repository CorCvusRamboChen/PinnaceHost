import AppKit
import Foundation
import Observation
import Security

/// Checks GitHub Releases for a newer DMG, verifies its signature against this app's own designated requirement, and
/// swaps the bundle in place before relaunching.
@Observable
final class HostUpdater {
  nonisolated struct Release: Equatable, Sendable {
    let version: String
    let dmgURL: URL
  }

  enum Phase: Equatable {
    case idle
    case checking
    case upToDate
    case available(Release)
    case updating(String)
    case failed(UpdateError)
  }

  /// Why checking for or installing an update failed.
  nonisolated enum UpdateError: Error, Equatable {
    case unreachable
    case signatureUnreadable
    case downloadFailed
    case mountFailed
    case signatureInvalid
    /// Anything else, in the system's words.
    case other(detail: String)

    @MainActor var message: LocalizedStringResource {
      switch self {
      case .unreachable: .Updates.unreachable
      case .signatureUnreadable: .Updates.signatureUnreadable
      case .downloadFailed: .Updates.downloadFailed
      case .mountFailed: .Updates.mountFailed
      case .signatureInvalid: .Updates.signatureInvalid
      case .other(let detail): .Updates.failed(detail: detail)
      }
    }
  }

  nonisolated private static let releasesURL = URL(string: "https://github.com/hiouttime/PinnaceHost/releases")!

  let currentVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
  private(set) var phase = Phase.idle

  init() {
    #if !DEBUG
    Task { await check(manual: false) }
    #endif
  }

  func checkNow() {
    Task { await check(manual: true) }
  }

  func check(manual: Bool) async {
    if case .updating = phase { return }
    if manual { phase = .checking }
    do {
      if let latest = try await Self.fetchLatest(),
         latest.version.compare(currentVersion, options: .numeric) == .orderedDescending {
        phase = .available(latest)
      } else if manual {
        phase = .upToDate
        try? await Task.sleep(for: .seconds(3))
        if phase == .upToDate { phase = .idle }
      } else {
        phase = .idle
      }
    } catch {
      if manual { phase = .failed(.unreachable) }
    }
  }

  func install(_ release: Release) {
    guard case .available = phase else { return }
    phase = .updating(release.version)
    let appURL = Bundle.main.bundleURL
    Task {
      do {
        try await Self.replaceApp(at: appURL, from: release.dmgURL)
        HostPermissions.reopenAfterQuit()
        NSApp.terminate(nil)
      } catch let failure as UpdateError {
        phase = .failed(failure)
      } catch {
        phase = .failed(.other(detail: error.localizedDescription))
      }
    }
  }

  /// Reads the newest published tag from GitHub's Atom feed and builds the DMG URL `scripts/package.sh` publishes.
  @concurrent private static func fetchLatest() async throws -> Release? {
    let feedURL = URL(string: releasesURL.absoluteString + ".atom")!
    let request = URLRequest(url: feedURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
    let (data, response) = try await URLSession.shared.data(for: request)
    guard (response as? HTTPURLResponse)?.statusCode == 200,
          let xml = String(data: data, encoding: .utf8)
    else { throw URLError(.badServerResponse) }
    guard let entry = xml.range(of: "<entry>"),
          let range = xml[entry.upperBound...].range(of: "/releases/tag/")
    else { return nil }
    let tag = String(xml[range.upperBound...].prefix { $0 != "\"" })
    let version = String(tag.dropFirst(tag.hasPrefix("v") ? 1 : 0))
    let dmgURL = releasesURL.appending(path: "download").appending(path: tag).appending(path: "PinnaceHost-\(version).dmg")
    return Release(version: version, dmgURL: dmgURL)
  }

  @concurrent private static func replaceApp(at appURL: URL, from dmgURL: URL) async throws {
    var me: SecStaticCode?
    var requirement: SecRequirement?
    guard SecStaticCodeCreateWithPath(appURL as CFURL, [], &me) == errSecSuccess, let me,
          SecCodeCopyDesignatedRequirement(me, [], &requirement) == errSecSuccess, let requirement
    else { throw UpdateError.signatureUnreadable }
    let (downloaded, response) = try await URLSession.shared.download(from: dmgURL)
    guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError.downloadFailed }
    let fm = FileManager.default
    let work = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: appURL, create: true)
    defer { try? fm.removeItem(at: work) }
    let dmg = work.appending(path: "PinnaceHost.dmg")
    let mount = work.appending(path: "mnt")
    let staged = work.appending(path: appURL.lastPathComponent)
    try fm.createDirectory(at: mount, withIntermediateDirectories: true)
    try fm.moveItem(at: downloaded, to: dmg)
    guard hdiutil("attach", dmg.path, "-nobrowse", "-readonly", "-mountpoint", mount.path) == 0 else {
      throw UpdateError.mountFailed
    }
    defer { _ = hdiutil("detach", mount.path, "-force") }
    try fm.copyItem(at: mount.appending(path: "PinnaceHost.app"), to: staged)
    var code: SecStaticCode?
    guard SecStaticCodeCreateWithPath(staged as CFURL, [], &code) == errSecSuccess, let code,
          SecStaticCodeCheckValidity(
            code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode), requirement
          ) == errSecSuccess
    else { throw UpdateError.signatureInvalid }
    _ = try fm.replaceItemAt(appURL, withItemAt: staged)
  }

  nonisolated private static func hdiutil(_ arguments: String...) -> Int32 {
    let process = Process()
    process.executableURL = URL(filePath: "/usr/bin/hdiutil")
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try? process.run()
    process.waitUntilExit()
    return process.terminationStatus
  }
}
