//! BC7 reconstruction for BCPack, ported from DropItLikeItsHot v1.2.4.
//! SPDX-License-Identifier: GPL-3.0-or-later
//!
//! The entropy decoder supplies 32-byte records. This code resolves the
//! two references per record, combines signed residuals with the history or
//! dictionary, and packs endpoints and indices into standard BC7 blocks.
//! Control words and public partition-anchor tables are supplied by Rust.
const std = @import("std");
const history_count = 256;
pub const Endpoints = extern struct { ctrl: u16, rows: [3][8]u16 };
pub const Indices = extern struct { bits: [2]u8, ix: [2][16]i16 };
pub const Entry = extern struct { ep: Endpoints, ix: Indices };
const empty = Entry{
    .ep = .{ .ctrl = 0, .rows = [_][8]u16{[_]u16{0} ** 8} ** 3 },
    .ix = .{ .bits = .{ 0, 0 }, .ix = [_][16]i16{[_]i16{0} ** 16} ** 2 },
};
const endpoint_bits = [8][4]u8{
    .{ 4, 4, 4, 0 }, .{ 6, 6, 6, 0 }, .{ 5, 5, 5, 0 }, .{ 7, 7, 7, 0 },
    .{ 5, 5, 5, 6 }, .{ 7, 7, 7, 8 }, .{ 7, 7, 7, 7 }, .{ 5, 5, 5, 5 },
};
const index_bits = [8][2]u8{
    .{ 3, 0 }, .{ 3, 0 }, .{ 2, 0 }, .{ 2, 0 },
    .{ 3, 2 }, .{ 2, 2 }, .{ 4, 0 }, .{ 2, 0 },
};

fn spread4(v: u8) u8 {
    var out: u8 = 0;
    for (0..4) |k| out |= ((v >> @intCast(k)) & 1) << @intCast(2 * k);
    return out;
}
fn interleave(a: u8, b: u8) u8 {
    return spread4(a) | (spread4(b) << 1);
}
fn references(s: []const u8) [2]u8 {
    const d = interleave(s[0], s[1]);
    const ix = interleave(s[2], s[3]);
    return .{ ix +% ((d >> 1) ^ (0 -% (d & 1))), ix };
}
fn pick(i: usize, r: u8, history: *const [history_count]Entry, dictionary: []const Entry) Entry {
    if (r == 0) return empty;
    if (r <= i) return history[(i - r) % history_count];
    return dictionary[@as(usize, r) - i - 1];
}
fn hasPbits(mode: u16) bool {
    return switch (mode) {
        0, 1, 3, 6, 7 => true,
        else => false,
    };
}
fn precision(ctrl: u16) [4]u8 {
    const mode = ctrl & 7;
    const rotation = (ctrl >> 3) & 3;
    var p = endpoint_bits[mode];
    if (rotation != 0) {
        std.mem.swap(u8, &p[3], &p[rotation - 1]);
    } else if (hasPbits(mode)) {
        p[0] += 1;
    }
    return p;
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
fn up(value: i16, bits: u8) u16 {
    if (bits == 0 or bits > 16) return 0;
    return @as(u16, @bitCast(value)) << @intCast(16 - bits);
}
fn addIndex(value: i16, bits: u8, reference: i16, ref_bits: u8) i16 {
    if (bits == 0) return 0;
    const sum: i16 = @bitCast(up(value, bits) +% up(reference, ref_bits));
    return sum >> @intCast(16 - bits);
}
const Bits = struct {
    value: u128 = 0,
    at: u32 = 0,
    fn put(self: *Bits, value: u64, n: u32) void {
        if (n > 0 and self.at < 128) {
            const bit_mask = (@as(u128, 1) << @intCast(n)) - 1;
            self.value |= (@as(u128, value) & bit_mask) << @intCast(self.at);
        }
        self.at += n;
    }
};
fn field(ep: Endpoints, row: usize, col: usize, p: u8) u64 {
    return ep.rows[row][col] >> @intCast(16 - p);
}
const Anchors = extern struct {
    two: *const [64]u8,
    three_a: *const [64]u8,
    three_b: *const [64]u8,
};
fn writeIndices(writer: *Bits, ix: Indices, set: usize, anchors: [3]u8, anchor_count: usize) void {
    const bits = ix.bits[set];
    for (ix.ix[set], 0..) |v, pos| {
        var short = false;
        for (anchors[0..anchor_count]) |anchor| {
            if (anchor == pos) short = true;
        }
        writer.put(@as(u16, @bitCast(v)), @as(u32, bits) - @intFromBool(short));
    }
}
fn pack(ep: Endpoints, ix: Indices, prec: [4]u8, anchors: Anchors, out: *[16]u8) void {
    const ctrl = ep.ctrl;
    const mode = ctrl & 7;
    const subsets: usize = (ctrl & 0xff) >> 6;
    const part: usize = (ctrl >> 8) & 63;
    const rot: usize = (ctrl >> 3) & 3;
    var w = Bits{};
    w.put(@as(u64, 1) << @intCast(mode), @as(u32, mode) + 1);
    switch (mode) {
        0 => w.put(part, 4),
        1, 2, 3, 7 => w.put(part, 6),
        4 => {
            w.put(rot, 2);
            w.put((ctrl >> 5) & 1, 1);
        },
        5 => w.put(rot, 2),
        else => {},
    }
    const ends = 2 * subsets;
    var order = [_]usize{ 0, 1, 2, 3 };
    if (rot != 0) std.mem.swap(usize, &order[3], &order[rot - 1]);
    for (order) |ch| {
        const p = prec[ch];
        if (p == 0) continue;
        const drop: u32 = @intFromBool(ch == 0 and hasPbits(mode));
        for (0..ends) |e| w.put(field(ep, e / 2, 2 * ch + e % 2, p) >> @intCast(drop), @as(u32, p) - drop);
    }
    if (mode == 1) {
        for (0..subsets) |row| w.put(field(ep, row, 0, prec[0]) & 1, 1);
    } else if (hasPbits(mode)) {
        for (0..ends) |e| w.put(field(ep, e / 2, e % 2, prec[0]) & 1, 1);
    }
    var points = [_]u8{ 0, 0, 0 };
    const n: usize = switch (subsets) {
        2 => blk: {
            points[1] = anchors.two[part];
            break :blk 2;
        },
        3 => blk: {
            points[1] = anchors.three_a[part];
            points[2] = anchors.three_b[part];
            break :blk 3;
        },
        else => 1,
    };
    switch (mode) {
        4 => {
            writeIndices(&w, ix, 1, points, n);
            writeIndices(&w, ix, 0, points, n);
        },
        5 => {
            writeIndices(&w, ix, 0, points, n);
            writeIndices(&w, ix, 1, points, n);
        },
        else => writeIndices(&w, ix, 0, points, n),
    }
    std.mem.writeInt(u128, out, w.value, .little);
}

const Error = error{ InvalidInput, InvalidControl };
fn decode(records: []const u8, out: []u8, dictionary: []const Entry, controls: *const [512]u16, anchors: Anchors) Error!void {
    if (records.len % 32 != 0 or out.len % 16 != 0 or records.len / 32 != out.len / 16 or dictionary.len != 255) return error.InvalidInput;
    var history = [_]Entry{empty} ** history_count;
    for (0..records.len / 32) |i| {
        const s = records[i * 32 ..][0..32];
        const ctrl = controls[@as(usize, s[31] & 15) << 5 | @as(usize, s[30] & 31)];
        if (ctrl == 0) return error.InvalidControl;
        const mode: usize = ctrl & 7;
        const subsets: usize = (ctrl & 0xff) >> 6;
        // Invalid custom tables go to Rust, not unchecked Zig indexing.
        const expected_subsets = [8]usize{ 3, 2, 3, 2, 1, 1, 1, 2 };
        const rotation = (ctrl >> 3) & 3;
        if (subsets != expected_subsets[mode] or (mode != 4 and mode != 5 and rotation != 0)) return error.InvalidControl;
        const prec = precision(ctrl);
        const three = subsets == 3;
        const stored = [3][8]u8{
            .{ s[4], s[5], s[6], s[7], s[8], s[9], if (three) 0 else s[10], if (three) 0 else s[11] },
            .{ s[12], s[13], s[14], s[15], s[16], s[17], if (three) 0 else s[18], if (three) 0 else s[19] },
            .{ s[20], s[21], if (three) s[10] else 0, if (three) s[11] else 0, if (three) s[18] else 0, if (three) s[19] else 0, 0, 0 },
        };
        const r = references(s);
        const ep_ref = pick(i, r[0], &history, dictionary).ep;
        const ix_ref = pick(i, r[1], &history, dictionary).ix;
        var ep = empty.ep;
        ep.ctrl = ctrl;
        const common = @min(subsets, @as(usize, (ep_ref.ctrl & 0xff) >> 6));
        const columns: usize = if (prec[3] > 0) 8 else 6;
        for (0..columns) |c| {
            const p = prec[c / 2];
            if (p == 0) continue;
            const shift = 16 - p;
            const bit_mask = @as(u16, 0xffff) << @intCast(shift);
            for (0..subsets) |row| {
                const v = stored[row][c];
                const sign: u16 = if (v & 1 != 0) 0xffff else 0;
                const residual = (@as(u16, v >> 1) ^ sign) << @intCast(shift);
                const base = ep_ref.rows[if (row < common) row else 0][c] & bit_mask;
                ep.rows[row][c] = base +% residual;
            }
        }
        var ix = empty.ix;
        ix.bits = index_bits[mode];
        const offsets = [2][4]usize{ .{ 22, 24, 26, 28 }, .{ 12, 14, 16, 20 } };
        for (0..2) |set| {
            if (ix.bits[set] == 0) continue;
            for (offsets[set], 0..) |offset, k| {
                for (s[offset..][0..2], 0..) |byte, b| {
                    const pair = nibbles(byte, k < 3);
                    for (pair, 0..) |v, h| {
                        const p = 4 * k + 2 * b + h;
                        ix.ix[set][p] = addIndex(v, ix.bits[set], ix_ref.ix[set][p], ix_ref.bits[set]);
                    }
                }
            }
        }
        history[i % history_count] = .{ .ep = ep, .ix = ix };
        pack(ep, ix, prec, anchors, out[i * 16 ..][0..16]);
    }
}

export fn larp_zig_bcpack_bc7(records: [*]const u8, records_len: usize, out: [*]u8, out_len: usize, dictionary: [*]const Entry, dictionary_len: usize, controls: *const [512]u16, anchors: *const Anchors) callconv(.C) u8 {
    decode(records[0..records_len], out[0..out_len], dictionary[0..dictionary_len], controls, anchors.*) catch return 0;
    return 1;
}
