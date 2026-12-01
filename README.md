<div align="center">

<img src=".github/icon.png" width="128" height="128" alt="Pinnace Host icon">

# Pinnace Host

**Remote desktop, reshaped for the hand: the Mac side of [Pinnace](https://pinnace.app).**

English | [简体中文](README.zh-CN.md)

[![License](https://img.shields.io/badge/license-Apache%202.0-blue)](LICENSE)
![macOS 26+](https://img.shields.io/badge/macOS-26%2B-black?logo=apple)
![Apple silicon](https://img.shields.io/badge/Apple%20silicon-arm64-555)
![Swift 6.2](https://img.shields.io/badge/Swift-6.2-F05138?logo=swift&logoColor=white)
![Rust](https://img.shields.io/badge/Rust-stable-B7410E?logo=rust)

</div>

Pinnace Host is a menu bar app. Instead of shrinking your Mac's screen onto a phone, it gives each paired phone a
display of its own, sized for the phone, streams it, and takes the phone's touch, keyboard and pointer back. Your
apps' windows move onto that display, and their menus and Touch Bar come along in a form made for touch.

This repository is the host, the wire protocol it speaks (spec, test vectors, a Swift implementation and a Rust core)
and its camera extension. **Get the phone app at [pinnace.app](https://pinnace.app).**

## Features

- **A display for the phone.** A virtual display at the phone's size and shape, streamed in HEVC; move any window onto
  it, or open apps right there.
- **Native menus, keys and Touch Bar.** The front app's menu bar and Touch Bar are read through Accessibility and shown
  as touch controls; typing goes into the focused text field, keyboard layout and all.
- **Sound.** The Mac's own audio plays on the phone, encoded in AAC-ELD.
- **Unlock from the phone.** A locked Mac can be unlocked from a phone that knows its login password.
- **Privacy screen.** While a phone uses the Mac, its own displays are covered, so no one at the desk sees the session.
- **iPhone as a camera.** An optional camera extension adds "Pinnace 摄像头" to FaceTime, Zoom and every other camera
  app, fed by the phone's camera.
- **Connects from anywhere.** On the local network the phone finds the Mac over Bonjour. From afar the two punch
  through NATs directly, with a relay of your own Cloudflare account as a fallback.

## Install

### Requirements

- An Apple silicon Mac with macOS 26 or later.
- Xcode 27.2 or later.
- Rust stable from [rustup](https://rustup.rs), with the Apple targets:

  ```sh
  rustup target add aarch64-apple-darwin aarch64-apple-ios aarch64-apple-ios-sim
  ```

  The iOS targets are there because the same `PinnaceCore` package also serves the phone app.

### Build from source

```sh
git clone https://github.com/hiouttime/PinnaceHost.git
cd PinnaceHost
scripts/install.sh
```

`install.sh` builds the Rust core and the app, puts it in `/Applications/PinnaceHost.app` and opens it. Running it
again replaces the app in place and keeps its signature, so the permissions you granted carry over. To build a
Developer ID signed, notarized DMG in `.build/` instead, run `scripts/package.sh`.

To work in Xcode, run `Core/ffi/build-apple.sh` once first (and again after changing `Core/`): the `PinnaceCore`
package's binary and generated Swift are build output, not in git. Then open `PinnaceHost.xcodeproj`.

If `xcode-select` points at the Command Line Tools, prefix Xcode and SwiftPM commands with
`DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`; the scripts already do this.

### Signing

`Config/PinnaceHost.xcconfig` holds only placeholders: no team, the bundle id prefix `com.example`, no entitlements
and no Cloudflare client. To sign with your own Apple team, create `Config/Local.xcconfig` (it is gitignored):

```
DEVELOPMENT_TEAM = ABCDE12345
PINNACE_BUNDLE_ID_PREFIX = com.yourname
PINNACE_HOST_ENTITLEMENTS = $(SRCROOT)/Config/Local.entitlements
```

`PINNACE_HOST_ENTITLEMENTS` is optional. Without it the host still runs, but it has no camera and trusts only phones
paired at the Mac. Entitlements you may want there:

- `com.apple.developer.system-extension.install`, for the camera extension. This needs a paid Apple Developer team
  whose provisioning profile includes the System Extension capability; `install.sh` passes
  `-allowProvisioningUpdates` so Xcode can add it.
- An iCloud container with CloudKit (`com.apple.developer.icloud-container-identifiers` and
  `com.apple.developer.icloud-services`), to trust the devices of your own iCloud account without pairing. The host
  reads the container back from its own signature; the phone must name the same container.

`PINNACE_CLOUDFLARE_CLIENT_ID` turns on remote connections. It names an OAuth client of your own Cloudflare account;
`Config/PinnaceHost.xcconfig` says what the client needs.

## Getting started

The first time Pinnace Host opens, its setup window walks through three steps:

1. **Grant permissions.**
   - **Accessibility**, to click, scroll and type, read menus and the Touch Bar, and place windows.
   - **Screen Recording**, to stream the phone's display and show window previews.
   - **Audio capture**, to send the Mac's sound to the phone.

   If no prompt appears, add Pinnace Host by hand under System Settings › Privacy & Security.
   The same step offers the **optional camera extension**: click Install, then allow it in System Settings › General ›
   Login Items & Extensions.
2. **Add a client.** Install Pinnace from [pinnace.app](https://pinnace.app) on your phone and pair it with this Mac.
   The phone asks for the Mac's login password once; phones signed in to the same iCloud account are trusted without
   pairing.
3. **Choose how to connect.** The local network works out of the box. To connect from elsewhere, sign in to your
   Cloudflare account; before you do, the host shows what it will create there.

After that Pinnace Host lives in the menu bar, where you can see who is connected, pair another phone, or reopen setup.

## Privacy

Pinnace Host has no accounts, no analytics and no telemetry, and there is no Pinnace server in the middle.

- **Encrypted end to end.** Phone and Mac talk TLS 1.3 or QUIC on port 5988 and accept each other only by device key,
  pinned at pairing. Every byte of screen, sound, input and camera travels inside that channel, relayed or not.
- **Your password stays between your devices.** A phone sends the Mac's login password once, inside the encrypted
  channel, so it can unlock the Mac later; the Mac checks it the way the login window does and doesn't store it.
  Only a phone that typed the code the Mac shows, or is on its iCloud account, gets that far, and the Mac takes at
  most three wrong passwords every 15 minutes.
- **Your own iCloud.** Trusted devices are listed in the CloudKit *private* database of your iCloud account, which
  only you can read.
- **Your own Cloudflare.** Remote connections use resources in *your* Cloudflare account (a D1 database as a mailbox
  for connection requests, and a Realtime TURN key), signed in to with OAuth and PKCE. The tokens stay in the Mac's
  keychain. Finding a direct path also asks public STUN servers for the Mac's public address.
- **Camera only when used.** The phone's camera is on only while an app on the Mac is using "Pinnace 摄像头".
- **Nothing hidden at the Mac.** While a phone is connected, the privacy screen covers the Mac's own displays with a
  notice that it is in use remotely, and the menu bar shows how many devices are connected.

It is all in this repository: read it, build it, and check.

## Development

### Tests

```sh
(cd Packages/PinnaceProtocol && swift test)      # the Swift protocol and the Cloudflare client
(cd Packages/PinnaceHostKit && swift test)       # the host's Mac-side pieces
(cd Core && cargo test)                          # the Rust core, against the same vectors
```

### Protocol

[`Protocol/v1.md`](Protocol/v1.md) is the wire protocol between phone and Mac, and it is authoritative: where an
implementation disagrees with it, the spec wins. Control messages are CBOR, beside the video, audio and input
channels.

[`Protocol/vectors/v1.json`](Protocol/vectors/v1.json) is written by the Swift encoders
(`PINNACE_WRITE_VECTORS=1 swift test --filter vectorsFileIsWhatTheSwiftEncodersWrite`), and both the Swift package and
the Rust core read it back, so the two can't drift apart unnoticed. [`Core/README.md`](Core/README.md) describes the
Rust core.

### Camera extension

`PinnaceCamera/` is a Core Media I/O camera extension, carried inside the app as a system extension. The host feeds
it the phone's frames through its sink stream; with no phone sending, it shows a placeholder. It installs only when
asked, from the setup window, and:

- the app must run from `/Applications` (`install.sh` puts it there; a build in DerivedData can't install it);
- macOS replaces an installed extension only with a different version, so `install.sh` gives every build its own
  `CURRENT_PROJECT_VERSION`. A replaced or removed extension may stay loaded until the Mac restarts.

`systemextensionsctl list` shows what is installed. The extension's logs are in Console, not Xcode.

### Layout

```
PinnaceHost.xcodeproj         the menu bar app's project
PinnaceHost/                  the app
  App/                        the app's scenes: menu bar panel and setup window
  Session/                    HostModel runs the sessions; StageWindows, StagePointer and FrontAppFeed do what
                              happens on the phone's display: windows, pointer, menus, Touch Bar, text focus
  Relay/                      the listener on port 5988 and one RelaySession per connected phone
  Remote/                     remote connections over Cloudflare
  Camera/                     installing the camera extension and feeding it the phone's camera
  Trust/                      which phones may connect, pairing, the login password check, this Mac's name and addresses
  Permissions/                Accessibility, Screen Recording and audio capture, as they stand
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

Dependencies run one way: the app uses the packages, `PinnaceHostKit` uses `PinnaceProtocol`, and `PinnaceProtocol`
uses only Apple's frameworks, so a client can depend on it alone.

### Private system interfaces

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

## Contributing

Bug reports, ideas and pull requests are welcome. Please read [CONTRIBUTING.md](CONTRIBUTING.md) first; in short:

- Open an [issue](https://github.com/hiouttime/PinnaceHost/issues) before a large change, so we can agree on the
  approach.
- A change to the wire protocol starts in `Protocol/v1.md`, with the vectors and both implementations updated in the
  same pull request.
- Run the tests above before you send it.

## Contributors

Thanks to everyone who has helped build Pinnace Host.

<a href="https://github.com/hiouttime/PinnaceHost/graphs/contributors">
  <img src="https://contrib.rocks/image?repo=hiouttime/PinnaceHost" alt="Contributors">
</a>

## License

Apache License 2.0; see [LICENSE](LICENSE). The vendored crates under `Core/vendor/` keep their own licenses.
