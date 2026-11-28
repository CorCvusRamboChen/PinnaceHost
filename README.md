# Pinnace Host

The Mac side of Pinnace: a menu bar app that gives a paired iPhone its own virtual display, streams it, and takes
input back.

```
PinnaceHost.xcodeproj       the menu bar app's project
PinnaceHost/                the app
Packages/PinnaceProtocol/   the wire format between phone and Mac, with its tests
Packages/PinnaceHostKit/    virtual display, screen capture and encoding, input injection, menu bar and Touch Bar reading
```

Everything here builds on its own: open `PinnaceHost.xcodeproj`, or run `swift test` in `Packages/PinnaceProtocol`.

To sign with your own Apple team, create `Config/Local.xcconfig` (it is gitignored):

```
DEVELOPMENT_TEAM = ABCDE12345
PINNACE_BUNDLE_ID_PREFIX = com.yourname
```

Pinnace Host is licensed under the Apache License 2.0; see [LICENSE](LICENSE).
