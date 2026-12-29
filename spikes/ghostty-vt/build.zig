const std = @import("std");

const LinkSource = struct {
    include: std.Build.LazyPath,
    /// Artifact returned by `ghostty-vt-static` when Ghostty is a dependency.
    dep_artifact: ?*std.Build.Step.Compile = null,
    /// Combined `libghostty-vt.a` from an installed prefix (`-Dghostty-prefix`).
    prefix_archive: ?std.Build.LazyPath = null,
};

/// Build the libghostty-vt vertical spike.
///
/// By default libghostty-vt is consumed as a Zig package dependency (`.ghostty`
/// in build.zig.zon). Ghostty's build detects that it is a dependency, enables
/// libghostty-vt-only mode, and installs two artifacts:
///
///   * `ghostty-vt`        - shared library
///   * `ghostty-vt-static` - static library (SIMD archives bundled)
///
/// We link the static artifact and expose the public C headers to Zig via
/// `b.addTranslateC`. There is no C source in this repository and no Ghostty
/// application build (no GTK, no macOS app, no resources/docs).
///
/// With `-Dghostty-prefix=<dir>` the build instead links a separately built
/// libghostty-vt install tree (`<dir>/include` + `<dir>/lib/libghostty-vt.a`),
/// which is the path a distribution package or an offline release-tarball
/// build takes. See README.md for the tarball build commands.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const prefix = b.option(
        []const u8,
        "ghostty-prefix",
        "Link an installed libghostty-vt prefix (include/ + lib/libghostty-vt.a) instead of the Zig package dependency",
    );

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    var source: ?LinkSource = null;
    if (prefix) |p| {
        source = .{
            .include = .{ .cwd_relative = b.pathJoin(&.{ p, "include" }) },
            .prefix_archive = .{ .cwd_relative = b.pathJoin(&.{ p, "lib", "libghostty-vt.a" }) },
        };
    } else if (b.lazyDependency("ghostty", .{
        .target = target,
        .optimize = optimize,
    })) |dep| {
        source = .{
            .include = dep.path("include"),
            .dep_artifact = dep.artifact("ghostty-vt-static"),
        };
    }

    if (source) |src| {
        // Translate the public C API (`#include <ghostty/vt.h>`).
        const tc = b.addTranslateC(.{
            .root_source_file = b.path("src/c.h"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        tc.addIncludePath(src.include);
        mod.addImport("ghostty_vt_c", tc.createModule());

        // Static link: one archive with the Zig code, SIMD C++ libraries and
        // compiler-rt bundled. The dependency artifact also carries the
        // vendored SIMD archives as link inputs. With SIMD enabled the archive
        // needs libc.
        if (src.dep_artifact) |artifact| {
            mod.linkLibrary(artifact);
        } else {
            mod.addObjectFile(src.prefix_archive.?);
        }
    }

    const exe = b.addExecutable(.{
        .name = "ghostty-vt-spike",
        .root_module = mod,
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);

    const run_step = b.step("run", "Build and run the libghostty-vt vertical spike");
    run_step.dependOn(&run_cmd.step);

    // `zig build test` runs the same binary; it asserts every expectation and
    // checks the deterministic rendered-cell digest.
    const test_step = b.step("test", "Run the libghostty-vt vertical spike checks");
    test_step.dependOn(&run_cmd.step);
}
