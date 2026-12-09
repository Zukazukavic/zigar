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
pub const PinResult = enum(u8) { pinned = 0, busy = 1, evicted = 2, faulted = 3, no_allocation = 4 };

pub const Heap = struct {
    mutex: std.Thread.Mutex = .{},
    state: State = .resident,
    // One heap must be dedicated to eligible allocations. A pinned heap can
    // never transition into evicting, even if all GPU fences are complete.
    evictable: bool,
    // A title descriptor can be consumed by a previously recorded or reused
    // list without a new CPU bind. Once exposed, quarantine this entire
    // pageable for its remaining lifetime, not merely the allocation.
    title_slot_pinned: bool = false,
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
    // A registry may reuse its slot only after allocations and recordings
    // have been removed and no eviction/restoration operation owns it.
    fn canDestroy(self: *Heap) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.state == .resident and self.allocations == 0 and self.leases == 0;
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
    fn recordFences(self: *Heap, submitted: Fences) void {
        self.last.graphics = @max(self.last.graphics, submitted.graphics);
        self.last.compute = @max(self.last.compute, submitted.compute);
        self.last.copy = @max(self.last.copy, submitted.copy);
    }
    // A reusable command list retains its lease across every submission. The
    // caller must serialize list submission, reset and lease access, and must
    // supply the fence signalled after each ExecuteCommandLists. If signalling
    // fails or the device is removed, the owner must quarantine the heap.
    fn noteSubmission(self: *Heap, lease: *Lease, submitted: Fences) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (lease.heap != self or self.leases == 0) return false;
        self.recordFences(submitted);
        return true;
    }
    fn release(self: *Heap, lease: *Lease, submitted: Fences) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (lease.heap != self or self.leases == 0) return false;
        self.recordFences(submitted);
        lease.heap = null;
        self.leases -= 1;
        return true;
    }
    // Must succeed before publishing a title descriptor referring to any
    // allocation of this pageable. If an eviction or restore is in progress,
    // the caller must wait/cancel/restore and retry before writing the slot.
    // The owner retains the real pageable until the gate is destroyed.
    pub fn pinTitleSlotStatus(self: *Heap) PinResult {
        self.mutex.lock();
        defer self.mutex.unlock();
        switch (self.state) {
            .evicting, .evict_call, .resident_call => return .busy,
            .evicted => return .evicted,
            .faulted => return .faulted,
            .resident => {},
        }
        if (self.allocations == 0) return .no_allocation;
        self.title_slot_pinned = true;
        return .pinned;
    }
    pub fn pinTitleSlot(self: *Heap) bool {
        return self.pinTitleSlotStatus() == .pinned;
    }
    // Blocks new leases before testing for pending recordings and GPU work.
    // A caller which abandons the attempt must call cancelEvict.
    pub fn beginEvict(self: *Heap) ?u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (!self.evictable or self.title_slot_pinned or self.allocations == 0 or self.state != .resident or self.generation == std.math.maxInt(u64)) return null;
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
    pub fn noteSubmission(self: *Lease, submitted: Fences) bool {
        const heap = self.heap orelse return false;
        return heap.noteSubmission(self, submitted);
    }
    pub fn release(self: *Lease, submitted: Fences) bool {
        const heap = self.heap orelse return false;
        return heap.release(self, submitted);
    }
};

// Stable-address slots. Every lookup and operation holds the registry mutex,
// including destruction, so a stale ID can never dereference a freed slot.
// Full command-list/COM lifetime ownership is still the caller's duty.
pub const Registry = struct {
    pub const capacity = 4096;
    const Slot = struct {
        generation: u32 = 1,
        occupied: bool = false,
        retired: bool = false,
        heap: Heap = Heap.init(true),
    };
    const LeaseSlot = struct {
        generation: u32 = 1,
        occupied: bool = false,
        retired: bool = false,
        lease: Lease = .{},
    };
    pub const lease_capacity = 16384;
    mutex: std.Thread.Mutex = .{},
    slots: [capacity]Slot = [_]Slot{.{}} ** capacity,
    lease_slots: [lease_capacity]LeaseSlot = [_]LeaseSlot{.{}} ** lease_capacity,

    fn lookupLease(self: *Registry, id: u64) ?*LeaseSlot {
        const index: u32 = @truncate(id);
        const generation: u32 = @truncate(id >> 32);
        if (index >= lease_capacity or generation == 0) return null;
        const slot = &self.lease_slots[index];
        if (!slot.occupied or slot.generation != generation) return null;
        return slot;
    }
    fn lookup(self: *Registry, id: u64) ?*Slot {
        const index: u32 = @truncate(id);
        const generation: u32 = @truncate(id >> 32);
        if (index >= capacity or generation == 0) return null;
        const slot = &self.slots[index];
        if (!slot.occupied or slot.generation != generation) return null;
        return slot;
    }
    pub fn create(self: *Registry, evictable: bool) ?u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (&self.slots, 0..) |*slot, index| {
            if (slot.occupied or slot.retired) continue;
            slot.heap = Heap.init(evictable);
            slot.occupied = true;
            return (@as(u64, slot.generation) << 32) | @as(u64, @intCast(index));
        }
        return null;
    }
    pub fn destroy(self: *Registry, id: u64) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        const slot = self.lookup(id) orelse return false;
        if (!slot.heap.canDestroy()) return false;
        slot.occupied = false;
        if (slot.generation == std.math.maxInt(u32)) {
            slot.retired = true;
        } else {
            slot.generation += 1;
        }
        return true;
    }
    pub fn add(self: *Registry, id: u64, eligible: bool) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        const slot = self.lookup(id) orelse return false;
        return slot.heap.addAllocation(eligible);
    }
    pub fn remove(self: *Registry, id: u64, done: Fences) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        const slot = self.lookup(id) orelse return false;
        return slot.heap.removeAllocation(done);
    }
    // 5 is reserved for InvalidOrStaleId; other values are PinResult.
    pub fn pin(self: *Registry, id: u64) u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        const slot = self.lookup(id) orelse return 5;
        return @intFromEnum(slot.heap.pinTitleSlotStatus());
    }
    pub fn acquireLease(self: *Registry, heap_id: u64) ?u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        const heap = self.lookup(heap_id) orelse return null;
        for (&self.lease_slots, 0..) |*slot, index| {
            if (slot.occupied or slot.retired) continue;
            if (!heap.heap.acquire(&slot.lease)) return null;
            slot.occupied = true;
            return (@as(u64, slot.generation) << 32) | @as(u64, @intCast(index));
        }
        return null;
    }
    pub fn submitLease(self: *Registry, lease_id: u64, submitted: Fences) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        const slot = self.lookupLease(lease_id) orelse return false;
        return slot.lease.noteSubmission(submitted);
    }
    pub fn releaseLease(self: *Registry, lease_id: u64, submitted: Fences) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        const slot = self.lookupLease(lease_id) orelse return false;
        if (!slot.lease.release(submitted)) return false;
        slot.occupied = false;
        if (slot.generation == std.math.maxInt(u32)) {
            slot.retired = true;
        } else {
            slot.generation += 1;
        }
        return true;
    }
    pub fn beginEvict(self: *Registry, id: u64) ?u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        const slot = self.lookup(id) orelse return null;
        return slot.heap.beginEvict();
    }
    pub fn cancelEvict(self: *Registry, id: u64, generation: u64) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        const slot = self.lookup(id) orelse return false;
        return slot.heap.cancelEvict(generation);
    }
    pub fn claimEvict(self: *Registry, id: u64, generation: u64, done: Fences) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        const slot = self.lookup(id) orelse return false;
        return slot.heap.claimEvict(generation, done);
    }
    pub fn finishEvict(self: *Registry, id: u64, generation: u64, success: bool) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        const slot = self.lookup(id) orelse return false;
        return slot.heap.finishEvict(generation, success);
    }
    pub fn beginResident(self: *Registry, id: u64) ?u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        const slot = self.lookup(id) orelse return null;
        return slot.heap.beginResident();
    }
    pub fn finishResident(self: *Registry, id: u64, generation: u64, success: bool) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        const slot = self.lookup(id) orelse return false;
        return slot.heap.finishResident(generation, success);
    }
};

test "title slot pins the pageable for its lifetime and races eviction under the gate" {
    const done: Fences = .{ .graphics = 0, .compute = 0, .copy = 0 };
    var heap = Heap.init(true);
    try std.testing.expect(!heap.pinTitleSlot());
    try std.testing.expect(heap.addAllocation(true));
    try std.testing.expect(heap.addAllocation(true));
    const attempt = heap.beginEvict().?;
    // Pinning cannot publish a descriptor while eviction is in progress.
    try std.testing.expect(!heap.pinTitleSlot());
    try std.testing.expect(heap.cancelEvict(attempt));
    try std.testing.expect(heap.pinTitleSlot());
    try std.testing.expect(heap.pinTitleSlot());
    try std.testing.expect(heap.beginEvict() == null);
    // Removing the resource that caused the pin cannot unpin the shared heap.
    try std.testing.expect(heap.removeAllocation(done));
    try std.testing.expect(heap.beginEvict() == null);
    try std.testing.expect(heap.removeAllocation(done));
    try std.testing.expect(heap.addAllocation(true));
    try std.testing.expect(heap.beginEvict() == null);
}

test "title pin and eviction are mutually exclusive under contention" {
    const Race = struct {
        heap: *Heap,
        start: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        pinned: bool = false,
        generation: ?u64 = null,
        fn pin(self: *@This()) void {
            while (!self.start.load(.acquire)) std.atomic.spinLoopHint();
            self.pinned = self.heap.pinTitleSlot();
        }
        fn evict(self: *@This()) void {
            while (!self.start.load(.acquire)) std.atomic.spinLoopHint();
            self.generation = self.heap.beginEvict();
        }
    };
    for (0..128) |_| {
        var heap = Heap.init(true);
        try std.testing.expect(heap.addAllocation(true));
        var race: Race = .{ .heap = &heap };
        const pinner = try std.Thread.spawn(.{}, Race.pin, .{&race});
        const evicter = try std.Thread.spawn(.{}, Race.evict, .{&race});
        race.start.store(true, .release);
        pinner.join();
        evicter.join();
        try std.testing.expect(race.pinned != (race.generation != null));
        if (race.generation) |generation| {
            try std.testing.expect(!heap.pinTitleSlot());
            try std.testing.expect(heap.cancelEvict(generation));
            try std.testing.expect(heap.pinTitleSlot());
        }
        try std.testing.expect(heap.beginEvict() == null);
    }
}

test "reusable recording retains lease and accumulates each queue submission" {
    var heap = Heap.init(true);
    try std.testing.expect(heap.addAllocation(true));
    var recording: Lease = .{};
    try std.testing.expect(heap.acquire(&recording));
    try std.testing.expect(recording.noteSubmission(.{ .graphics = 4, .compute = 0, .copy = 2 }));
    try std.testing.expect(recording.noteSubmission(.{ .graphics = 9, .compute = 7, .copy = 0 }));
    const evict = heap.beginEvict().?;
    // A closed reusable list still blocks eviction even after all work ends.
    try std.testing.expect(!heap.claimEvict(evict, .{ .graphics = 99, .compute = 99, .copy = 99 }));
    // A list recorded before beginEvict can still be resubmitted; publish the
    // new fence while the lease is retained, then release only at reset.
    try std.testing.expect(recording.noteSubmission(.{ .graphics = 12, .compute = 0, .copy = 3 }));
    try std.testing.expect(recording.release(.{ .graphics = 0, .compute = 0, .copy = 0 }));
    try std.testing.expect(!recording.noteSubmission(.{ .graphics = 20, .compute = 0, .copy = 0 }));
    try std.testing.expect(!heap.claimEvict(evict, .{ .graphics = 11, .compute = 7, .copy = 3 }));
    try std.testing.expect(!heap.claimEvict(evict, .{ .graphics = 12, .compute = 6, .copy = 3 }));
    try std.testing.expect(!heap.claimEvict(evict, .{ .graphics = 12, .compute = 7, .copy = 2 }));
    try std.testing.expect(heap.claimEvict(evict, .{ .graphics = 12, .compute = 7, .copy = 3 }));
}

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
