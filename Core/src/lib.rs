//! The shared core of the Pinnace protocol, version 1. The wire spec is `../Protocol/v1.md`; this crate follows it
//! section by section.

#![forbid(unsafe_code)]

pub mod blob;
pub mod cbor;
pub mod identity;
pub mod input;
pub mod messages;
pub mod mlkem768;
pub mod pairing;
pub mod tailnet;
pub mod tls;
pub mod transport;
pub mod video;
pub mod wire;
