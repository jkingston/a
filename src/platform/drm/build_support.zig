//! Build-graph integration for the DRM/KMS backend.
//!
//! Zig 0.17 no longer accepts `@cImport` directly in source files; C bindings
//! are produced at build time with `std.Build.Step.TranslateC` and imported as
//! the module named "c". This file is the single place that knows how to do
//! that for `src/platform/drm/`.
//!
//! Consumers (the root build.zig, or the standalone build.zig next to this
//! file) only need:
//!
//!     const drm_build = @import("src/platform/drm/build_support.zig");
//!     drm_build.attach(b, module, target, optimize);
//!
//! where `module` is the module that contains (or imports) `device.zig`,
//! `output.zig`, `session.zig`, `egl.zig`, `gamma.zig`, and `probe.zig`.
//! No C source files are added to the repository; the include list below is
//! generated into the build cache as a header and translated to Zig.
//!
//! `attach` links the system libraries listed in SYSTEM_LIBS. The libraries
//! are consumed via translate-c output; `libudev` is intentionally NOT needed
//! (device discovery walks /dev/dri/card0..31 directly).

const std = @import("std");

/// Header glue that is translated to the Zig module named "c".
/// Kept as a Zig multiline string so the repository contains no C files.
pub const header_source: []const u8 =
    \\#include <stdint.h>
    \\#include <stddef.h>
    \\#include <stdlib.h>
    \\#include <string.h>
    \\#include <errno.h>
    \\#include <fcntl.h>
    \\#include <unistd.h>
    \\#include <time.h>
    \\#include <poll.h>
    \\#include <sys/mman.h>
    \\#include <sys/ioctl.h>
    \\#include <linux/kd.h>
    \\#include <linux/vt.h>
    \\#include <termios.h>
    \\#include <sys/stat.h>
    \\#include <xf86drm.h>
    \\#include <xf86drmMode.h>
    \\#include <drm_fourcc.h>
    \\#include <gbm.h>
    \\#include <EGL/egl.h>
    \\#include <EGL/eglext.h>
    \\#include <GLES2/gl2.h>
    \\#include <GLES3/gl3.h>
    \\#include <libseat.h>
    \\
;

/// System libraries linked into any module that uses the DRM backend.
/// Names are as accepted by pkg-config (libseat) / the linker (-lEGL, ...).
pub const SYSTEM_LIBS = [_][]const u8{
    "drm", // libdrm: xf86drm + xf86drmMode (drmMode*, atomic API, dumb buffers)
    "gbm", // Mesa GBM: gbm_device, gbm_surface, BO export
    "EGL", // EGL: GBM platform display, GLES context
    "GLESv2", // GLES2/3 entry points
    "libseat", // pkg-config libseat -> -lseat (Arch package "seatd")
};

/// Where libdrm keeps `drm.h` (xf86drm.h includes <drm.h>). Override with
/// `-Dlibdrm-include=...` or `attachWithIncludes` on exotic layouts.
pub const default_libdrm_include = "/usr/include/libdrm";

pub const AttachOptions = struct {
    libdrm_include: []const u8 = default_libdrm_include,
    /// Link libseat (set false for a build that only wants direct tty).
    seat: bool = true,
    /// Optional override of the module import name for the translated bindings.
    /// All backend sources import "c".
    c_module_name: []const u8 = "c",
};

/// Adds the translated C bindings module as `c` on `mod` and links the DRM,
/// GBM, EGL, GLES and libseat system libraries.
pub fn attach(
    b: *std.Build,
    mod: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
) void {
    attachWithOptions(b, mod, target, optimize, .{});
}

pub fn attachWithOptions(
    b: *std.Build,
    mod: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
    options: AttachOptions,
) void {
    const wf = b.addWriteFiles();
    const header = wf.add("a_drm_c_bindings.h", header_source);

    const tc = b.addTranslateC(.{
        .root_source_file = header,
        .target = target,
        .optimize = optimize,
    });
    // libdrm installs <drm.h> under /usr/include/libdrm on Arch and Fedora;
    // pkg-config --cflags libdrm carries the same -I.
    if (options.libdrm_include.len > 0) {
        tc.addSystemIncludePath(.{ .cwd_relative = options.libdrm_include });
    }
    const cmod = tc.createModule();
    mod.addImport(options.c_module_name, cmod);

    mod.link_libc = true;
    for (SYSTEM_LIBS) |lib| {
        if (!options.seat and std.mem.eql(u8, lib, "libseat")) continue;
        // Resolve headers/libs via pkg-config when available, falling back to
        // plain -l<name> in the default search paths.
        mod.linkSystemLibrary(lib, .{ .use_pkg_config = .yes, .search_strategy = .paths_first });
    }
}
