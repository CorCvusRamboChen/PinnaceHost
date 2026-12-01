# Pinnace Host

English | [简体中文](README.zh-CN.md)

The Mac side of [Pinnace](https://pinnace.app), which lets an iPhone control a Mac. Pinnace Host is a menu bar app.
It gives a paired iPhone its own virtual display, streams that display to the phone, and takes the phone's touch,
keyboard and pointer input back. It can also put the phone's camera among the Mac's cameras.

This repository holds the host, the wire protocol (spec, shared test vectors, a Swift implementation and a Rust
core), and the camera extension. The iPhone app is not part of it.

## Requirements

- An Apple silicon Mac with macOS 26 or later. The Rust core is built for `aarch64-apple-darwin` only.
- Xcode 27.2 or later (Swift 6.2 tools).
- Rust stable from [rustup](https://rustup.rs), with the Apple targets the core is built for:

  ```sh
  rustup target add aarch64-apple-darwin aarch64-apple-ios aarch64-apple-ios-sim
  ```

  The iOS targets are there because the same `PinnaceCore` package also serves the iPhone app.

## Building

The app links the Rust core through the `PinnaceCore` package, and that package's binary and generated Swift are
build output, not in git. Build them once before opening Xcode on a fresh checkout, and again after changing `Core/`:

```sh
Core/ffi/build-apple.sh            # release build; pass "debug" for a debug build
```

Then open `PinnaceHost.xcodeproj`, or use the scripts:

```sh
scripts/install.sh                 # build, replace /Applications/PinnaceHost.app and open it
scripts/package.sh                 # Developer ID signed, notarized DMG in .build/
```

Both scripts run `Core/ffi/build-apple.sh` themselves. `install.sh` keeps the app's signature, so the Screen Recording
and Accessibility grants carry over from one install to the next.

If `xcode-select` points at the Command Line Tools, prefix Xcode and SwiftPM commands with
`DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`; the scripts already do this.

### Signing

`Config/PinnaceHost.xcconfig` has only placeholders: no team, the bundle id prefix `com.example`, no entitlements and
no Cloudflare client. To sign with your own Apple team, create `Config/Local.xcconfig` (it is gitignored):

```
DEVELOPMENT_TEAM = ABCDE12345
PINNACE_BUNDLE_ID_PREFIX = com.yourname
PINNACE_HOST_ENTITLEMENTS = $(SRCROOT)/Config/Local.entitlements
```

`PINNACE_HOST_ENTITLEMENTS` is optional. Without it the host still runs, but it has no camera and trusts only phones
paired at the Mac. Entitlements you may want there:

- `com.apple.developer.system-extension.install`, to activate the camera extension (see below).
- An iCloud container with CloudKit (`com.apple.developer.icloud-container-identifiers` and
  `com.apple.developer.icloud-services`), to trust the devices of your own iCloud account without pairing. The host
  reads the container back from its own signature; the phone must name the same container.

`PINNACE_CLOUDFLARE_CLIENT_ID` turns on remote connections over Cloudflare. It names an OAuth client of your own
Cloudflare account; `Config/PinnaceHost.xcconfig` says what the client needs.

## Tests

```sh
(cd Packages/PinnaceProtocol && swift test)      # the Swift protocol and the Cloudflare client
(cd Core && cargo test)                          # the Rust core, against the same vectors
```

## Permissions

The setup window asks for these when it first opens:

- **Accessibility**, to move the pointer, type, read menus and the Touch Bar, and place windows.
- **Screen Recording**, to stream the phone's display and capture window previews.
- **Audio capture**, to send the Mac's own sound to the phone. No public API asks for it, so the host goes through
  TCC's private calls; see `PinnaceHost/Permissions/HostPermissions.swift`.

## Camera extension

`PinnaceCamera/` is a Core Media I/O camera extension, carried inside the app as a system extension. Once active,
"Pinnace 摄像头" shows up in FaceTime, Zoom and every other camera app; the host feeds it frames from the phone's
camera through the extension's sink stream, and the extension shows a placeholder while no phone is sending.

Activation has a few conditions:

- The app must run from `/Applications`. `scripts/install.sh` puts it there; a build run from DerivedData can't
  activate the extension.
- The app needs the `com.apple.developer.system-extension.install` entitlement, and so a paid Apple Developer team
  whose provisioning profile includes the System Extension capability. `install.sh` passes
  `-allowProvisioningUpdates` so Xcode can add it.
- The first time, macOS asks to allow the extension in System Settings (General > Login Items & Extensions).
- macOS replaces an active extension only with a different version, so `install.sh` gives every build its own
  `CURRENT_PROJECT_VERSION`. A replaced or removed extension may stay loaded until the Mac restarts.

`systemextensionsctl list` shows what is installed. The extension's logs are in Console, not Xcode.

## Protocol

[`Protocol/v1.md`](Protocol/v1.md) is the wire protocol between phone and Mac, and it is authoritative: where an
implementation disagrees with it, the spec wins. Phone and Mac talk TLS 1.3 or QUIC on port 5988, accept each other
by device key, and carry control messages in CBOR beside the video, audio and input channels.

[`Protocol/vectors/v1.json`](Protocol/vectors/v1.json) is written by the Swift encoders
(`PINNACE_WRITE_VECTORS=1 swift test --filter vectorsFileIsWhatTheSwiftEncodersWrite`), and both the Swift package
and the Rust core read it back, so the two can't drift apart unnoticed. [`Core/README.md`](Core/README.md) describes
the Rust core.

## Layout

```
PinnaceHost.xcodeproj         the menu bar app's project
PinnaceHost/                  the app
  App/                        the app's scenes: menu bar panel and setup window
  Session/                    HostModel runs the sessions; StageWindows, StagePointer and FrontAppFeed do what
                              happens on the phone's display: windows, pointer, menus, Touch Bar, text focus
  Relay/                      the listener on port 5988 and one RelaySession per connected phone
  Remote/                     remote connections over Cloudflare
  Camera/                     activating the camera extension and feeding it the phone's camera
  Trust/                      which phones may connect, pairing, the login password check, this Mac's name and addresses
  Permissions/                Accessibility and Screen Recording, as they stand
  Views/                      the menu bar panel, pairing and setup
PinnaceCamera/                the camera extension
Packages/PinnaceProtocol/     the wire format between phone and Mac in Swift, with its tests
  PinnaceProtocol/            transport, messages, pairing, identity, and the models the messages carry
  PinnaceCloudflare/          the Cloudflare account, mailbox and TURN credentials remote connections use
Packages/PinnaceCore/         the Rust core as a Swift package, built by Core/ffi/build-apple.sh
Packages/PinnaceHostKit/      what the host does on the Mac, without any UI
  Display/                    the virtual display, the privacy screen, the lock screen
  Capture/                    ScreenCaptureKit capture, HEVC and AAC-ELD encoding, system audio, previews
  Input/                      pointer, keys, keyboard layout
  Windows/                    listing apps and windows, moving a window onto the phone's display, window server events
  Accessibility/              focus, focused text, menu bars
  TouchBar/                   reading an app's Touch Bar
  System/                     logging, and the private system calls in one place
Core/                         pinnace-core, the protocol in Rust: frames, messages, keys, pairing, and the carriers
                              (TLS over a stream, QUIC, ICE); vendor/ holds two patched crates, see Core/Cargo.toml
Protocol/                     the wire protocol, v1: the spec and the shared test vectors
Config/                       build settings, Info.plists and entitlements; signing placeholders
scripts/                      install.sh, package.sh, forget-displays.swift
```

Dependencies run one way: the app uses the packages, `PinnaceHostKit` uses `PinnaceProtocol`, and
`PinnaceProtocol` uses only Apple's frameworks, so a client can depend on it alone.

## Private system interfaces

The host relies on a few interfaces macOS doesn't publish, so it can't be sandboxed or shipped on the Mac App Store.
They are declared in `Packages/PinnaceHostKit/Sources/CGVirtualDisplay` and
`Packages/PinnaceHostKit/Sources/PinnaceHostKit/System/PrivateAPI.swift`, or loaded by name where they are used:

- `CGVirtualDisplay` (CoreGraphics) for the phone's display.
- SkyLight's window notifications, window queries and off-screen window capture.
- `_AXUIElementGetWindow` to tell which window an Accessibility element is.
- `TCCAccessPreflight` and `TCCAccessRequest` (TCC) for the audio capture permission.
- `DFRTouchBarSimulatorCreate` (DFRFoundation) so apps build their Touch Bar on Macs without one.

Every virtual display uses one of four fixed serial numbers. ColorSync registers a device for good for each new
serial, and a few dozen leftovers make apps hang for seconds when they come forward;
`sudo swift scripts/forget-displays.swift` removes leftovers that other tools made.

## License

Apache License 2.0; see [LICENSE](LICENSE). The vendored crates under `Core/vendor/` keep their own licenses.
