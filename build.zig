const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const tests = b.addTest(.{
        .root_source_file = b.path("src/pad.zig"),
        .target = target,
        .optimize = optimize,
    });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run ported module tests");
    test_step.dependOn(&run_tests.step);
    const texture_tests = b.addTest(.{
        .root_source_file = b.path("src/texture.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_step.dependOn(&b.addRunArtifact(texture_tests).step);
    const avx2_abi_tests = b.addTest(.{
        .root_source_file = b.path("src/bcpack_avx2.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_step.dependOn(&b.addRunArtifact(avx2_abi_tests).step);
    const frontend_tests = b.addTest(.{
        .root_source_file = b.path("src/frontend.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_step.dependOn(&b.addRunArtifact(frontend_tests).step);
}
