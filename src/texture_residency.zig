//! Resident texture memory calculations, adapted from larp-formats/src/texture.rs.
//! The original texture code follows AMD addrlib.
//! Copyright (C) 2007-2026 Advanced Micro Devices, Inc. All rights reserved.
//! SPDX-License-Identifier: MIT
//!
//! Permission is hereby granted, free of charge, to any person obtaining a
//! copy of this software and associated documentation files (the "Software"),
//! to deal in the Software without restriction, including without limitation
//! the rights to use, copy, modify, merge, publish, distribute, sublicense,
//! and/or sell copies of the Software, and to permit persons to whom the
//! Software is furnished to do so, subject to the following conditions:
//! The above copyright notice and this permission notice shall be included in
//! all copies or substantial portions of the Software. THE SOFTWARE IS
//! PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED.
const std = @import("std");

/// One mip's footprint, for calculating the bytes resident from a given mip.
pub const MipFootprint = extern struct { offset: u64, pitch: u32, rows: u32, tail: u32 };
pub const BytesFrom = extern struct {
    first: u32,
    declared_mips: u32,
    slices: u32,
    thick: u32,
    dimension_3d: u32,
    samples: u32,
    element_bytes: u32,
    size: u64,
    alignment: u64,
};

pub fn residentBytes(input: BytesFrom, mips: []const MipFootprint) error{Invalid}!u64 {
    if (input.first == 0 or input.slices != 1 or input.thick != 0 or input.dimension_3d != 0 or input.samples != 1 or input.first >= input.declared_mips) return input.size;
    if (input.first >= mips.len) return error.Invalid;
    var largest: u64 = 0;
    for (mips[input.first..]) |mip| {
        const end = if (mip.tail != 0) input.alignment else blk: {
            const area = std.math.mul(u64, mip.pitch, mip.rows) catch return error.Invalid;
            const bytes = std.math.mul(u64, area, input.element_bytes) catch return error.Invalid;
            break :blk std.math.add(u64, mip.offset, bytes) catch return error.Invalid;
        };
        largest = @max(largest, end);
    }
    return @min(largest, input.size);
}

export fn larp_zig_texture_bytes_from(input: *const BytesFrom, mips: [*]const MipFootprint, len: usize, output: *u64) callconv(.C) u8 {
    output.* = residentBytes(input.*, mips[0..len]) catch return 0;
    return 1;
}

test "resident mip bytes respect tail and whole texture cases" {
    const mips = [_]MipFootprint{ .{ .offset = 256, .pitch = 16, .rows = 4, .tail = 0 }, .{ .offset = 0, .pitch = 4, .rows = 4, .tail = 1 } };
    var request = BytesFrom{ .first = 1, .declared_mips = 2, .slices = 1, .thick = 0, .dimension_3d = 0, .samples = 1, .element_bytes = 4, .size = 512, .alignment = 256 };
    try std.testing.expectEqual(@as(u64, 256), try residentBytes(request, &mips));
    request.slices = 2;
    try std.testing.expectEqual(@as(u64, 512), try residentBytes(request, &mips));
}

test "resident size checks overflow and clamps to the allocation" {
    var request = BytesFrom{ .first = 1, .declared_mips = 2, .slices = 1, .thick = 0, .dimension_3d = 0, .samples = 1, .element_bytes = 4, .size = 128, .alignment = 256 };
    const clamped = [_]MipFootprint{ .{ .offset = 0, .pitch = 0, .rows = 0, .tail = 0 }, .{ .offset = 100, .pitch = 8, .rows = 8, .tail = 0 } };
    try std.testing.expectEqual(@as(u64, 128), try residentBytes(request, &clamped));
    const overflowing = [_]MipFootprint{ clamped[0], .{ .offset = std.math.maxInt(u64), .pitch = 1, .rows = 1, .tail = 0 } };
    try std.testing.expectError(error.Invalid, residentBytes(request, &overflowing));
    try std.testing.expectError(error.Invalid, residentBytes(request, clamped[0..1]));
    request.first = 0;
    try std.testing.expectEqual(@as(u64, 128), try residentBytes(request, &.{}));
}
