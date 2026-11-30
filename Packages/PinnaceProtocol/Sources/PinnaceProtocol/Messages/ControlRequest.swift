import Foundation

/// Client → host control messages, the JSON on `RelayChannel.control` (`Host/Protocol/v1.md`, section 5.1). Input events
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
  case resizeDisplay(pixelWidth: Int, pixelHeight: Int)
  /// Asks for a keyframe, after the phone could not decode the stream.
  case requestKeyframe
  /// How the video arrived since the last report, sent every quarter second; the host's bitrate follows it.
  case receiverReport(report: ReceiverReport)
  /// Changes `SessionOptions.maxBitrate` while the session runs.
  case setMaxBitrate(bitrate: Int)
  /// Changes `SessionOptions.fitsContent` while the session runs.
  case setFitsContent(fits: Bool)
  /// Types `text` with the modifiers held, as if each character were typed on the Mac's keyboard.
  case text(text: String)
  /// Takes keyboard focus out of the text input it is in, as the phone puts its keyboard away. The Mac tells where focus
  /// went with `textInputFocus`, as for any move.
  case leaveTextInput
  /// Asks for the frontmost app's menu bar; the host answers with `menuBar` and pushes it again whenever another app
  /// comes forward.
  case fetchMenuBar
  /// Asks for the items of top-level menu `index`, answered with `menu`.
  case fetchMenu(processIdentifier: Int32, index: Int)
  /// Chooses the item at `path` (see `MenuItem`) as if clicked.
  case pressMenuItem(processIdentifier: Int32, path: [Int])
  /// Asks for the frontmost app's Touch Bar, answered with `touchBar`; the host pushes it again whenever another app
  /// comes forward.
  case fetchTouchBar
  /// Presses the Touch Bar item at `path`: an index into the top-level items, then into each one's children. Answered
  /// with the Touch Bar as it is afterwards, or `touchBarFailed`.
  case pressTouchBarItem(processIdentifier: Int32, path: [Int])
  /// Asks for the launcher, answered with `launcher`, then a blob for every app icon whose path is not in
  /// `cachedIcons`, and a blob for every window.
  case fetchLauncher(cachedIcons: [String])
  /// Opens the app at `path` and puts its window full screen on the session's display. Answered with `launched` once
  /// it is there, or `launchFailed`.
  case openApp(path: String)
  /// Brings window `id` to the session's display and puts it full screen, like `openApp`.
  case showWindow(id: UInt32, processIdentifier: Int32)
  /// Closes window `id` as its close button does. Answered with `launcher` once it closed, or `closeFailed`.
  case closeWindow(id: UInt32, processIdentifier: Int32)
  /// Unlocks the Mac's screen with its login password, typed into the lock screen once the Mac checked it. Answered
  /// with `screenUnlocked`, or `unlockFailed`.
  case unlock(password: String)
}
