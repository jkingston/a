const std = @import("std");
const drm_build = @import("src/platform/drm/build_support.zig");
const vt_build = @import("src/vt/build_support.zig");
const render_build = @import("src/render/build.zig");

const font_libs = [_][]const u8{ "freetype2", "harfbuzz", "fontconfig" };
const font_headers = [_][]const u8{ "freetype2", "harfbuzz", "fontconfig" };

/// Attach translate-c bindings for FreeType/HarfBuzz/fontconfig to `mod`.
/// The repository contains no C implementation; translate-c only translates
/// the system headers into an importable Zig module.
fn wireFonts(b: *std.Build, mod: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize) void {
    const tc = b.addTranslateC(.{
        .root_source_file = b.path("src/render/c_fonts.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const cflags = b.run(&(.{ "pkg-config", "--cflags-only-I" } ++ font_headers));
    var tokens = std.mem.tokenizeAny(u8, cflags, " \t\r\n");
    while (tokens.next()) |tok| {
        if (std.mem.startsWith(u8, tok, "-I") and tok.len > 2) {
            tc.addIncludePath(.{ .cwd_relative = tok[2..] });
        }
    }
    for (font_libs) |lib| tc.linkSystemLibrary(lib, .{});
    mod.addImport("c_fonts", tc.createModule());
    mod.link_libc = true;
    for (font_libs) |lib| mod.linkSystemLibrary(lib, .{});
}

fn wirePng(b: *std.Build, mod: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize) void {
    const wf = b.addWriteFiles();
    const header = wf.add("a_png_bindings.h", "#include <stdint.h>\n#include <stddef.h>\n#include <png.h>\n");
    const tc = b.addTranslateC(.{
        .root_source_file = header,
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const cflags = b.run(&.{ "pkg-config", "--cflags-only-I", "libpng" });
    var tokens = std.mem.tokenizeAny(u8, cflags, " \t\r\n");
    while (tokens.next()) |tok| {
        if (std.mem.startsWith(u8, tok, "-I") and tok.len > 2) {
            tc.addIncludePath(.{ .cwd_relative = tok[2..] });
        }
    }
    mod.addImport("c_png", tc.createModule());
    mod.link_libc = true;
    mod.linkSystemLibrary("libpng", .{ .use_pkg_config = .yes, .search_strategy = .paths_first });
}

fn wireLinuxInput(b: *std.Build, mod: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize) void {
    if (target.result.os.tag != .linux) return;
    const tc = b.addTranslateC(.{
        .root_source_file = b.path("src/input/c_deps.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addImport("c_deps", tc.createModule());
    mod.link_libc = true;
    mod.linkSystemLibrary("input", .{});
    mod.linkSystemLibrary("libudev", .{});
    mod.linkSystemLibrary("xkbcommon", .{});
}

fn wireLinuxSystem(b: *std.Build, mod: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize) void {
    if (target.result.os.tag != .linux) return;
    const tc = b.addTranslateC(.{
        .root_source_file = b.path("src/platform/linux/c_system.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addImport("c_system", tc.createModule());
    mod.link_libc = true;
    mod.linkSystemLibrary("pam", .{});
    mod.linkSystemLibrary("crypt", .{});
    mod.linkSystemLibrary("keyutils", .{});
    mod.linkSystemLibrary("libsystemd", .{ .use_pkg_config = .force, .search_strategy = .paths_first });
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const is_linux = target.result.os.tag == .linux;
    const ghostty_prefix = b.option(
        []const u8,
        "ghostty-prefix",
        "Link an installed libghostty-vt prefix (include/ + lib/) instead of the Zig dependency",
    );

    // --- library module ---------------------------------------------------
    const mod = b.addModule("a", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    wireFonts(b, mod, target, optimize);
    wirePng(b, mod, target, optimize);
    wireLinuxInput(b, mod, target, optimize);
    vt_build.attachWithOptions(b, mod, target, optimize, .{ .ghostty_prefix = ghostty_prefix });
    if (is_linux) {
        render_build.attachGles(b, mod, target, optimize);
        drm_build.attach(b, mod, target, optimize);
        wireLinuxSystem(b, mod, target, optimize);
    }

    // --- executables ------------------------------------------------------
    const exe = b.addExecutable(.{
        .name = "a",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "a", .module = mod }},
        }),
    });
    b.installArtifact(exe);

    const ctl = b.addExecutable(.{
        .name = "actl",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/ctl_main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "a", .module = mod }},
        }),
    });
    b.installArtifact(ctl);

    // --- tests ------------------------------------------------------------
    const test_step = b.step("test", "Run unit tests for all modules");

    const vt_mod = b.createModule(.{
        .root_source_file = b.path("src/vt/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    vt_build.attachWithOptions(b, vt_mod, target, optimize, .{ .ghostty_prefix = ghostty_prefix });
    const vt_tests = b.addTest(.{ .root_module = vt_mod });
    test_step.dependOn(&b.addRunArtifact(vt_tests).step);

    const png_mod = b.createModule(.{
        .root_source_file = b.path("src/png_decode.zig"),
        .target = target,
        .optimize = optimize,
    });
    wirePng(b, png_mod, target, optimize);
    vt_build.attachWithOptions(b, png_mod, target, optimize, .{ .ghostty_prefix = ghostty_prefix });
    const png_tests = b.addTest(.{ .root_module = png_mod });
    test_step.dependOn(&b.addRunArtifact(png_tests).step);

    const core_mod = b.createModule(.{
        .root_source_file = b.path("src/core/test_root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const core_tests = b.addTest(.{ .root_module = core_mod });
    test_step.dependOn(&b.addRunArtifact(core_tests).step);

    const render_pure_mod = b.createModule(.{
        .root_source_file = b.path("src/render/render.zig"),
        .target = target,
        .optimize = optimize,
    });
    const render_pure_tests = b.addTest(.{ .root_module = render_pure_mod });
    test_step.dependOn(&b.addRunArtifact(render_pure_tests).step);

    const render_native_mod = b.createModule(.{
        .root_source_file = b.path("src/render/font.zig"),
        .target = target,
        .optimize = optimize,
    });
    wireFonts(b, render_native_mod, target, optimize);
    const render_native_tests = b.addTest(.{ .root_module = render_native_mod });
    test_step.dependOn(&b.addRunArtifact(render_native_tests).step);

    const input_mod = b.createModule(.{
        .root_source_file = b.path("src/input/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    wireLinuxInput(b, input_mod, target, optimize);
    const input_tests = b.addTest(.{ .root_module = input_mod });
    test_step.dependOn(&b.addRunArtifact(input_tests).step);

    if (is_linux) {
        const gpu_mod = b.createModule(.{
            .root_source_file = b.path("src/render/gpu_tests.zig"),
            .target = target,
            .optimize = optimize,
        });
        wireFonts(b, gpu_mod, target, optimize);
        render_build.attachGles(b, gpu_mod, target, optimize);
        const gpu_tests = b.addTest(.{
            .root_module = gpu_mod,
            .filters = &.{ "GLES3", "graphemes", "atlas sync", "empty list" },
        });
        test_step.dependOn(&b.addRunArtifact(gpu_tests).step);

        const drm_pure_mod = b.createModule(.{
            .root_source_file = b.path("src/platform/drm/tests.zig"),
            .target = target,
            .optimize = optimize,
        });
        const drm_pure_tests = b.addTest(.{ .root_module = drm_pure_mod });
        test_step.dependOn(&b.addRunArtifact(drm_pure_tests).step);

        const drm_check_mod = b.createModule(.{
            .root_source_file = b.path("src/platform/drm/check.zig"),
            .target = target,
            .optimize = optimize,
        });
        drm_build.attach(b, drm_check_mod, target, optimize);
        const drm_check_tests = b.addTest(.{ .root_module = drm_check_mod });
        test_step.dependOn(&b.addRunArtifact(drm_check_tests).step);
    }

    // --- run --------------------------------------------------------------
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run a");
    run_step.dependOn(&run_cmd.step);
}
