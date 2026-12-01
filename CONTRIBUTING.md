# Contributing to Pinnace Host

Thanks for helping. Issues and pull requests are welcome in English or Chinese (欢迎使用中文或英文).

## Reporting a bug

Open an [issue](https://github.com/hiouttime/PinnaceHost/issues) with:

- your Mac model and macOS version, and the phone and Pinnace app version;
- how the phone connects: same network, or from elsewhere through Cloudflare;
- what you did, what you expected, and what happened;
- the host's log, if you can: in Console, filter by the process `PinnaceHost` (for camera problems, also the
  extension's process, whose name ends in `.pinnace.host.camera`).

Logs can carry device names and network addresses; look them over before you post them.

**Security issues** — anything that lets a device connect, pair or unlock without the user's say — please don't
report in a public issue. Email [hello@pinnace.app](mailto:hello@pinnace.app) instead.

## Sending a change

1. For anything bigger than a small fix, open an issue first, so we can agree on the approach before you put in the
   work.
2. Fork the repository and build it as the [README](README.md#build-from-source) describes. Sign with your own team in
   `Config/Local.xcconfig`; never commit it, or a team ID, bundle id or Cloudflare client of your own.
3. Keep a pull request to one change, and say in its description what it changes and how you checked it.
4. Run the tests:

   ```sh
   (cd Packages/PinnaceProtocol && swift test)
   (cd Packages/PinnaceHostKit && swift test)
   (cd Core && cargo test)
   ```

   For anything the phone sees, also try it with a real phone: tests don't cover streaming, input or windows.

### Protocol changes

[`Protocol/v1.md`](Protocol/v1.md) is the source of truth for what goes between phone and Mac. A change to the wire
format updates, in the same pull request:

- the spec;
- the Swift implementation in `Packages/PinnaceProtocol`;
- the test vectors, regenerated with
  `PINNACE_WRITE_VECTORS=1 swift test --filter vectorsFileIsWhatTheSwiftEncodersWrite`;
- the Rust core in `Core/`, so `cargo test` passes against the new vectors.

### Code style

- Follow the code around you: Swift 6 strict concurrency, two-space indentation, lines of about 120 columns at most.
- Doc comments say what a type or function is for and anything surprising about it, not how the code reads.
- Calls into private system interfaces go in `Packages/PinnaceHostKit/Sources/PinnaceHostKit/System/PrivateAPI.swift`
  (or the `CGVirtualDisplay` module), and the README's list of them is kept up to date.
- Don't add analytics, telemetry or any server of our own: the host talks only to the user's devices and the user's
  own accounts.

## License

By contributing, you agree that your contributions are licensed under the [Apache License 2.0](LICENSE), the same as
the project.
