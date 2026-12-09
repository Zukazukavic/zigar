//! Allocation metadata for one mapped UPLOAD buffer. Rust retains the ring
//! and its D3D12 buffer through every recording lease and GPU submission.
const std = @import("std");
const unit: u64 = 64 * 1024;
const max_leases: usize = 4096;
const Slot = struct { generation: u32 = 1, start: usize = 0, count: usize = 0, live: bool = false, retired: bool = false };
const Ring = struct {
    mutex: std.Thread.Mutex = .{},
    used: []bool,
    slots: [max_leases]Slot = [_]Slot{.{}} ** max_leases,
    head: usize = 0,

    fn reserve(self: *Ring, bytes: u64, offset: *u64) u64 {
        if (bytes == 0 or bytes > @as(u64, @intCast(self.used.len)) * unit) return 0;
        const count: usize = @intCast(bytes / unit + @intFromBool(bytes % unit != 0));
        self.mutex.lock();
        defer self.mutex.unlock();
        var free_slot: ?usize = null;
        for (&self.slots, 0..) |*s, i| {
            if (!s.live and !s.retired) { free_slot = i; break; }
        }
        const index = free_slot orelse return 0;
        var attempt: usize = 0;
        while (attempt < self.used.len) : (attempt += 1) {
            const start = (self.head + attempt) % self.used.len;
            if (start + count > self.used.len) continue;
            var free = true;
            for (self.used[start .. start + count]) |taken| {
                if (taken) { free = false; break; }
            }
            if (!free) continue;
            @memset(self.used[start .. start + count], true);
            const s = &self.slots[index];
            s.start = start;
            s.count = count;
            s.live = true;
            self.head = (start + count) % self.used.len;
            offset.* = @as(u64, @intCast(start)) * unit;
            return (@as(u64, s.generation) << 32) | @as(u64, @intCast(index));
        }
        return 0;
    }
    fn release(self: *Ring, id: u64) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        const index: u32 = @truncate(id);
        const generation: u32 = @truncate(id >> 32);
        if (index >= max_leases or generation == 0) return false;
        const s = &self.slots[index];
        if (!s.live or s.generation != generation) return false;
        @memset(self.used[s.start .. s.start + s.count], false);
        s.live = false;
        if (s.generation == std.math.maxInt(u32)) s.retired = true else s.generation += 1;
        return true;
    }
};
export fn larp_upload_ring_create(bytes: u64) callconv(.C) ?*Ring {
    if (bytes == 0 or bytes % unit != 0) return null;
    const count = std.math.cast(usize, bytes / unit) orelse return null;
    const a = std.heap.c_allocator;
    const r = a.create(Ring) catch return null;
    const used = a.alloc(bool, count) catch { a.destroy(r); return null; };
    @memset(used, false);
    r.* = .{ .used = used };
    return r;
}
// Caller guarantees every lease is gone and no call is concurrent.
export fn larp_upload_ring_destroy(r: *Ring) callconv(.C) void {
    std.heap.c_allocator.free(r.used);
    std.heap.c_allocator.destroy(r);
}
export fn larp_upload_ring_reserve(r: *Ring, bytes: u64, offset: *u64) callconv(.C) u64 { return r.reserve(bytes, offset); }
export fn larp_upload_ring_release(r: *Ring, id: u64) callconv(.C) u8 { return @intFromBool(r.release(id)); }
