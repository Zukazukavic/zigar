//! C bridge for the residency gate. An opaque pointer here is NOT a
//! ResidencyHeapId: the host must keep a separate generation-tagged owner,
//! retain the COM pageable, and serialize destruction with all FFI calls.
//! Until every access path is tracked, these functions must not be used to
//! authorize a real D3D12 eviction.
const std = @import("std");
const gate = @import("vram_heap.zig");
const allocator = std.heap.c_allocator;

// Process-wide registry; zero is invalid. Exhaustion fails closed. These IDs
// do not themselves own the D3D12 pageable and are not yet used by larp-gpu.
var registry: gate.Registry = .{};
export fn larp_residency_id_create(evictable: u8) callconv(.C) u64 {
    return registry.create(evictable != 0) orelse 0;
}
export fn larp_residency_id_destroy(id: u64) callconv(.C) u8 {
    return @intFromBool(registry.destroy(id));
}
export fn larp_residency_id_add(id: u64, eligible: u8) callconv(.C) u8 {
    return @intFromBool(registry.add(id, eligible != 0));
}
export fn larp_residency_id_remove(id: u64, done: *const gate.Fences) callconv(.C) u8 {
    return @intFromBool(registry.remove(id, done.*));
}
export fn larp_residency_id_pin_title(id: u64) callconv(.C) u8 {
    return registry.pin(id);
}

export fn larp_residency_heap_create(evictable: u8) callconv(.C) ?*gate.Heap {
    const heap = allocator.create(gate.Heap) catch return null;
    heap.* = gate.Heap.init(evictable != 0);
    return heap;
}

// Caller must prove no leases, concurrent FFI calls or device calls remain.
export fn larp_residency_heap_destroy(heap: *gate.Heap) callconv(.C) void {
    allocator.destroy(heap);
}

export fn larp_residency_add_allocation(heap: *gate.Heap, eligible: u8) callconv(.C) u8 {
    return @intFromBool(heap.addAllocation(eligible != 0));
}
export fn larp_residency_remove_allocation(heap: *gate.Heap, done: *const gate.Fences) callconv(.C) u8 {
    return @intFromBool(heap.removeAllocation(done.*));
}
export fn larp_residency_pin_title(heap: *gate.Heap) callconv(.C) u8 {
    return @intFromBool(heap.pinTitleSlot());
}
// 0 pinned, 1 operation in progress, 2 evicted, 3 quarantined,
// 4 no registered allocation. Faulted or unknown must fail closed.
export fn larp_residency_pin_title_status(heap: *gate.Heap) callconv(.C) u8 {
    return @intFromEnum(heap.pinTitleSlotStatus());
}
// Zero means refused; generations produced by beginEvict start at one.
export fn larp_residency_begin_evict(heap: *gate.Heap) callconv(.C) u64 {
    return heap.beginEvict() orelse 0;
}
export fn larp_residency_cancel_evict(heap: *gate.Heap, generation: u64) callconv(.C) u8 {
    return @intFromBool(heap.cancelEvict(generation));
}
export fn larp_residency_claim_evict(heap: *gate.Heap, generation: u64, done: *const gate.Fences) callconv(.C) u8 {
    return @intFromBool(heap.claimEvict(generation, done.*));
}
export fn larp_residency_finish_evict(heap: *gate.Heap, generation: u64, success: u8) callconv(.C) u8 {
    return @intFromBool(heap.finishEvict(generation, success != 0));
}
export fn larp_residency_begin_resident(heap: *gate.Heap) callconv(.C) u64 {
    return heap.beginResident() orelse 0;
}
export fn larp_residency_finish_resident(heap: *gate.Heap, generation: u64, success: u8) callconv(.C) u8 {
    return @intFromBool(heap.finishResident(generation, success != 0));
}

// Lease handles have stable addresses and exactly one owner. Creation and
// release must be serialized against submit/reset, and every repeat submit
// must publish its signalled fence. NULL means the heap refused the lease.
export fn larp_residency_lease_acquire(heap: *gate.Heap) callconv(.C) ?*gate.Lease {
    const lease = allocator.create(gate.Lease) catch return null;
    lease.* = .{};
    if (!heap.acquire(lease)) {
        allocator.destroy(lease);
        return null;
    }
    return lease;
}
export fn larp_residency_lease_submit(lease: *gate.Lease, submitted: *const gate.Fences) callconv(.C) u8 {
    return @intFromBool(lease.noteSubmission(submitted.*));
}
// Only destroys the handle on successful release.
export fn larp_residency_lease_release(lease: *gate.Lease, submitted: *const gate.Fences) callconv(.C) u8 {
    if (!lease.release(submitted.*)) return 0;
    allocator.destroy(lease);
    return 1;
}
