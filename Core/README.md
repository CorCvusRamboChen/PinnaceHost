# pinnace-core

The shared Rust core of the Pinnace protocol, version 1. It holds the parts every host and client must agree on
byte for byte: frames, input and blob encodings, the control messages, device keys, pairing codes, TLS pinning,
and the two carriers (TLS over a byte stream, and QUIC).

The spec is `../Protocol/v1.md`. Where this crate and the spec disagree, the spec wins.

## Modules

- `wire`: preamble, frame header and decoder, datagrams, timer constants. The decoder knows which end it reads
  from, holds each channel to its own length, and joins a video packet the stream carrier sent in parts.
- `input`: pointer, scroll, magnify and key events.
- `blob`: app icons, window thumbnails, previews and Touch Bar previews.
- `video`: video packets with their sequence and length-prefixed NAL units.
- `messages`: control requests and responses as CBOR, and the binary receiver report.
- `cbor`: the CBOR profile the control messages use.
- `identity`: P-256 device keys and self-signed certificates.
- `pairing`: pairing codes, passkey commitments, framing, and device names.
- `tls`: TLS 1.3 configs that accept peers by key and require `pinnace/1`.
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
- `tests/loopback.rs` runs both carriers over loopback sockets with real TLS and pinned keys.
- `tests/vectors.rs` checks the shared vectors in `../Protocol/vectors/v1.json`. The file is required: the test
  fails if it is missing.

## Bindings

The Swift and Kotlin apps will call this crate through UniFFI. The plan is one UDL-free proc-macro interface
covering `Identity`, `Connection`, `Listener`, and the message and input types, with `Frame` and the messages
crossing as bytes or records. Errors become a single flat enum per module. The binding crate will be a separate
`cdylib` crate that depends on this one, so the core stays free of FFI code.
