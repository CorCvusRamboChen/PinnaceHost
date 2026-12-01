# Pinnace Host

The Mac side of [Pinnace](https://pinnace.app): a menu bar app that gives a paired iPhone its own virtual display,
streams it, and takes input back.

Requires macOS 26 or later. Built with Xcode 27.2 (Swift 6.2 tools).

## Layout

```
PinnaceHost.xcodeproj         the menu bar app's project
PinnaceHost/                  the app
  App/                        the app's scenes: menu bar panel and setup window
  Session/                    HostModel runs the sessions; StageWindows, StagePointer and FrontAppFeed do what
                              happens on the phone's display: windows, pointer, menus, Touch Bar, text focus
  Relay/                      the TLS listener on port 5988 and one RelaySession per connected phone
  Trust/                      which phones may connect, pairing, the login password check, this Mac's name and addresses
  Permissions/                Accessibility and Screen Recording, as they stand
  Views/                      the menu bar panel, pairing and setup
Packages/PinnaceProtocol/     the wire format between phone and Mac, with its tests
  Transport/                  TLS parameters, frames, video packets
  Messages/                   ControlRequest and ControlResponse
  Pairing/                    the code shown at the Mac and the passkey rounds that check it
  Identity/                   device keys, and the iCloud directory of an account's devices
  Models/                     what the messages carry: session options, launcher, menus, Touch Bar, text input
Protocol/                     the wire protocol, v1: the spec (v1.md) and the shared test vectors every
                              implementation checks itself against
Core/                         pinnace-core, the protocol in Rust for every platform: frames, messages, keys, pairing,
                              and both carriers (TLS over TCP or a tunnel's stream, and QUIC); see Core/README.md
Packages/PinnaceHostKit/      what the host does on the Mac, without any UI
  Display/                    the virtual display, the privacy screen, the lock screen
  Capture/                    ScreenCaptureKit capture, HEVC and AAC-ELD encoding, previews
  Input/                      pointer, keys, keyboard layout
  Windows/                    listing apps and windows, moving a window onto the phone's display, window server events
  Accessibility/              focus, focused text, menu bars
  TouchBar/                   reading an app's Touch Bar
  System/                     logging, and the private system calls in one place
Config/                       build settings; signing placeholders
scripts/                      install.sh, package.sh, forget-displays.swift
```

Dependencies run one way: the app uses both packages, `PinnaceHostKit` uses `PinnaceProtocol`, and `PinnaceProtocol`
uses only Apple's frameworks, so a client can depend on it alone.

## Building

Everything here builds on its own. Open `PinnaceHost.xcodeproj`, or:

```
scripts/install.sh                               # build, install to /Applications and open
scripts/package.sh                               # Developer ID signed, notarized DMG in .build/
(cd Packages/PinnaceProtocol && swift test)      # the protocol's tests
(cd Core && cargo test)                          # the Rust core's tests, against the same vectors
```

`Protocol/v1.md` is authoritative. `Protocol/vectors/v1.json` is written by the Swift encoders
(`PINNACE_WRITE_VECTORS=1 swift test --filter vectorsFileIsWhatTheSwiftEncodersWrite`), and both the Swift package and
the Rust core read it back, so the two can't drift apart unnoticed.

To sign with your own Apple team, create `Config/Local.xcconfig` (it is gitignored):

```
DEVELOPMENT_TEAM = ABCDE12345
PINNACE_BUNDLE_ID_PREFIX = com.yourname
```

Without an iCloud container the host still runs, and lets in only phones paired at the Mac. To trust the devices of
your own iCloud account without pairing, point `PINNACE_HOST_ENTITLEMENTS` at entitlements that name your container;
the host reads the container back from its own signature.

## Permissions

The setup window asks for both when it first opens:

- **Accessibility** to move the pointer, type, read menus and the Touch Bar, and place windows.
- **Screen Recording** to stream the phone's display and capture window previews.

## Private system interfaces

The host relies on a few interfaces macOS doesn't publish, so it can't be sandboxed or shipped on the Mac App Store.
They are declared in `Packages/PinnaceHostKit/Sources/CGVirtualDisplay` and
`Packages/PinnaceHostKit/Sources/PinnaceHostKit/System/PrivateAPI.swift`, or loaded by name where they are used:

- `CGVirtualDisplay` (CoreGraphics) for the phone's display.
- SkyLight's window notifications, window queries and off-screen window capture.
- `_AXUIElementGetWindow` to tell which window an Accessibility element is.
- `DFRTouchBarSimulatorCreate` (DFRFoundation) so apps build their Touch Bar on Macs without one.

Every virtual display uses one of four fixed serial numbers. ColorSync registers a device for good for each new serial,
and a few dozen leftovers make apps hang for seconds when they come forward; `sudo swift scripts/forget-displays.swift`
removes leftovers that other tools made.

## License

Apache License 2.0; see [LICENSE](LICENSE).
