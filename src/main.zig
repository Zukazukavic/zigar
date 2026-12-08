//! Experimental larp entry-point control flow. Argument parsing and the
//! implementations of commands are still Rust callbacks across the C ABI.
const std = @import("std");

pub const Callbacks = extern struct {
    init: *const fn (*anyopaque) callconv(.C) void,
    parse: *const fn (*anyopaque) callconv(.C) u32,
    translate_setup: *const fn (*anyopaque) callconv(.C) void,
    run_setup: *const fn (*anyopaque) callconv(.C) void,
    inspect: *const fn (*anyopaque) callconv(.C) void,
    census: *const fn (*anyopaque) callconv(.C) void,
    lib_exports: *const fn (*anyopaque) callconv(.C) void,
    shader_info: *const fn (*anyopaque) callconv(.C) void,
    translate: *const fn (*anyopaque) callconv(.C) void,
    run: *const fn (*anyopaque) callconv(.C) void,
    config: *const fn (*anyopaque) callconv(.C) void,
    nvprofile: *const fn (*anyopaque) callconv(.C) void,
    precompile: *const fn (*anyopaque) callconv(.C) void,
};

const Kind = enum(u8) { inspect = 1, census, lib_exports, shader_info, translate, run, config, nvprofile, precompile };
const execute_flag: u32 = 0x100;

/// Return false for an invalid tag or unsupported flag, without invoking a
/// command callback. A valid invocation calls exactly one command callback.
export fn larp_zig_main(context: *anyopaque, callbacks: *const Callbacks) callconv(.C) bool {
    callbacks.init(context);
    const tag = callbacks.parse(context);
    const kind = std.meta.intToEnum(Kind, tag & 0xff) catch return false;
    if (tag & ~@as(u32, 0x1ff) != 0 or (kind != .run and tag & execute_flag != 0)) return false;
    switch (kind) {
        .inspect => callbacks.inspect(context),
        .census => callbacks.census(context),
        .lib_exports => callbacks.lib_exports(context),
        .shader_info => callbacks.shader_info(context),
        .translate => {
            callbacks.translate_setup(context);
            callbacks.translate(context);
        },
        .run => {
            if (tag & execute_flag != 0) callbacks.run_setup(context);
            callbacks.run(context);
        },
        .config => callbacks.config(context),
        .nvprofile => callbacks.nvprofile(context),
        .precompile => callbacks.precompile(context),
    }
    return true;
}

const Trace = struct {
    tag: u32,
    events: [5]u8 = undefined,
    len: usize = 0,
    fn append(ctx: *anyopaque, event: u8) void {
        const self: *Trace = @ptrCast(@alignCast(ctx));
        self.events[self.len] = event;
        self.len += 1;
    }
    fn init(ctx: *anyopaque) callconv(.C) void {
        append(ctx, 1);
    }
    fn parse(ctx: *anyopaque) callconv(.C) u32 {
        append(ctx, 2);
        const self: *Trace = @ptrCast(@alignCast(ctx));
        return self.tag;
    }
    fn translation_setup(ctx: *anyopaque) callconv(.C) void {
        append(ctx, 3);
    }
    fn run_setup(ctx: *anyopaque) callconv(.C) void {
        append(ctx, 4);
    }
    fn inspect(ctx: *anyopaque) callconv(.C) void {
        append(ctx, 11);
    }
    fn census(ctx: *anyopaque) callconv(.C) void {
        append(ctx, 12);
    }
    fn lib_exports(ctx: *anyopaque) callconv(.C) void {
        append(ctx, 13);
    }
    fn shader_info(ctx: *anyopaque) callconv(.C) void {
        append(ctx, 14);
    }
    fn translate(ctx: *anyopaque) callconv(.C) void {
        append(ctx, 15);
    }
    fn run(ctx: *anyopaque) callconv(.C) void {
        append(ctx, 16);
    }
    fn config(ctx: *anyopaque) callconv(.C) void {
        append(ctx, 17);
    }
    fn nvprofile(ctx: *anyopaque) callconv(.C) void {
        append(ctx, 18);
    }
    fn precompile(ctx: *anyopaque) callconv(.C) void {
        append(ctx, 19);
    }
};

const test_callbacks = Callbacks{
    .init = Trace.init,
    .parse = Trace.parse,
    .translate_setup = Trace.translation_setup,
    .run_setup = Trace.run_setup,
    .inspect = Trace.inspect,
    .census = Trace.census,
    .lib_exports = Trace.lib_exports,
    .shader_info = Trace.shader_info,
    .translate = Trace.translate,
    .run = Trace.run,
    .config = Trace.config,
    .nvprofile = Trace.nvprofile,
    .precompile = Trace.precompile,
};

test "every command is dispatched once in the right order" {
    for (1..10) |kind| {
        var trace = Trace{ .tag = @intCast(kind) };
        try std.testing.expect(larp_zig_main(&trace, &test_callbacks));
        if (kind == 5) {
            try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 15 }, trace.events[0..trace.len]);
        } else {
            try std.testing.expectEqualSlices(u8, &.{ 1, 2, @as(u8, @intCast(kind + 10)) }, trace.events[0..trace.len]);
        }
    }
    var run = Trace{ .tag = 6 | execute_flag };
    try std.testing.expect(larp_zig_main(&run, &test_callbacks));
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 4, 16 }, run.events[0..run.len]);
}

test "invalid command tags do not dispatch" {
    for ([_]u32{ 0, 10, 0x101, 0x200, 0xffffffff }) |tag| {
        var trace = Trace{ .tag = tag };
        try std.testing.expect(!larp_zig_main(&trace, &test_callbacks));
        try std.testing.expectEqualSlices(u8, &.{ 1, 2 }, trace.events[0..trace.len]);
    }
}
