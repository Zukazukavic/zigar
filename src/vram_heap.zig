//! Serialized, allocation-free residency gate for one independently owned
//! pageable heap. This module does not own the COM object and does not call
//! D3D12. Every recording, copy and submission that can reference the heap
//! must hold a lease until it has either been abandoned or its signalled
//! fence is known. The owner must keep this gate and the heap alive through
//! all operations and exclude untracked resource use.
const std = @import("std");
const vram = @import("vram_manager.zig");

pub const Fences = vram.Completed;
const State = enum(u8) { resident, evicting, evict_call, evicted, resident_call, faulted };

pub const Heap = struct {
    mutex: std.Thread.Mutex = .{},
    state: State = .resident,
    // One heap must be dedicated to eligible allocations. A pinned heap can
    // never transition into evicting, even if all GPU fences are complete.
    evictable: bool,
    allocations: u32 = 0,
    leases: u32 = 0,
    last: Fences = .{ .graphics = 0, .compute = 0, .copy = 0 },
    generation: u64 = 0,

    pub fn init(evictable: bool) Heap {
        return .{ .evictable = evictable };
    }

    // The owner protects individual allocation lifetimes; callers must not
    // destroy/reassign allocations referenced by a lease or in-flight work.
    pub fn addAllocation(self: *Heap, eligible: bool) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (!self.evictable or !eligible or self.state != .resident or self.allocations == std.math.maxInt(u32)) return false;
        self.allocations += 1;
        return true;
    }
    pub fn removeAllocation(self: *Heap, done: Fences) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.state != .resident or self.leases != 0 or self.allocations == 0 or !self.completed(done)) return false;
        self.allocations -= 1;
        return true;
    }

    fn completed(self: *Heap, done: Fences) bool {
        if (done.graphics == std.math.maxInt(u64) or done.compute == std.math.maxInt(u64) or done.copy == std.math.maxInt(u64)) return false;
        return done.graphics >= self.last.graphics and done.compute >= self.last.compute and done.copy >= self.last.copy;
    }

    // A lease must have a stable address and be accessed by one owner. Its
    // paired release occurs exactly once with every relevant submitted fence.
    pub fn acquire(self: *Heap, lease: *Lease) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (lease.heap != null or self.state != .resident or self.allocations == 0 or self.leases == std.math.maxInt(u32)) return false;
        self.leases += 1;
        lease.heap = self;
        return true;
    }
    fn release(self: *Heap, lease: *Lease, submitted: Fences) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (lease.heap != self or self.leases == 0) return false;
        self.last.graphics = @max(self.last.graphics, submitted.graphics);
        self.last.compute = @max(self.last.compute, submitted.compute);
        self.last.copy = @max(self.last.copy, submitted.copy);
        lease.heap = null;
        self.leases -= 1;
        return true;
    }
    // Blocks new leases before testing for pending recordings and GPU work.
    // A caller which abandons the attempt must call cancelEvict.
    pub fn beginEvict(self: *Heap) ?u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (!self.evictable or self.allocations == 0 or self.state != .resident or self.generation == std.math.maxInt(u64)) return null;
        self.generation += 1;
        self.state = .evicting;
        return self.generation;
    }
    pub fn cancelEvict(self: *Heap, generation: u64) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.state != .evicting or self.generation != generation) return false;
        self.state = .resident;
        return true;
    }
    // Claims the only permission to invoke Evict. Called after reading all
    // queue fences; existing lease owners may publish later fence values, so
    // check both their count and the final last-used fences under the lock.
    pub fn claimEvict(self: *Heap, generation: u64, done: Fences) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.state != .evicting or self.generation != generation or self.leases != 0) return false;
        if (!self.completed(done)) return false;
        self.state = .evict_call;
        return true;
    }
    // Execute the device call outside the lock. Failure leaves residency
    // unknown, so quarantine it until the owner handles device recovery.
    // A successful Evict prohibits new use until MakeResident.
    pub fn finishEvict(self: *Heap, generation: u64, success: bool) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.state != .evict_call or self.generation != generation) return false;
        self.state = if (success) .evicted else .faulted;
        return true;
    }
    pub fn beginResident(self: *Heap) ?u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.state != .evicted or self.generation == std.math.maxInt(u64)) return null;
        self.generation += 1;
        self.state = .resident_call;
        return self.generation;
    }
    // For asynchronous EnqueueMakeResident this must only be called after its
    // completion fence has succeeded; enqueuing alone does not grant a lease.
    pub fn finishResident(self: *Heap, generation: u64, success: bool) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.state != .resident_call or self.generation != generation) return false;
        self.state = if (success) .resident else .evicted;
        return true;
    }
};
pub const Lease = struct {
    heap: ?*Heap = null,
    pub fn release(self: *Lease, submitted: Fences) bool {
        const heap = self.heap orelse return false;
        return heap.release(self, submitted);
    }
};

// Mock device callbacks must be invoked only after claimEvict / beginResident
// and never while the gate mutex is held. These tests verify the lifecycle,
// not a real D3D12 driver or the production command-list integration.
test "mock device observes binding exclusion, multi-queue fences and recovery" {
    const Mock = struct {
        evicts: u32 = 0,
        restores: u32 = 0,
        observed_binding_during_call: bool = false,
        fn evict(self: *@This(), heap: *Heap) bool {
            var denied: Lease = .{};
            self.observed_binding_during_call = heap.acquire(&denied);
            self.evicts += 1;
            return true;
        }
        fn resident(self: *@This(), heap: *Heap) bool {
            var denied: Lease = .{};
            self.observed_binding_during_call = self.observed_binding_during_call or heap.acquire(&denied);
            self.restores += 1;
            return true;
        }
    };
    var mock: Mock = .{};
    var heap = Heap.init(true);
    try std.testing.expect(heap.addAllocation(true));
    var lease: Lease = .{};
    try std.testing.expect(heap.acquire(&lease));
    const generation = heap.beginEvict().?;
    var blocked_lease: Lease = .{};
    try std.testing.expect(!heap.acquire(&blocked_lease));
    try std.testing.expect(!heap.claimEvict(generation, .{ .graphics = 100, .compute = 100, .copy = 100 }));
    try std.testing.expect(lease.release(.{ .graphics = 5, .compute = 7, .copy = 9 }));
    try std.testing.expect(!lease.release(.{ .graphics = 0, .compute = 0, .copy = 0 }));
    try std.testing.expect(!heap.claimEvict(generation, .{ .graphics = 5, .compute = 6, .copy = 9 }));
    try std.testing.expect(!heap.claimEvict(generation, .{ .graphics = 5, .compute = 7, .copy = 8 }));
    try std.testing.expect(!heap.removeAllocation(.{ .graphics = 100, .compute = 100, .copy = 100 }));
    try std.testing.expect(!heap.claimEvict(generation, .{ .graphics = std.math.maxInt(u64), .compute = 7, .copy = 9 }));
    try std.testing.expect(heap.claimEvict(generation, .{ .graphics = 5, .compute = 7, .copy = 9 }));
    try std.testing.expect(!heap.claimEvict(generation, .{ .graphics = 5, .compute = 7, .copy = 9 }));
    try std.testing.expect(heap.finishEvict(generation, mock.evict(&heap)));
    try std.testing.expect(!heap.acquire(&blocked_lease));
    const restore = heap.beginResident().?;
    try std.testing.expect(!heap.finishResident(generation, true));
    try std.testing.expect(heap.finishResident(restore, mock.resident(&heap)));
    try std.testing.expect(heap.acquire(&blocked_lease));
    try std.testing.expect(blocked_lease.release(.{ .graphics = 0, .compute = 0, .copy = 0 }));
    try std.testing.expect(!mock.observed_binding_during_call);
    try std.testing.expectEqual(@as(u32, 1), mock.evicts);
    try std.testing.expectEqual(@as(u32, 1), mock.restores);
}

test "failed operations retain state, pinning and generation safety" {
    var pinned_heap = Heap.init(false);
    try std.testing.expect(!pinned_heap.addAllocation(true));
    try std.testing.expect(pinned_heap.beginEvict() == null);
    var heap = Heap.init(true);
    try std.testing.expect(!heap.addAllocation(false));
    try std.testing.expect(heap.addAllocation(true));
    const first = heap.beginEvict().?;
    try std.testing.expect(heap.cancelEvict(first));
    const second = heap.beginEvict().?;
    try std.testing.expect(!heap.cancelEvict(first));
    try std.testing.expect(heap.claimEvict(second, .{ .graphics = 0, .compute = 0, .copy = 0 }));
    try std.testing.expect(!heap.cancelEvict(second));
    try std.testing.expect(heap.finishEvict(second, false));
    var lease: Lease = .{};
    try std.testing.expect(!heap.acquire(&lease));
    try std.testing.expect(heap.beginEvict() == null);
    // Continue with a fresh heap; failure cannot silently reopen the old one.
    var retry_heap = Heap.init(true);
    try std.testing.expect(retry_heap.addAllocation(true));
    const third = retry_heap.beginEvict().?;
    try std.testing.expect(retry_heap.claimEvict(third, .{ .graphics = 0, .compute = 0, .copy = 0 }));
    try std.testing.expect(retry_heap.finishEvict(third, true));
    const restore = retry_heap.beginResident().?;
    try std.testing.expect(retry_heap.finishResident(restore, false));
    try std.testing.expect(!retry_heap.acquire(&lease));
    const retry = retry_heap.beginResident().?;
    try std.testing.expect(!retry_heap.finishResident(restore, true));
    try std.testing.expect(retry_heap.finishResident(retry, true));
    try std.testing.expect(retry_heap.acquire(&lease));
    try std.testing.expect(lease.release(.{ .graphics = 0, .compute = 0, .copy = 0 }));
}

test "existing recording publishes its fence after eviction starts" {
    const Context = struct {
        heap: *Heap,
        acquired: std.Thread.ResetEvent = .{},
        finish: std.Thread.ResetEvent = .{},
        ok: bool = false,
        fn run(ctx: *@This()) void {
            var lease: Lease = .{};
            ctx.ok = ctx.heap.acquire(&lease);
            ctx.acquired.set();
            ctx.finish.wait();
            if (ctx.ok) ctx.ok = lease.release(.{ .graphics = 21, .compute = 11, .copy = 7 });
        }
    };
    var heap = Heap.init(true);
    try std.testing.expect(heap.addAllocation(true));
    var context: Context = .{ .heap = &heap };
    const thread = try std.Thread.spawn(.{}, Context.run, .{&context});
    context.acquired.wait();
    const generation = heap.beginEvict().?;
    var new_lease: Lease = .{};
    const denied = !heap.acquire(&new_lease);
    const pending_denied = !heap.claimEvict(generation, .{ .graphics = 100, .compute = 100, .copy = 100 });
    context.finish.set();
    thread.join();
    try std.testing.expect(context.ok);
    try std.testing.expect(denied and pending_denied);
    try std.testing.expect(!heap.claimEvict(generation, .{ .graphics = 20, .compute = 11, .copy = 7 }));
    try std.testing.expect(heap.claimEvict(generation, .{ .graphics = 21, .compute = 11, .copy = 7 }));
    try std.testing.expect(heap.finishEvict(generation, false));
    try std.testing.expect(!heap.acquire(&new_lease));
}
