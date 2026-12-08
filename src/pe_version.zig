//! Read D3D12 SDK versions from untrusted PE bytes, without allocation.
//! Adapted from apps/larp/src/agility.rs (GPL-3.0-or-later).
const std = @import("std");

fn read16(bytes: []const u8, at: usize) ?u16 {
    if (at > bytes.len or bytes.len - at < 2) return null;
    return std.mem.readInt(u16, bytes[at..][0..2], .little);
}
fn read32(bytes: []const u8, at: usize) ?u32 {
    if (at > bytes.len or bytes.len - at < 4) return null;
    return std.mem.readInt(u32, bytes[at..][0..4], .little);
}
fn plus(a: usize, b: usize) ?usize {
    return std.math.add(usize, a, b) catch null;
}

/// The first VS_FIXEDFILEINFO signature, if it names an Agility version.
pub fn agilityVersion(bytes: []const u8) ?u32 {
    const signature = [_]u8{ 0xbd, 0x04, 0xef, 0xfe };
    const at = std.mem.indexOf(u8, bytes, &signature) orelse return null;
    const version = read32(bytes, plus(at, 8) orelse return null) orelse return null;
    const minor = version & 0xffff;
    return if (version >> 16 == 1 and minor >= 600) minor else null;
}

const Sections = struct {
    bytes: []const u8,
    table: usize,
    count: usize,

    /// Match Rust's first matching section with readable header fields.
    fn offset(self: Sections, rva: u32) ?usize {
        if (self.table > self.bytes.len or self.bytes.len - self.table < 24) return null;
        // Later section records cannot be read if even their first 24 bytes
        // fall outside the image; bound work on malformed headers.
        const readable = 1 + (self.bytes.len - self.table - 24) / 40;
        for (0..@min(self.count, readable)) |i| {
            const step = std.math.mul(usize, i, 40) catch return null;
            const at = plus(self.table, step) orelse return null;
            const size = read32(self.bytes, plus(at, 8) orelse return null) orelse continue;
            const va = read32(self.bytes, plus(at, 12) orelse return null) orelse continue;
            const raw_size = read32(self.bytes, plus(at, 16) orelse return null) orelse continue;
            const raw = read32(self.bytes, plus(at, 20) orelse return null) orelse continue;
            const limit = @as(u64, va) + @max(size, raw_size);
            if (rva >= va and @as(u64, rva) < limit) {
                const result = @as(u64, rva - va) + raw;
                return std.math.cast(usize, result);
            }
        }
        return null;
    }
};

/// Find the value of the D3D12SDKVersion data export in a PE32+ image.
pub fn exportedVersion(bytes: []const u8) ?u32 {
    const pe: usize = read32(bytes, 0x3c) orelse return null;
    if (pe > bytes.len or bytes.len - pe < 4 or !std.mem.eql(u8, bytes[pe..][0..4], "PE\x00\x00")) return null;
    const section_count = read16(bytes, plus(pe, 6) orelse return null) orelse return null;
    const optional = plus(pe, 24) orelse return null;
    const optional_size = read16(bytes, plus(pe, 20) orelse return null) orelse return null;
    const table = plus(optional, optional_size) orelse return null;
    if ((read16(bytes, optional) orelse return null) != 0x20b) return null;
    const sections = Sections{ .bytes = bytes, .table = table, .count = section_count };
    const exports = sections.offset(read32(bytes, plus(optional, 112) orelse return null) orelse return null) orelse return null;
    const count = read32(bytes, plus(exports, 24) orelse return null) orelse return null;
    const functions = sections.offset(read32(bytes, plus(exports, 28) orelse return null) orelse return null) orelse return null;
    const names = sections.offset(read32(bytes, plus(exports, 32) orelse return null) orelse return null) orelse return null;
    const ordinals = sections.offset(read32(bytes, plus(exports, 36) orelse return null) orelse return null) orelse return null;
    if (names > bytes.len) return null;
    // A name entry needs four readable bytes. Never scan a hostile count
    // beyond the backing image even when its header claims billions.
    const readable_names = (bytes.len - names) / 4;
    for (0..@min(count, readable_names)) |i| {
        const name_at = plus(names, std.math.mul(usize, i, 4) catch return null) orelse return null;
        const name_rva = read32(bytes, name_at) orelse continue;
        const name = sections.offset(name_rva) orelse continue;
        if (name > bytes.len or bytes.len - name < 16 or !std.mem.eql(u8, bytes[name..][0..16], "D3D12SDKVersion\x00")) continue;
        const ordinal_at = plus(ordinals, std.math.mul(usize, i, 2) catch return null) orelse return null;
        const ordinal = read16(bytes, ordinal_at) orelse continue;
        const func_at = plus(functions, @as(usize, ordinal) * 4) orelse return null;
        const func_rva = read32(bytes, func_at) orelse continue;
        return read32(bytes, sections.offset(func_rva) orelse continue) orelse continue;
    }
    return null;
}

/// On success writes version and returns true; on failure output is untouched.
export fn larp_zig_agility_version(ptr: [*]const u8, len: usize, out: *u32) callconv(.C) bool {
    out.* = agilityVersion(ptr[0..len]) orelse return false;
    return true;
}
export fn larp_zig_exported_sdk_version(ptr: [*]const u8, len: usize, out: *u32) callconv(.C) bool {
    out.* = exportedVersion(ptr[0..len]) orelse return false;
    return true;
}

test "fixed file info and malformed PE" {
    var bytes = [_]u8{0} ** 32;
    @memcpy(bytes[3..7], &[_]u8{ 0xbd, 0x04, 0xef, 0xfe });
    std.mem.writeInt(u32, bytes[11..15], (1 << 16) | 620, .little);
    try std.testing.expectEqual(@as(?u32, 620), agilityVersion(&bytes));
    try std.testing.expectEqual(@as(?u32, null), exportedVersion(&bytes));
    std.mem.writeInt(u32, bytes[11..15], (10 << 16), .little);
    try std.testing.expectEqual(@as(?u32, null), agilityVersion(&bytes));
}
