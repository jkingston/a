//! Standalone spike: GPU glyph-atlas terminal renderer (GLES3 instanced quads
//! vs GLES2 batched quads vs CPU raster + texture upload) on EGL surfaceless.
//!
//! Linux only (EGL + GLESv2 headers/libs). No C source files: EGL/GLES
//! declarations come from `addTranslateC` over a generated header.
//!
//! The pure reference renderer (`src/render/*.zig`) and the native font backend
//! (`src/render/font.zig` + FreeType/HarfBuzz/fontconfig) are consumed
//! read-only. Zig requires every file to belong to a single module and forbids
//! imports outside a module root, so the build copies the unmodified
//! `src/render` sources into the build cache as one `render_bundle` module
//! (the same files, no repo edits). The spike imports `render_bridge.zig`,
//! which re-exports `bundle.render` and `bundle.font`.
//!
//!   zig build
//!   zig build run -- verify
//!   zig build run -- bench --api es3 --cols 80 --rows 24
//!   zig build run -- demo --api es2 --cols 80 --rows 24 --out /tmp/card.ppm
//!   zig build test
//!
//! Run with `LIBGL_ALWAYS_SOFTWARE=1` (and/or no /dev/dri) to force Mesa
//! llvmpipe via the surfaceless EGL platform.

const std = @import("std");

const header_source =
    \\#include <stdint.h>
    \\#include <stddef.h>
    \\#include <stdlib.h>
    \\#include <string.h>
    \\#include <stdio.h>
    \\#include <errno.h>
    \\#include <fcntl.h>
    \\#include <unistd.h>
    \\#include <time.h>
    \\#include <EGL/egl.h>
    \\#include <EGL/eglext.h>
    \\#include <GLES2/gl2.h>
    \\#include <GLES3/gl3.h>
    \\
;

const system_libs = [_][]const u8{ "EGL", "GLESv2" };
const font_libs = [_][]const u8{ "freetype2", "harfbuzz", "fontconfig" };
const render_files = [_][]const u8{
    "color.zig",
    "frame.zig",
    "font_types.zig",
    "fallback_font.zig",
    "atlas.zig",
    "grid.zig",
    "render.zig",
    "font.zig",
};

/// One module containing read-only copies of `src/render/*.zig` + `font.zig`
/// (same translate-c/pkg-config wiring as `src/render/build.zig`).
fn makeRenderBundle(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
) *std.Build.Module {
    const wf = b.addWriteFiles();
    for (render_files) |name| {
        _ = wf.addCopyFile(b.path(b.fmt("../../src/render/{s}", .{name})), name);
    }
    const root = wf.add("bundle.zig",
        \\pub const render = @import("render.zig");
        \\pub const font = @import("font.zig");
        \\
    );

    const tc = b.addTranslateC(.{
        .root_source_file = b.path("../../src/render/c_fonts.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const cflags = b.run(&(.{ "pkg-config", "--cflags-only-I" } ++ font_libs));
    var tokens = std.mem.tokenizeAny(u8, cflags, " \t\r\n");
    while (tokens.next()) |tok| {
        if (std.mem.startsWith(u8, tok, "-I") and tok.len > 2) {
            tc.addIncludePath(.{ .cwd_relative = tok[2..] });
        }
    }
    for (font_libs) |lib| tc.linkSystemLibrary(lib, .{});
    const c_fonts_mod = tc.createModule();

    const mod = b.createModule(.{
        .root_source_file = root,
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addImport("c_fonts", c_fonts_mod);
    for (font_libs) |lib| mod.linkSystemLibrary(lib, .{});
    return mod;
}

fn linkFontLibs(mod: *std.Build.Module) void {
    for (font_libs) |lib| mod.linkSystemLibrary(lib, .{ .use_pkg_config = .yes, .search_strategy = .paths_first });
}

fn addGlesSupport(
    b: *std.Build,
    mod: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
) void {
    const wf = b.addWriteFiles();
    const header = wf.add("a_gles_c_bindings.h", header_source);
    const tc = b.addTranslateC(.{
        .root_source_file = header,
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("c", tc.createModule());
    mod.link_libc = true;
    for (system_libs) |lib| {
        mod.linkSystemLibrary(lib, .{ .use_pkg_config = .yes, .search_strategy = .paths_first });
    }
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const bundle_mod = makeRenderBundle(b, target, optimize);

    // --- executable --------------------------------------------------------
    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    exe_mod.addImport("render_bundle", bundle_mod);
    addGlesSupport(b, exe_mod, target, optimize);
    linkFontLibs(exe_mod);
    const exe = b.addExecutable(.{ .name = "gpu-renderer-spike", .root_module = exe_mod });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run the GPU renderer spike");
    run_step.dependOn(&run_cmd.step);

    // --- tests (need EGL surfaceless + GLES, no DRM hardware) --------------
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_mod.addImport("render_bundle", bundle_mod);
    addGlesSupport(b, test_mod, target, optimize);
    linkFontLibs(test_mod);
    const unit_tests = b.addTest(.{ .root_module = test_mod });
    const run_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run GPU/CPU parity and API tests (EGL surfaceless)");
    test_step.dependOn(&run_tests.step);
}
