# pinnace-core

The shared Rust core of the Pinnace protocol, version 1. It holds the transport every host and client runs: frames,
device keys, TLS pinning, the two carriers (TLS over a byte stream, and QUIC), ICE for connecting from afar, and the
embedded Tailscale node. What a frame carries (control messages, input, blobs, video packets, receiver reports,
pairing) is encoded by `codec` in the binding crate `ffi/`, so every app, on every platform, speaks the protocol
through the same code; the carriers only peek at a pointer event's buttons and a video packet's sequence.

The spec is `../Protocol/v1.md`. Where this crate and the spec disagree, the spec wins.

## Modules

- `wire`: preamble, frame header and decoder, datagrams, timer constants. The decoder knows which end it reads
  from, holds each channel to its own length, and joins a video packet the stream carrier sent in parts.
- `identity`: P-256 device keys and self-signed certificates.
- `tls`: TLS 1.3 configs that accept peers by key and require `pinnace/1`, with the hybrid post-quantum key exchange
  in `mlkem768`.
- `tailnet`: the embedded userspace Tailscale node (control, DERP, disco, peer relay, WireGuard).
- `transport`: the `Connection` API over either carrier, the connect race, and the host `Listener` on port 5988.
  A connection knows which end its peer is, answers pings, and keeps the session's shorter liveness times once told
  the session began.

## Running the tests

```sh
export PATH="$HOME/.cargo/bin:$PATH"
cargo test
cargo clippy --all-targets
```

- Unit tests live beside each module.
- `src/transport/tests.rs` runs both carriers over loopback sockets with real TLS and pinned keys.
- `tests/vectors.rs` checks frames and device keys against the shared vectors in `../Protocol/vectors/v1.json`, and
  `ffi/tests/vectors.rs` checks the rest of the file against the codec. The file is required: the tests fail if it is
  missing.

## Bindings

The apps call this crate through UniFFI, by the proc-macro interface in `ffi/` (crate `pinnace-ffi`, a member of this
workspace), so the core stays free of FFI code. It offers `Identity`, the host's `Listener`, a client's `connect`, and
`Connection`, with frames crossing as a `Frame` record of channel and payload bytes. Its `codec` module turns those
bytes into typed messages and back: `encode_request` and `decode_response` and their kin for control messages, input
events, blobs, video packets' headers (each app checks the units itself, `../Protocol/v1.md` section 7) and receiver
reports, and the pairing code and passkey commitments. The messages are the
CBOR profile of the spec, written by a small serde serializer in `codec/cbor.rs`; `ffi/uniffi.toml` maps a few types
to Swift's own (`Int`, `CGRect`). The transport's errors are one flat `PinnaceError`; a decoder answers nothing for a
payload the spec doesn't allow, and encoding can't fail. The core's futures run on a tokio runtime of the binding's
own, entered around every poll, so any executor can await them. `ffi/tests/bindings.rs` drives it from threads with
no tokio runtime, as an app does.

For the Apple apps, `ffi/build-apple.sh` builds a static library for the Mac, iPhone and iPhone simulator into
`../Packages/PinnaceCore/pinnace_ffiFFI.xcframework`, and the Swift that calls it into that package's sources. Both
are build output, outside git: run it after changing this crate, and before the first Xcode build of a fresh
checkout. `swift test` in that package checks the binding from Swift.
