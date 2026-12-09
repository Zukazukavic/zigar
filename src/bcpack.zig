//! BCPack BC1, BC3, BC4 and BC5 block reconstruction.
//! Ported from larp-formats/src/bcpack.rs in DropItLikeItsHot v1.2.4.
//! SPDX-License-Identifier: GPL-3.0-or-later
//!
//! The entropy decoder still runs in Rust and produces fixed-size records.
//! This module reconstructs references and residuals, maintains the 256-block
//! history, and writes standard BC blocks. It uses the same static dictionaries
//! and rank tables as the original implementation; no game data is embedded.
const std = @import("std");

const history_size = 256;
const dictionary_size = 255;

pub const Plain = extern struct {
    ep: [8]u8,
    ix: [32]u8,
};
const zero = Plain{ .ep = [_]u8{0} ** 8, .ix = [_]u8{0} ** 32 };

const Config = struct {
    stride: usize,
    block_bytes: usize,
    paired: bool,
    ep_widths: [8]u8,
    ix3_count: usize,
    ix2_count: usize,
};
fn config(bc: u8) ?Config {
    return switch (bc) {
        1 => .{ .stride = 12, .block_bytes = 8, .paired = false, .ep_widths = .{ 5, 6, 5, 5, 6, 5, 0, 0 }, .ix3_count = 0, .ix2_count = 16 },
        3 => .{ .stride = 24, .block_bytes = 16, .paired = true, .ep_widths = .{ 5, 6, 5, 5, 6, 5, 8, 8 }, .ix3_count = 16, .ix2_count = 16 },
        4 => .{ .stride = 12, .block_bytes = 8, .paired = false, .ep_widths = .{ 8, 8, 0, 0, 0, 0, 0, 0 }, .ix3_count = 16, .ix2_count = 0 },
        5 => .{ .stride = 24, .block_bytes = 16, .paired = true, .ep_widths = .{ 8, 8, 8, 8, 0, 0, 0, 0 }, .ix3_count = 32, .ix2_count = 0 },
        else => null,
    };
}

/// Spread a four-bit value to bit positions 0, 2, 4, 6.
fn spread4(value: u8) u8 {
    var result: u8 = 0;
    for (0..4) |k| result |= ((value >> @intCast(k)) & 1) << @intCast(2 * k);
    return result;
}
fn interleave(a: u8, b: u8) u8 {
    return spread4(a) | (spread4(b) << 1);
}
fn references(record: []const u8, paired: bool) [2]u8 {
    const delta_code = if (paired) interleave(record[0], record[1]) else record[0];
    const index = if (paired) interleave(record[2], record[3]) else record[1];
    const delta = (delta_code >> 1) ^ (0 -% (delta_code & 1));
    return .{ index +% delta, index };
}
fn pick(i: usize, reference: u8, history: *const [history_size]Plain, dictionary: []const Plain) Plain {
    if (reference == 0) return zero;
    const r: usize = reference;
    if (r <= i) return history[(i - r) % history_size];
    return dictionary[r - i - 1];
}
fn zigzag(value: u8, bits: u4) u8 {
    const bitmask: u8 = @intCast((@as(u16, 1) << bits) - 1);
    return ((value >> 1) ^ (if (value & 1 != 0) bitmask else @as(u8, 0))) & bitmask;
}
/// Decode 2-bit indices, one symbol per 2x2 pixel quad.
fn quads(rank: *const [256]u8, symbols: []const u8, ix: []u8) void {
    for (symbols, 0..) |sym, q| {
        const value = rank[sym];
        const base = (q >> 1) * 8 + (q & 1) * 2;
        for ([_]usize{ 0, 1, 4, 5 }, 0..) |position, k| {
            ix[base + position] = (value >> @intCast(2 * k)) & 3;
        }
    }
}
/// Decode 3-bit indices, one symbol per pair of pixels.
fn pairs(rank: *const [64]u8, symbols: []const u8, ix: []u8) void {
    for (symbols, 0..) |sym, k| {
        const value = rank[sym & 63];
        ix[2 * k] = value & 7;
        ix[2 * k + 1] = (value >> 4) & 7;
    }
}

const Ranks = struct {
    rank1: *const [256]u8,
    rank3a: *const [64]u8,
    rank3c: *const [256]u8,
    rank4: *const [64]u8,
    rank5: *const [64]u8,
};
fn residual(bc: u8, s: []const u8, ranks: Ranks) Plain {
    var v = zero;
    switch (bc) {
        1 => {
            const widths = [_]u4{ 5, 6, 5, 5, 6, 5 };
            for (widths, 0..) |bits, k| v.ep[k] = zigzag(s[2 + k], bits);
            quads(ranks.rank1, s[8..12], &v.ix);
        },
        3 => {
            v.ep = .{ zigzag(s[14], 5), zigzag(s[16], 6), zigzag(s[18], 5), zigzag(s[15], 5), zigzag(s[17], 6), zigzag(s[19], 5), zigzag(s[4], 8), zigzag(s[5], 8) };
            pairs(ranks.rank3a, s[6..14], v.ix[0..16]);
            quads(ranks.rank3c, s[20..24], v.ix[16..32]);
        },
        4 => {
            v.ep[0] = zigzag(s[2], 8);
            v.ep[1] = zigzag(s[3], 8);
            pairs(ranks.rank4, s[4..12], v.ix[0..16]);
        },
        5 => {
            for (0..4) |k| v.ep[k] = zigzag(s[4 + k], 8);
            pairs(ranks.rank5, s[8..24], &v.ix);
        },
        else => unreachable,
    }
    return v;
}
fn mask(bits: u8) u8 {
    return @intCast((@as(u16, 1) << @intCast(bits)) - 1);
}
fn reconstruct(v: *Plain, endpoint_ref: Plain, index_ref: Plain, c: Config) void {
    for (&v.ep, 0..) |*value, k| value.* = (value.* +% endpoint_ref.ep[k]) & mask(c.ep_widths[k]);
    for (&v.ix, 0..) |*value, k| {
        const bits: u8 = if (k < c.ix3_count) 3 else if (k < c.ix3_count + c.ix2_count) 2 else 0;
        value.* = (value.* +% index_ref.ix[k]) & mask(bits);
    }
}

const bc1_code = [4]u32{ 0, 2, 3, 1 };
const bc4_code = [8]u64{ 0, 2, 3, 4, 5, 6, 7, 1 };
fn writeLe(out: []u8, value: u64) void {
    for (out, 0..) |*byte, i| byte.* = @truncate(value >> @intCast(8 * i));
}
fn color(ep: []const u8, ix: []const u8, out: []u8) void {
    const c0 = (@as(u16, ep[0]) << 11) | (@as(u16, ep[1]) << 5) | ep[2];
    const c1 = (@as(u16, ep[3]) << 11) | (@as(u16, ep[4]) << 5) | ep[5];
    var bits: u32 = 0;
    for (0..16) |p| bits |= bc1_code[ix[p] & 3] << @intCast(2 * p);
    writeLe(out[0..2], c0);
    writeLe(out[2..4], c1);
    writeLe(out[4..8], bits);
}
fn alpha(e0: u8, e1: u8, ix: []const u8, out: []u8) void {
    var value: u64 = @as(u64, e0 ^ 0x80) | (@as(u64, e1 ^ 0x80) << 8);
    for (0..16) |p| value |= bc4_code[ix[p] & 7] << @intCast(16 + 3 * p);
    writeLe(out[0..8], value);
}
fn pack(bc: u8, v: Plain, out: []u8) void {
    switch (bc) {
        1 => color(&v.ep, &v.ix, out),
        3 => {
            alpha(v.ep[6], v.ep[7], v.ix[0..16], out[0..8]);
            color(&v.ep, v.ix[16..32], out[8..16]);
        },
        4 => alpha(v.ep[0], v.ep[1], &v.ix, out),
        5 => {
            alpha(v.ep[0], v.ep[1], v.ix[0..16], out[0..8]);
            alpha(v.ep[2], v.ep[3], v.ix[16..32], out[8..16]);
        },
        else => unreachable,
    }
}

const Error = error{InvalidInput};
fn decode(bc: u8, records: []const u8, out: []u8, dictionary: []const Plain, ranks: Ranks) Error!void {
    const c = config(bc) orelse return error.InvalidInput;
    if (dictionary.len != dictionary_size or records.len % c.stride != 0 or out.len % c.block_bytes != 0 or records.len / c.stride != out.len / c.block_bytes) return error.InvalidInput;
    var history = [_]Plain{zero} ** history_size;
    const count = records.len / c.stride;
    for (0..count) |i| {
        const s = records[i * c.stride ..][0..c.stride];
        const refs = references(s, c.paired);
        const ep_ref = pick(i, refs[0], &history, dictionary);
        const ix_ref = pick(i, refs[1], &history, dictionary);
        var v = residual(bc, s, ranks);
        reconstruct(&v, ep_ref, ix_ref, c);
        history[i % history_size] = v;
        pack(bc, v, out[i * c.block_bytes ..][0..c.block_bytes]);
    }
}

// Streaming reconstruction keeps the same 256-block history as `decode`.
// The scheduler owns the record buffer and invokes the sink synchronously.
const StreamSink = *const fn (*anyopaque, [*]const u8, usize) callconv(.C) u8;
const StreamScheduler = *const fn (*const anyopaque, *const [12]u8, usize, usize, [*]const u8, usize, bool, StreamSink, *anyopaque) callconv(.C) u8;
const PlainStream = struct {
    bc: u8,
    config: Config,
    dictionary: []const Plain,
    ranks: Ranks,
    output: []u8,
    history: [history_size]Plain = [_]Plain{zero} ** history_size,
    index: usize = 0,
};
fn plainStreamRecord(raw: *anyopaque, record: [*]const u8, len: usize) callconv(.C) u8 {
    const state: *PlainStream = @ptrCast(@alignCast(raw));
    const c = state.config;
    if (len != c.stride or state.index >= state.output.len / c.block_bytes) return 0;
    const s = record[0..len];
    const refs = references(s, c.paired);
    const ep_ref = pick(state.index, refs[0], &state.history, state.dictionary);
    const ix_ref = pick(state.index, refs[1], &state.history, state.dictionary);
    var v = residual(state.bc, s, state.ranks);
    reconstruct(&v, ep_ref, ix_ref, c);
    state.history[state.index % history_size] = v;
    pack(state.bc, v, state.output[state.index * c.block_bytes ..][0..c.block_bytes]);
    state.index += 1;
    return 1;
}

// On stream failure the temporary output may be partially written: callers
// must only publish it after success. Tables and buffers must not overlap.
export fn larp_zig_bcpack_plain_stream(bc: u8, models: *const anyopaque, widths: *const [12]u8, per: usize, src: [*]const u8, src_len: usize, out: [*]u8, out_len: usize, dictionary: [*]const Plain, dictionary_len: usize, rank1: *const [256]u8, rank3a: *const [64]u8, rank3c: *const [256]u8, rank4: *const [64]u8, rank5: *const [64]u8, simd: bool, scheduler: StreamScheduler) callconv(.C) u8 {
    const c = config(bc) orelse return 0;
    if (dictionary_len != dictionary_size or out_len % c.block_bytes != 0 or (per != 1 and per != 2) or per * 12 != c.stride) return 0;
    var state = PlainStream{
        .bc = bc,
        .config = c,
        .dictionary = dictionary[0..dictionary_len],
        .ranks = .{ .rank1 = rank1, .rank3a = rank3a, .rank3c = rank3c, .rank4 = rank4, .rank5 = rank5 },
        .output = out[0..out_len],
    };
    const blocks = out_len / c.block_bytes;
    if (scheduler(models, widths, per, blocks, src, src_len, simd, plainStreamRecord, &state) == 0) return 0;
    return @intFromBool(state.index == blocks);
}

/// C ABI: all pointers must reference their stated lengths, and output must
/// not overlap the inputs. On invalid lengths no bytes are written.
export fn larp_zig_bcpack_plain(bc: u8, records: [*]const u8, records_len: usize, out: [*]u8, out_len: usize, dictionary: [*]const Plain, dictionary_len: usize, rank1: *const [256]u8, rank3a: *const [64]u8, rank3c: *const [256]u8, rank4: *const [64]u8, rank5: *const [64]u8) callconv(.C) u8 {
    const ranks = Ranks{ .rank1 = rank1, .rank3a = rank3a, .rank3c = rank3c, .rank4 = rank4, .rank5 = rank5 };
    decode(bc, records[0..records_len], out[0..out_len], dictionary[0..dictionary_len], ranks) catch return 0;
    return 1;
}

test "zero BC1 block and invalid size" {
    const dict = [_]Plain{zero} ** dictionary_size;
    const r256 = [_]u8{0} ** 256;
    const r64 = [_]u8{0} ** 64;
    const ranks = Ranks{ .rank1 = &r256, .rank3a = &r64, .rank3c = &r256, .rank4 = &r64, .rank5 = &r64 };
    const record = [_]u8{0} ** 12;
    var out = [_]u8{9} ** 8;
    try decode(1, &record, &out, &dict, ranks);
    try std.testing.expectEqualSlices(u8, &([_]u8{0} ** 8), &out);
    @memset(&out, 9);
    try std.testing.expectError(error.InvalidInput, decode(1, record[0..11], &out, &dict, ranks));
    try std.testing.expectEqualSlices(u8, &([_]u8{9} ** 8), &out);
}

/// The model tables built from the BCPack table file's frequency prefix.
/// Arrays are owned and initialized by the caller and have C-compatible
/// row-major layouts; the generated tables match Rust's scalar/AVX2 paths.
pub const ModelOutput = extern struct {
    freq: *[128][9]u32,
    start: *[128][10]u32,
    bucket: *[128][256]u8,
    recip: *[128][9]u64,
};
const ModelError = error{ WrongSize, EmptyBucket, DoesNotTile };
fn buildModels(bytes: []const u8, out: ModelOutput) ModelError!void {
    if (bytes.len != 128 * 9 * 2) return error.WrongSize;
    for (0..128) |m| {
        for (0..9) |b| {
            const offset = (m * 9 + b) * 2;
            out.freq[m][b] = @as(u32, bytes[offset]) | (@as(u32, bytes[offset + 1]) << 8);
            out.start[m][b] = 0;
            out.recip[m][b] = 0;
        }
        out.start[m][9] = 0;
        const used = m / 16 + 2;
        var at: u32 = 0;
        for (0..used) |b| {
            const f = out.freq[m][b];
            if (f == 0) return error.EmptyBucket;
            out.start[m][b] = at;
            out.recip[m][b] = ((@as(u64, 1) << 32) + f - 1) / f;
            at += f << @intCast(if (b > 0) b - 1 else 0);
        }
        if (at != 1 << 16) return error.DoesNotTile;
        for (used..10) |b| out.start[m][b] = 1 << 16;
        for (0..256) |window| {
            const first: u32 = @as(u32, @intCast(window)) << 8;
            var count: u8 = 0;
            for (out.start[m][1..]) |start| {
                if (start <= first) count += 1;
            }
            out.bucket[m][window] = count;
        }
    }
}

/// 1 success; 2 an empty used bucket; 3 model does not tile 65536; 0 size.
export fn larp_zig_bcpack_models(bytes: [*]const u8, len: usize, out: *const ModelOutput) callconv(.C) u8 {
    buildModels(bytes[0..len], out.*) catch |err| return switch (err) {
        error.WrongSize => 0,
        error.EmptyBucket => 2,
        error.DoesNotTile => 3,
    };
    return 1;
}

const bc6 = @import("bcpack_bc6.zig");
const bc7 = @import("bcpack_bc7.zig");
const dictionary_count = 255;
const sections_size = 256 + 64 + 256 + 64 + 64 + 512 * 2 + dictionary_count * (22 + 40 + 18 + 36 + 58 + 116);

/// All table-file sections after the model frequencies. Each pointer refers
/// to a caller-owned initialized array of its specified static size.
pub const SectionOutput = extern struct {
    rank1: *[256]u8,
    rank3a: *[64]u8,
    rank3c: *[256]u8,
    rank4: *[64]u8,
    rank5: *[64]u8,
    ctrl7: *[512]u16,
    bc1: *[dictionary_count]Plain,
    bc3: *[dictionary_count]Plain,
    bc4: *[dictionary_count]Plain,
    bc5: *[dictionary_count]Plain,
    bc6: *[dictionary_count]bc6.Entry,
    bc7: *[dictionary_count]bc7.Entry,
};
const Cursor = struct {
    bytes: []const u8,
    pos: usize = 0,
    fn byte(self: *Cursor) u8 {
        const v = self.bytes[self.pos];
        self.pos += 1;
        return v;
    }
    fn word(self: *Cursor) u16 {
        const a: u16 = self.byte();
        return a | (@as(u16, self.byte()) << 8);
    }
    fn copy(self: *Cursor, dst: []u8) void {
        @memcpy(dst, self.bytes[self.pos..][0..dst.len]);
        self.pos += dst.len;
    }
};
fn readPlain(r: *Cursor, output: *[dictionary_count]Plain, ep_len: usize, ix_len: usize) void {
    for (output) |*entry| {
        entry.* = zero;
        r.copy(entry.ep[0..ep_len]);
        r.copy(entry.ix[0..ix_len]);
    }
}
fn readSections(bytes: []const u8, old_bc7: bool, output: SectionOutput) error{InvalidSize}!void {
    if (bytes.len != sections_size) return error.InvalidSize;
    var r = Cursor{ .bytes = bytes };
    r.copy(output.rank1);
    r.copy(output.rank3a);
    r.copy(output.rank3c);
    r.copy(output.rank4);
    r.copy(output.rank5);
    for (output.ctrl7) |*control| control.* = r.word();
    readPlain(&r, output.bc1, 6, 16);
    readPlain(&r, output.bc3, 8, 32);
    readPlain(&r, output.bc4, 2, 16);
    readPlain(&r, output.bc5, 4, 32);
    for (output.bc6) |*entry| {
        _ = r.byte(); // Endpoint dictionary mode is not used by decoding.
        for (&entry.ep.e) |*row| for (row) |*v| {
            v.* = r.word();
        };
        entry.ix.mode = r.byte();
        for (&entry.ix.ix) |*v| v.* = @bitCast(r.word());
    }
    for (output.bc7) |*entry| {
        entry.ep.ctrl = r.word();
        for (&entry.ep.rows) |*row| for (row) |*v| {
            v.* = r.word();
        };
        entry.ix.bits = .{ r.byte(), r.byte() };
        entry.ix.ix = [_][16]i16{[_]i16{0} ** 16} ** 2;
        if (old_bc7) {
            _ = r.word();
            for (0..31) |k| entry.ix.ix[k / 16][k % 16] = @bitCast(r.word());
        } else {
            for (&entry.ix.ix) |*row| for (row) |*v| {
                v.* = @bitCast(r.word());
            };
        }
    }
    std.debug.assert(r.pos == sections_size);
}

export fn larp_zig_bcpack_sections(bytes: [*]const u8, len: usize, old_bc7: bool, output: *const SectionOutput) callconv(.C) u8 {
    readSections(bytes[0..len], old_bc7, output.*) catch return 0;
    return 1;
}
