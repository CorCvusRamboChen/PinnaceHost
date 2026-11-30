//! Section 8: binary input events, client to host.

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum Error {
    #[error("unknown input kind {0:#04x}")]
    UnknownKind(u8),
    #[error("input kind {kind:#04x} needs {expected} bytes, got {actual}")]
    Length { kind: u8, expected: usize, actual: usize },
    #[error("empty input payload")]
    Empty,
    #[error("unknown phase {0}")]
    UnknownPhase(u8),
    #[error("key down must be 0 or 1, got {0}")]
    BadDown(u8),
    #[error("pointer buttons {0:#04x} hold more than left, right and middle")]
    BadButtons(u8),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum ScrollPhase {
    Began = 0,
    Changed = 1,
    Ended = 2,
    MomentumBegan = 3,
    Momentum = 4,
    MomentumEnded = 5,
}

impl TryFrom<u8> for ScrollPhase {
    type Error = Error;

    fn try_from(value: u8) -> Result<Self, Error> {
        match value {
            0 => Ok(ScrollPhase::Began),
            1 => Ok(ScrollPhase::Changed),
            2 => Ok(ScrollPhase::Ended),
            3 => Ok(ScrollPhase::MomentumBegan),
            4 => Ok(ScrollPhase::Momentum),
            5 => Ok(ScrollPhase::MomentumEnded),
            other => Err(Error::UnknownPhase(other)),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum MagnifyPhase {
    Began = 0,
    Changed = 1,
    Ended = 2,
}

impl TryFrom<u8> for MagnifyPhase {
    type Error = Error;

    fn try_from(value: u8) -> Result<Self, Error> {
        match value {
            0 => Ok(MagnifyPhase::Began),
            1 => Ok(MagnifyPhase::Changed),
            2 => Ok(MagnifyPhase::Ended),
            other => Err(Error::UnknownPhase(other)),
        }
    }
}

pub const POINTER: u8 = 0x01;
pub const SCROLL: u8 = 0x02;
pub const MAGNIFY: u8 = 0x03;
pub const KEY: u8 = 0x04;

/// Places are fractions of the session's display, 0 at its top-left to 1 at its bottom-right.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum InputEvent {
    /// `buttons`: bit 0 left, bit 1 right, bit 2 middle.
    Pointer { x: f32, y: f32, buttons: u8 },
    Scroll { x: f32, y: f32, dx: f32, dy: f32, phase: ScrollPhase },
    Magnify { x: f32, y: f32, amount: f32, phase: MagnifyPhase },
    /// `keysym` is an X11 keysym.
    Key { keysym: u32, down: bool },
}

impl InputEvent {
    pub fn encode(&self) -> Vec<u8> {
        match *self {
            InputEvent::Pointer { x, y, buttons } => [&[POINTER][..], &x.to_be_bytes(), &y.to_be_bytes(), &[buttons]].concat(),
            InputEvent::Scroll { x, y, dx, dy, phase } => [
                &[SCROLL][..],
                &x.to_be_bytes(),
                &y.to_be_bytes(),
                &dx.to_be_bytes(),
                &dy.to_be_bytes(),
                &[phase as u8],
            ]
            .concat(),
            InputEvent::Magnify { x, y, amount, phase } => {
                [&[MAGNIFY][..], &x.to_be_bytes(), &y.to_be_bytes(), &amount.to_be_bytes(), &[phase as u8]].concat()
            }
            InputEvent::Key { keysym, down } => [&[KEY][..], &keysym.to_be_bytes(), &[u8::from(down)]].concat(),
        }
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, Error> {
        let (&kind, body) = bytes.split_first().ok_or(Error::Empty)?;
        match kind {
            POINTER => {
                let body = exact::<9>(kind, body)?;
                if body[8] & !0b111 != 0 {
                    return Err(Error::BadButtons(body[8]));
                }
                Ok(InputEvent::Pointer { x: f32_at(&body, 0), y: f32_at(&body, 4), buttons: body[8] })
            }
            SCROLL => {
                let body = exact::<17>(kind, body)?;
                Ok(InputEvent::Scroll {
                    x: f32_at(&body, 0),
                    y: f32_at(&body, 4),
                    dx: f32_at(&body, 8),
                    dy: f32_at(&body, 12),
                    phase: ScrollPhase::try_from(body[16])?,
                })
            }
            MAGNIFY => {
                let body = exact::<13>(kind, body)?;
                Ok(InputEvent::Magnify {
                    x: f32_at(&body, 0),
                    y: f32_at(&body, 4),
                    amount: f32_at(&body, 8),
                    phase: MagnifyPhase::try_from(body[12])?,
                })
            }
            KEY => {
                let body = exact::<5>(kind, body)?;
                let down = match body[4] {
                    0 => false,
                    1 => true,
                    other => return Err(Error::BadDown(other)),
                };
                Ok(InputEvent::Key { keysym: u32::from_be_bytes([body[0], body[1], body[2], body[3]]), down })
            }
            other => Err(Error::UnknownKind(other)),
        }
    }
}

/// The buttons of a pointer event payload, without decoding the rest; the QUIC carrier routes on them.
pub fn pointer_buttons(payload: &[u8]) -> Option<u8> {
    match payload {
        [POINTER, .., buttons] if payload.len() == 10 => Some(*buttons),
        _ => None,
    }
}

fn exact<const N: usize>(kind: u8, body: &[u8]) -> Result<[u8; N], Error> {
    body.try_into().map_err(|_| Error::Length { kind, expected: N + 1, actual: body.len() + 1 })
}

fn f32_at(body: &[u8], offset: usize) -> f32 {
    f32::from_be_bytes([body[offset], body[offset + 1], body[offset + 2], body[offset + 3]])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pointer_layout() {
        let event = InputEvent::Pointer { x: 0.5, y: 1.0, buttons: 0b101 };
        let bytes = event.encode();
        assert_eq!(bytes, vec![0x01, 0x3F, 0x00, 0x00, 0x00, 0x3F, 0x80, 0x00, 0x00, 0x05]);
        assert_eq!(InputEvent::decode(&bytes).unwrap(), event);
        assert_eq!(pointer_buttons(&bytes), Some(0b101));
    }

    #[test]
    fn every_kind_round_trips() {
        let events = [
            InputEvent::Pointer { x: 0.25, y: 0.75, buttons: 1 },
            InputEvent::Scroll { x: 0.1, y: 0.2, dx: -3.5, dy: 12.0, phase: ScrollPhase::MomentumEnded },
            InputEvent::Scroll { x: 0.0, y: 0.0, dx: 0.0, dy: 0.0, phase: ScrollPhase::Began },
            InputEvent::Magnify { x: 0.5, y: 0.5, amount: 0.02, phase: MagnifyPhase::Changed },
            InputEvent::Key { keysym: 0xFF0D, down: true },
            InputEvent::Key { keysym: 0x61, down: false },
        ];
        for event in events {
            assert_eq!(InputEvent::decode(&event.encode()).unwrap(), event);
        }
    }

    #[test]
    fn key_layout() {
        assert_eq!(InputEvent::Key { keysym: 0xFF0D, down: true }.encode(), vec![0x04, 0, 0, 0xFF, 0x0D, 1]);
        assert_eq!(InputEvent::decode(&[0x04, 0, 0, 0, 0x61, 2]), Err(Error::BadDown(2)));
    }

    #[test]
    fn rejects_bad_payloads() {
        assert_eq!(InputEvent::decode(&[]), Err(Error::Empty));
        assert_eq!(InputEvent::decode(&[0x05, 0]), Err(Error::UnknownKind(0x05)));
        assert_eq!(InputEvent::decode(&[0x01, 0, 0]), Err(Error::Length { kind: 1, expected: 10, actual: 3 }));
        assert_eq!(InputEvent::decode(&[0x04, 0, 0, 0, 0, 0, 0]), Err(Error::Length { kind: 4, expected: 6, actual: 7 }));
        let mut magnify = InputEvent::Magnify { x: 0.0, y: 0.0, amount: 1.0, phase: MagnifyPhase::Ended }.encode();
        magnify[13] = 3;
        assert_eq!(InputEvent::decode(&magnify), Err(Error::UnknownPhase(3)));
        let mut scroll = InputEvent::Scroll { x: 0.0, y: 0.0, dx: 0.0, dy: 0.0, phase: ScrollPhase::Ended }.encode();
        scroll[17] = 6;
        assert_eq!(InputEvent::decode(&scroll), Err(Error::UnknownPhase(6)));
    }

    #[test]
    fn pointer_buttons_ignores_other_kinds() {
        assert_eq!(pointer_buttons(&InputEvent::Key { keysym: 1, down: true }.encode()), None);
        assert_eq!(pointer_buttons(&[0x01, 0]), None);
    }
}
