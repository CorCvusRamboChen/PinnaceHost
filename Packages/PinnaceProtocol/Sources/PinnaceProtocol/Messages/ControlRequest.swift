import Foundation

/// Client → host control messages carried on `RelayChannel.control`.
/// Closing the relay connection ends the session.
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
  /// Asks for a small picture of the Mac's screen as it is now, answered with `preview`. Heard once the phone is let
  /// in, with or without a session, so a phone can show its Macs' screens in its list.
  case fetchPreview
  /// Starts the session. Every session shows the same display, made at the size of the first one's phone; `role` says
  /// whether this one operates the Mac or watches.
  case beginSession(SessionOptions, role: SessionRole)
  /// Makes this session the one that operates the Mac, the one that did watching from then on. Every session is told
  /// with `controller`.
  case takeControl
  /// Resizes the display, for example when the phone turns; only the operating session's is heard. Every session is
  /// sent `display`.
  case resizeDisplay(pixelWidth: Int, pixelHeight: Int)
  /// Asks for a keyframe, after the phone could not decode the stream.
  case requestKeyframe
  /// How the video arrived since the last report, sent every quarter second; the host's bitrate follows it.
  case receiverReport(ReceiverReport)
  /// Changes `SessionOptions.maxBitrate` while the session runs.
  case setMaxBitrate(Int)
  /// Changes `SessionOptions.fitsContent` while the session runs.
  case setFitsContent(Bool)
  /// Presses or releases the key for an X11 keysym (see `Keysym`). Modifiers stay held until released.
  case key(keysym: UInt32, down: Bool)
  /// Types `text` with the modifiers held, as if each character were typed on the Mac's keyboard.
  case text(String)
  /// Takes keyboard focus out of the text input it is in, as the phone puts its keyboard away. The Mac tells where focus
  /// went with `textInputFocus`, as for any move.
  case leaveTextInput
  /// Asks for the frontmost app's menu bar once the session is ready; the host answers with `menuBar` and pushes it
  /// again whenever another app comes forward.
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
  /// Asks for the launcher, answered with `launcher`, then `appIcon` for every app whose path is not in
  /// `cachedIcons`, and `windowThumbnail` for every window.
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
  /// Moves the pointer on the session's virtual display and holds `buttons` (bit 0 left, bit 1 right, bit 2 middle).
  /// `x` and `y` run from 0 at the display's top-left to 1 at its bottom-right.
  case pointer(x: Double, y: Double, buttons: UInt8)
  /// Scrolls at a point given like `pointer`'s, the way a trackpad does: the content follows the fingers by `dx` and
  /// `dy`, fractions of the display's width and height, positive right and down. For `momentumBegan` they are the
  /// flick's velocity per second instead.
  case scroll(x: Double, y: Double, dx: Double, dy: Double, phase: ScrollGesturePhase)
  /// Pinches at a point given like `pointer`'s, the way a trackpad does: the content grows by `amount` since the last
  /// one, 0.1 for a tenth bigger, negative for smaller.
  case magnify(x: Double, y: Double, amount: Double, phase: MagnifyPhase)
}

/// Where a `scroll` falls in a trackpad-style gesture. Apps scroll smoothly and rubber-band only with phased events.
public enum ScrollGesturePhase: String, Codable, Hashable, Sendable {
  case began, changed, ended
  /// The glide after a flick. The phone sends only `momentumBegan`, with the velocity, and `momentumEnded` when a touch
  /// catches the glide; the host runs it in between, keeping 0.998 of the velocity every millisecond as UIScrollView does,
  /// and ends it once it slows to a stop.
  case momentumBegan, momentum, momentumEnded
}

/// Where a `magnify` falls in a pinch.
public enum MagnifyPhase: String, Codable, Hashable, Sendable {
  case began, changed, ended
}
