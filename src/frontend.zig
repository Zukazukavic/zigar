//! Portable portions of the larp front end, adapted from host_name.rs and hooks.rs.
const std = @import("std");
comptime {
    _ = @import("main.zig");
    _ = @import("pe_version.zig");
}
test {
    _ = @import("main.zig");
    _ = @import("pe_version.zig");
}

/// Check the same Windows filename restrictions as host_name::valid.
/// Rust passes UTF-16 units (including both units of a non-BMP scalar).
export fn larp_zig_valid_host_name(name: [*]const u16, len: usize) callconv(.C) bool {
    if (len == 0 or len > 200) return false;
    if (name[0] == '.' and (len == 1 or (len == 2 and name[1] == '.'))) return false;
    for (name[0..len]) |ch| switch (ch) {
        '\\', '/', ':', 0, '<', '>', '"', '|', '?', '*' => return false,
        else => {},
    };
    return true;
}

/// Prefix length through the last path separator in a Windows path. The
/// UTF-16 contents are treated as raw units, as in the original code.
export fn larp_zig_host_folder_len(path: [*]const u16, len: usize) callconv(.C) usize {
    var cut = len;
    while (cut > 0) {
        if (path[cut - 1] == '\\' or path[cut - 1] == '/') return cut;
        cut -= 1;
    }
    return 0;
}

/// Returns zero for the stock resolution, invalid dimensions, or a budget
/// that does not fit in u32. A non-zero result is always 2 MiB aligned.
export fn larp_zig_backbuffer_budget(w: u32, h: u32) callconv(.C) u32 {
    if ((w == 3840 and h == 2160) or w == 0 or h == 0) return 0;
    const width = (@as(u128, w) + 127) / 128;
    const height = (@as(u128, h) + 127) / 128;
    const surface = width * height * 0x10000;
    const baseline: u128 = 2 * 30 * 17 * 0x10000;
    const aligned = (baseline + 2 * surface + 0x1fffff) & ~@as(u128, 0x1fffff);
    return std.math.cast(u32, aligned) orelse 0;
}

test "front end boundaries" {
    const good = [_]u16{ 'h', 'o', 's', 't', '.', 'e', 'x', 'e' };
    const bad = [_]u16{ 'a', '/', 'b' };
    try std.testing.expect(larp_zig_valid_host_name(&good, good.len));
    try std.testing.expect(!larp_zig_valid_host_name(&bad, bad.len));
    try std.testing.expectEqual(@as(usize, 2), larp_zig_host_folder_len(&bad, bad.len));
    try std.testing.expectEqual(@as(u32, 0), larp_zig_backbuffer_budget(3840, 2160));
    try std.testing.expectEqual(@as(u32, 0), larp_zig_backbuffer_budget(std.math.maxInt(u32), std.math.maxInt(u32)));
}
