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
    _ = @import("texture_residency.zig");
    _ = @import("xma.zig");
    _ = @import("bcpack.zig");
    _ = @import("bcpack_lanes.zig");
    _ = @import("bcpack_bc6.zig");
    _ = @import("bcpack_bc7.zig");
}
test {
    _ = @import("texture_layout.zig");
    _ = @import("texture_residency.zig");
    _ = @import("xma.zig");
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

/// Coordinate-to-address-bit mapping for each axis of a tiled block.
/// Based on the MICRO patterns in larp-formats/src/texture.rs v1.2.4.
const micro = [3][5]*const [16]u8{
    .{ "x0x1x2x3y0y1y2y3", "--x0x1x2y0y1y2x3", "----x0x1y0y1y2x2", "------x0y0y1x1x2", "--------y0y1x0x1" },
    .{ "x0x1x2y1y0y2x3y3", "--x0x1x2y0y1y2x3", "----x0x1y0y1x2y2", "------x0y0x1x2y1", "--------x0y0x1y1" },
    .{ "x0x1z0y0z1y1x2z2", "--x0z0y0z1y1x1z2", "----x0y0z0y1x1z1", "------x0z0y0x1z1", "--------z0y0x0z1" },
};
pub const Pattern = extern struct { lengths: [3]u32, bits: [3][16]u32 };

pub fn makePattern(kind: u32, element_log2: u32, block_log2: u32) error{InvalidPattern}!Pattern {
    if (kind >= 3 or element_log2 >= 5 or block_log2 < 8 or block_log2 > 16) return error.InvalidPattern;
    var result = Pattern{ .lengths = .{ 0, 0, 0 }, .bits = [_][16]u32{[_]u32{0} ** 16} ** 3 };
    const tile = micro[kind][element_log2];
    for (0..8) |bit| {
        const axis: usize = switch (tile[2 * bit]) {
            'x' => 0,
            'y' => 1,
            'z' => 2,
            else => continue,
        };
        const index = tile[2 * bit + 1] - '0';
        result.lengths[axis] = @max(result.lengths[axis], @as(u32, index) + 1);
        result.bits[axis][index] = @intCast(bit);
    }
    const order = if (kind == 2) &[_]usize{ 1, 0, 2 } else &[_]usize{ 1, 0 };
    for (8..block_log2) |bit| {
        const axis = order[(bit - 8) % order.len];
        const index = result.lengths[axis];
        if (index >= 16) return error.InvalidPattern;
        result.bits[axis][index] = @intCast(bit);
        result.lengths[axis] += 1;
    }
    return result;
}

export fn larp_zig_texture_pattern(kind: u32, element_log2: u32, block_log2: u32, output: *Pattern) callconv(.C) u8 {
    output.* = makePattern(kind, element_log2, block_log2) catch return 0;
    return 1;
}

/// Per-element byte size and block dimensions for supported DXGI formats.
pub const DxgiFormat = extern struct { bytes: u32, block: u32, stencil: u32 };
pub fn dxgiFormat(dxgi: u32) ?DxgiFormat {
    return switch (dxgi) {
        1...4 => .{ .bytes = 16, .block = 1, .stencil = 0 },
        9...18 => .{ .bytes = 8, .block = 1, .stencil = 0 },
        19...22, 44...47 => .{ .bytes = 4, .block = 1, .stencil = 1 },
        23...43, 67, 87...93, 116, 117 => .{ .bytes = 4, .block = 1, .stencil = 0 },
        48...59, 85, 86, 115 => .{ .bytes = 2, .block = 1, .stencil = 0 },
        118...120 => .{ .bytes = 2, .block = 1, .stencil = 1 },
        60...65 => .{ .bytes = 1, .block = 1, .stencil = 0 },
        70...72, 79...81 => .{ .bytes = 8, .block = 4, .stencil = 0 },
        73...78, 82...84, 94...99 => .{ .bytes = 16, .block = 4, .stencil = 0 },
        else => null,
    };
}
export fn larp_zig_texture_format(dxgi: u32, output: *DxgiFormat) callconv(.C) u8 {
    output.* = dxgiFormat(dxgi) orelse return 0;
    return 1;
}

test "format mapping and invalid patterns" {
    try std.testing.expectEqual(@as(u32, 4), dxgiFormat(98).?.block);
    try std.testing.expectEqual(@as(u32, 1), dxgiFormat(44).?.stencil);
    try std.testing.expect(dxgiFormat(100) == null);
    try std.testing.expectError(error.InvalidPattern, makePattern(3, 0, 8));
    try std.testing.expectError(error.InvalidPattern, makePattern(0, 0, 7));
    const p = try makePattern(0, 0, 8);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2, 3 }, p.bits[0][0..p.lengths[0]]);
    try std.testing.expectEqualSlices(u32, &.{ 4, 5, 6, 7 }, p.bits[1][0..p.lengths[1]]);
}

/// Validated subresource description used for an element address calculation.
pub const Offset = extern struct {
    x: usize,
    y: usize,
    z: usize,
    width: usize,
    height: usize,
    depth: usize,
    pitch: usize,
    element_bytes: usize,
    block_width: usize,
    block_height: usize,
    block_depth: usize,
    alignment: usize,
    slice_size: usize,
    mip_offset: usize,
    tail_x: usize,
    tail_y: usize,
    thick: usize,
    linear: usize,
};

/// The byte offset of one element. Pattern tables are the expanded bit
/// positions computed by makePattern and spread. All arithmetic is checked.
pub fn elementOffset(o: Offset, x_pattern: []const u32, y_pattern: []const u32, z_pattern: []const u32) WalkError!usize {
    if (o.x >= o.width or o.y >= o.height or o.z >= o.depth or o.block_depth == 0) return error.Invalid;
    const slice = if (o.thick != 0) o.z / o.block_depth else o.z;
    const inner = if (o.thick != 0) o.z % o.block_depth else 0;
    const base = try add(try mul(slice, o.slice_size), o.mip_offset);
    if (o.linear != 0) return try add(base, try mul(try add(try mul(o.y, o.pitch), o.x), o.element_bytes));
    if (o.block_width == 0 or o.block_height == 0 or o.alignment == 0) return error.Invalid;
    const y = try add(o.y, o.tail_y);
    const x = try add(o.x, o.tail_x);
    const yi = y % o.block_height;
    const xi = x % o.block_width;
    if (xi >= x_pattern.len or yi >= y_pattern.len or inner >= z_pattern.len) return error.Invalid;
    const row_blocks = try mul(y / o.block_height, o.pitch / o.block_width);
    const row = try add(try mul(row_blocks, o.alignment), y_pattern[yi] | z_pattern[inner]);
    const column = try add(try mul(x / o.block_width, o.alignment), x_pattern[xi]);
    return try add(try add(base, row), column);
}

export fn larp_zig_texture_offset(o: *const Offset, x_pattern: [*]const u32, x_len: usize, y_pattern: [*]const u32, y_len: usize, z_pattern: [*]const u32, z_len: usize, output: *usize) callconv(.C) u8 {
    output.* = elementOffset(o.*, x_pattern[0..x_len], y_pattern[0..y_len], z_pattern[0..z_len]) catch return 0;
    return 1;
}

test "linear element offsets and invalid coordinates" {
    const o = Offset{ .x = 1, .y = 2, .z = 1, .width = 5, .height = 4, .depth = 2, .pitch = 8, .element_bytes = 4, .block_width = 1, .block_height = 1, .block_depth = 1, .alignment = 256, .slice_size = 128, .mip_offset = 16, .tail_x = 0, .tail_y = 0, .thick = 0, .linear = 1 };
    try std.testing.expectEqual(@as(usize, 212), try elementOffset(o, &.{}, &.{}, &.{}));
    var bad = o;
    bad.x = 5;
    try std.testing.expectError(error.Invalid, elementOffset(bad, &.{}, &.{}, &.{}));
}

/// Compute the contiguous linear-to-tiled runs used for one subresource row.
/// The caller provides room for at least `width` runs; most layouts need fewer.
pub fn planRuns(width: usize, element_bytes: usize, block_width: usize, alignment: usize, tail_x: usize, pattern: []const u32, runs: []Run) WalkError!usize {
    if (width == 0 or element_bytes == 0 or block_width == 0 or alignment == 0 or runs.len < width or pattern.len < block_width) return error.Invalid;
    // Validate the maximum arithmetic before filling the run list.
    const last = try add(width - 1, tail_x);
    _ = try add(try mul(last / block_width, alignment), pattern[last % block_width]);
    const bytes = try mul(width, element_bytes);
    var first_linear: usize = 0;
    var first_tiled = try add(try mul(tail_x / block_width, alignment), pattern[tail_x % block_width]);
    var count: usize = 0;
    for (1..width) |x| {
        const at = try mul(x, element_bytes);
        const xx = try add(x, tail_x);
        const offset = try add(try mul(xx / block_width, alignment), pattern[xx % block_width]);
        if (offset != try add(first_tiled, at - first_linear)) {
            runs[count] = .{ .tiled = first_tiled, .linear = first_linear, .len = at - first_linear };
            count += 1;
            first_tiled = offset;
            first_linear = at;
        }
    }
    runs[count] = .{ .tiled = first_tiled, .linear = first_linear, .len = bytes - first_linear };
    return count + 1;
}

/// Returns zero on failure, otherwise the number of initialized runs.
export fn larp_zig_texture_plan_runs(width: usize, element_bytes: usize, block_width: usize, alignment: usize, tail_x: usize, pattern: [*]const u32, pattern_len: usize, runs: [*]Run, runs_len: usize) callconv(.C) usize {
    return planRuns(width, element_bytes, block_width, alignment, tail_x, pattern[0..pattern_len], runs[0..runs_len]) catch 0;
}

test "plan contiguous and non-contiguous runs" {
    const pattern = [_]u32{ 0, 1, 4, 5 };
    var runs = [_]Run{.{ .tiled = 0, .linear = 0, .len = 0 }} ** 4;
    const count = try planRuns(4, 1, 4, 8, 0, &pattern, &runs);
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqual(Run{ .tiled = 0, .linear = 0, .len = 2 }, runs[0]);
    try std.testing.expectEqual(Run{ .tiled = 4, .linear = 2, .len = 2 }, runs[1]);
    try std.testing.expectError(error.Invalid, planRuns(4, 1, 4, 8, 0, &pattern, runs[0..1]));
}

/// Plan and copy a small tiled subresource with stack-owned run storage.
/// The call makes no heap allocation. All input ranges are validated by
/// planRuns/walk before writes; caller can fall back when it returns zero.
export fn larp_zig_walk_small(w: *const Walk, width: usize, tail_x: usize, src: [*]const u8, src_len: usize, dst: [*]u8, dst_len: usize, x_pattern: [*]const u32, x_len: usize, y_pattern: [*]const u32, y_len: usize, z_pattern: [*]const u32, z_len: usize, detile: bool) callconv(.C) u8 {
    const max_width = 256;
    if (width == 0 or width > max_width or w.linear != 0) return 0;
    var storage: [max_width]Run = undefined;
    const count = planRuns(width, w.element_bytes, w.block_width, w.alignment, tail_x, x_pattern[0..x_len], storage[0..width]) catch return 0;
    walk(w.*, if (detile) .detile else .tile, src[0..src_len], dst[0..dst_len], storage[0..count], y_pattern[0..y_len], z_pattern[0..z_len]) catch return 0;
    return 1;
}

test "small stack walk rejects invalid input without writing" {
    const w = Walk{ .width_bytes = 4, .height = 1, .depth = 1, .first_slice = 0, .row_pitch = 4, .depth_pitch = 4, .element_bytes = 1, .mip_pitch = 4, .mip_offset = 0, .slice_size = 4, .block_width = 4, .block_height = 1, .block_depth = 1, .alignment = 4, .tail_y = 0, .thick = 0, .linear = 0 };
    const src = [_]u8{ 1, 2, 3, 4 };
    var dst = [_]u8{9} ** 4;
    const x = [_]u32{ 0, 1, 2, 3 };
    const yz = [_]u32{0};
    try std.testing.expectEqual(@as(u8, 0), larp_zig_walk_small(&w, 257, 0, &src, src.len, &dst, dst.len, &x, x.len, &yz, yz.len, &yz, yz.len, true));
    try std.testing.expectEqual(@as(u8, 0), larp_zig_walk_small(&w, 4, 0, &src, 3, &dst, dst.len, &x, x.len, &yz, yz.len, &yz, yz.len, true));
    try std.testing.expectEqualSlices(u8, &.{ 9, 9, 9, 9 }, &dst);
    try std.testing.expectEqual(@as(u8, 1), larp_zig_walk_small(&w, 4, 0, &src, src.len, &dst, dst.len, &x, x.len, &yz, yz.len, &yz, yz.len, true));
    try std.testing.expectEqualSlices(u8, &src, &dst);
}
