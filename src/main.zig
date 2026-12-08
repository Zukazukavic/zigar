//! Experimental orchestration for larp's main entry point.
//! CLI parsing and command implementations remain Rust callbacks; the order
//! of initialisation, optional setup and command execution is owned here.
const std = @import("std");

pub const Callbacks = extern struct {
    init: *const fn (*anyopaque) callconv(.C) void,
    parse: *const fn (*anyopaque) callconv(.C) u32,
    translate_setup: *const fn (*anyopaque) callconv(.C) void,
    run_setup: *const fn (*anyopaque) callconv(.C) void,
    execute: *const fn (*anyopaque) callconv(.C) void,
};

pub const translate_flag: u32 = 1;
pub const run_execute_flag: u32 = 2;

export fn larp_zig_main(context: *anyopaque, callbacks: *const Callbacks) callconv(.C) void {
    callbacks.init(context);
    const flags = callbacks.parse(context);
    if (flags & translate_flag != 0) callbacks.translate_setup(context);
    if (flags & run_execute_flag != 0) callbacks.run_setup(context);
    callbacks.execute(context);
}

const Trace = struct {
    flags: u32,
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
        return self.flags;
    }
    fn translate(ctx: *anyopaque) callconv(.C) void {
        append(ctx, 3);
    }
    fn run(ctx: *anyopaque) callconv(.C) void {
        append(ctx, 4);
    }
    fn execute(ctx: *anyopaque) callconv(.C) void {
        append(ctx, 5);
    }
};

test "initialization, optional setup and command execution order" {
    const callbacks = Callbacks{ .init = Trace.init, .parse = Trace.parse, .translate_setup = Trace.translate, .run_setup = Trace.run, .execute = Trace.execute };
    var plain = Trace{ .flags = 0 };
    larp_zig_main(&plain, &callbacks);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 5 }, plain.events[0..plain.len]);
    var translation = Trace{ .flags = translate_flag };
    larp_zig_main(&translation, &callbacks);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 5 }, translation.events[0..translation.len]);
    var run = Trace{ .flags = run_execute_flag };
    larp_zig_main(&run, &callbacks);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 4, 5 }, run.events[0..run.len]);
}
