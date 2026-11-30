import Foundation

/// Host → client control messages carried on `RelayChannel.control`.
public enum ControlResponse: Codable, Hashable, Sendable {
  /// Sent when a client the host approved connects, or once its password let it in. Nothing else comes before it but
  /// pairing and the password.
  case hello(HostCapabilities)
  /// Sent instead of `hello` to a client whose key the host doesn't know, neither from the same iCloud account nor
  /// from an earlier pairing, and in answer to `requestPairing`, while the host's pairing window is open; answered
  /// with `requestCode` (see `Pairing`). With the window closed the host sends
  /// `authenticationFailed(.pairingClosed)` instead and closes the connection, as it does if the window closes before
  /// the pairing ends. The host ignores every request but the next step of pairing until it sends `hello`.
  case pairingRequired
  /// Asks for the login password of `user`, the Mac's: sent instead of `hello` to a phone on the Mac's iCloud account
  /// that hasn't given it yet, and after the last `passkeyReveal` of a code that passed. Answered with `authenticate`;
  /// a phone that can't tell this Mac from a device posing as it answers `requestPairing` instead.
  case passwordRequired(MacUser)
  /// The password `authenticate` gave was wrong; the Mac waits for another, as the login window does, and makes a
  /// phone that keeps getting it wrong wait longer before checking the next.
  case passwordRejected
  /// The Mac shows a code for the phone's person to type; answered with `passkeyCommit` for round 0.
  case enterCode
  /// The Mac's commitment to bit `round` of the code it shows. See `Passkey`.
  case passkeyCommit(round: Int, commitment: Data)
  /// Opens the Mac's commitment for `round`, once the phone's opened to the Mac's bit.
  case passkeyReveal(round: Int, nonce: Data)
  /// The attempt that began with `passkeyCommit` for round 0 didn't pass; the phone may start another.
  case codeRejected(CodeRejection)
  /// Pairing didn't let the client in; the connection closes after it.
  case authenticationFailed(AuthenticationFailure)
  /// The Mac's main display as a JPEG at most 640 pixels wide, answering `fetchPreview`; empty when it can't be
  /// captured, as without the Screen Recording permission.
  case preview(jpeg: Data)
  /// Sent once the session's display exists and its video is about to start.
  case sessionReady(display: DisplayGeometry)
  /// Which session operates the Mac: sent right after `sessionReady`, and to every session whenever it changes.
  /// `showsWindow` says whether the display shows a window, for a session that just came to operate the Mac.
  case controller(Controller, showsWindow: Bool)
  /// Sent if the host cannot start the session, for example without the Screen Recording permission.
  case sessionFailed(String)
  /// The display after the operating session's `resizeDisplay`, sent to every session.
  case display(DisplayGeometry)
  /// What the video is sent as now; it changes as the bitrate follows the network.
  case quality(StreamQuality)
  /// The frontmost app's menu bar, sent on `fetchMenuBar` and whenever the frontmost app changes.
  case menuBar(MenuBar)
  /// The items of one top-level menu, answering `fetchMenu`.
  case menu(processIdentifier: Int32, index: Int, items: [MenuItem])
  /// A menu request could not be served, for example without the Accessibility permission.
  case menuFailed(String)
  /// The launcher's windows and apps, answering `fetchLauncher`.
  case launcher(LauncherContents)
  /// An app's icon as PNG, keyed by its bundle path.
  case appIcon(path: String, png: Data)
  /// A window's current contents as JPEG.
  case windowThumbnail(id: UInt32, jpeg: Data)
  /// The window `openApp` or `showWindow` asked for is full screen on the phone's display, its animation over.
  case launched
  /// `openApp` or `showWindow` could not be done.
  case launchFailed(String)
  /// `appName` took focus from the window on the phone's display, and the window it opens is coming there in its place,
  /// answered like `showWindow` with `launched` or `launchFailed`, or with `noWindowOpened` when none comes in time.
  case awaitingWindow(appName: String)
  /// The app `awaitingWindow` announced opened no new window in time, or focus went back to the phone's window.
  case noWindowOpened
  /// The window on the phone's display closed, or its app quit, and the display shows nothing.
  case windowClosed
  /// `closeWindow` could not be done, or the window is still open, as when its app asks whether to save it.
  case closeFailed(String)
  /// App `processIdentifier`'s Touch Bar, empty when it has none or it can't be read.
  case touchBar(processIdentifier: Int32, snapshot: TouchBarSnapshot)
  /// A JPEG preview of the tab titled `title` in a tab scrubber, such as Safari's, sent apart from `touchBar` so many tabs
  /// never outgrow one frame.
  case touchBarPreview(title: String, jpeg: Data)
  /// A Touch Bar press could not be done.
  case touchBarFailed(String)
  /// Focus moved into a text input on the phone's display, or out of one with nil; also sent when another app comes
  /// forward.
  case textInputFocus(TextInputState?)
  /// The insertion point of the focused input moved, as typing or a click moves it.
  case textInputMoved(TextInputState)
  /// The Mac's screen is locked, and `user`'s password unlocks it: sent right after `sessionReady` if it is, and
  /// whenever it locks.
  case screenLocked(MacUser)
  /// The Mac's screen unlocked, at the Mac or answering `unlock`.
  case screenUnlocked
  /// `unlock` didn't unlock the screen.
  case unlockFailed(UnlockFailure)
}

public enum AuthenticationFailure: String, Codable, Hashable, Sendable {
  case wrongPassword
  /// The code passed too late, after the window or its attempt ended, or the phone is no longer on the Mac's iCloud
  /// account.
  case denied
  /// The host isn't taking pairings or passwords for now, after too many wrong ones, the last of which may be the one
  /// just given, or the window's codes ran out (`Pairing.CodeSchedule.maxFailures`); the window is closed then.
  case tooManyAttempts
  /// The host doesn't know the client and its pairing window is closed: someone has to open it at the Mac first.
  /// Sent instead of `pairingRequired`, before anything else; nothing was shown at the Mac and no password checked.
  case pairingClosed
}

/// Whose login password `ControlResponse.passwordRequired` asks for, as the phone shows it.
public struct MacUser: Codable, Hashable, Sendable {
  /// The full name, else the account name.
  public var name: String
  /// The account picture as a small JPEG, if it has one.
  public var picture: Data?
  /// The Mac's name, as `HostCapabilities.computerName`, so the phone can say whose password it asks for before
  /// `hello`.
  public var computerName: String

  public init(name: String, picture: Data?, computerName: String) {
    self.name = name
    self.picture = picture
    self.computerName = computerName
  }
}

/// Why the Mac didn't take a typed code; the phone may try again with the code the Mac shows now.
public enum CodeRejection: String, Codable, Hashable, Sendable {
  /// A bit didn't match: the code was mistyped, or had already changed. The Mac shows a new one.
  case wrong
  /// Another attempt is running, or the last one began less than a second ago. Nothing was used up.
  case tooSoon
}

/// Why `ControlRequest.unlock` left the Mac locked.
public enum UnlockFailure: String, Codable, Hashable, Sendable {
  /// The password isn't the Mac's login password; nothing was typed.
  case wrongPassword
  /// The password was typed but the screen stayed locked, as when the lock screen didn't take the keystrokes.
  case stillLocked
}
