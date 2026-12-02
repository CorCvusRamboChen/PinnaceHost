import Foundation

/// Client → host control messages, the CBOR on `RelayChannel.control` (`Host/Protocol/v1.md`, section 5.1). Input events
/// and attachments aren't here: see `InputEvent` and `Blob`. Closing the relay connection ends the session.
public enum ControlRequest: Codable, Hashable, Sendable {
  /// Answers `pairingRequired`: the Mac shows a code to type, and answers `enterCode`. `deviceName` is what the Mac
  /// shows and lists the phone as. See `Pairing`.
  case requestCode(deviceName: String)
  /// The phone's commitment to bit `round` of the code its person typed, after `enterCode` or `codeRejected`; round 0
  /// starts an attempt. See `Passkey`.
  case passkeyCommit(round: Int, commitment: Data)
  /// Opens the phone's commitment for `round`, once the Mac committed to its own.
  case passkeyReveal(round: Int, nonce: Data)
  /// Answers `passwordRequired` with the Mac's login password, which the phone keeps to unlock the Mac with. Sent only
  /// to a Mac the phone knows, by the key it saved for it or from its iCloud account, or one whose commitments opened
  /// to the code typed on the phone for every round in this connection. Answered with `hello`, or with
  /// `authenticationFailed`.
  case authenticate(password: String, deviceName: String)
  /// Asks a host that greeted with `hello` or `passwordRequired` to pair anyway, before `beginSession`: the phone
  /// doesn't know the Mac's key yet, as after the Mac's identity changed, so it can't tell the Mac from a device posing
  /// as it. Answered with `pairingRequired`, or `authenticationFailed(.pairingClosed)`.
  case requestPairing
  /// Asks for a small picture of the Mac's screen as it is now, answered with a `preview` blob. Heard once the phone is
  /// let in, with or without a session, so a phone can show its Macs' screens in its list.
  case fetchPreview
  /// Starts the session. Every session shows the same display, made at the size of the first one's phone; `role` says
  /// whether this one operates the Mac or watches.
  case beginSession(options: SessionOptions, role: SessionRole)
  /// Makes this session the one that operates the Mac, the one that did watching from then on. Every session is told
  /// with `controller`.
  case takeControl
  /// Resizes the display, for example when the phone turns; only the operating session's is heard. Every session is
  /// sent `display`.
  case resizeDisplay(width: Int, height: Int)
  /// Asks for a keyframe, after the phone could not decode the stream.
  case requestKeyframe
  /// Changes `SessionOptions.maxBitrate` while the session runs.
  case setMaxBitrate(bitrate: Int)
  /// Changes `SessionOptions.fitsContent` while the session runs.
  case setFitsContent(fits: Bool)
  /// Types `text` with the modifiers held, as if each character were typed on the Mac's keyboard.
  case text(String)
  /// Takes keyboard focus out of the text input it is in, as the phone puts its keyboard away. The Mac tells where focus
  /// went with `textInputFocus`, as for any move.
  case leaveTextInput
  /// Asks for the frontmost app's menu bar; the host answers with `menuBar` and pushes it again whenever another app
  /// comes forward.
  case fetchMenuBar
  /// Asks for the items of top-level menu `index`, answered with `menu`.
  case fetchMenu(pid: Int32, index: Int)
  /// Chooses the item at `path` (see `MenuItem`) as if clicked.
  case pressMenuItem(pid: Int32, path: [Int])
  /// Asks for the frontmost app's Touch Bar, answered with `touchBar`; the host pushes it again whenever another app
  /// comes forward.
  case fetchTouchBar
  /// Presses the Touch Bar item at `path`: an index into the top-level items, then into each one's children. Answered
  /// with the Touch Bar as it is afterwards, or `touchBarFailed`.
  case pressTouchBarItem(pid: Int32, path: [Int])
  /// Asks for the launcher, answered with `launcher`, then a blob for every app icon whose path is not in
  /// `cachedIcons`, and a blob for every window.
  case fetchLauncher(cachedIcons: [String])
  /// Opens the app at `path` and puts its window full screen on the session's display. Answered with `launched` once
  /// it is there, or `launchFailed`.
  case openApp(path: String)
  /// Brings window `id` to the session's display and puts it full screen, like `openApp`.
  case showWindow(id: UInt32, pid: Int32)
  /// Closes window `id` as its close button does. Answered with `launcher` once it closed, or `closeFailed`.
  case closeWindow(id: UInt32, pid: Int32)
  /// Unlocks the Mac's screen with its login password, typed into the lock screen once the Mac checked it. Answered
  /// with `screenUnlocked`, or `unlockFailed`.
  case unlock(password: String)
  /// Changes `SessionOptions.audio` while the session runs, as the phone mutes the Mac or stops showing the session.
  case setAudio(on: Bool)
  /// What the phone's camera sends now, on `video`; nil when it sends nothing. Sent whenever it changes, as on
  /// `captureWanted`.
  case captureState(camera: CameraState?)
  /// The phone can't send what `captureWanted` asks for.
  case captureFailed(reason: CaptureFailure)
  /// Asks for the menu of the Dock tile of the app at `path`, a `LauncherApp`'s, as a right-click opens it. Answered
  /// with `dockMenu`, or `menuFailed`.
  case fetchDockMenu(path: String)
  /// Chooses the item at index path `item` of that menu (see `MenuItem`) as if clicked. Answered only when it fails,
  /// with `menuFailed`; a window it brings forward comes to the session's display as with `awaitingWindow`.
  case pressDockMenuItem(path: String, item: [Int])

  /// A message's key is its case's position, and a field's its position in the case, so new ones go at the end.
  private enum CodingKeys: Int, CodingKey {
    case requestCode, passkeyCommit, passkeyReveal, authenticate, requestPairing, fetchPreview, beginSession, takeControl
    case resizeDisplay, requestKeyframe, setMaxBitrate, setFitsContent, text, leaveTextInput, fetchMenuBar, fetchMenu
    case pressMenuItem, fetchTouchBar, pressTouchBarItem, fetchLauncher, openApp, showWindow, closeWindow, unlock
    case setAudio, captureState, captureFailed, fetchDockMenu, pressDockMenuItem
  }
  private enum RequestCodeCodingKeys: Int, CodingKey { case deviceName }
  private enum PasskeyCommitCodingKeys: Int, CodingKey { case round, commitment }
  private enum PasskeyRevealCodingKeys: Int, CodingKey { case round, nonce }
  private enum AuthenticateCodingKeys: Int, CodingKey { case password, deviceName }
  private enum BeginSessionCodingKeys: Int, CodingKey { case options, role }
  private enum ResizeDisplayCodingKeys: Int, CodingKey { case width, height }
  private enum SetMaxBitrateCodingKeys: Int, CodingKey { case bitrate }
  private enum SetFitsContentCodingKeys: Int, CodingKey { case fits }
  private enum TextCodingKeys: Int, CodingKey { case _0 }
  private enum FetchMenuCodingKeys: Int, CodingKey { case pid, index }
  private enum PressMenuItemCodingKeys: Int, CodingKey { case pid, path }
  private enum PressTouchBarItemCodingKeys: Int, CodingKey { case pid, path }
  private enum FetchLauncherCodingKeys: Int, CodingKey { case cachedIcons }
  private enum OpenAppCodingKeys: Int, CodingKey { case path }
  private enum ShowWindowCodingKeys: Int, CodingKey { case id, pid }
  private enum CloseWindowCodingKeys: Int, CodingKey { case id, pid }
  private enum UnlockCodingKeys: Int, CodingKey { case password }
  private enum SetAudioCodingKeys: Int, CodingKey { case on }
  private enum CaptureStateCodingKeys: Int, CodingKey { case camera }
  private enum CaptureFailedCodingKeys: Int, CodingKey { case reason }
  private enum FetchDockMenuCodingKeys: Int, CodingKey { case path }
  private enum PressDockMenuItemCodingKeys: Int, CodingKey { case path, item }

  /// The phases this request may be sent in. A request outside them is a protocol violation.
  public var phases: Set<RelayPhase> {
    switch self {
    case .requestCode, .passkeyCommit, .passkeyReveal, .authenticate: [.admission]
    case .requestPairing: [.admission, .admitted]
    case .beginSession: [.admitted]
    case .fetchPreview: [.admitted, .session]
    case .takeControl, .resizeDisplay, .requestKeyframe, .setMaxBitrate, .setFitsContent, .text, .leaveTextInput,
      .fetchMenuBar, .fetchMenu, .pressMenuItem, .fetchTouchBar, .pressTouchBarItem, .fetchLauncher, .openApp,
      .showWindow, .closeWindow, .unlock, .setAudio, .captureState, .captureFailed,
      .fetchDockMenu, .pressDockMenuItem: [.session]
    }
  }
}

/// The phases of a relay connection, in order (`Host/Protocol/v1.md`, section 6).
public enum RelayPhase: Sendable, Hashable {
  /// From the preambles until `hello`.
  case admission
  /// After `hello`, until `beginSession`.
  case admitted
  /// After `beginSession`, until `sessionReady`.
  case starting
  /// After `sessionReady`.
  case session
}
