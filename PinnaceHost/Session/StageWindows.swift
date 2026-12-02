import AppKit
import Foundation
import OSLog
import PinnaceHostKit
import PinnaceProtocol

private let log = Logger.host("AppLauncher")

/// The windows shown on the stage, the display every session sees: putting one there, keeping it filling the stage,
/// following the windows it opens, and where each goes back to when the last session ends.
final class StageWindows {
  private let launcher = AppLauncher()
  /// The stage, while there is one.
  private let stage: () -> VirtualDisplay?
  /// Sends what only the operating session acts on: its window closing, or a window coming in its place.
  private let tellController: (ControlResponse) -> Void
  /// The stage's points changed to make room for a window, so every stream crops the display anew.
  private let onDisplayChanged: () -> Void
  /// A window was put on the stage, and the input focus may be on the stage with it.
  private let onPlaced: () -> Void

  /// Where the window last put on the stage came from.
  private var placement: WindowPlacement?
  /// Where the windows shown before the current one came from. They stay on the stage, behind the current one, so
  /// showing one again only brings it forward; all go back when the last session ends.
  private var kept: [WindowPlacement] = []
  /// Every window's frame just before the stage was last made. Making it brings back the windows macOS remembers on a
  /// display with its ID, and their frames from then are where they go back to.
  private var homes: [CGWindowID: CGRect] = [:]
  /// Every window that existed when the last one was put on the stage: a window not among them is new.
  private var windowsAtPlacement: Set<CGWindowID>?
  /// The focused window at the last look, while the stage shows a window.
  private var lastFocus: CGWindowID?
  /// Whether `awaitWindow` is looking for the window another app opens; focus changes are its own meanwhile.
  private var awaiting = false
  /// Launches under way, which move windows and focus themselves.
  private var launching = 0
  /// Looks for the shown window closing, while the stage shows one.
  private var placementWatch: Task<Void, Never>?
  /// Keeps a newly shown window filling the stage while its app settles there.
  private var settling: Task<Void, Never>?
  /// Room the shown window took on the stage beyond the minimum its app lists, as its app kept it larger than that.
  /// Kept until another window is shown or the phone turns, so the stage doesn't shrink and grow again with each of
  /// its app's layouts.
  private var extraRoom = CGSize.zero
  /// The minimize, zoom and full-screen buttons of the shown window, from its top-left corner.
  private var windowButtons: [CGRect] = []
  /// `windowButtons` from the stage's area's top-left corner, where the window was last placed: at it, or, kept smaller
  /// by its app, further in. The phone's pointer doesn't go there.
  private(set) var titleBarButtons: [CGRect] = []

  init(
    stage: @escaping () -> VirtualDisplay?, tellController: @escaping (ControlResponse) -> Void,
    onDisplayChanged: @escaping () -> Void, onPlaced: @escaping () -> Void
  ) {
    self.stage = stage
    self.tellController = tellController
    self.onDisplayChanged = onDisplayChanged
    self.onPlaced = onPlaced
  }

  /// Whether the stage shows a window.
  var showsWindow: Bool { placement != nil }

  /// Opens the app at `path` and puts its window on the stage, replying `launched` or `launchFailed`.
  func open(appAt path: String, reply: (ControlResponse) -> Void) async {
    await launch(reply: reply) { room throws(LaunchError) in
      try await launcher.open(appAt: path, in: room)
    }
  }

  /// Puts window `id` on the stage, replying `launched` or `launchFailed`.
  func show(window id: CGWindowID, of processIdentifier: pid_t, reply: (ControlResponse) -> Void) async {
    await launch(showing: id, reply: reply) { room throws(LaunchError) in
      try await launcher.show(window: id, of: processIdentifier, in: room)
    }
  }

  /// Chooses item `item` of the Dock menu of the app at `path`, replying `menuFailed` when it can't, and puts on the
  /// stage the window it brings forward within 10 s, as Parallels Desktop's Control Center or a virtual machine it
  /// resumes: a new one, or one of that app's. A window of another app taking focus, as hiding or quitting the app gives
  /// it, stays where it is.
  func pressDockMenuItem(_ item: [Int], ofAppAt path: String, reply: (ControlResponse) -> Void) async {
    launching += 1
    defer { launching -= 1 }
    let windowsBefore = WindowServer.windowIDs()
    let focusBefore = await launcher.focusedWindow()?.id
    do throws(MenuBarError) {
      try await DockMenuReader().press(item, ofAppAt: path)
    } catch {
      return reply(.menuFailed(message: error.description))
    }
    let start = ContinuousClock.now
    while ContinuousClock.now - start < .seconds(10) {
      try? await Task.sleep(for: .milliseconds(150))
      guard let focus = await launcher.focusedWindow(), focus.id != focusBefore, focus.id != placement?.windowID
      else { continue }
      let app = NSRunningApplication(processIdentifier: focus.processIdentifier)
      guard !windowsBefore.contains(focus.id) || app?.bundleURL?.path == path else { continue }
      lastFocus = focus.id
      reply(.awaitingWindow(appName: app?.localizedName ?? ""))
      return await show(window: focus.id, of: focus.processIdentifier, reply: reply)
    }
    lastFocus = await launcher.focusedWindow()?.id
  }

  /// The stage is about to be made: the windows' frames now are where those macOS brings onto it go back to.
  func stageWillBeMade() {
    homes = WindowServer.frames()
  }

  /// The stage took the size of a phone that turned, at its own scale again, which the shown window may not fit.
  func stageResized() async {
    extraRoom = .zero
    await fitPlacedWindow()
  }

  /// The last session ended and the stage is no longer shown.
  func stageClosed() {
    windowsAtPlacement = nil
    settling?.cancel()
    settling = nil
    windowButtons = []
    titleBarButtons = []
  }

  /// Puts every window shown on the stage back where it came from, off `stageBounds`, and returns how many.
  func restoreAll(offStage stageBounds: CGRect) async -> Int {
    let placed = [placement].compactMap { $0 } + kept
    placement = nil
    kept = []
    guard !placed.isEmpty else { return 0 }
    watchPlacements()
    for placement in placed { await launcher.restore(placement, to: homeFrame(of: placement, offStage: stageBounds)) }
    return placed.count
  }

  /// Runs `body` with the stage's usable area, made ready for the window it places, and replies `launched`, or
  /// `launchFailed` when either fails. The window shown before stays on the stage, unless it is `windowID`, and goes back
  /// when the last session ends.
  private func launch(
    showing windowID: UInt32? = nil,
    reply: (ControlResponse) -> Void,
    _ body: (@escaping AppLauncher.WindowArea) async throws(LaunchError) -> WindowPlacement
  ) async {
    launching += 1
    defer { launching -= 1 }
    let start = ContinuousClock.now
    let step = { (name: String) in
      log.notice("Launch: \(name, privacy: .public) at \(ContinuousClock.now - start, privacy: .public)")
    }
    do throws(LaunchError) {
      guard let stage = stage() else { throw .displayNotFound("Pinnace") }
      // The window shown before stays on the phone's display, behind the next one, until the session ends.
      if let previous = placement, previous.windowID != windowID {
        placement = nil
        // Without an ID it can't be found again anyway.
        if previous.windowID != 0 { kept.append(previous) }
      }
      extraRoom = .zero
      let placed = try await body { [self] id in
        await makeRoom(for: id)
        return stage.area
      }
      step("window \(placed.windowID) placed")
      // A window shown before keeps its first placement, which still knows where it came from; so does the shown one
      // shown again.
      let earlier = kept.first { $0.windowID == placed.windowID }
      kept.removeAll { $0.windowID == placed.windowID }
      if placement == nil { placement = earlier ?? placed }
      watchPlacements()
      windowsAtPlacement = WindowServer.windowIDs()
      // Focus changes while the window moved were ignored; focus ends on the window shown.
      lastFocus = placed.windowID
      // The window is on the phone's display, already filled to it, so the phone stops waiting. A window that needs more
      // room gets it after: its app is often too busy right after the move to be asked again for seconds.
      reply(.launched)
      step("launched sent")
      settle()
      // An input focused before the window came over is now on the phone's display, though focus never moved.
      onPlaced()
    } catch {
      reply(.launchFailed(message: error.description))
      step("failed: \(error.description)")
    }
  }

  /// Tells the operating session when the shown window closes, or its app quits, and the stage shows nothing, for the
  /// phone to open its launcher. Accessibility reports no window closing reliably; the window server does.
  private func watchPlacements() {
    placementWatch?.cancel()
    // A window without an ID was never found again anyway.
    guard let windowID = placement?.windowID, windowID != 0 else { return placementWatch = nil }
    placementWatch = Task {
      for await event in WindowServer.events(watching: [windowID]) where event == .closed(windowID) {
        guard placement?.windowID == windowID else { return }
        placement = nil
        windowsAtPlacement = nil
        tellController(.windowClosed)
        return
      }
    }
  }

  /// Keeps the shown window filling the stage for 15 s after it was placed, then reads its title bar buttons. Many apps
  /// lay a window out again on the display it came to, as the phone's has twice the pixels per point, which left it
  /// shorter than the display, after it had filled it; the window server tells each move and size change.
  private func settle() {
    settling?.cancel()
    windowButtons = []
    titleBarButtons = []
    guard let windowID = placement?.windowID, windowID != 0 else { return }
    // Made before the task starts, so no change is missed meanwhile.
    let events = WindowServer.events(watching: [windowID], for: 15)
    settling = Task {
      await fitPlacedWindow()
      if let placement, placement.windowID == windowID {
        windowButtons = await launcher.titleBarButtons(of: placement) ?? []
        placeButtons()
      }
      for await event in events where event == .moved(windowID) || event == .resized(windowID) {
        guard !Task.isCancelled, placement?.windowID == windowID else { return }
        await fitPlacedWindow()
      }
    }
  }

  /// Fills the shown window to the stage's area, after the stage changed size or the window was placed. A window still
  /// larger than the area, its app keeping it larger than the minimum it lists, gives the stage more points: the part
  /// past the display's edge wouldn't show.
  private func fitPlacedWindow() async {
    guard let stage = stage(), let placement, placement.windowID != 0 else { return }
    defer { placeButtons() }
    await makeRoom(for: placement.windowID)
    await launcher.fill(placement, in: stage.area)
    guard let frame = WindowServer.frame(of: placement.windowID) else { return }
    let area = stage.area
    guard frame.width > area.width + 1 || frame.height > area.height + 1 else { return }
    log.info("Window \(placement.windowID) is \(Int(frame.width))x\(Int(frame.height)) pt on a \(Int(area.width))x\(Int(area.height)) pt area; making room")
    extraRoom = CGSize(width: max(extraRoom.width, frame.width), height: max(extraRoom.height, frame.height))
    await makeRoom(for: placement.windowID)
    await launcher.fill(placement, in: stage.area)
  }

  /// Puts `titleBarButtons` where the shown window is now on the stage.
  private func placeButtons() {
    guard let area = stage()?.area, let windowID = placement?.windowID, let frame = WindowServer.frame(of: windowID)
    else { return titleBarButtons = [] }
    titleBarButtons = windowButtons.map { $0.offsetBy(dx: frame.minX - area.minX, dy: frame.minY - area.minY) }
  }

  /// Gives the stage's area the points window `id` needs, and no more: the phone's own size, or the smallest the window's
  /// app lets it be when that is larger, as Music's 980 pt wide window on a phone held upright, which then shows all of
  /// it, smaller. A window that fits the phone gets the phone's size back from the one before.
  private func makeRoom(for id: CGWindowID) async {
    guard let stage = stage() else { return }
    let minimum = WindowServer.minimumSize(of: id) ?? .zero
    let needed = CGSize(width: max(minimum.width, extraRoom.width), height: max(minimum.height, extraRoom.height))
    guard await stage.fit(needed) else { return }
    log.info("Window \(id) needs at least \(Int(needed.width))x\(Int(needed.height)) pt; display points scaled \(stage.pointScale)")
    onDisplayChanged()
  }

  /// Puts a window opened from the shown one, such as a document double-clicked in Finder, on the stage in its place.
  /// Only a new window that takes focus from the shown one counts, so someone at the Mac switching to their own windows
  /// keeps them. Runs on each change `FocusWatcher` reports.
  func focusChanged() async {
    guard placement != nil else {
      lastFocus = nil
      return
    }
    guard launching == 0, !awaiting else { return }
    let focus = await launcher.focusedWindow()
    guard launching == 0, !awaiting, focus?.id != lastFocus, let placed = placement, placed.windowID == lastFocus else {
      if let focus { lastFocus = focus.id }
      return
    }
    // Another app came forward from the shown window. Its window can take seconds, and apps such as Microsoft Word report
    // neither its creation nor its focus to Accessibility while they load, so it is looked for until it comes.
    guard let focus, focus.processIdentifier == placed.processIdentifier else {
      return await awaitWindow(replacing: placed.windowID)
    }
    // A window of the same app is already there to move, so the phone isn't told an app is opening.
    lastFocus = focus.id
    guard windowsAtPlacement?.contains(focus.id) == false else { return }
    await show(focus)
  }

  /// Looks for a new window taking focus in the frontmost app, which took it from window `shownID` on the stage, and puts
  /// it there. The phone covers its stream from the start, so it never shows the old window for seconds. An app opening
  /// a document comes forward with its existing windows first, so only a window that wasn't there when the shown one was
  /// placed counts.
  private func awaitWindow(replacing shownID: CGWindowID) async {
    guard let app = NSWorkspace.shared.frontmostApplication else { return }
    awaiting = true
    defer { awaiting = false }
    tellController(.awaitingWindow(appName: app.localizedName ?? ""))
    let start = ContinuousClock.now
    // A cold launch shows its first window long after it comes forward.
    while ContinuousClock.now - start < .seconds(10) || !app.isFinishedLaunching && ContinuousClock.now - start < .seconds(30) {
      try? await Task.sleep(for: .milliseconds(150))
      // The session ended, or the phone picked a window itself.
      guard placement?.windowID == shownID, launching == 0 else { return }
      guard let focus = await launcher.focusedWindow() else { continue }
      if focus.id == shownID { break }
      guard windowsAtPlacement?.contains(focus.id) == false else { continue }
      lastFocus = focus.id
      awaiting = false
      return await show(focus)
    }
    lastFocus = await launcher.focusedWindow()?.id
    tellController(.noWindowOpened)
  }

  private func show(_ window: (id: CGWindowID, processIdentifier: pid_t)) async {
    await show(window: window.id, of: window.processIdentifier, reply: tellController)
  }

  /// Where `placement`'s window goes back to, off the stage. macOS remembers the display a window was on by its ID, so a
  /// stage made again with the same ID brings the window back onto it, and its frame then is on the stage: its frame
  /// from before the stage was made is used, or else, for a window that came after, it is centered on the Mac's display.
  private func homeFrame(of placement: WindowPlacement, offStage stageBounds: CGRect) -> CGRect? {
    guard let frame = placement.frame else { return nil }
    if !stageBounds.contains(CGPoint(x: frame.midX, y: frame.midY)) { return frame }
    if let home = homes[placement.windowID] { return home }
    let display = CGDisplayBounds(CGMainDisplayID())
    let size = CGSize(width: min(frame.width, display.width), height: min(frame.height, display.height))
    return CGRect(x: display.midX - size.width / 2, y: display.midY - size.height / 2, width: size.width, height: size.height)
  }
}
