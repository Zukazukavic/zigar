//! Scalar BCPack rANS lanes and interleaved-byte scheduler.
//! Ported from larp-formats/src/bcpack.rs, DropItLikeItsHot v1.2.4.
//! SPDX-License-Identifier: GPL-3.0-or-later
//!
//! Six block formats share this scheduler: each has 12 or 16 lanes and one
//! or two symbols per block. The caller supplies the original parsed model
//! tables. The separate Zig AVX2 implementation is preferred on supported
//! CPUs; this implementation is the scalar path for the experimental build.
const std = @import("std");
const model_count = 128;
const bucket_count = 9;
const low: u32 = 1 << 24;
const round_bytes = 8;

pub const Tables = extern struct {
    freq: *const [model_count][bucket_count]u32,
    start: *const [model_count][bucket_count + 1]u32,
    bucket: *const [model_count][256]u8,
    recip: *const [model_count][bucket_count]u64,
};

const Lane = struct {
    width: u8 = 0,
    phase: u8 = 0,
    long: bool = false,
    reset: bool = false,
    model: u8 = 0,
    need: bool = false,
    latch: ?u8 = null,
    output: ?u8 = null,
    stalled: bool = false,
    x: u32 = 0,
    left: u32 = 0,

    /// Consume a fragment header, a fragment length, or at most one symbol.
    fn step(self: *Lane, tables: Tables) void {
        if (self.phase != 3) {
            const byte = self.latch orelse return;
            self.latch = null;
            self.need = true;
            switch (self.phase) {
                0 => {
                    const group = self.width - (byte >> 6);
                    self.model = group * 16 + (byte & 15);
                    self.reset = byte & 0x10 != 0;
                    self.long = byte & 0x20 != 0;
                    self.left = 0;
                    self.phase = 1;
                },
                1 => {
                    if (self.long) {
                        self.left = byte;
                        self.phase = 2;
                    } else {
                        self.left = @as(u32, byte) + 1;
                        self.phase = 3;
                    }
                },
                else => {
                    self.left = (@as(u32, byte) << 8 | self.left) + 257;
                    self.phase = 3;
                },
            }
            return;
        }
        var x = self.x;
        if (x < low) {
            if (self.latch) |byte| {
                self.latch = null;
                self.left -%= 1;
                x = (x << 8) | byte;
            }
        }
        self.need = self.left != 0 and self.latch == null;
        if (x > low) {
            const model: usize = self.model;
            const slot = x & 0xffff;
            var b: usize = tables.bucket[model][slot >> 8];
            while (tables.start[model][b + 1] <= slot) b += 1;
            var symbol: u32 = 0;
            var f: u32 = 0;
            var rem: u32 = 0;
            if (b == 0) {
                f = tables.freq[model][0] -% 1;
                rem = slot -% 1;
            } else {
                const offset = slot - tables.start[model][b];
                const q: u32 = @intCast((@as(u64, offset) * tables.recip[model][b]) >> 32);
                symbol = (@as(u32, 1) << @intCast(b - 1)) + q;
                f = tables.freq[model][b];
                rem = offset - q * f;
            }
            self.x = ((x >> 16) *% f) +% rem;
            self.output = @truncate(symbol);
        } else if (self.left != 0) {
            self.x = x;
        } else {
            self.phase = 0;
            self.need = self.latch == null;
            if (self.reset) self.x = 0;
        }
    }
};

const Error = error{ InvalidInput, CorruptStream };

/// Walk the fixed input schedule, filling records in block-major order.
/// A stalled lane waits when the current round's eight bytes are exhausted,
/// or when it has already produced the current symbol. The loop rejects a
/// truncated or stuck stream after four rounds without reading or producing.
fn decode(tables: Tables, widths: []const u8, per: usize, blocks: usize, src: []const u8, records: []u8) Error!void {
    if (widths.len == 0 or widths.len > 16 or (per != 1 and per != 2)) return error.InvalidInput;
    for (widths) |width| if (width < 3 or width > 7) return error.InvalidInput;
    const stride = std.math.mul(usize, widths.len, per) catch return error.InvalidInput;
    const required = std.math.mul(usize, blocks, stride) catch return error.InvalidInput;
    const symbols = std.math.mul(usize, blocks, per) catch return error.InvalidInput;
    if (records.len != required) return error.InvalidInput;
    var storage = [_]Lane{.{}} ** 16;
    const lanes = storage[0..widths.len];
    for (lanes, widths) |*lane, width| {
        lane.width = width;
        lane.need = true;
    }
    const full = (@as(u32, 1) << @intCast(widths.len)) - 1;
    var pos: usize = 0;
    var done: u32 = 0;
    var idle: usize = 0;
    var at: usize = 0;
    var src_at: usize = 0;
    while (pos < symbols) {
        var taken: usize = 0;
        var moved = false;
        for (lanes, 0..) |*lane, j| {
            const bit = @as(u32, 1) << @intCast(j);
            const before = taken;
            if (!lane.stalled) lane.step(tables);
            const waiting = lane.output != null and done & bit != 0;
            if (lane.need and !waiting and taken < round_bytes and src_at < src.len) {
                lane.latch = src[src_at];
                src_at += 1;
                taken += 1;
            }
            lane.stalled = (lane.need and before >= round_bytes) or waiting;
            if (!lane.stalled) {
                if (lane.output) |symbol| {
                    lane.output = null;
                    records[at + j * per] = symbol;
                    done |= bit;
                    moved = true;
                }
            }
        }
        if (done == full) {
            pos += 1;
            at += if (pos % per == 0) stride - per + 1 else 1;
            done = 0;
            moved = true;
        }
        idle = if (taken > 0 or moved) 0 else idle + 1;
        if (idle > 3) return error.CorruptStream;
    }
}

/// Pointers refer to parsed tables and nonoverlapping buffers supplied by Rust.
/// Returns 1 on success, 0 on malformed input or truncated streams.
export fn larp_zig_bcpack_lanes(tables: *const Tables, widths: [*]const u8, widths_len: usize, per: usize, blocks: usize, src: [*]const u8, src_len: usize, records: [*]u8, records_len: usize) callconv(.C) u8 {
    decode(tables.*, widths[0..widths_len], per, blocks, src[0..src_len], records[0..records_len]) catch return 0;
    return 1;
}
