//! Keyboard stand-in for a gamepad, ported from larp-core/src/pad.rs v1.2.4.
const std = @import("std");

pub const vk_back: u8 = 0x08;
pub const vk_tab: u8 = 0x09;
pub const vk_return: u8 = 0x0d;
pub const vk_escape: u8 = 0x1b;
pub const vk_left: u8 = 0x25;
pub const vk_up: u8 = 0x26;
pub const vk_right: u8 = 0x27;
pub const vk_down: u8 = 0x28;

pub const PadControl = enum {
    menu,
    view,
    a,
    b,
    x,
    y,
    up,
    down,
    left,
    right,
    left_shoulder,
    right_shoulder,
    left_stick,
    right_stick,
    left_trigger,
    right_trigger,
    left_stick_up,
    left_stick_down,
    left_stick_left,
    left_stick_right,
    right_stick_up,
    right_stick_down,
    right_stick_left,
    right_stick_right,
};

pub fn fallbackKey(control: PadControl) u8 {
    return switch (control) {
        .menu => vk_escape,
        .view => vk_tab,
        .a => vk_return,
        .b => vk_back,
        .x => 'X',
        .y => 'Y',
        .up => vk_up,
        .down => vk_down,
        .left => vk_left,
        .right => vk_right,
        .left_shoulder => 'Q',
        .right_shoulder => 'E',
        .left_stick => 'F',
        .right_stick => 'H',
        .left_trigger => 'Z',
        .right_trigger => 'C',
        .left_stick_up => 'W',
        .left_stick_down => 'S',
        .left_stick_left => 'A',
        .left_stick_right => 'D',
        .right_stick_up => 'I',
        .right_stick_down => 'K',
        .right_stick_left => 'J',
        .right_stick_right => 'L',
    };
}

pub const LetterPosition = struct { scan: u32, letter: u8 };
pub const letter_positions = [_]LetterPosition{
    .{ .scan = 0x10, .letter = 'Q' }, .{ .scan = 0x11, .letter = 'W' },
    .{ .scan = 0x12, .letter = 'E' }, .{ .scan = 0x13, .letter = 'R' },
    .{ .scan = 0x15, .letter = 'Y' }, .{ .scan = 0x17, .letter = 'I' },
    .{ .scan = 0x1e, .letter = 'A' }, .{ .scan = 0x1f, .letter = 'S' },
    .{ .scan = 0x20, .letter = 'D' }, .{ .scan = 0x21, .letter = 'F' },
    .{ .scan = 0x23, .letter = 'H' }, .{ .scan = 0x24, .letter = 'J' },
    .{ .scan = 0x25, .letter = 'K' }, .{ .scan = 0x26, .letter = 'L' },
    .{ .scan = 0x2c, .letter = 'Z' }, .{ .scan = 0x2d, .letter = 'X' },
    .{ .scan = 0x2e, .letter = 'C' },
};

pub fn letterPosition(vk: u8) ?u32 {
    for (letter_positions) |position| {
        if (position.letter == vk) return position.scan;
    }
    return null;
}

/// scan_to_vk maps a scan code to the active layout's virtual key.
pub fn letterInLayout(letter: u8, scan_to_vk: anytype) u8 {
    const scan = letterPosition(letter) orelse return letter;
    const vk: u32 = scan_to_vk(scan);
    return if (vk >= 'A' and vk <= 'Z') @intCast(vk) else letter;
}

fn azerty(scan: u32) u32 {
    return switch (scan) {
        0x10 => 'A',
        0x11 => 'Z',
        0x1e => 'Q',
        0x2c => 'W',
        0x12 => 'E',
        0x1f => 'S',
        0x20 => 'D',
        else => 0,
    };
}
fn us(scan: u32) u32 {
    for (letter_positions) |position| {
        if (position.scan == scan) return position.letter;
    }
    return 0;
}
fn nonLetter(_: u32) u32 {
    return 0xbc;
}

test "layout names and unknown keys" {
    const input = "WASDQZ";
    const expected = "ZQSDAW";
    for (input, expected) |key, want| try std.testing.expectEqual(want, letterInLayout(key, azerty));
    try std.testing.expectEqual(@as(u8, 'M'), letterInLayout('M', azerty));
    try std.testing.expectEqual(@as(u8, 'E'), letterInLayout('E', nonLetter));
    for (letter_positions) |position| try std.testing.expectEqual(position.letter, letterInLayout(position.letter, us));
}

test "all controls have distinct expected fallback keys" {
    const expected = [_]u8{ vk_escape, vk_tab, vk_return, vk_back, 'X', 'Y', vk_up, vk_down, vk_left, vk_right, 'Q', 'E', 'F', 'H', 'Z', 'C', 'W', 'S', 'A', 'D', 'I', 'K', 'J', 'L' };
    const fields = @typeInfo(PadControl).@"enum".fields;
    try std.testing.expectEqual(expected.len, fields.len);
    var seen = [_]bool{false} ** 256;
    inline for (fields, 0..) |field, i| {
        const key = fallbackKey(@enumFromInt(field.value));
        try std.testing.expectEqual(expected[i], key);
        try std.testing.expect(!seen[key]);
        seen[key] = true;
    }
}

/// C ABI: Rust's PadControl discriminants follow this enum's declaration order.
export fn larp_zig_pad_fallback_key(control: u32) callconv(.C) u8 {
    if (control >= @typeInfo(PadControl).@"enum".fields.len) return 0;
    return fallbackKey(@enumFromInt(control));
}

/// Zero means no physical-position mapping; all valid scan codes are nonzero.
export fn larp_zig_pad_letter_position(letter: u8) callconv(.C) u32 {
    return letterPosition(letter) orelse 0;
}

/// Apply a layout mapping already obtained by the host through its callback.
export fn larp_zig_pad_letter_layout(letter: u8, mapped: u32) callconv(.C) u8 {
    return if (mapped >= 'A' and mapped <= 'Z') @intCast(mapped) else letter;
}
