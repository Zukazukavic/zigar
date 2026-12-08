//! BCPack rANS AVX2 scheduler. Based on DropItLikeItsHot v1.2.4,
//! originally adapted from readmet3xt-lab/foxhound (Texbirds 2262afb).
//! SPDX-License-Identifier: GPL-3.0-or-later
const std = @import("std");
const Bucket = extern struct { start: u16, freq: u16, base: u16, pad: u16, recip: u64 };
const Model = extern struct { win: [256]u8, buckets: [9]Bucket align(16), start: [10]u32 };
const V16 = @Vector(16, u8);
const V32 = @Vector(32, u8);
const low: u32 = 1 << 24;

inline fn symbol(mt: *const Model, x: u32) struct { u8, u32 } {
    const slot = x & 0xffff;
    const entry = mt.win[slot >> 8];
    var b: usize = entry & 0x7f;
    if (entry & 0x80 != 0) while (mt.start[b + 1] <= slot) {
        b += 1;
    };
    const bk = mt.buckets[b];
    const offset = slot -% bk.start;
    const q: u32 = @truncate((@as(u64, offset) * bk.recip) >> 32);
    return .{ @truncate(@as(u32, bk.base) +% q), ((x >> 16) -% q) *% bk.freq +% offset };
}

fn run(comptime N: usize, comptime PER: usize, models: *const [128]Model, widths: *const [N]u8, blocks: usize, src: []const u8, records: []u8) bool {
    const stride = N * PER;
    const total_pos = std.math.mul(usize, blocks, PER) catch return false;
    const need = std.math.mul(usize, blocks, stride) catch return false;
    if (records.len != need) return false;
    const full: u32 = (1 << N) - 1;
    var xs = [_]u32{0} ** 16;
    var lefts = [_]u32{0} ** 16;
    var latches = [_]u8{0} ** 16;
    var outs = [_]u8{0} ** 16;
    var phases = [_]u8{0} ** 16;
    var flags = [_]u8{0} ** 16;
    var model: [16]*const Model = @splat(&models[0]);
    var need_mask: u32 = full;
    var latch_mask: u32 = 0;
    var out_mask: u32 = 0;
    var stalled_mask: u32 = 0;
    var fast_mask: u32 = 0;
    var safe_rounds: u32 = 0;
    var src_pos: usize = 0;
    var pos: usize = 0;
    var done: u32 = 0;
    var idle: u32 = 0;
    while (pos < total_pos) {
        const active_mask = full & ~stalled_mask;
        if (fast_mask == full) {
            if (safe_rounds == 0) {
                const first: @Vector(8, u32) = lefts[0..8].*;
                var min_left = @reduce(.Min, first);
                if (N == 16) {
                    const second: @Vector(8, u32) = lefts[8..16].*;
                    min_left = @min(min_left, @reduce(.Min, second));
                } else {
                    for (lefts[8..N]) |l| min_left = @min(min_left, l);
                }
                safe_rounds = min_left -| 1;
            }
            if (safe_rounds != 0) {
                safe_rounds -= 1;
                var active = active_mask;
                var refilled: u32 = 0;
                var decoded: u32 = 0;
                while (active != 0) {
                    const j: usize = @ctz(active);
                    const bit = @as(u32, 1) << @intCast(j);
                    active &= active - 1;
                    var x = xs[j];
                    if (x < low and latch_mask & bit != 0) {
                        lefts[j] -= 1;
                        x = x << 8 | latches[j];
                        refilled |= bit;
                    }
                    if (x > low) {
                        const s, const nx = symbol(model[j], x);
                        xs[j] = nx;
                        outs[j] = s;
                        decoded |= bit;
                    } else xs[j] = x;
                }
                latch_mask &= ~refilled;
                out_mask |= decoded;
                need_mask = (need_mask & stalled_mask) | (active_mask & ~latch_mask);
                if (safe_rounds == 0) for (lefts[0..N], 0..) |l, j| {
                    if (l <= 1) fast_mask &= ~(@as(u32, 1) << @intCast(j));
                };
            } else {
                for (lefts[0..N], 0..) |l, j| {
                    if (l <= 1) fast_mask &= ~(@as(u32, 1) << @intCast(j));
                }
                continue;
            }
        } else {
            safe_rounds = 0;
            var active = active_mask;
            while (active != 0) {
                const j: usize = @ctz(active);
                const bit = @as(u32, 1) << @intCast(j);
                active &= active - 1;
                if (phases[j] != 3) {
                    if (latch_mask & bit != 0) {
                        const b = latches[j];
                        latch_mask &= ~bit;
                        need_mask |= bit;
                        switch (phases[j]) {
                            0 => {
                                const group = widths[j] -% (b >> 6);
                                const m: usize = @as(usize, group) * 16 + (b & 15);
                                if (m >= 128) return false;
                                model[j] = &models[m];
                                flags[j] = @as(u8, @intFromBool(b & 0x20 != 0)) | (@as(u8, @intFromBool(b & 0x10 != 0)) << 1);
                                lefts[j] = 0;
                                phases[j] = 1;
                            },
                            1 => {
                                if (flags[j] & 1 != 0) {
                                    lefts[j] = b;
                                    phases[j] = 2;
                                } else {
                                    lefts[j] = @as(u32, b) + 1;
                                    phases[j] = 3;
                                    if (lefts[j] > 1) fast_mask |= bit;
                                }
                            },
                            else => {
                                lefts[j] = (@as(u32, b) << 8 | lefts[j]) + 257;
                                phases[j] = 3;
                                fast_mask |= bit;
                            },
                        }
                    }
                    continue;
                }
                var x = xs[j];
                if (x < low and latch_mask & bit != 0) {
                    lefts[j] -%= 1;
                    x = x << 8 | latches[j];
                    latch_mask &= ~bit;
                }
                if (lefts[j] != 0 and latch_mask & bit == 0) {
                    need_mask |= bit;
                } else {
                    need_mask &= ~bit;
                }
                if (x > low) {
                    const s, const nx = symbol(model[j], x);
                    xs[j] = nx;
                    outs[j] = s;
                    out_mask |= bit;
                    if (lefts[j] > 1) {
                        fast_mask |= bit;
                    } else {
                        fast_mask &= ~bit;
                    }
                } else if (lefts[j] != 0) {
                    xs[j] = x;
                    if (lefts[j] > 1) {
                        fast_mask |= bit;
                    } else {
                        fast_mask &= ~bit;
                    }
                } else {
                    phases[j] = 0;
                    fast_mask &= ~bit;
                    if (latch_mask & bit == 0) {
                        need_mask |= bit;
                    } else {
                        need_mask &= ~bit;
                    }
                    if (flags[j] & 2 != 0) xs[j] = 0;
                }
            }
        }
        const waiting_mask = out_mask & done;
        var want_mask = need_mask & ~waiting_mask;
        const take_n = @min(@min(@as(usize, @popCount(want_mask)), 8), src.len - src_pos);
        var taken_mask: u32 = 0;
        for (src[src_pos..][0..take_n]) |b| {
            const j: usize = @ctz(want_mask);
            const bit = @as(u32, 1) << @intCast(j);
            want_mask &= want_mask - 1;
            taken_mask |= bit;
            latches[j] = b;
        }
        src_pos += take_n;
        latch_mask |= taken_mask;
        stalled_mask = waiting_mask | if (take_n == 8) want_mask else 0;
        const emit = out_mask & ~stalled_mask;
        if (emit != 0) {
            const base = (pos / PER) * stride;
            const sub = pos % PER;
            if (PER == 1 and base + 16 <= records.len) {
                const shifts: @Vector(16, u16) = .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
                const mask = (@as(@Vector(16, u16), @splat(@intCast(emit))) & (@as(@Vector(16, u16), @splat(1)) << @as(@Vector(16, u4), @intCast(shifts)))) != @as(@Vector(16, u16), @splat(0));
                const old: V16 = records[base..][0..16].*;
                const new: V16 = outs;
                records[base..][0..16].* = @select(u8, mask, new, old);
            } else if (PER == 2 and base + 32 <= records.len) {
                const outvec: V16 = outs;
                const vals: @Vector(16, u16) = @as(@Vector(16, u16), outvec) << @as(@Vector(16, u4), @splat(@intCast(sub * 8)));
                const shifts: @Vector(16, u4) = .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
                const bits = (@as(@Vector(16, u16), @splat(@intCast(emit))) >> shifts) & @as(@Vector(16, u16), @splat(1));
                const masks: @Vector(16, u16) = (bits * @as(@Vector(16, u16), @splat(255))) << @as(@Vector(16, u4), @splat(@intCast(sub * 8)));
                const old: V32 = records[base..][0..32].*;
                const mask: V32 = @bitCast(masks);
                const value: V32 = @bitCast(vals);
                records[base..][0..32].* = (old & ~mask) | (value & mask);
            } else {
                var em = emit;
                while (em != 0) {
                    const j: usize = @ctz(em);
                    em &= em - 1;
                    records[base + j * PER + sub] = outs[j];
                }
            }
            out_mask &= ~emit;
            done |= emit;
        }
        var moved = emit != 0;
        if (done == full) {
            pos += 1;
            done = 0;
            moved = true;
        }
        idle = if (take_n > 0 or moved) 0 else idle + 1;
        if (idle > 3) return false;
    }
    return true;
}
export fn larp_zig_bcpack_avx2(models: *const [128]Model, widths: [*]const u8, n: usize, per: usize, blocks: usize, src: [*]const u8, src_len: usize, out: [*]u8, out_len: usize) callconv(.C) u8 {
    const ok = switch (n) {
        12 => if (per == 1) run(12, 1, models, widths[0..12], blocks, src[0..src_len], out[0..out_len]) else if (per == 2) run(12, 2, models, widths[0..12], blocks, src[0..src_len], out[0..out_len]) else false,
        16 => if (per == 2) run(16, 2, models, widths[0..16], blocks, src[0..src_len], out[0..out_len]) else false,
        else => false,
    };
    return @intFromBool(ok);
}

/// Fill the compact per-model tables. The caller invokes this only after
/// detecting AVX2, because this translation unit targets Haswell.
export fn larp_zig_bcpack_avx2_models(freq: *const [128][9]u32, starts: *const [128][10]u32, out: *[128]Model) callconv(.C) void {
    for (0..128) |m| {
        const mt = &out[m];
        mt.* = std.mem.zeroes(Model);
        for (0..m / 16 + 2) |b| {
            if (b == 0) {
                mt.buckets[b].start = 1;
                mt.buckets[b].freq = @truncate(freq[m][0] - 1);
            } else {
                mt.buckets[b].start = @truncate(starts[m][b]);
                mt.buckets[b].freq = @truncate(freq[m][b]);
                mt.buckets[b].base = @as(u16, 1) << @intCast(b - 1);
                mt.buckets[b].recip = ((@as(u64, 1) << 32) + freq[m][b] - 1) / freq[m][b];
            }
        }
        mt.start = starts[m];
        for (0..256) |window| {
            const first: u32 = @as(u32, @intCast(window)) << 8;
            var idx: usize = 0;
            for (starts[m][1..]) |start| if (start <= first) {
                idx += 1;
            };
            mt.win[window] = @as(u8, @intCast(idx)) | if (starts[m][idx + 1] <= first + 255) @as(u8, 0x80) else 0;
        }
    }
}

test "model ABI" {
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(Bucket));
    try std.testing.expectEqual(@as(usize, 256), @offsetOf(Model, "buckets"));
    try std.testing.expectEqual(@as(usize, 400), @offsetOf(Model, "start"));
    try std.testing.expectEqual(@as(usize, 448), @sizeOf(Model));
    try std.testing.expectEqual(@as(usize, 16), @alignOf(Model));
}
