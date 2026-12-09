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
    const vram_tests = b.addTest(.{
        .root_source_file = b.path("src/vram_manager.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_step.dependOn(&b.addRunArtifact(vram_tests).step);
    const vram_heap_tests = b.addTest(.{
        .root_source_file = b.path("src/vram_heap.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_step.dependOn(&b.addRunArtifact(vram_heap_tests).step);
    const avx2_abi_tests = b.addTest(.{
        .root_source_file = b.path("src/bcpack_avx2.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_step.dependOn(&b.addRunArtifact(avx2_abi_tests).step);
    const scheduler_tests = b.addTest(.{
        .root_source_file = b.path("src/pso_scheduler.zig"),
        .target = target,
        .optimize = optimize,
        // Required for foreign-language callbacks on pthread platforms.
        .link_libc = true,
    });
    test_step.dependOn(&b.addRunArtifact(scheduler_tests).step);
    // Explicit experimental artifact; not yet linked into larp-gpu.
    const scheduler_lib = b.addStaticLibrary(.{
        .name = "larp_pso_prototype",
        .root_source_file = b.path("src/pso_scheduler.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const install_scheduler = b.addInstallArtifact(scheduler_lib, .{});
    b.step("pso-prototype", "Build experimental PSO C ABI library").dependOn(&install_scheduler.step);
    const frontend_tests = b.addTest(.{
        .root_source_file = b.path("src/frontend.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_step.dependOn(&b.addRunArtifact(frontend_tests).step);
}
