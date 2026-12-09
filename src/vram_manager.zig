//! Allocation-free VRAM policy and candidate selection. This module does not
//! own D3D12 objects or perform Evict, MakeResident, copies, or aliasing:
//! callers must validate ownership and synchronize those operations on the GPU.
const std = @import("std");

const mib: u64 = 1024 * 1024;
const gib: u64 = 1024 * mib;
const margin: u64 = 600 * mib;

/// Local capacity is the adapter's dedicated memory, not DXGI's process budget.
/// A zero budget is invalid; missing capacity selects the conservative profile.
pub const Budget = extern struct {
    capacity: u64,
    budget: u64,
    used: u64,
};
pub const Limits = extern struct {
    target: u64,
    pressure_enter: u64,
    pressure_exit: u64,
    high_capacity: u8,
    valid: u8,
};

fn percent(n: u64, p: u64) u64 {
    // Quotient/remainder form does not overflow even for maxInt(u64).
    return (n / 100) * p + (n % 100) * p / 100;
}

pub fn limits(b: Budget) Limits {
    if (b.budget == 0) return .{ .target = 0, .pressure_enter = 0, .pressure_exit = 0, .high_capacity = 0, .valid = 0 };
    // Missing capacity is conservative, not proof of a large GPU.
    const high = b.capacity >= 16 * gib;
    const ceiling = b.budget -| margin;
    const target = @min(ceiling, percent(b.budget, if (high) 90 else 82));
    return .{
        .target = target,
        .pressure_enter = target,
        .pressure_exit = @min(target, percent(b.budget, if (high) 85 else 78)),
        .high_capacity = @intFromBool(high),
        .valid = 1,
    };
}

/// Hysteresis is explicitly owned by the caller per adapter. Invalid DXGI
/// data preserves the last state rather than assuming the GPU is empty.
pub fn pressure(l: Limits, used: u64, previous: bool) bool {
    if (l.valid == 0) return previous;
    return if (previous) used > l.pressure_exit else used > l.pressure_enter;
}

/// Streaming-quality state is owned per adapter. Bias is expressed in mip
/// levels; scale applies to squared distance thresholds, not to the D3D12
/// sampler descriptor. The caller must serialize updates of this state.
pub const StreamingState = extern struct {
    bias: f32 = 0,
    pressured: u8 = 0,
};

// Smooth, monotonic cubic Hermite approximation of exp2(2*bias) on the
// bounded [0, 1.5] range. Endpoints and slopes match exp2 at integer points;
// avoids a platform libm dependency in the static FFI library.
fn distanceScale(bias: f32) f32 {
    const x = std.math.clamp(bias, 0, 1.5) * 2;
    const whole: u32 = @intFromFloat(x);
    const fraction = x - @as(f32, @floatFromInt(whole));
    const ln2: f32 = 0.69314718056;
    const ratio = 1 + fraction * (ln2 + fraction * ((3 - 4 * ln2) + fraction * (3 * ln2 - 2)));
    return @as(f32, @floatFromInt(@as(u32, 1) << @intCast(whole))) * ratio;
}

pub fn updateStreaming(b: Budget, state: *StreamingState, elapsed_ns: u64) f32 {
    const l = limits(b);
    if (!std.math.isFinite(state.bias) or state.bias < 0 or state.bias > 1.5) state.* = .{};
    if (l.valid == 0) return distanceScale(state.bias);
    // The high-capacity profile never applies automatic quality loss.
    if (l.high_capacity != 0) {
        state.* = .{};
        return 1;
    }
    const active = pressure(l, b.used, state.pressured != 0);
    state.pressured = @intFromBool(active);
    var desired: f32 = 0;
    if (active) {
        const ceiling = b.budget -| margin;
        const span = ceiling -| l.pressure_enter;
        const over = @min(b.used -| l.pressure_enter, span);
        const fraction: f32 = if (span == 0) 1 else @as(f32, @floatFromInt(over)) / @as(f32, @floatFromInt(span));
        desired = 0.5 + fraction;
    }
    // Slew in elapsed time, capped per sample after a stall. No CPU-frame
    // rate assumption; long pauses cannot jump the quality instantly.
    const elapsed = @min(elapsed_ns, 250 * std.time.ns_per_ms);
    const step = @as(f32, @floatFromInt(elapsed)) * (0.25 / @as(f32, std.time.ns_per_s));
    if (state.bias < desired) {
        state.bias = @min(desired, state.bias + step);
    } else {
        state.bias = @max(desired, state.bias - step);
    }
    return distanceScale(state.bias);
}

/// Free heap reserve retained from the existing cache allocator.
pub fn existingReserve(budget: u64) u64 {
    return std.math.clamp(budget / 16, 256 * mib, gib);
}

/// Bytes the existing texture-cache trim must release to reach its reserve
/// target, after accounting for free heap space and releases still pending.
/// This plans cache drops only; it never approves D3D12 Evict.
pub fn cacheTrimShortfall(used: u64, reserve: u64, target: u64, heaps: u64, taken: u64, going: u64) u64 {
    // Widen before addition so even adversarial accounting cannot wrap or
    // understate demand when used + reserve exceeds u64.
    const demand = (@as(u128, used) + reserve) -| target;
    const available = @as(u128, heaps -| taken) + going;
    return @intCast(@min(demand -| available, std.math.maxInt(u64)));
}

/// Existing heap-growth gate: allocations may only consume the measured
/// target's remaining headroom. Subtraction avoids integer overflow.
pub fn canGrow(target: u64, used: u64, grown: u64, bytes: u64) bool {
    if (used > target) return false;
    const headroom = target - used;
    return grown <= headroom and bytes <= headroom - grown;
}

/// Compatibility policy for device-local shadow copies: preserve one fifth
/// of the process budget for other allocations. Reservations are serialized
/// with the caller's budget snapshot; this function performs no allocation.
pub fn canPlace(budget: u64, used: u64, reserved: u64, bytes: u64) bool {
    return canGrow((budget / 10) * 8, used, reserved, bytes);
}

/// A caller-owned SoA view; no allocation or locks are performed here.
/// A candidate must be independently pageable and not aliased, pinned,
/// pending a copy, or referenced by a recording command list. The three
/// fence values represent the last use on their respective queues.
/// Flags are conservative: unknown capabilities must not set pageable.
pub const CandidateView = extern struct {
    last_touch: [*]const u64,
    bytes: [*]const u64,
    graphics_fence: [*]const u64,
    compute_fence: [*]const u64,
    copy_fence: [*]const u64,
    flags: [*]const u8,
    len: usize,
};
pub const Completed = extern struct { graphics: u64, compute: u64, copy: u64 };
pub const pageable: u8 = 1;
pub const pinned: u8 = 2;
pub const recording: u8 = 4;
pub const alias: u8 = 8;
pub const copy_pending: u8 = 16;

/// Returns an index, not a COM pointer. Caller must revalidate atomically
/// with resource/command-list ownership before actually taking any action.
/// The view must remain immutable for the duration of this function.
pub fn oldest(view: CandidateView, completed: Completed) ?usize {
    // ID3D12Fence::GetCompletedValue returns UINT64_MAX for device removal.
    // Treating it as an advanced fence would falsely approve every resource.
    if (completed.graphics == std.math.maxInt(u64) or completed.compute == std.math.maxInt(u64) or completed.copy == std.math.maxInt(u64)) return null;
    var best: ?usize = null;
    for (0..view.len) |i| {
        const flags = view.flags[i];
        // Unknown future flags are not evidence that a resource is safe.
        if (flags != pageable or view.bytes[i] == 0) continue;
        if (view.graphics_fence[i] > completed.graphics or view.compute_fence[i] > completed.compute or view.copy_fence[i] > completed.copy) continue;
        if (best == null or view.last_touch[i] < view.last_touch[best.?]) best = i;
    }
    return best;
}

export fn larp_vram_streaming_update(b: *const Budget, state: *StreamingState, elapsed_ns: u64) callconv(.C) f32 {
    return updateStreaming(b.*, state, elapsed_ns);
}
export fn larp_vram_existing_reserve(budget: u64) callconv(.C) u64 {
    return existingReserve(budget);
}
export fn larp_vram_cache_trim_shortfall(used: u64, reserve: u64, target: u64, heaps: u64, taken: u64, going: u64) callconv(.C) u64 {
    return cacheTrimShortfall(used, reserve, target, heaps, taken, going);
}
export fn larp_vram_can_place(budget: u64, used: u64, reserved: u64, bytes: u64) callconv(.C) u8 {
    return @intFromBool(canPlace(budget, used, reserved, bytes));
}
export fn larp_vram_can_grow(target: u64, used: u64, grown: u64, bytes: u64) callconv(.C) u8 {
    return @intFromBool(canGrow(target, used, grown, bytes));
}
export fn larp_vram_limits(b: *const Budget, out: *Limits) callconv(.C) void {
    out.* = limits(b.*);
}
export fn larp_vram_pressure(l: *const Limits, used: u64, previous: u8) callconv(.C) u8 {
    return @intFromBool(pressure(l.*, used, previous != 0));
}
/// SIZE_MAX means no candidate; indices are valid only for the supplied view.
export fn larp_vram_oldest(view: *const CandidateView, done: *const Completed) callconv(.C) usize {
    return oldest(view.*, done.*) orelse std.math.maxInt(usize);
}

test "cache trim shortfall accounts for free and pending without overflow" {
    try std.testing.expectEqual(@as(u64, 0), cacheTrimShortfall(700, 100, 800, 0, 0, 0));
    try std.testing.expectEqual(@as(u64, 150), cacheTrimShortfall(900, 100, 800, 100, 80, 30));
    try std.testing.expectEqual(@as(u64, 0), cacheTrimShortfall(900, 100, 800, 400, 0, 0));
    try std.testing.expectEqual(@as(u64, 200), cacheTrimShortfall(900, 100, 800, 10, 20, 0));
    const max = std.math.maxInt(u64);
    try std.testing.expectEqual(@as(u64, max), cacheTrimShortfall(max, max, 0, 0, 0, 0));
    try std.testing.expectEqual(@as(u64, max - 1), cacheTrimShortfall(max, max, max, 0, 0, 1));
}

test "8 GiB and 16 GiB policy follows live budget and margin" {
    const small = limits(.{ .capacity = 8 * gib, .budget = 8 * gib, .used = 0 });
    const large = limits(.{ .capacity = 16 * gib, .budget = 16 * gib, .used = 0 });
    try std.testing.expectEqual(@as(u8, 0), small.high_capacity);
    try std.testing.expectEqual(@as(u8, 1), large.high_capacity);
    try std.testing.expectEqual(percent(8 * gib, 82), small.target);
    try std.testing.expectEqual(percent(16 * gib, 90), large.target);
    const constrained = limits(.{ .capacity = 16 * gib, .budget = 4 * gib, .used = 0 });
    try std.testing.expectEqual(4 * gib - margin, constrained.target);
    try std.testing.expect(limits(.{ .capacity = 8 * gib, .budget = 0, .used = 0 }).valid == 0);
    try std.testing.expectEqual(@as(u64, 0), limits(.{ .capacity = 0, .budget = 100 * mib, .used = 0 }).target);
    try std.testing.expectEqual(percent(std.math.maxInt(u64), 90), limits(.{ .capacity = 16 * gib, .budget = std.math.maxInt(u64), .used = 0 }).target);
}

test "pressure uses hysteresis and preserves state on unknown budget" {
    const l = limits(.{ .capacity = 8 * gib, .budget = 8 * gib, .used = 0 });
    try std.testing.expect(!pressure(l, l.pressure_enter, false));
    try std.testing.expect(pressure(l, l.pressure_enter + 1, false));
    try std.testing.expect(pressure(l, l.pressure_exit + 1, true));
    try std.testing.expect(!pressure(l, l.pressure_exit, true));
    const unknown = limits(.{ .capacity = 0, .budget = 0, .used = 0 });
    try std.testing.expect(pressure(unknown, 0, true));
    try std.testing.expect(!pressure(unknown, 0, false));
}

test "LRU excludes pinned, aliasing, recorded, copy and unfinished resources" {
    const touches = [_]u64{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 };
    const sizes = [_]u64{1} ** 10;
    const flags = [_]u8{ pageable | pinned, pageable | recording, pageable | alias, pageable | copy_pending, 0, pageable, pageable, pageable, pageable, pageable };
    const graphics = [_]u64{ 0, 0, 0, 0, 0, 2, 0, 0, 0, 0 };
    const compute = [_]u64{ 0, 0, 0, 0, 0, 0, 2, 0, 0, 0 };
    const copy = [_]u64{ 0, 0, 0, 0, 0, 0, 0, 2, 0, 0 };
    const view = CandidateView{ .last_touch = &touches, .bytes = &sizes, .flags = &flags, .graphics_fence = &graphics, .compute_fence = &compute, .copy_fence = &copy, .len = touches.len };
    try std.testing.expectEqual(@as(?usize, 8), oldest(view, .{ .graphics = 1, .compute = 1, .copy = 1 }));
    try std.testing.expectEqual(@as(?usize, 5), oldest(view, .{ .graphics = 2, .compute = 2, .copy = 2 }));
    try std.testing.expectEqual(@as(?usize, null), oldest(view, .{ .graphics = std.math.maxInt(u64), .compute = 2, .copy = 2 }));
    try std.testing.expectEqual(@as(?usize, null), oldest(view, .{ .graphics = 2, .compute = std.math.maxInt(u64), .copy = 2 }));
    try std.testing.expectEqual(@as(?usize, null), oldest(view, .{ .graphics = 2, .compute = 2, .copy = std.math.maxInt(u64) }));
    var none = view;
    none.len = 5;
    try std.testing.expectEqual(@as(?usize, null), oldest(none, .{ .graphics = 10, .compute = 10, .copy = 10 }));
}

test "growth admission is bounded and overflow safe" {
    try std.testing.expect(canGrow(100, 80, 10, 10));
    try std.testing.expect(!canGrow(100, 80, 10, 11));
    try std.testing.expect(!canGrow(100, 101, 0, 0));
    try std.testing.expect(!canGrow(std.math.maxInt(u64), std.math.maxInt(u64) - 2, 1, std.math.maxInt(u64)));
}

test "free heap reserve stays bounded" {
    try std.testing.expectEqual(@as(u64, 256 * mib), existingReserve(2 * gib));
    try std.testing.expectEqual(@as(u64, gib), existingReserve(32 * gib));
}

test "shadow copy admission respects pending reservations and overflow" {
    try std.testing.expect(canPlace(100, 60, 10, 10));
    try std.testing.expect(!canPlace(100, 60, 10, 11));
    try std.testing.expect(!canPlace(100, 81, 0, 0));
    try std.testing.expect(!canPlace(std.math.maxInt(u64), 2, std.math.maxInt(u64), 3));
}

test "streaming pressure ramps in time, uses hysteresis and releases for 16 GiB" {
    var state: StreamingState = .{};
    const b = Budget{ .capacity = 8 * gib, .budget = 8 * gib, .used = 7 * gib };
    const threshold = limits(b);
    const first = updateStreaming(b, &state, 250 * std.time.ns_per_ms);
    try std.testing.expect(first > 1 and state.bias > 0 and state.bias < 0.5);
    for (0..100) |_| _ = updateStreaming(b, &state, 250 * std.time.ns_per_ms);
    try std.testing.expect(state.bias >= 0.5 and state.bias <= 1.5);
    var lower = b;
    lower.used = threshold.pressure_exit + 1;
    _ = updateStreaming(lower, &state, 250 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(u8, 1), state.pressured);
    lower.used = threshold.pressure_exit;
    const before = state.bias;
    _ = updateStreaming(lower, &state, 250 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(u8, 0), state.pressured);
    try std.testing.expect(state.bias < before and state.bias > 0);
    const unknown = Budget{ .capacity = 0, .budget = 0, .used = 0 };
    const retained = state.bias;
    _ = updateStreaming(unknown, &state, std.time.ns_per_s);
    try std.testing.expectEqual(retained, state.bias);
    const big = Budget{ .capacity = 16 * gib, .budget = 16 * gib, .used = 15 * gib };
    try std.testing.expectEqual(@as(f32, 1), updateStreaming(big, &state, std.time.ns_per_s));
    try std.testing.expectEqual(@as(f32, 0), state.bias);
}

test "distance scale stays monotonic and within mip shift endpoints" {
    try std.testing.expectEqual(@as(f32, 1), distanceScale(0));
    try std.testing.expectEqual(@as(f32, 2), distanceScale(0.5));
    try std.testing.expectEqual(@as(f32, 4), distanceScale(1));
    try std.testing.expectEqual(@as(f32, 8), distanceScale(1.5));
    var previous: f32 = 0;
    for (0..1501) |i| {
        const value = distanceScale(@as(f32, @floatFromInt(i)) / 1000);
        try std.testing.expect(value >= previous);
        previous = value;
    }
}
