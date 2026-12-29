const std = @import("std");
const support = @import("build_support.zig");

/// Standalone build for the DRM/KMS backend (compile checks + probe/demo tool).
/// Run from this directory:
///   zig build          # builds zig-out/bin/a-drm-probe (Linux only)
///   zig build test     # pure-Zig LUT / pattern unit tests (no DRM needed)
///   zig build run -- --help
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const libdrm_include = b.option(
        []const u8,
        "libdrm-include",
        "directory containing libdrm's drm.h (default /usr/include/libdrm)",
    ) orelse support.default_libdrm_include;

    // --- probe / demo executable -----------------------------------------
    const probe_mod = b.createModule(.{
        .root_source_file = b.path("probe.zig"),
        .target = target,
        .optimize = optimize,
    });
    support.attachWithOptions(b, probe_mod, target, optimize, .{
        .libdrm_include = libdrm_include,
    });

    const exe = b.addExecutable(.{
        .name = "a-drm-probe",
        .root_module = probe_mod,
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run a-drm-probe");
    run_step.dependOn(&run_cmd.step);

    // --- pure-Zig unit tests (no C modules, no DRM hardware) --------------
    const test_mod = b.createModule(.{
        .root_source_file = b.path("tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    const unit_tests = b.addTest(.{ .root_module = test_mod });
    const run_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run gamma LUT and pattern unit tests");
    test_step.dependOn(&run_tests.step);

    // --- full API compile check (needs C headers + libs, no DRM hardware) --
    const check_mod = b.createModule(.{
        .root_source_file = b.path("check.zig"),
        .target = target,
        .optimize = optimize,
    });
    support.attachWithOptions(b, check_mod, target, optimize, .{
        .libdrm_include = libdrm_include,
    });
    const check_tests = b.addTest(.{ .root_module = check_mod });
    const run_check = b.addRunArtifact(check_tests);
    const check_step = b.step("check", "Compile-check all backend APIs (no DRM device touched)");
    check_step.dependOn(&run_check.step);
}
