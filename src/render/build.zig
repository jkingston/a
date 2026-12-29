//! Standalone build for the renderer foundation (src/render only).
//!
//! The root project's build.zig is owned by the lead; this file lets the
//! renderer be tested/developed independently and doubles as a reference for
//! wiring the native font backend and the GPU renderer into the root build:
//!
//!   cd src/render
//!   mise exec -- zig build test-pure      # no system libraries needed
//!   mise exec -- zig build test-native    # needs FreeType/HarfBuzz/fontconfig
//!   mise exec -- zig build test-gpu       # Linux: EGL surfaceless + GLES3 (Mesa)
//!   mise exec -- zig build test           # pure + native (+ gpu on Linux)
//!   mise exec -- zig build demo -- out.ppm
//!
//! GPU tests need EGL/GLESv2 headers and libraries plus a GLES3-capable EGL
//! driver; with no /dev/dri use `LIBGL_ALWAYS_SOFTWARE=1` to run Mesa llvmpipe
//! through the surfaceless platform. On non-Linux targets GPU tests are skipped
//! automatically; pass `-Dgpu=false` / `-Dgpu=true` to override.
//!
//! Zig 0.17 removed `@cImport`, so C headers are consumed through
//! `addTranslateC` (translate-c) and linked with `linkSystemLibrary`; no C
//! source files are compiled.

const std = @import("std");

const font_libs = [_][]const u8{ "freetype2", "harfbuzz", "fontconfig" };
const font_headers = [_][]const u8{ "freetype2", "harfbuzz", "fontconfig" };

/// Header-only translate-c input for the GPU modules (`gles_renderer.zig`
/// imports this module as `c_gles`; tests also use the EGL declarations).
/// GLES/EGL headers come from the system (Mesa: `mesa` package on Arch).
const gles_header_source =
    \\#include <stdint.h>
    \\#include <stddef.h>
    \\#include <time.h>
    \\#include <EGL/egl.h>
    \\#include <EGL/eglext.h>
    \\#include <GLES2/gl2.h>
    \\#include <GLES3/gl3.h>
    \\
;

const gles_libs = [_][]const u8{ "EGL", "GLESv2" };

/// Attach the generated EGL/GLES3 translate-c bindings (imported as `c_gles`
/// by `gles_renderer.zig`, `gpu_offscreen.zig` and `gpu_bench.zig`) and link
/// `EGL` + `GLESv2` to `mod`. Call this from the root build for any module
/// whose source graph imports the GPU renderer; it is a no-op for non-Linux
/// targets only in the sense that the headers/libs must exist there (so guard
/// with a Linux check). No C source files are compiled.
pub fn attachGles(
    b: *std.Build,
    mod: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
) void {
    const wf = b.addWriteFiles();
    const gles_header = wf.add("a_gles_c_bindings.h", gles_header_source);
    const gles_tc = b.addTranslateC(.{
        .root_source_file = gles_header,
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("c_gles", gles_tc.createModule());
    mod.link_libc = true;
    for (gles_libs) |lib| mod.linkSystemLibrary(lib, .{});
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const gpu_enabled = b.option(
        bool,
        "gpu",
        "Build/link the GLES3 GPU renderer tests (default: true on Linux targets)",
    ) orelse (target.result.os.tag == .linux);

    // --- translate-c bindings for FreeType / fontconfig / HarfBuzz ---------
    const tc = b.addTranslateC(.{
        .root_source_file = b.path("c_fonts.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    // translate-c needs the same -I directories pkg-config reports.
    const cflags = b.run(&(.{ "pkg-config", "--cflags-only-I" } ++ font_headers));
    var tokens = std.mem.tokenizeAny(u8, cflags, " \t\r\n");
    while (tokens.next()) |tok| {
        if (std.mem.startsWith(u8, tok, "-I") and tok.len > 2) {
            tc.addIncludePath(.{ .cwd_relative = tok[2..] });
        }
    }
    for (font_libs) |lib| tc.linkSystemLibrary(lib, .{});
    const c_fonts_mod = tc.createModule();

    // --- pure-Zig renderer tests (no C, no system libraries) ---------------
    const pure_mod = b.createModule(.{
        .root_source_file = b.path("render.zig"),
        .target = target,
        .optimize = optimize,
    });
    const pure_tests = b.addTest(.{ .root_module = pure_mod });
    const run_pure_tests = b.addRunArtifact(pure_tests);
    const pure_step = b.step("test-pure", "Run pure-Zig renderer tests (no system libraries)");
    pure_step.dependOn(&run_pure_tests.step);

    // --- native font tests (FreeType + HarfBuzz + fontconfig) --------------
    const native_mod = b.createModule(.{
        .root_source_file = b.path("font.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    native_mod.addImport("c_fonts", c_fonts_mod);
    for (font_libs) |lib| native_mod.linkSystemLibrary(lib, .{});
    const native_tests = b.addTest(.{ .root_module = native_mod });
    const run_native_tests = b.addRunArtifact(native_tests);
    const native_step = b.step("test-native", "Run native font tests (needs FreeType, HarfBuzz, fontconfig)");
    native_step.dependOn(&run_native_tests.step);

    // --- default `test` runs pure and native (+ gpu on Linux) --------------
    const test_step = b.step("test", "Run pure and native renderer tests (+ GPU tests on Linux)");
    test_step.dependOn(&run_pure_tests.step);
    test_step.dependOn(&run_native_tests.step);

    // --- GPU renderer tests + benchmark: offscreen EGL surfaceless + GLES3 --
    if (gpu_enabled) {
        const gpu_mod = b.createModule(.{
            .root_source_file = b.path("gpu_tests.zig"),
            .target = target,
            .optimize = optimize,
        });
        attachGles(b, gpu_mod, target, optimize);
        gpu_mod.addImport("c_fonts", c_fonts_mod);
        for (font_libs) |lib| gpu_mod.linkSystemLibrary(lib, .{});

        // Importing font.zig into this module also pulls in its unit tests,
        // which assume the host has the project's default Nerd Font installed.
        // Filter to the GPU tests so `test-gpu` only depends on a GLES3 stack.
        const gpu_tests = b.addTest(.{
            .root_module = gpu_mod,
            .filters = &.{ "GLES3", "graphemes", "atlas sync", "empty list" },
        });
        const run_gpu_tests = b.addRunArtifact(gpu_tests);
        const gpu_step = b.step("test-gpu", "Run GLES3 GPU renderer tests offscreen (needs EGL/GLESv2 + GLES3 driver)");
        gpu_step.dependOn(&run_gpu_tests.step);
        test_step.dependOn(&run_gpu_tests.step);

        // Benchmark executable: emit / GL submit / glFinish timings for the
        // production GlesRenderer on the offscreen EGL target.
        const bench_mod = b.createModule(.{
            .root_source_file = b.path("gpu_bench.zig"),
            .target = target,
            .optimize = optimize,
        });
        attachGles(b, bench_mod, target, optimize);
        bench_mod.addImport("c_fonts", c_fonts_mod);
        for (font_libs) |lib| bench_mod.linkSystemLibrary(lib, .{});
        const bench_exe = b.addExecutable(.{ .name = "render-gpu-bench", .root_module = bench_mod });
        const run_bench = b.addRunArtifact(bench_exe);
        run_bench.addPassthruArgs();
        const bench_step = b.step("bench-gpu", "Benchmark the GLES3 renderer offscreen: zig build bench-gpu -- [--cols 80 --rows 24 --native --frames 120]");
        bench_step.dependOn(&run_bench.step);
    }

    // --- demo: render the test card to a PPM image -------------------------
    const demo_mod = b.createModule(.{
        .root_source_file = b.path("demo.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    demo_mod.addImport("c_fonts", c_fonts_mod);
    for (font_libs) |lib| demo_mod.linkSystemLibrary(lib, .{});
    const demo_exe = b.addExecutable(.{ .name = "render-demo", .root_module = demo_mod });
    const run_demo = b.addRunArtifact(demo_exe);
    run_demo.addPassthruArgs();
    const demo_step = b.step("demo", "Render the test card to a PPM file: zig build demo -- out.ppm [family]");
    demo_step.dependOn(&run_demo.step);
}
