//! The keyboard's stand-in gamepad: which key drives each gamepad control.
//!
//! Input reads the keys through it, and anything that shows a control to
//! the player names the key from it, so both agree. It knows nothing of
//! readings or devices.

/// The Windows virtual key of Backspace.
pub const VK_BACK: u8 = 0x08;
/// The Windows virtual key of Tab.
pub const VK_TAB: u8 = 0x09;
/// The Windows virtual key of Enter.
pub const VK_RETURN: u8 = 0x0D;
/// The Windows virtual key of Esc.
pub const VK_ESCAPE: u8 = 0x1B;
/// The Windows virtual key of the left arrow.
pub const VK_LEFT: u8 = 0x25;
/// The Windows virtual key of the up arrow.
pub const VK_UP: u8 = 0x26;
/// The Windows virtual key of the right arrow.
pub const VK_RIGHT: u8 = 0x27;
/// The Windows virtual key of the down arrow.
pub const VK_DOWN: u8 = 0x28;

/// Declares the gamepad's controls and the list of all of them from one
/// list, so that the list cannot miss a control.
macro_rules! pad_controls {
    ($($control:ident),* $(,)?) => {
        /// A control of a gamepad.
        #[repr(u32)]
        #[derive(Clone, Copy, Debug, PartialEq, Eq)]
        pub enum PadControl {
            $($control),*
        }

        impl PadControl {
            /// Every control, in the order declared.
            pub const ALL: &[Self] = &[$(Self::$control),*];
        }
    };
}

pad_controls!(
    Menu,
    View,
    A,
    B,
    X,
    Y,
    Up,
    Down,
    Left,
    Right,
    LeftShoulder,
    RightShoulder,
    LeftStick,
    RightStick,
    LeftTrigger,
    RightTrigger,
    LeftStickUp,
    LeftStickDown,
    LeftStickLeft,
    LeftStickRight,
    RightStickUp,
    RightStickDown,
    RightStickLeft,
    RightStickRight,
);

// Rust keeps this module's public types and adapts closures; the key and
// layout algorithms live in src/pad.zig.
unsafe extern "C" {
    fn larp_zig_pad_fallback_key(control: u32) -> u8;
    fn larp_zig_pad_letter_position(letter: u8) -> u32;
    fn larp_zig_pad_letter_layout(letter: u8, mapped: u32) -> u8;
}

/// The virtual key that drives `control` on the keyboard's stand-in gamepad.
#[must_use]
pub fn fallback_key(control: PadControl) -> u8 {
    // The enum's u32 discriminants are mirrored by the Zig PadControl enum.
    unsafe { larp_zig_pad_fallback_key(control as u32) }
}

/// Where the stand-in pad's letters are on the keyboard: scan code (set 1) and the letter a
/// US layout prints there. These letters are read by their place, not by what a layout
/// prints on them, so the same keys are under the fingers on every layout (Z/Q/S/D on
/// AZERTY); other letters are read as the layout prints them.
pub const LETTER_POSITIONS: [(u32, u8); 17] = [
    (0x10, b'Q'),
    (0x11, b'W'),
    (0x12, b'E'),
    (0x13, b'R'),
    (0x15, b'Y'),
    (0x17, b'I'),
    (0x1E, b'A'),
    (0x1F, b'S'),
    (0x20, b'D'),
    (0x21, b'F'),
    (0x23, b'H'),
    (0x24, b'J'),
    (0x25, b'K'),
    (0x26, b'L'),
    (0x2C, b'Z'),
    (0x2D, b'X'),
    (0x2E, b'C'),
];

/// The scan code of the stand-in pad's letter `vk` on a US layout.
#[must_use]
pub fn letter_position(vk: u8) -> Option<u32> {
    // Zero is reserved as Zig's "not found" sentinel.
    match unsafe { larp_zig_pad_letter_position(vk) } { 0 => None, scan => Some(scan) }
}

/// The key a layout has where the US layout has `letter`, for the letters read by their
/// place ([`LETTER_POSITIONS`]); `scan_to_vk` is the layout's scan code to virtual key
/// (`MapVirtualKeyExW`). Any other key, or a place where the layout has no letter: `letter`.
#[must_use]
pub fn letter_in_layout(letter: u8, scan_to_vk: impl Fn(u32) -> u32) -> u8 {
    // Invoke the Rust callback outside the C boundary, so a panic can unwind
    // normally; unknown keys never invoke the callback, as before.
    match letter_position(letter) {
        Some(scan) => unsafe { larp_zig_pad_letter_layout(letter, scan_to_vk(scan)) },
        None => letter,
    }
}

#[cfg(test)]
mod tests {
    use super::{PadControl, fallback_key, letter_in_layout};

    /// An AZERTY layout's letters at the US letters' places (A and Q, W and Z swapped;
    /// the US M place holds a comma).
    fn azerty(scan: u32) -> u32 {
        match scan {
            0x10 => u32::from(b'A'),
            0x11 => u32::from(b'Z'),
            0x1E => u32::from(b'Q'),
            0x2C => u32::from(b'W'),
            0x32 => 0xBC,
            0x12 => u32::from(b'E'),
            0x1F => u32::from(b'S'),
            0x20 => u32::from(b'D'),
            _ => 0,
        }
    }

    #[test]
    fn the_letters_read_by_place_are_named_as_the_layout_prints_them() {
        let shown = |letter| letter_in_layout(letter, azerty);
        // W/A/S/D are Z/Q/S/D on AZERTY; Q (left shoulder) is A there, Z (left trigger) W.
        assert_eq!(b"WASDQZ".map(shown), *b"ZQSDAW");
        // M is read as the layout prints it, so it keeps its name; so does a place with no letter.
        assert_eq!(shown(b'M'), b'M');
        assert_eq!(letter_in_layout(b'E', |_| 0), b'E');
        // A US layout changes nothing.
        let us = |scan| super::LETTER_POSITIONS.iter().find(|(s, _)| *s == scan).map_or(0, |&(_, l)| u32::from(l));
        assert!(super::LETTER_POSITIONS.iter().all(|&(_, l)| letter_in_layout(l, us) == l));
    }

    #[test]
    fn every_control_has_a_key_of_its_own() {
        let mut keys: Vec<u8> = PadControl::ALL.iter().map(|&c| fallback_key(c)).collect();
        keys.sort_unstable();
        keys.dedup();

        assert_eq!(keys.len(), 24);
    }
}

#[cfg(test)]
mod zig_abi_tests {
    use super::*;

    #[test]
    fn exact_fallback_mapping_and_every_byte_position() {
        let expected = [VK_ESCAPE, VK_TAB, VK_RETURN, VK_BACK, b'X', b'Y', VK_UP, VK_DOWN,
            VK_LEFT, VK_RIGHT, b'Q', b'E', b'F', b'H', b'Z', b'C', b'W', b'S', b'A', b'D', b'I', b'K', b'J', b'L'];
        for (&control, &key) in PadControl::ALL.iter().zip(&expected) {
            assert_eq!(fallback_key(control), key, "{control:?}");
        }
        assert_eq!(PadControl::ALL.len(), expected.len());
        for byte in 0..=u8::MAX {
            let expected = LETTER_POSITIONS.iter().find(|(_, key)| *key == byte).map(|&(scan, _)| scan);
            assert_eq!(letter_position(byte), expected, "{byte}");
            assert_eq!(letter_in_layout(byte, |_| 0x1234), byte);
        }
    }

    #[test]
    fn callback_is_only_invoked_for_mapped_letters_and_can_unwind() {
        assert_eq!(letter_in_layout(b'M', |_| panic!("unexpected callback")), b'M');
        let result = std::panic::catch_unwind(|| letter_in_layout(b'Q', |_| panic!("callback panic")));
        assert!(result.is_err());
    }
}
