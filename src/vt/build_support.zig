//! Build-graph integration for the `src/vt` libghostty-vt adapter.
//!
//! Zig 0.17 removed `@cImport`; the public libghostty-vt C header is translated
//! at build time with `b.addTranslateC` and exposed as the module
//! `ghostty_vt_c` on the module that imports `src/vt` sources. The header
//! glue lives in this file as a string, so the repository contains no C
//! sources. Modeled after `src/platform/drm/build_support.zig`.
//!
//! # Wiring into the root build
//!
//! 1. Add the same lazy dependency to the root `build.zig.zon` (needed for the
//!    default Zig-dependency path; skip it for distro builds that always pass
//!    `-Dghostty-prefix`):
//!
//!    ```zig
//!    .ghostty = .{
//!        .url = "git+https://github.com/ghostty-org/ghostty#58deb5fb92503433c9da25047f9e7932b0ef1a2c",
//!        .hash = "ghostty-1.4.1-dev-5UdBC9VIsAXr_WTePhvqdPvkznxtDut6pE0flQdofJ-u",
//!        .lazy = true,
//!    },
//!    ```
//!
//! 2. In the root `build.zig`, read the option once and attach to the module
//!    that owns `a` (or a dedicated `vt` module):
//!
//!    ```zig
//!    const vt_build = @import("src/vt/build_support.zig");
//!    const ghostty_prefix = b.option([]const u8, "ghostty-prefix",
//!        "Link an installed libghostty-vt prefix (include/ + lib/) instead of the Zig dependency");
//!    vt_build.attachWithOptions(b, mod, target, optimize, .{ .ghostty_prefix = ghostty_prefix });
//!    ```
//!
//!    With this, `src/vt/*.zig` (and anything else in the same module) can
//!    `@import("ghostty_vt_c")`. If `src/vt` is instead compiled as its own
//!    module imported by `a`, call `attachWithOptions` on that module.
//!
//! 3. `-Dghostty-prefix=/usr` (Arch `extra/libghostty-vt` or a local prefix
//!    built from the release tarballs) selects:
//!    - `<prefix>/lib/libghostty-vt.a` if present (spike-proven static path),
//!    - otherwise `<prefix>/lib/libghostty-vt.{so,dylib}` via `-lghostty-vt`
//!      with a library path + rpath,
//!    - otherwise `-lghostty-vt` from the default linker search paths.
//!
//! No option is read inside `attach`/`attachWithOptions`, so the root build
//! can own the `ghostty-prefix` option declaration.

const std = @import("std");

/// Header glue translated to the Zig module named `ghostty_vt_c`. Kept as a
/// Zig multiline string so the repository contains no C files. The `#include`
/// is resolved against the dependency's or prefix's `include/` directory.
pub const header_source =
    \\#define GHOSTTY_STATIC
    \\#include <ghostty/vt.h>
    \\
;

/// Default import name for the translated bindings (`@import("ghostty_vt_c")`).
pub const default_c_module_name = "ghostty_vt_c";

pub const AttachOptions = struct {
    /// Installed libghostty-vt prefix (`<prefix>/include/ghostty/vt.h` plus
    /// `<prefix>/lib/libghostty-vt.a` or shared library). When null, the
    /// `.ghostty` lazy Zig dependency is used and its `ghostty-vt-static`
    /// artifact linked.
    ghostty_prefix: ?[]const u8 = null,
    /// Import name of the translated C module. All adapter sources import
    /// `ghostty_vt_c`, so change this only if you also change the sources.
    c_module_name: []const u8 = default_c_module_name,
};

/// Attach using the `.ghostty` Zig dependency (development/CI default).
pub fn attach(
    b: *std.Build,
    mod: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
) void {
    attachWithOptions(b, mod, target, optimize, .{});
}

/// Attach the translated C bindings to `mod`, link libc and link
/// libghostty-vt from either `options.ghostty_prefix` or the `.ghostty`
/// dependency. No C source is compiled by this project.
///
/// If the `.ghostty` dependency is declared but not fetched yet, this is a
/// no-op for the current configure pass: `b.lazyDependency` returns null, the
/// configure pass ends, the build runner fetches the package and re-runs the
/// build script, and the second pass attaches everything. Callers do not need
/// to handle that case.
pub fn attachWithOptions(
    b: *std.Build,
    mod: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
    options: AttachOptions,
) void {
    const wf = b.addWriteFiles();
    const header = wf.add("a_ghostty_vt_bindings.h", header_source);

    const tc = b.addTranslateC(.{
        .root_source_file = header,
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    var archive: ?std.Build.LazyPath = null;
    var artifact: ?*std.Build.Step.Compile = null;
    var shared = false;
    var lib_dir: ?[]const u8 = null;

    if (options.ghostty_prefix) |prefix| {
        tc.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ prefix, "include" }) });
        const dir = b.pathJoin(&.{ prefix, "lib" });
        const static_archive = b.pathJoin(&.{ dir, "libghostty-vt.a" });
        if (fileExists(b, static_archive)) {
            archive = .{ .cwd_relative = static_archive };
        } else {
            shared = true;
            if (fileExists(b, b.pathJoin(&.{ dir, "libghostty-vt.so" })) or
                fileExists(b, b.pathJoin(&.{ dir, "libghostty-vt.dylib" })))
            {
                lib_dir = dir;
            }
        }
    } else if (b.lazyDependency("ghostty", .{ .target = target, .optimize = optimize })) |dep| {
        tc.addIncludePath(dep.path("include"));
        artifact = dep.artifact("ghostty-vt-static");
    } else {
        // A declared lazy dependency that has not been fetched yet makes
        // `lazyDependency` return null during this configure pass. Leave the
        // module unwired and let configure finish: the build runner then
        // fetches `.ghostty`, re-runs this script, and the branch above
        // succeeds. (A dependency missing from build.zig.zon panics inside
        // `lazyDependency` with "no dependency named ghostty".)
        return;
    }

    mod.addImport(options.c_module_name, tc.createModule());
    mod.link_libc = true;

    if (archive) |path| {
        // Static archive from an installed prefix (includes the SIMD support
        // libraries, as produced by the upstream build).
        mod.addObjectFile(path);
    } else if (artifact) |a| {
        mod.linkLibrary(a);
    } else if (shared) {
        if (lib_dir) |dir| {
            mod.addLibraryPath(.{ .cwd_relative = dir });
            mod.addRPath(.{ .cwd_relative = dir });
        }
        mod.linkSystemLibrary("ghostty-vt", .{});
    }
}

fn fileExists(b: *std.Build, path: []const u8) bool {
    std.Io.Dir.cwd().access(b.graph.io, path, .{}) catch return false;
    return true;
}
