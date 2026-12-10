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

// Eight independent payload lanes. Table entries have per-lane bases, so
// the loads are scalar gathers; bucket comparisons, rANS arithmetic and
// renormalization use vectors. Inactive lanes use a harmless initialized model.
inline fn payload8(xs: *[16]u32, lefts: *[16]u32, latches: *[16]u8, outs: *[16]u8, models: *[16]*const Model, first: usize, active: u32, latch_mask: u32) struct { u32, u32 } {
    const U = @Vector(8, u32);
    const B = @Vector(8, bool);
    var flags: [8]bool = undefined;
    var has_latch: [8]bool = undefined;
    var bytes: [8]u32 = undefined;
    inline for (0..8) |k| {
        const bit = @as(u32, 1) << @intCast(first + k);
        flags[k] = active & bit != 0;
        has_latch[k] = latch_mask & bit != 0;
        bytes[k] = latches[first + k];
    }
    const enabled: B = flags;
    const x0: U = xs[first..][0..8].*;
    const refill = @select(bool, enabled, @select(bool, @as(B, has_latch), x0 < @as(U, @splat(low)), @as(B, @splat(false))), @as(B, @splat(false)));
    const x = @select(u32, refill, (x0 << @as(@Vector(8, u5), @splat(8))) | @as(U, bytes), x0);
    const decode = @select(bool, enabled, x > @as(U, @splat(low)), @as(B, @splat(false)));
    const old_left: U = lefts[first..][0..8].*;
    lefts[first..][0..8].* = old_left -% @select(u32, refill, @as(U, @splat(1)), @as(U, @splat(0)));
    const slot = x & @as(U, @splat(0xffff));
    var bucket: [8]u32 = undefined;
    var scanning: [8]bool = undefined;
    inline for (0..8) |k| {
        const entry = if (decode[k]) models[first + k].win[slot[k] >> 8] else 0;
        bucket[k] = entry & 0x7f;
        scanning[k] = decode[k] and entry & 0x80 != 0;
    }
    var b: U = bucket;
    var search: B = scanning;
    // Most 256-slot windows do not cross a bucket boundary, in which case
    // no second table lookup is necessary. Unused starts are sentinels.
    for (0..8) |_| {
        if (!@reduce(.Or, search)) break;
        var next: [8]u32 = undefined;
        inline for (0..8) |k| next[k] = if (search[k]) models[first + k].start[b[k] + 1] else 65536;
        search = @select(bool, search, @as(U, next) <= slot, @as(B, @splat(false)));
        b += @select(u32, search, @as(U, @splat(1)), @as(U, @splat(0)));
    }
    var starts: [8]u32 = undefined;
    var freqs: [8]u32 = undefined;
    var bases: [8]u32 = undefined;
    var recips: [8]u64 = undefined;
    inline for (0..8) |k| {
        const bk = models[first + k].buckets[b[k]];
        starts[k] = bk.start;
        freqs[k] = bk.freq;
        bases[k] = bk.base;
        recips[k] = bk.recip;
    }
    const offset = slot -% @as(U, starts);
    const wide_offset: @Vector(8, u64) = offset;
    const q: U = @truncate((wide_offset *% @as(@Vector(8, u64), recips)) >> @as(@Vector(8, u6), @splat(32)));
    const result = ((x >> @as(@Vector(8, u5), @splat(16))) -% q) *% @as(U, freqs) +% offset;
    xs[first..][0..8].* = @select(u32, decode, result, @select(u32, enabled, x, x0));
    const syms: U = @as(U, bases) +% q;
    var refilled: u32 = 0;
    var decoded: u32 = 0;
    inline for (0..8) |k| {
        const bit = @as(u32, 1) << @intCast(first + k);
        if (refill[k]) refilled |= bit;
        if (decode[k]) {
            outs[first + k] = @truncate(syms[k]);
            decoded |= bit;
        }
    }
    return .{ refilled, decoded };
}

// Equal power-of-two symbol frequencies permit direct slot arithmetic.
// Bucket zero excludes slot zero, so it needs its own wrapping expression.
inline fn uniform8(xs: *[16]u32, lefts: *[16]u32, latches: *[16]u8, outs: *[16]u8, shifts: *const [16]u32, first: usize, active: u32, latch_mask: u32) struct { u32, u32 } {
    const U = @Vector(8, u32);
    const B = @Vector(8, bool);
    var a: [8]bool = undefined;
    var l: [8]bool = undefined;
    var bytes: [8]u32 = undefined;
    inline for (0..8) |k| {
        const bit = @as(u32, 1) << @intCast(first + k);
        a[k] = active & bit != 0;
        l[k] = latch_mask & bit != 0;
        bytes[k] = latches[first + k];
    }
    const enabled: B = a;
    const x0: U = xs[first..][0..8].*;
    const refill = @select(bool, enabled, @select(bool, @as(B, l), x0 < @as(U, @splat(low)), @as(B, @splat(false))), @as(B, @splat(false)));
    const x = @select(u32, refill, (x0 << @as(@Vector(8, u5), @splat(8))) | @as(U, bytes), x0);
    const decode = @select(bool, enabled, x > @as(U, @splat(low)), @as(B, @splat(false)));
    const left: U = lefts[first..][0..8].*;
    lefts[first..][0..8].* = left -% @select(u32, refill, @as(U, @splat(1)), @as(U, @splat(0)));
    const slot = x & @as(U, @splat(0xffff));
    const sh: @Vector(8, u5) = @intCast(@as(U, shifts[first..][0..8].*));
    const freq = @as(U, @splat(1)) << sh;
    const sym = slot >> sh;
    const hi = x >> @as(@Vector(8, u5), @splat(16));
    const result = @select(u32, sym == @as(U, @splat(0)), hi *% (freq -% @as(U, @splat(1))) +% slot -% @as(U, @splat(1)), hi *% freq +% (slot & (freq -% @as(U, @splat(1)))));
    xs[first..][0..8].* = @select(u32, decode, result, @select(u32, enabled, x, x0));
    var refilled: u32 = 0;
    var decoded: u32 = 0;
    inline for (0..8) |k| {
        const bit = @as(u32, 1) << @intCast(first + k);
        if (refill[k]) refilled |= bit;
        if (decode[k]) {
            outs[first + k] = @truncate(sym[k]);
            decoded |= bit;
        }
    }
    return .{ refilled, decoded };
}

const Sink = *const fn (*anyopaque, [*]const u8, usize) callconv(.C) u8;

fn run(comptime SIMD: bool, comptime FUSED: bool, comptime N: usize, comptime PER: usize, models: *const [128]Model, widths: *const [N]u8, blocks: usize, src: []const u8, records: []u8, sink: ?Sink, context: ?*anyopaque) bool {
    const stride = N * PER;
    const total_pos = std.math.mul(usize, blocks, PER) catch return false;
    const need = std.math.mul(usize, blocks, stride) catch return false;
    if (records.len != (if (FUSED) stride else need)) return false;
    if (FUSED and (sink == null or context == null)) return false;
    const full: u32 = (1 << N) - 1;
    var xs = [_]u32{0} ** 16;
    var lefts = [_]u32{0} ** 16;
    var latches = [_]u8{0} ** 16;
    var outs = [_]u8{0} ** 16;
    var phases = [_]u8{0} ** 16;
    var flags = [_]u8{0} ** 16;
    var model: [16]*const Model = @splat(&models[0]);
    var uniform_shifts = [_]u32{0} ** 16;
    var uniform_mask: u32 = 0;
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
                var refilled: u32 = 0;
                var decoded: u32 = 0;
                if (SIMD) {
                    if (uniform_mask == full) {
                        const r0, const d0 = uniform8(&xs, &lefts, &latches, &outs, &uniform_shifts, 0, active_mask, latch_mask);
                        const r1, const d1 = uniform8(&xs, &lefts, &latches, &outs, &uniform_shifts, 8, active_mask, latch_mask);
                        refilled = r0 | r1;
                        decoded = d0 | d1;
                    } else {
                        const r0, const d0 = payload8(&xs, &lefts, &latches, &outs, &model, 0, active_mask, latch_mask);
                        const r1, const d1 = payload8(&xs, &lefts, &latches, &outs, &model, 8, active_mask, latch_mask);
                        refilled = r0 | r1;
                        decoded = d0 | d1;
                    }
                } else {
                    var active = active_mask;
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
                                const uniform = model[j].buckets[0].pad;
                                if (uniform != 0) {
                                    uniform_shifts[j] = uniform - 1;
                                    uniform_mask |= bit;
                                } else uniform_mask &= ~bit;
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
            const base = if (FUSED) 0 else (pos / PER) * stride;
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
            if (FUSED and pos % PER == 0 and sink.?(context.?, records.ptr, stride) == 0) return false;
            done = 0;
            moved = true;
        }
        idle = if (take_n > 0 or moved) 0 else idle + 1;
        if (idle > 3) return false;
    }
    return true;
}
fn dispatch(comptime SIMD: bool, models: *const [128]Model, widths: [*]const u8, n: usize, per: usize, blocks: usize, src: [*]const u8, src_len: usize, out: [*]u8, out_len: usize) u8 {
    const ok = switch (n) {
        12 => if (per == 1) run(SIMD, false, 12, 1, models, widths[0..12], blocks, src[0..src_len], out[0..out_len], null, null) else if (per == 2) run(SIMD, false, 12, 2, models, widths[0..12], blocks, src[0..src_len], out[0..out_len], null, null) else false,
        16 => if (per == 2) run(SIMD, false, 16, 2, models, widths[0..16], blocks, src[0..src_len], out[0..out_len], null, null) else false,
        else => false,
    };
    return @intFromBool(ok);
}

// Streaming variant for plain BC formats: one completed record at a time.
// The sink owns block history and must not retain the scratch record pointer.
export fn larp_zig_bcpack_avx2_stream(models: *const [128]Model, widths: *const [12]u8, per: usize, blocks: usize, src: [*]const u8, src_len: usize, simd: bool, sink: Sink, context: *anyopaque) callconv(.C) u8 {
    var record = [_]u8{0} ** 24;
    const ok = switch (per) {
        1 => if (simd) run(true, true, 12, 1, models, widths, blocks, src[0..src_len], record[0..12], sink, context) else run(false, true, 12, 1, models, widths, blocks, src[0..src_len], record[0..12], sink, context),
        2 => if (simd) run(true, true, 12, 2, models, widths, blocks, src[0..src_len], &record, sink, context) else run(false, true, 12, 2, models, widths, blocks, src[0..src_len], &record, sink, context),
        else => false,
    };
    return @intFromBool(ok);
}

fn discardRecord(_: *anyopaque, _: [*]const u8, _: usize) callconv(.C) u8 {
    return 1;
}

// Validation pass for transactional write-through: consumes the whole rANS
// stream before allowing reconstruction to write the caller's destination.
export fn larp_zig_bcpack_avx2_validate(models: *const [128]Model, widths: *const [12]u8, per: usize, blocks: usize, src: [*]const u8, src_len: usize, simd: bool) callconv(.C) u8 {
    var unused: u8 = 0;
    return larp_zig_bcpack_avx2_stream(models, widths, per, blocks, src, src_len, simd, discardRecord, &unused);
}

// The original path remains the default. The SIMD variant is opt-in until
// real workloads demonstrate parity and no unacceptable regression.
export fn larp_zig_bcpack_avx2(models: *const [128]Model, widths: [*]const u8, n: usize, per: usize, blocks: usize, src: [*]const u8, src_len: usize, out: [*]u8, out_len: usize) callconv(.C) u8 {
    return dispatch(false, models, widths, n, per, blocks, src, src_len, out, out_len);
}
export fn larp_zig_bcpack_avx2_simd(models: *const [128]Model, widths: [*]const u8, n: usize, per: usize, blocks: usize, src: [*]const u8, src_len: usize, out: [*]u8, out_len: usize) callconv(.C) u8 {
    return dispatch(true, models, widths, n, per, blocks, src, src_len, out, out_len);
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
        // pad is unused by the scalar path and records the uniform model's
        // log2(freq)+1 only if every used bucket has the same power-of-two
        // frequency. The tables are validated by the Rust caller.
        const f = freq[m][0];
        if (std.math.isPowerOfTwo(f)) {
            var uniform = true;
            for (freq[m][0 .. m / 16 + 2]) |v| uniform = uniform and v == f;
            if (uniform) mt.buckets[0].pad = @as(u16, @intCast(@ctz(f))) + 1;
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

test "eight payload lanes match scalar across models and refill masks" {
    var freq = [_][9]u32{[_]u32{0} ** 9} ** 128;
    var starts = [_][10]u32{[_]u32{65536} ** 10} ** 128;
    for (0..128) |m| {
        const group = m / 16;
        const f: u32 = @as(u32, 65536) >> @intCast(group + 1);
        var at: u32 = 0;
        for (0..group + 2) |b| {
            freq[m][b] = f;
            starts[m][b] = at;
            at += f << @intCast(if (b == 0) 0 else b - 1);
        }
        try std.testing.expectEqual(@as(u32, 65536), at);
    }
    var models: [128]Model = undefined;
    larp_zig_bcpack_avx2_models(&freq, &starts, &models);
    var prng = std.Random.DefaultPrng.init(0x4281);
    const rng = prng.random();
    for (0..20000) |_| {
        var xs: [16]u32 = undefined;
        var lefts: [16]u32 = undefined;
        var latches: [16]u8 = undefined;
        var outs: [16]u8 = undefined;
        var pointers: [16]*const Model = undefined;
        for (0..16) |i| {
            xs[i] = rng.int(u32);
            if (i % 4 == 0) xs[i] &= 0xffffff;
            if (i % 11 == 0) xs[i] = low;
            lefts[i] = rng.intRangeAtMost(u32, 2, 600);
            latches[i] = rng.int(u8);
            outs[i] = rng.int(u8);
            pointers[i] = &models[rng.uintLessThan(usize, 128)];
        }
        var expected_x = xs;
        var expected_left = lefts;
        var expected_out = outs;
        const active = rng.int(u16);
        const latch_mask = rng.int(u16);
        var expected_refill: u32 = 0;
        var expected_decoded: u32 = 0;
        for (0..16) |i| {
            const bit = @as(u32, 1) << @intCast(i);
            if (active & bit == 0) continue;
            var x = expected_x[i];
            if (x < low and latch_mask & bit != 0) {
                expected_left[i] -= 1;
                x = x << 8 | latches[i];
                expected_refill |= bit;
            }
            if (x > low) {
                expected_out[i], expected_x[i] = symbol(pointers[i], x);
                expected_decoded |= bit;
            } else expected_x[i] = x;
        }
        const r0, const d0 = payload8(&xs, &lefts, &latches, &outs, &pointers, 0, active, latch_mask);
        const r1, const d1 = payload8(&xs, &lefts, &latches, &outs, &pointers, 8, active, latch_mask);
        try std.testing.expectEqual(expected_refill, r0 | r1);
        try std.testing.expectEqual(expected_decoded, d0 | d1);
        try std.testing.expectEqualSlices(u32, &expected_x, &xs);
        try std.testing.expectEqualSlices(u32, &expected_left, &lefts);
        try std.testing.expectEqualSlices(u8, &expected_out, &outs);
    }
}

test "uniform vector arithmetic matches scalar for every slot" {
    var freq = [_][9]u32{[_]u32{0} ** 9} ** 128;
    var starts = [_][10]u32{[_]u32{65536} ** 10} ** 128;
    for (0..128) |m| {
        const f: u32 = @as(u32, 65536) >> @intCast(m / 16 + 1);
        var at: u32 = 0;
        for (0..m / 16 + 2) |b| {
            freq[m][b] = f;
            starts[m][b] = at;
            at += f << @intCast(if (b == 0) 0 else b - 1);
        }
    }
    var models: [128]Model = undefined;
    larp_zig_bcpack_avx2_models(&freq, &starts, &models);
    for (0..8) |group| {
        const model = &models[group * 16];
        try std.testing.expect(model.buckets[0].pad != 0);
        var xs = [_]u32{0} ** 16;
        var lefts = [_]u32{8} ** 16;
        var latches = [_]u8{0} ** 16;
        var outs = [_]u8{0} ** 16;
        const shifts = [_]u32{model.buckets[0].pad - 1} ** 16;
        var slot: u32 = 0;
        while (slot < 65536) : (slot += 8) {
            var expected_x: [8]u32 = undefined;
            var expected_s: [8]u8 = undefined;
            for (0..8) |i| {
                xs[i] = 0x0200_0000 | (slot + @as(u32, @intCast(i)));
                expected_s[i], expected_x[i] = symbol(model, xs[i]);
            }
            const r, const d = uniform8(&xs, &lefts, &latches, &outs, &shifts, 0, 0xff, 0);
            try std.testing.expectEqual(@as(u32, 0), r);
            try std.testing.expectEqual(@as(u32, 0xff), d);
            try std.testing.expectEqualSlices(u32, &expected_x, xs[0..8]);
            try std.testing.expectEqualSlices(u8, &expected_s, outs[0..8]);
        }
    }
}
