//! C bridge for the residency gate using generation-tagged heap and lease IDs.
//! The host must retain the COM pageable and coordinate its lifetime.
//! Until every access path is tracked, these functions must not be used to
//! authorize a real D3D12 eviction.
const gate = @import("vram_heap.zig");
comptime { _ = @import("upload_ring.zig"); }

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
// Lease IDs are distinct from heap IDs; 0 means unavailable or stale.
export fn larp_residency_id_lease_acquire(id: u64) callconv(.C) u64 {
    return registry.acquireLease(id) orelse 0;
}
export fn larp_residency_id_lease_submit(lease: u64, submitted: *const gate.Fences) callconv(.C) u8 {
    return @intFromBool(registry.submitLease(lease, submitted.*));
}
export fn larp_residency_id_lease_release(lease: u64, submitted: *const gate.Fences) callconv(.C) u8 {
    return @intFromBool(registry.releaseLease(lease, submitted.*));
}
export fn larp_residency_id_begin_evict(id: u64) callconv(.C) u64 {
    return registry.beginEvict(id) orelse 0;
}
export fn larp_residency_id_cancel_evict(id: u64, generation: u64) callconv(.C) u8 {
    return @intFromBool(registry.cancelEvict(id, generation));
}
export fn larp_residency_id_claim_evict(id: u64, generation: u64, done: *const gate.Fences) callconv(.C) u8 {
    return @intFromBool(registry.claimEvict(id, generation, done.*));
}
export fn larp_residency_id_finish_evict(id: u64, generation: u64, success: u8) callconv(.C) u8 {
    return @intFromBool(registry.finishEvict(id, generation, success != 0));
}
export fn larp_residency_id_begin_resident(id: u64) callconv(.C) u64 {
    return registry.beginResident(id) orelse 0;
}
export fn larp_residency_id_finish_resident(id: u64, generation: u64, success: u8) callconv(.C) u8 {
    return @intFromBool(registry.finishResident(id, generation, success != 0));
}
