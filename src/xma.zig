//! XMA2 inverse MDCT FFT core, adapted from larp-formats/src/xma.rs.
//! Rotation tables are supplied by the caller so the existing cached tables
//! and floating point results are shared between implementations.
const std = @import("std");

const Tables = extern struct {
    pre_re: [*]const f64,
    pre_im: [*]const f64,
    post_re: [*]const f64,
    post_im: [*]const f64,
    reversed: [*]const u16,
    twiddle_re: [*]const f64,
    twiddle_im: [*]const f64,
};

/// Accept only XMA's three supported subframe sizes. Buffers and tables are
/// non-overlapping and supplied by Rust, with n/2 entries in the rotation
/// arrays and n/2-1 entries in the twiddle arrays.
export fn larp_zig_xma_imdct(input: [*]const f32, out: [*]f32, n: usize, scale: f32, t: *const Tables) callconv(.C) bool {
    @setFloatMode(.strict);
    if (n != 128 and n != 256 and n != 512) return false;
    const m = n / 2;
    var re: [256]f64 = undefined;
    var im: [256]f64 = undefined;
    for (0..m) |k| {
        const a: f64 = input[2 * k];
        const b: f64 = input[n - 1 - 2 * k];
        const c = t.pre_re[k];
        const s = t.pre_im[k];
        const to: usize = t.reversed[k];
        if (to >= m) return false;
        re[to] = a * c - b * s;
        im[to] = a * s + b * c;
    }
    var len: usize = 2;
    while (len <= m) : (len *= 2) {
        const half = len / 2;
        var start: usize = 0;
        while (start < m) : (start += len) {
            for (0..half) |j| {
                const ai = start + j;
                const bi = ai + half;
                const cr = t.twiddle_re[half - 1 + j];
                const ci = t.twiddle_im[half - 1 + j];
                const tr = re[bi] * cr - im[bi] * ci;
                const ti = re[bi] * ci + im[bi] * cr;
                const ar = re[ai];
                const av = im[ai];
                re[bi] = ar - tr;
                im[bi] = av - ti;
                re[ai] = ar + tr;
                im[ai] = av + ti;
            }
        }
    }
    for (0..m) |k| {
        const c = t.post_re[k];
        const s = t.post_im[k];
        const wr = re[k] * c - im[k] * s;
        const wi = re[k] * s + im[k] * c;
        out[n - 1 - 2 * k] = @as(f32, @floatCast(wr)) * scale;
        out[2 * k] = -@as(f32, @floatCast(wi)) * scale;
    }
    return true;
}

test "unsupported sizes do not write" {
    var input = [_]f32{0} ** 2;
    var output = [_]f32{42} ** 2;
    const f = [_]f64{0};
    const r = [_]u16{0};
    const t = Tables{ .pre_re = &f, .pre_im = &f, .post_re = &f, .post_im = &f, .reversed = &r, .twiddle_re = &f, .twiddle_im = &f };
    try std.testing.expect(!larp_zig_xma_imdct(&input, &output, 2, 1, &t));
    try std.testing.expectEqualSlices(f32, &.{ 42, 42 }, &output);
}
