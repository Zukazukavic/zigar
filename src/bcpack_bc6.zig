//! BC6H block reconstruction for BCPack, ported from DropItLikeItsHot v1.2.4.
//! SPDX-License-Identifier: GPL-3.0-or-later
//!
//! This consumes decoded lane records, reconstructs endpoints and indices
//! from dictionary/history references, and writes native 128-bit BC6H blocks.
//! The public BC6 layout and anchor tables are supplied by the caller.
const std = @import("std");
const count = 256;
pub const Endpoints = extern struct { e: [4][3]u16 };
pub const Indices = extern struct { mode: u8, ix: [16]i16 };
pub const Entry = extern struct { ep: Endpoints, ix: Indices };
pub const Run = extern struct { ch: u8, ep: u8, first: u8, len: u8 };
pub const Runs = extern struct { ptr: [*]const Run, len: usize };
const empty = Entry{ .ep = .{ .e = [_][3]u16{.{ 0, 0, 0 }} ** 4 }, .ix = .{ .mode = 0, .ix = [_]i16{0} ** 16 } };
const no_reference = Entry{ .ep = empty.ep, .ix = .{ .mode = 11, .ix = [_]i16{0} ** 16 } };
const precision = [15][4]u8{
    .{ 0, 0, 0, 0 },  .{ 10, 5, 5, 5 },    .{ 7, 6, 6, 6 },  .{ 11, 5, 4, 4 }, .{ 11, 4, 5, 4 },
    .{ 11, 4, 4, 5 }, .{ 9, 5, 5, 5 },     .{ 8, 6, 5, 5 },  .{ 8, 5, 6, 5 },  .{ 8, 5, 5, 6 },
    .{ 6, 6, 6, 6 },  .{ 10, 10, 10, 10 }, .{ 11, 9, 9, 9 }, .{ 12, 8, 8, 8 }, .{ 16, 4, 4, 4 },
};
const mode_code = [15]u8{ 0, 0, 1, 2, 6, 10, 14, 18, 22, 26, 30, 3, 7, 11, 15 };

fn spread4(v: u8) u8 {
    var result: u8 = 0;
    for (0..4) |k| result |= ((v >> @intCast(k)) & 1) << @intCast(2 * k);
    return result;
}
fn interleave(a: u8, b: u8) u8 {
    return spread4(a) | (spread4(b) << 1);
}
fn refs(s: []const u8) [2]u8 {
    const d = interleave(s[0], s[1]);
    const ix = interleave(s[2], s[3]);
    return .{ ix +% ((d >> 1) ^ (0 -% (d & 1))), ix };
}
fn pick(i: usize, r: u8, history: *const [count]Entry, dictionary: []const Entry) Entry {
    if (r == 0) return no_reference;
    if (r <= i) return history[(i - r) % count];
    return dictionary[@as(usize, r) - i - 1];
}
fn wide(a: u8, b: u8) u16 {
    var out: u16 = 0;
    for (0..8) |k| {
        out |= @as(u16, (a >> @intCast(k)) & 1) << @intCast(2 * k);
        out |= @as(u16, (b >> @intCast(k)) & 1) << @intCast(2 * k + 1);
    }
    return out;
}
fn zigzag(v: u16) u16 {
    return (v >> 1) ^ (0 -% (v & 1));
}
fn half(v: u8) u8 {
    var out: u8 = 0;
    for (0..4) |k| out |= ((v >> @intCast(2 * k)) & 1) << @intCast(k);
    return out;
}
fn signedNibble(v: u8) i16 {
    return @as(i16, v >> 1) ^ -@as(i16, v & 1);
}
fn nibbles(v: u8, odd_first: bool) [2]i16 {
    const even = signedNibble(half(v));
    const odd = signedNibble(half(v >> 1));
    return if (odd_first) .{ odd, even } else .{ even, odd };
}
fn indexBits(mode: u8) u8 {
    return switch (mode) {
        1...10 => 3,
        11...14 => 4,
        else => 0,
    };
}
fn up(v: i16, bits: u8) u16 {
    if (bits == 0 or bits > 16) return 0;
    return @as(u16, @bitCast(v)) << @intCast(16 - bits);
}
fn addIndex(cur: i16, bits: u8, ref: i16, ref_bits: u8) i16 {
    if (bits == 0) return 0;
    const sum: i16 = @bitCast(up(cur, bits) +% up(ref, ref_bits));
    return sum >> @intCast(16 - bits);
}
const Bits = struct {
    value: u128 = 0,
    at: u32 = 0,
    fn put(self: *Bits, value: u64, bits: u32) void {
        if (bits > 0 and self.at < 128) {
            const bit_mask = (@as(u128, 1) << @intCast(bits)) - 1;
            self.value |= (@as(u128, value) & bit_mask) << @intCast(self.at);
        }
        self.at += bits;
    }
};
fn mask(shift: u32) u16 {
    return @as(u16, 0xffff) << @intCast(shift);
}
fn field(ep: Endpoints, k: usize, c: usize, shifts: [4]u32) u16 {
    const shift = if (k == 0) shifts[0] else shifts[1 + c];
    return (ep.e[k][c] ^ 0x8000) >> @intCast(shift);
}

const Error = error{ InvalidInput, InvalidMode };
fn decode(records: []const u8, out: []u8, dictionary: []const Entry, layouts: *const [15]Runs, anchors: *const [64]u8) Error!void {
    if (records.len % 32 != 0 or out.len % 16 != 0 or records.len / 32 != out.len / 16 or dictionary.len != 255) return error.InvalidInput;
    var history = [_]Entry{empty} ** count;
    for (0..records.len / 32) |i| {
        const s = records[i * 32 ..][0..32];
        const mode = s[30] +% 1;
        if (mode < 1 or mode > 14) return error.InvalidMode;
        const two = mode < 11;
        var shifts: [4]u32 = undefined;
        for (precision[mode], 0..) |bits, k| shifts[k] = 16 - @as(u32, bits);
        var e0: [3]u16 = undefined;
        var e1: [3]u16 = undefined;
        var e2: [3]u16 = undefined;
        var e3: [3]u16 = undefined;
        for (0..3) |c| {
            e0[c] = zigzag(wide(s[4 + 2 * c], s[5 + 2 * c]));
            e1[c] = zigzag(wide(s[10 + 2 * c], s[11 + 2 * c]));
            e2[c] = if (two) zigzag(s[16 + 2 * c]) else e0[c];
            e3[c] = if (two) zigzag(s[17 + 2 * c]) else e1[c];
        }
        const reference = refs(s);
        const ep_ref = pick(i, reference[0], &history, dictionary).ep;
        const ix_ref = pick(i, reference[1], &history, dictionary).ix;
        var ep = empty.ep;
        for (0..3) |c| ep.e[0][c] = (ep_ref.e[0][c] +% (e0[c] << @intCast(shifts[0]))) & mask(shifts[0]);
        const residuals = [3][3]u16{ e1, e2, e3 };
        for (0..if (two) @as(usize, 3) else 1) |k| {
            for (0..3) |c| ep.e[k + 1][c] = (ep_ref.e[k + 1][c] +% (residuals[k][c] << @intCast(shifts[1 + c]))) & mask(shifts[1 + c]);
        }
        if (!two) {
            for (0..3) |c| ep.e[2][c] = (ep.e[0][c] >> @intCast(shifts[0])) << @intCast(shifts[1]);
            ep.e[3] = ep.e[1];
        }
        const bits = indexBits(mode);
        var ix = Indices{ .mode = mode, .ix = [_]i16{0} ** 16 };
        for (0..8) |k| {
            const pair = nibbles(s[22 + k], k < 6);
            for (pair, 0..) |v, h| {
                const p = 2 * k + h;
                ix.ix[p] = addIndex(v, bits, ix_ref.ix[p], indexBits(ix_ref.mode));
            }
        }
        history[i % count] = .{ .ep = ep, .ix = ix };
        var writer = Bits{};
        writer.put(mode_code[mode], if (mode <= 2) 2 else 5);
        const part = s[31] & 31;
        const runs = layouts[mode];
        for (runs.ptr[0..runs.len]) |run| {
            if (run.ch == 3) {
                writer.put(part, 5);
            } else {
                writer.put(field(ep, run.ep, run.ch, shifts) >> @intCast(run.first), run.len);
            }
        }
        const anchor = if (two) anchors[part] else 0;
        for (ix.ix, 0..) |v, p| {
            const short = p == 0 or p == anchor;
            const biased = @as(u16, @bitCast(v)) +% (@as(u16, 1) << @intCast(bits - 1));
            writer.put(biased, @as(u32, bits) - @intFromBool(short));
        }
        std.mem.writeInt(u128, out[i * 16 ..][0..16], writer.value, .little);
    }
}

export fn larp_zig_bcpack_bc6(records: [*]const u8, records_len: usize, out: [*]u8, out_len: usize, dictionary: [*]const Entry, dictionary_len: usize, layouts: *const [15]Runs, anchors: *const [64]u8) callconv(.C) u8 {
    decode(records[0..records_len], out[0..out_len], dictionary[0..dictionary_len], layouts, anchors) catch return 0;
    return 1;
}
