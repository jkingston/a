const std = @import("std");
const vt_build = @import("build_support.zig");

/// Standalone build for the `src/vt` adapter (libghostty-vt C ABI wrapper).
///
/// By default it fetches Ghostty at the pinned `vt-1.1.0` commit through the
/// lazy `.ghostty` dependency in build.zig.zon and links the `ghostty-vt-static`
/// artifact. `-Dghostty-prefix=<dir>` links an installed libghostty-vt prefix
/// instead (static `lib/libghostty-vt.a` if present, else shared
/// `lib/libghostty-vt.{so,dylib}`, else `-lghostty-vt` from system paths).
///
///     mise exec -- zig build test
///     mise exec -- zig build test -Dghostty-prefix=/usr
///
/// The root build wires the same code through `build_support.zig`.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const ghostty_prefix = b.option(
        []const u8,
        "ghostty-prefix",
        "Link an installed libghostty-vt prefix (include/ + lib/) instead of the Zig package dependency",
    );

    const mod = b.createModule(.{
        .root_source_file = b.path("root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    vt_build.attachWithOptions(b, mod, target, optimize, .{ .ghostty_prefix = ghostty_prefix });

    const tests = b.addTest(.{ .root_module = mod });
    const run_tests = b.addRunArtifact(tests);

    const test_step = b.step("test", "Build and run the src/vt adapter tests");
    test_step.dependOn(&run_tests.step);
}
