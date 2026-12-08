//! Row-run texture copies adapted from larp-formats/src/texture.rs, v1.2.4.
//! The upstream texture implementation follows AMD addrlib. Its notice:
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
comptime {
    _ = @import("texture_layout.zig");
    _ = @import("bcpack.zig");
    _ = @import("bcpack_lanes.zig");
    _ = @import("bcpack_bc6.zig");
    _ = @import("bcpack_bc7.zig");
}
test {
    _ = @import("texture_layout.zig");
    _ = @import("bcpack.zig");
    _ = @import("bcpack_lanes.zig");
    _ = @import("bcpack_bc6.zig");
    _ = @import("bcpack_bc7.zig");
}

pub const Direction = enum { detile, tile };
pub const Run = extern struct { tiled: usize, linear: usize, len: usize };
pub const CopyError = error{TooSmall};

fn range(base: usize, offset: usize, len: usize, size: usize) CopyError!usize {
    const start = std.math.add(usize, base, offset) catch return error.TooSmall;
    const end = std.math.add(usize, start, len) catch return error.TooSmall;
    if (end > size) return error.TooSmall;
    return start;
}

/// Copy a row's runs. Source and destination must not overlap. Bounds are
/// checked for every run before writing, so invalid input makes no changes.
pub fn copyRuns(direction: Direction, src: []const u8, dst: []u8, runs: []const Run, tiled_row: usize, linear_row: usize) CopyError!void {
    for (runs) |run| {
        const from_base, const from_off, const to_base, const to_off = switch (direction) {
            .detile => .{ tiled_row, run.tiled, linear_row, run.linear },
            .tile => .{ linear_row, run.linear, tiled_row, run.tiled },
        };
        _ = try range(from_base, from_off, run.len, src.len);
        _ = try range(to_base, to_off, run.len, dst.len);
    }
    for (runs) |run| {
        const from, const to = switch (direction) {
            .detile => .{ tiled_row + run.tiled, linear_row + run.linear },
            .tile => .{ linear_row + run.linear, tiled_row + run.tiled },
        };
        @memcpy(dst[to..][0..run.len], src[from..][0..run.len]);
    }
}

test "detile and tile with offsets and irregular runs" {
    const runs = [_]Run{
        .{ .tiled = 4, .linear = 0, .len = 3 },
        .{ .tiled = 0, .linear = 3, .len = 2 },
    };
    const tiled = [_]u8{ 99, 99, 4, 5, 99, 99, 1, 2, 3, 99 };
    var linear = [_]u8{0} ** 8;
    try copyRuns(.detile, &tiled, &linear, &runs, 2, 1);
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2, 3, 4, 5, 0, 0 }, &linear);
    var output = [_]u8{99} ** 10;
    try copyRuns(.tile, &linear, &output, &runs, 2, 1);
    try std.testing.expectEqualSlices(u8, &tiled, &output);
}

test "invalid run is rejected before any writes" {
    const runs = [_]Run{ .{ .tiled = 0, .linear = 0, .len = 1 }, .{ .tiled = 3, .linear = 1, .len = 2 } };
    const src = [_]u8{ 1, 2, 3, 4 };
    var dst = [_]u8{9} ** 4;
    try std.testing.expectError(error.TooSmall, copyRuns(.detile, &src, &dst, &runs, 0, 0));
    try std.testing.expectEqualSlices(u8, &.{ 9, 9, 9, 9 }, &dst);
    try std.testing.expectError(error.TooSmall, copyRuns(.tile, &src, &dst, &runs, std.math.maxInt(usize), 0));
}

/// C ABI entry point. The caller must supply valid, non-overlapping buffers
/// and a valid array of runs. Returns zero without writing on invalid ranges.
export fn larp_zig_copy_runs(src: [*]const u8, src_len: usize, dst: [*]u8, dst_len: usize, runs: [*]const Run, run_count: usize, tiled_row: usize, linear_row: usize, detile: bool) callconv(.C) u8 {
    copyRuns(if (detile) .detile else .tile, src[0..src_len], dst[0..dst_len], runs[0..run_count], tiled_row, linear_row) catch return 0;
    return 1;
}

/// Build a table mapping each coordinate to its scattered address bits.
/// Reject malformed patterns before writing. The layout generator uses unique
/// target bits in the 0..31 range and at most 16 coordinate bits.
pub fn spread(bits: []const u32, output: []u32) error{InvalidPattern}!void {
    if (bits.len > 16 or output.len != (@as(usize, 1) << @intCast(bits.len))) return error.InvalidPattern;
    var used: u32 = 0;
    for (bits) |bit| {
        if (bit >= 32) return error.InvalidPattern;
        const mask = @as(u32, 1) << @intCast(bit);
        if (used & mask != 0) return error.InvalidPattern;
        used |= mask;
    }
    output[0] = 0;
    for (bits, 0..) |bit, i| {
        const count = @as(usize, 1) << @intCast(i);
        const mask = @as(u32, 1) << @intCast(bit);
        for (0..count) |c| output[count + c] = output[c] | mask;
    }
}

export fn larp_zig_spread(bits: [*]const u32, bits_len: usize, output: [*]u32, output_len: usize) callconv(.C) u8 {
    spread(bits[0..bits_len], output[0..output_len]) catch return 0;
    return 1;
}

test "spread builds address lookup tables and rejects malformed patterns" {
    var out = [_]u32{0} ** 8;
    try spread(&.{ 2, 0, 4 }, &out);
    try std.testing.expectEqualSlices(u32, &.{ 0, 4, 1, 5, 16, 20, 17, 21 }, &out);
    const before = out;
    try std.testing.expectError(error.InvalidPattern, spread(&.{ 1, 1, 2 }, &out));
    try std.testing.expectEqualSlices(u32, &before, &out);
    try std.testing.expectError(error.InvalidPattern, spread(&.{32}, out[0..2]));
    try std.testing.expectError(error.InvalidPattern, spread(&.{ 0, 1 }, &out));
}

/// Description of a validated subresource, supplied by the Rust layout code.
/// Sizes and offsets are in bytes except for coordinates, dimensions and pitch.
pub const Walk = extern struct {
    width_bytes: usize,
    height: usize,
    depth: usize,
    first_slice: usize,
    row_pitch: usize,
    depth_pitch: usize,
    element_bytes: usize,
    mip_pitch: usize,
    mip_offset: usize,
    slice_size: usize,
    block_width: usize,
    block_height: usize,
    block_depth: usize,
    alignment: usize,
    tail_y: usize,
    thick: usize,
    linear: usize,
};

const WalkError = error{Invalid};
fn add(a: usize, b: usize) WalkError!usize {
    return std.math.add(usize, a, b) catch error.Invalid;
}
fn mul(a: usize, b: usize) WalkError!usize {
    return std.math.mul(usize, a, b) catch error.Invalid;
}

fn rowOffsets(w: Walk, z: usize, y: usize, y_pattern: []const u32, z_pattern: []const u32) WalkError!struct { usize, usize } {
    const slice_z = try add(w.first_slice, z);
    if (w.block_depth == 0) return error.Invalid;
    const slice = if (w.thick != 0) slice_z / w.block_depth else slice_z;
    const inner = if (w.thick != 0) slice_z % w.block_depth else 0;
    const base = try add(try mul(slice, w.slice_size), w.mip_offset);
    const linear_row = try add(try mul(z, w.depth_pitch), try mul(y, w.row_pitch));
    if (w.linear != 0) {
        const row = try mul(try mul(y, w.mip_pitch), w.element_bytes);
        return .{ try add(base, row), linear_row };
    }
    if (w.block_width == 0 or w.block_height == 0 or w.alignment == 0) return error.Invalid;
    const yy = try add(y, w.tail_y);
    const yi = yy % w.block_height;
    if (yi >= y_pattern.len or inner >= z_pattern.len) return error.Invalid;
    const blocks = try mul(yy / w.block_height, w.mip_pitch / w.block_width);
    const row = try add(try mul(blocks, w.alignment), y_pattern[yi] | z_pattern[inner]);
    return .{ try add(base, row), linear_row };
}

/// Traverse every depth slice and row. Validate all ranges first so that a
/// malformed request cannot leave a partially written destination. The caller
/// owns the run list and the non-overlapping source and destination buffers.
pub fn walk(w: Walk, direction: Direction, src: []const u8, dst: []u8, runs: []const Run, y_pattern: []const u32, z_pattern: []const u32) WalkError!void {
    if (w.height == 0 or w.depth == 0 or w.row_pitch < w.width_bytes) return error.Invalid;
    // Two passes preserve the original fallback's all-or-nothing behavior.
    for (0..2) |pass| {
        for (0..w.depth) |z| {
            for (0..w.height) |y| {
                const tiled_row, const linear_row = try rowOffsets(w, z, y, y_pattern, z_pattern);
                if (w.linear != 0) {
                    const from = if (direction == .detile) tiled_row else linear_row;
                    const to = if (direction == .detile) linear_row else tiled_row;
                    _ = range(from, 0, w.width_bytes, src.len) catch return error.Invalid;
                    _ = range(to, 0, w.width_bytes, dst.len) catch return error.Invalid;
                    if (pass == 1) @memcpy(dst[to..][0..w.width_bytes], src[from..][0..w.width_bytes]);
                } else {
                    for (runs) |run| {
                        const from = if (direction == .detile) try add(tiled_row, run.tiled) else try add(linear_row, run.linear);
                        const to = if (direction == .detile) try add(linear_row, run.linear) else try add(tiled_row, run.tiled);
                        _ = range(from, 0, run.len, src.len) catch return error.Invalid;
                        _ = range(to, 0, run.len, dst.len) catch return error.Invalid;
                        if (pass == 1) @memcpy(dst[to..][0..run.len], src[from..][0..run.len]);
                    }
                }
            }
        }
    }
}

export fn larp_zig_walk(w: *const Walk, src: [*]const u8, src_len: usize, dst: [*]u8, dst_len: usize, runs: [*]const Run, runs_len: usize, y_pattern: [*]const u32, y_len: usize, z_pattern: [*]const u32, z_len: usize, detile: bool) callconv(.C) u8 {
    walk(w.*, if (detile) .detile else .tile, src[0..src_len], dst[0..dst_len], runs[0..runs_len], y_pattern[0..y_len], z_pattern[0..z_len]) catch return 0;
    return 1;
}

test "walk copies multiple rows and slices and rejects insufficient buffers" {
    const w = Walk{ .width_bytes = 2, .height = 2, .depth = 2, .first_slice = 0, .row_pitch = 3, .depth_pitch = 7, .element_bytes = 1, .mip_pitch = 4, .mip_offset = 0, .slice_size = 8, .block_width = 1, .block_height = 1, .block_depth = 1, .alignment = 1, .tail_y = 0, .thick = 0, .linear = 1 };
    const linear = [_]u8{ 1, 2, 0, 3, 4, 0, 0, 5, 6, 0, 7, 8 };
    var tiled = [_]u8{0} ** 16;
    try walk(w, .tile, &linear, &tiled, &.{}, &.{}, &.{});
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 0, 0, 3, 4, 0, 0, 5, 6, 0, 0, 7, 8, 0, 0 }, &tiled);
    var restored = [_]u8{0} ** linear.len;
    try walk(w, .detile, &tiled, &restored, &.{}, &.{}, &.{});
    try std.testing.expectEqualSlices(u8, &linear, &restored);
    var small = [_]u8{9} ** 8;
    try std.testing.expectError(error.Invalid, walk(w, .tile, &linear, &small, &.{}, &.{}, &.{}));
    try std.testing.expectEqualSlices(u8, &([_]u8{9} ** 8), &small);
}
