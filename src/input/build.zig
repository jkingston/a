const std = @import("std");

/// Standalone build for the input subsystem.
///
///   cd src/input && zig build test
///
/// On Linux this translates `c_deps.h` (libinput, libudev, xkbcommon,
/// linux/input-event-codes.h) into the "c_deps" module with translate-c and
/// links libinput, libudev and libxkbcommon. On non-Linux hosts it only builds
/// the pure-Zig tests (the Linux-only test bodies are skipped at comptime).
///
/// Root build integration: the lead's build.zig should create the same
/// translate-c module, add it as an import named "c_deps" to the module(s)
/// containing src/input files, and link `input`, `libudev` and `xkbcommon` plus
/// libc on the final Linux artifact. See src/input/NOTES.md.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const is_linux = target.result.os.tag == .linux;

    const test_step = b.step("test", "Run input subsystem unit tests");

    var c_deps: ?*std.Build.Module = null;
    if (is_linux) {
        const translate = b.addTranslateC(.{
            .root_source_file = b.path("c_deps.h"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        c_deps = translate.createModule();
    }

    // root.zig imports pointer.zig, touchpad_config.zig, keyboard.zig and
    // libinput.zig, so this single test root covers the whole subsystem.
    const mod = b.createModule(.{
        .root_source_file = b.path("root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = if (is_linux) true else null,
    });
    if (c_deps) |cd| {
        mod.addImport("c_deps", cd);
        mod.linkSystemLibrary("input", .{});
        mod.linkSystemLibrary("libudev", .{});
        mod.linkSystemLibrary("xkbcommon", .{});
    }

    const unit_tests = b.addTest(.{
        .name = "input-tests",
        .root_module = mod,
    });
    const run_tests = b.addRunArtifact(unit_tests);
    test_step.dependOn(&run_tests.step);
}
