//! GFX10 texture layout calculations, ported from larp-formats texture.rs
//! in DropItLikeItsHot v1.2.4, GPL-3.0-or-later.
//!
//! The upstream algorithm follows AMD's addrlib:
//! Copyright (C) 2007-2026 Advanced Micro Devices, Inc. All rights reserved.
//! SPDX-License-Identifier: MIT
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

pub const Desc = extern struct {
    dimension: u32, // 0: 1D, 1: 2D, 2: 3D
    width: u32,
    height: u32,
    depth: u32,
    mips: u32,
    element_bytes: u32,
    block: u32,
    samples: u32,
    swizzle: u32,
};

pub const Mip = extern struct {
    width: u32,
    height: u32,
    depth: u32,
    pitch: u32,
    rows: u32,
    depth_pitch: u32,
    offset: u64,
    has_tail: u32,
    tail_offset: u32,
    tail_x: u32,
    tail_y: u32,
};

pub const Layout = extern struct {
    block: [3]u32,
    thick: u32,
    slices: u32,
    first_tail_mip: u32,
    slice_size: u64,
    size: u64,
    alignment: u64,
    mips: [16]Mip,
};

const zero_mip: Mip = .{ .width = 0, .height = 0, .depth = 0, .pitch = 0, .rows = 0, .depth_pitch = 0, .offset = 0, .has_tail = 0, .tail_offset = 0, .tail_x = 0, .tail_y = 0 };
const block_256_2d = [5][2]u32{ .{ 16, 16 }, .{ 16, 8 }, .{ 8, 8 }, .{ 8, 4 }, .{ 4, 4 } };
const block_256_3d = [5][3]u32{ .{ 8, 4, 8 }, .{ 4, 4, 8 }, .{ 4, 4, 4 }, .{ 4, 2, 4 }, .{ 2, 2, 4 } };
const block_1k_3d = [5][3]u32{ .{ 16, 8, 8 }, .{ 8, 8, 8 }, .{ 8, 8, 4 }, .{ 8, 4, 4 }, .{ 4, 4, 4 } };

fn ceilDiv(n: u32, divisor: u32) u32 {
    return n / divisor + @intFromBool(n % divisor != 0);
}
fn alignUp(n: u32, a: u32) u32 {
    return ceilDiv(n, a) * a;
}
fn dim(texels: u32, mip: u32, block: u32) u32 {
    return ceilDiv(@max(texels >> @intCast(mip), 1), block);
}
fn padded(texels: u32, mip: u32, block: u32) u32 {
    return ceilDiv(ceilDiv(@max(texels, 1), block), @as(u32, 1) << @intCast(mip));
}
fn standard(swizzle: u32) bool {
    return switch (swizzle) {
        1, 5, 9, 17, 21, 25 => true,
        else => false,
    };
}
fn display(swizzle: u32) bool {
    return switch (swizzle) {
        2, 6, 10, 18, 22, 26 => true,
        else => false,
    };
}
fn blockLog2(swizzle: u32) ?u32 {
    return switch (swizzle) {
        0 => 0,
        1, 2 => 8,
        5, 6, 21...23 => 12,
        9, 10, 17, 18, 24...27 => 16,
        else => null,
    };
}
fn valid(d: Desc) bool {
    if (blockLog2(d.swizzle) == null or d.dimension > 2) return false;
    if (d.width == 0 or d.width > 16384 or d.height == 0 or d.height > 16384 or d.depth == 0 or d.depth > 16384 or d.mips == 0 or d.mips > 16) return false;
    if (d.element_bytes == 0 or !std.math.isPowerOfTwo(d.element_bytes) or d.element_bytes > 16 or (d.block != 1 and d.block != 4)) return false;
    if (d.samples == 0 or !std.math.isPowerOfTwo(d.samples) or d.samples > 8 or (d.samples != 1 and (d.dimension != 1 or d.mips != 1))) return false;
    if (d.dimension == 0 and d.height != 1) return false;
    if (d.dimension == 2) switch (d.swizzle) {
        0, 5, 9, 17, 21, 24...27 => {},
        else => return false,
    };
    return true;
}
fn empty(d: Desc) Layout {
    return .{ .block = .{ 0, 0, 0 }, .thick = 0, .slices = 0, .first_tail_mip = d.mips, .slice_size = 0, .size = 0, .alignment = 0, .mips = [_]Mip{zero_mip} ** 16 };
}
fn linear(d: Desc) Layout {
    var out = empty(d);
    const alignment = 256 / d.element_bytes;
    const three_d = d.dimension == 2;
    var offset: u64 = 0;
    var i = d.mips;
    while (i > 0) {
        i -= 1;
        const rows = padded(d.height, i, d.block);
        const pitch = alignUp(padded(d.width, i, d.block), alignment);
        out.mips[i] = .{
            .width = dim(d.width, i, d.block),
            .height = dim(d.height, i, d.block),
            .depth = if (three_d) dim(d.depth, i, 1) else 1,
            .pitch = pitch,
            .rows = rows,
            .depth_pitch = if (three_d) d.depth else 1,
            .offset = offset,
            .has_tail = 0,
            .tail_offset = 0,
            .tail_x = 0,
            .tail_y = 0,
        };
        offset += @as(u64, pitch) * rows * d.element_bytes;
    }
    out.block = .{ alignment, 1, 1 };
    out.slices = d.depth;
    out.slice_size = offset;
    out.size = offset * d.depth;
    out.alignment = 256;
    return out;
}

fn tailBits(offset: u32, from: u32) u32 {
    var result: u32 = 0;
    for (0..6) |b| result |= ((offset >> @intCast(from + 2 * b)) & 1) << @intCast(b);
    return result;
}
fn makeMip(d: Desc, i: u32, pitch: u32, rows: u32, depth_pitch: u32) Mip {
    return .{
        .width = dim(d.width, i, d.block),
        .height = dim(d.height, i, d.block),
        .depth = if (d.dimension == 2) dim(d.depth, i, 1) else 1,
        .pitch = pitch,
        .rows = rows,
        .depth_pitch = depth_pitch,
        .offset = 0,
        .has_tail = 0,
        .tail_offset = 0,
        .tail_x = 0,
        .tail_y = 0,
    };
}

fn tiled(d: Desc, block_log2: u32) Layout {
    var out = empty(d);
    const element_log2: u32 = @intCast(@ctz(d.element_bytes));
    const block_bytes: u64 = @as(u64, 1) << @intCast(block_log2);
    const thick = d.dimension == 2 and (standard(d.swizzle) or display(d.swizzle));
    const three_d = d.dimension == 2;
    const block: [3]u32 = blk: {
        if (thick) {
            const amp = (block_log2 - 10) / 3;
            const rest = (block_log2 - 10) % 3;
            const b = block_1k_3d[element_log2];
            break :blk .{ b[0] << @intCast(amp), b[1] << @intCast(amp + rest / 2), b[2] << @intCast(amp + @as(u32, @intFromBool(rest != 0))) };
        }
        const samples_log2: u32 = @intCast(@ctz(d.samples));
        const elements_log2 = block_log2 - element_log2 - samples_log2;
        const wide = samples_log2 & 1 == 0 or block_log2 & 1 != 0;
        const w = (elements_log2 + @as(u32, @intFromBool(wide))) / 2;
        break :blk .{ @as(u32, 1) << @intCast(w), @as(u32, 1) << @intCast(elements_log2 - w), 1 };
    };
    const padded_slices = alignUp(d.depth, block[2]);
    var slice_size: u64 = 0;
    if (d.mips == 1) {
        const pitch = alignUp(dim(d.width, 0, d.block), block[0]);
        const rows = alignUp(dim(d.height, 0, d.block), block[1]);
        out.mips[0] = makeMip(d, 0, pitch, rows, if (three_d) padded_slices else 1);
        slice_size = @as(u64, pitch) * rows * d.element_bytes * d.samples;
    } else {
        var tail_max = block;
        if (thick) {
            switch (block_log2 % 3) {
                0 => tail_max[1] >>= 1,
                1 => tail_max[0] >>= 1,
                else => tail_max[2] >>= 1,
            }
        } else tail_max[0] >>= 1;
        const effective = if (thick) block_log2 - (block_log2 - 8) / 3 else block_log2;
        const max_tail: u32 = switch (effective) {
            8 => 0,
            9...11 => 1 + (@as(u32, 1) << @intCast(effective - 9)),
            else => effective - 4,
        };
        var fixed = tail_max;
        if (d.swizzle == 24 and element_log2 <= 1) {
            const b = block_256_2d[element_log2];
            fixed[0] /= b[0] / block_256_2d[2][0];
            fixed[1] /= b[1] / block_256_2d[2][1];
        }
        var sizes = [_]u64{0} ** 16;
        for (0..d.mips) |idx| {
            const i: u32 = @intCast(idx);
            const w = padded(d.width, i, d.block);
            const h = padded(d.height, i, d.block);
            if (w <= fixed[0] and h <= fixed[1] and d.mips - i <= max_tail) {
                out.first_tail_mip = i;
                slice_size += block_bytes / block[2];
                break;
            }
            const pitch = alignUp(w, block[0]);
            const rows = alignUp(h, block[1]);
            const depth = alignUp(if (thick) padded(d.depth, i, 1) else 1, block[2]);
            const one = @as(u64, pitch) * rows * d.element_bytes;
            slice_size += one;
            sizes[i] = one * block[2];
            out.mips[i] = makeMip(d, i, pitch, rows, if (three_d) depth else 1);
        }
        var offset: u64 = if (out.first_tail_mip < d.mips) block_bytes else 0;
        var i = out.first_tail_mip;
        while (i > 0) {
            i -= 1;
            out.mips[i].offset = offset;
            offset += sizes[i];
        }
        const micro: [2]u32 = if (thick) .{ block_256_3d[element_log2][0], block_256_3d[element_log2][1] } else block_256_2d[element_log2];
        var pitch = tail_max[0];
        var rows = tail_max[1];
        i = out.first_tail_mip;
        while (i < d.mips) : (i += 1) {
            const m = max_tail - 1 - (i - out.first_tail_mip);
            const tail_offset = if (m > 6) @as(u32, 16) << @intCast(m) else m << 8;
            var x = tailBits(tail_offset, 9);
            var y = tailBits(tail_offset, 8);
            if (block_log2 & 1 != 0) {
                std.mem.swap(u32, &x, &y);
                if (element_log2 & 1 != 0) {
                    y = (y << 1) | (x & 1);
                    x >>= 1;
                }
            }
            const depth_pitch = if (thick) alignUp(padded(d.depth, i, 1), block_256_3d[element_log2][2]) else 1;
            out.mips[i] = makeMip(d, i, pitch, rows, depth_pitch);
            out.mips[i].has_tail = 1;
            out.mips[i].tail_offset = tail_offset;
            out.mips[i].tail_x = x * micro[0];
            out.mips[i].tail_y = y * micro[1];
            pitch = @max(pitch >> 1, micro[0]);
            rows = @max(rows >> 1, micro[1]);
        }
    }
    out.block = block;
    out.thick = @intFromBool(thick);
    out.slices = padded_slices / block[2];
    out.slice_size = slice_size * (if (thick) @as(u64, block[2]) else 1);
    out.size = out.slice_size * out.slices;
    out.alignment = block_bytes;
    return out;
}

pub fn compute(d: Desc) ?Layout {
    if (!valid(d)) return null;
    const log = blockLog2(d.swizzle).?;
    return if (log == 0) linear(d) else tiled(d, log);
}

export fn larp_zig_texture_layout(d: *const Desc, out: *Layout) callconv(.C) u8 {
    out.* = compute(d.*) orelse return 0;
    return 1;
}

test "linear layout and validation" {
    const d = Desc{ .dimension = 1, .width = 17, .height = 3, .depth = 2, .mips = 1, .element_bytes = 4, .block = 1, .samples = 1, .swizzle = 0 };
    const l = compute(d).?;
    try std.testing.expectEqual(@as(u32, 64), l.mips[0].pitch);
    try std.testing.expectEqual(@as(u64, 1536), l.size);
    var invalid = d;
    invalid.width = 0;
    try std.testing.expect(compute(invalid) == null);
}
