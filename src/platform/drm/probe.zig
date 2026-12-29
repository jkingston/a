//! a-drm-probe: Linux DRM/KMS backend probe and demo tool.
//!
//! Default (read-only):
//!   a-drm-probe [--device /dev/dri/cardN] [--connector ID] [--crtc ID]
//!     Prints driver/caps, every connector and its modes, encoders, CRTCs with
//!     atomic/legacy gamma info, planes, and the selected target. Does not
//!     change modes. Exit 0 if a connected connector + CRTC was selected.
//!
//! Demo (modesets, then cleanly restores the CRTC):
//!   a-drm-probe --present [--frames N] [--hold-ms MS] [--gamma K]
//!                        [--legacy] [--seat] [--connector ID] [--crtc ID]
//!   a-drm-probe --egl     [same options] [--gles 2|3]
//!     --present : double-buffered dumb buffers, cycles bars/gradient/solid.
//!     --egl     : GBM + EGL + GLES3 presenter; clears the framebuffer via GL
//!                 and presents via AddFB2 + page flip (the terminal renderer
//!                 itself lives in src/render/gles_renderer.zig).
//!     --gamma K : apply Kelvin LUT after modeset, read back and verify.
//!     --legacy  : do not use atomic modeset/flips (legacy SetCrtc/PageFlip).
//!     --seat    : acquire the DRM fd through libseat (falls back to direct
//!                 tty if no seat manager is running).
//!
//! Arguments are read from /proc/self/cmdline (Linux-only tool) so the code
//! does not depend on std.process argument helpers that move between Zig
//! snapshots.

const std = @import("std");
const c = @import("c");
const device = @import("device.zig");
const output = @import("output.zig");
const session = @import("session.zig");
const egl = @import("egl.zig");
const gamma = @import("gamma.zig");
const pattern = @import("pattern.zig");

const Options = struct {
    device_path: ?[]const u8 = null,
    connector_id: ?u32 = null,
    crtc_id: ?u32 = null,
    use_seat: bool = false,
    present: bool = false,
    use_egl: bool = false,
    force_legacy: bool = false,
    gamma_kelvin: ?f64 = null,
    frames: usize = 3,
    hold_ms: u32 = 2000,
    gles_major: u8 = 3,
};

fn usage() void {
    const out = device.Log{ .fd = 1 };
    out.print(
        \\a-drm-probe — DRM/KMS probe and modeset demo for `a`
        \\
        \\Usage:
        \\  a-drm-probe [probe options]
        \\  a-drm-probe --present [demo options]
        \\  a-drm-probe --egl [demo options] [--gles 2|3]
        \\
        \\Probe options:
        \\  --device PATH     open this DRM node (default: first KMS /dev/dri/card*)
        \\  --connector ID    select this connector id instead of the first connected
        \\  --crtc ID         select this CRTC id instead of the encoder-preferred one
        \\  --seat            acquire the device through libseat (auto/direct fallback)
        \\  --legacy          force legacy SetCrtc/PageFlip instead of atomic
        \\  --present         modeset and present CPU-drawn test patterns, then restore
        \\  --egl             modeset and present via GBM+EGL+GLES (GL clear), then restore
        \\  --gles 2|3        GLES major version to request for --egl (default 3)
        \\  --frames N        frames to present (default 3)
        \\  --hold-ms MS      hold final frame before restoring (default 2000)
        \\  --gamma K         after modeset: apply K Kelvin, read back + verify LUT
        \\  --help, -h        show this help
        \\
    , .{});
}

fn runProbeOne(dev_path: []const u8, select: device.SelectOptions, out: device.Log, err_out: device.Log) struct { opened: bool, kms: bool, ok: bool } {
    var dev = device.Device.openPath(dev_path) catch |err| {
        err_out.print("error: {s}: {s}\n", .{ dev_path, @errorName(err) });
        return .{ .opened = false, .kms = false, .ok = false };
    };
    defer dev.close();

    const summary = device.probeCard(dev.fd, dev.path(), out, select) catch |err| {
        err_out.print("error: probe {s}: {s}\n", .{ dev_path, @errorName(err) });
        return .{ .opened = true, .kms = false, .ok = false };
    };
    return .{ .opened = true, .kms = summary.kms, .ok = summary.kms and summary.target != null };
}

fn runProbeOnly(opts: Options, out: device.Log, err_out: device.Log) u8 {
    const select: device.SelectOptions = .{ .connector_id = opts.connector_id, .crtc_id = opts.crtc_id };

    if (opts.device_path) |p| {
        const r = runProbeOne(p, select, out, err_out);
        return if (r.ok) 0 else 1;
    }

    var pbuf: [64]u8 = undefined;
    var any_opened = false;
    var any_kms = false;
    var any_ok = false;
    for (0..32) |i| {
        const p = std.fmt.bufPrint(&pbuf, "/dev/dri/card{d}", .{i}) catch continue;
        // Skip nodes that do not exist silently; report other open errors.
        var z: [64]u8 = undefined;
        @memcpy(z[0..p.len], p);
        z[p.len] = 0;
        if (c.access(@ptrCast(&z), c.F_OK) != 0) continue;

        const r = runProbeOne(p, select, out, err_out);
        any_opened = any_opened or r.opened;
        any_kms = any_kms or r.kms;
        any_ok = any_ok or r.ok;
    }

    if (!any_opened) {
        err_out.print("error: no /dev/dri/card* device could be opened (need video/render access or root)\n", .{});
        return 2;
    }
    if (!any_kms) {
        err_out.print("error: no KMS-capable DRM device found\n", .{});
        return 1;
    }
    if (!any_ok) {
        err_out.print("warning: no connected connector with a usable CRTC was found\n", .{});
        return 1;
    }
    return 0;
}

// --- demo / modeset path ---------------------------------------------------

const Demo = struct {
    path_buf: [64]u8 = undefined,
    path_len: usize = 0,
    sess: ?*session.Session = null,
    handle: session.DeviceHandle = .{},
    enable_count: u32 = 0,
    disable_count: u32 = 0,
    open_err: bool = false,

    fn path(self: *const Demo) []const u8 {
        return self.path_buf[0..self.path_len];
    }
};

fn demoOnEnable(ctx: ?*anyopaque) void {
    const d: *Demo = @ptrCast(@alignCast(ctx.?));
    d.enable_count += 1;
    if (d.sess) |s| {
        s.openDevice(d.path(), &d.handle) catch {
            d.open_err = true;
        };
    }
}

fn demoOnDisable(ctx: ?*anyopaque) void {
    const d: *Demo = @ptrCast(@alignCast(ctx.?));
    d.disable_count += 1;
    if (d.sess) |s| s.closeDevice(&d.handle);
}

fn runDemo(allocator: std.mem.Allocator, opts: Options, out: device.Log, err_out: device.Log) u8 {
    // Resolve the DRM node.
    var path_buf: [64]u8 = undefined;
    var path: []const u8 = undefined;
    if (opts.device_path) |p| {
        if (p.len > path_buf.len) {
            err_out.print("error: device path too long\n", .{});
            return 64;
        }
        path = p;
    } else {
        var probe_dev = device.Device.openFirst() catch |err| {
            err_out.print("error: no usable /dev/dri/card* ({s})\n", .{@errorName(err)});
            return 2;
        };
        const n = probe_dev.path().len;
        @memcpy(path_buf[0..n], probe_dev.path());
        path = path_buf[0..n];
        probe_dev.close();
    }

    var demo: Demo = .{};
    @memcpy(demo.path_buf[0..path.len], path);
    demo.path_len = path.len;

    var sess: session.Session = undefined;
    demo.sess = &sess;
    const backend: session.Backend = if (opts.use_seat) .auto else .direct;
    sess.init(backend, .{ .ctx = &demo, .on_enable = demoOnEnable, .on_disable = demoOnDisable }) catch |err| {
        err_out.print("error: session init ({s}) failed: {s}\n", .{ @tagName(backend), @errorName(err) });
        return 1;
    };
    defer sess.deinit();

    if (!demo.handle.valid()) {
        err_out.print("error: could not acquire {s} via {s} session ({s})\n", .{
            path,
            @tagName(backend),
            if (demo.open_err) "open failed" else "seat inactive",
        });
        return 1;
    }
    defer sess.closeDevice(&demo.handle);

    const fd = demo.handle.fd;
    out.print("session: backend={s} seat={s} fd={d} ({s})\n", .{ @tagName(backend), sess.seatName(), fd, path });

    var outdev: output.Output = undefined;
    const out_config: output.Config = .{
        .connector_id = opts.connector_id,
        .crtc_id = opts.crtc_id,
        .prefer_atomic = !opts.force_legacy,
        .allow_legacy_fallback = true,
        .initial_fill = .bars,
    };
    outdev.init(allocator, fd, out_config) catch |err| {
        err_out.print("error: output init failed: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer outdev.deinit();

    const t = &outdev.target;
    out.print("modeset: backend={s} connector={d} ({s}-{d}) crtc={d} (index {d}) plane={d} mode={s} {d}x{d}@{d}Hz\n", .{
        @tagName(outdev.backend),
        t.connector_id,
        t.connectorTypeLabel(),
        t.connector_type_id,
        t.crtc_id,
        t.crtc_index,
        t.plane_id,
        device.modeName(&outdev.mode),
        outdev.width,
        outdev.height,
        t.refresh(),
    });
    out.print("gamma-caps: atomic-lut={} lut-size={d} legacy-size={d} ({s})\n", .{
        outdev.gamma_caps.hasAtomic(),
        outdev.gamma_caps.gamma_lut_size,
        outdev.gamma_caps.legacy_gamma_size,
        outdev.gamma_caps.summary(),
    });

    // Apply + verify gamma after modeset (the CRTC must be active).
    // --legacy selects the legacy drmModeCrtcSetGamma path; otherwise the
    // atomic GAMMA_LUT blob is preferred when available.
    const gamma_mode: gamma.ApplyMode = if (opts.force_legacy) .legacy else .auto;
    var gamma_applied = false;
    if (opts.gamma_kelvin) |kelvin| {
        if (outdev.verifyGamma(kelvin, gamma_mode, 1)) |res| {
            out.print("gamma: kelvin={d:.0} transport={s} size={d} max_diff={d} matched={}\n", .{
                res.kelvin, @tagName(res.transport), res.size, res.max_diff, res.matched,
            });
            gamma_applied = true;
        } else |err| {
            err_out.print("error: gamma apply/verify failed: {s}\n", .{@errorName(err)});
            return 1;
        }
    }

    if (opts.use_egl) {
        var presenter: egl.Presenter = undefined;
        presenter.init(allocator, fd, outdev.width, outdev.height, opts.gles_major) catch |err| {
            err_out.print("error: GBM/EGL init failed: {s}\n", .{@errorName(err)});
            return 1;
        };
        out.print("egl: GLES{d} | GL_VERSION: {s} | GL_RENDERER: {s}\n", .{
            presenter.gles_major, presenter.glVersion(), presenter.glRenderer(),
        });

        // The probe only exercises the presenter: clear the GBM back buffer
        // through GL and swap/flip. The terminal GPU renderer
        // (src/render/gles_renderer.zig) draws into the same default
        // framebuffer between beginFrame() and present().
        const clear_colors = [_]u32{ 0x102040, 0x204060, 0x306080 };
        var frames: usize = 0;
        while (frames < opts.frames) : (frames += 1) {
            const rgb = clear_colors[frames % clear_colors.len];
            presenter.beginFrame();
            c.glDisable(@intCast(c.GL_SCISSOR_TEST));
            c.glClearColor(
                @as(f32, @floatFromInt((rgb >> 16) & 0xFF)) / 255.0,
                @as(f32, @floatFromInt((rgb >> 8) & 0xFF)) / 255.0,
                @as(f32, @floatFromInt(rgb & 0xFF)) / 255.0,
                1.0,
            );
            c.glClear(@intCast(c.GL_COLOR_BUFFER_BIT));
            presenter.present(&outdev) catch |err| {
                err_out.print("error: EGL present failed at frame {d}: {s}\n", .{ frames, @errorName(err) });
                outdev.deinit();
                presenter.deinit();
                return 1;
            };
        }
        out.print("egl: presented {d} frame(s), holding {d} ms\n", .{ presenter.frames, opts.hold_ms });
        if (opts.hold_ms > 0) _ = c.usleep(opts.hold_ms * 1000);

        if (gamma_applied) _ = outdev.setGamma(gamma.neutral_kelvin, .auto) catch {};
        // Teardown order: restore/disable CRTC first, then release BOs/EGL/GBM.
        outdev.deinit();
        presenter.deinit();
    } else {
        var frames: usize = 0;
        while (frames < opts.frames) : (frames += 1) {
            const f = pattern.demoFill(frames);
            outdev.present(f.kind, f.color) catch |err| {
                err_out.print("error: present failed at frame {d}: {s}\n", .{ frames, @errorName(err) });
                return 1;
            };
        }
        out.print("present: {d} page flip(s) via {s}, holding {d} ms\n", .{
            opts.frames, @tagName(outdev.backend), opts.hold_ms,
        });
        if (opts.hold_ms > 0) _ = c.usleep(opts.hold_ms * 1000);

        if (gamma_applied) _ = outdev.setGamma(gamma.neutral_kelvin, .auto) catch {};
        outdev.deinit();
    }

    out.print("cleanup: CRTC restored, framebuffers released\n", .{});
    return 0;
}

// --- argument parsing ------------------------------------------------------

fn readCmdline(buf: []u8) usize {
    const fd = c.open("/proc/self/cmdline", c.O_RDONLY | c.O_CLOEXEC);
    if (fd < 0) return 0;
    defer _ = c.close(fd);
    var total: usize = 0;
    while (total < buf.len) {
        const n = c.read(fd, buf.ptr + total, buf.len - total);
        if (n <= 0) break;
        total += @intCast(n);
    }
    return total;
}

fn parseU32(s: []const u8) ?u32 {
    return std.fmt.parseInt(u32, s, 0) catch null;
}

fn parseUsize(s: []const u8) ?usize {
    return std.fmt.parseInt(usize, s, 10) catch null;
}

fn parseF64(s: []const u8) ?f64 {
    return std.fmt.parseFloat(f64, s) catch null;
}

fn parseArgs(argv: []const []const u8, opts: *Options, err_out: device.Log) bool {
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        const need = struct {
            fn value(list: []const []const u8, idx: *usize) ?[]const u8 {
                if (idx.* + 1 >= list.len) return null;
                idx.* += 1;
                return list[idx.*];
            }
        };

        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            usage();
            std.process.exit(0);
        } else if (std.mem.eql(u8, a, "--device")) {
            const v = need.value(argv, &i) orelse {
                err_out.print("error: --device needs a path\n", .{});
                return false;
            };
            opts.device_path = v;
        } else if (std.mem.eql(u8, a, "--connector")) {
            const v = need.value(argv, &i) orelse {
                err_out.print("error: --connector needs an id\n", .{});
                return false;
            };
            opts.connector_id = parseU32(v) orelse {
                err_out.print("error: bad connector id: {s}\n", .{v});
                return false;
            };
        } else if (std.mem.eql(u8, a, "--crtc")) {
            const v = need.value(argv, &i) orelse {
                err_out.print("error: --crtc needs an id\n", .{});
                return false;
            };
            opts.crtc_id = parseU32(v) orelse {
                err_out.print("error: bad crtc id: {s}\n", .{v});
                return false;
            };
        } else if (std.mem.eql(u8, a, "--seat")) {
            opts.use_seat = true;
        } else if (std.mem.eql(u8, a, "--present")) {
            opts.present = true;
        } else if (std.mem.eql(u8, a, "--egl")) {
            opts.use_egl = true;
            opts.present = true;
        } else if (std.mem.eql(u8, a, "--legacy")) {
            opts.force_legacy = true;
        } else if (std.mem.eql(u8, a, "--gamma")) {
            const v = need.value(argv, &i) orelse {
                err_out.print("error: --gamma needs a Kelvin value\n", .{});
                return false;
            };
            opts.gamma_kelvin = parseF64(v) orelse {
                err_out.print("error: bad Kelvin value: {s}\n", .{v});
                return false;
            };
            opts.present = true;
        } else if (std.mem.eql(u8, a, "--frames")) {
            const v = need.value(argv, &i) orelse {
                err_out.print("error: --frames needs a count\n", .{});
                return false;
            };
            opts.frames = parseUsize(v) orelse {
                err_out.print("error: bad frame count: {s}\n", .{v});
                return false;
            };
            if (opts.frames == 0) opts.frames = 1;
        } else if (std.mem.eql(u8, a, "--hold-ms")) {
            const v = need.value(argv, &i) orelse {
                err_out.print("error: --hold-ms needs milliseconds\n", .{});
                return false;
            };
            opts.hold_ms = parseU32(v) orelse {
                err_out.print("error: bad hold time: {s}\n", .{v});
                return false;
            };
        } else if (std.mem.eql(u8, a, "--gles")) {
            const v = need.value(argv, &i) orelse {
                err_out.print("error: --gles needs 2 or 3\n", .{});
                return false;
            };
            const major = parseU32(v) orelse 0;
            if (major != 2 and major != 3) {
                err_out.print("error: --gles expects 2 or 3\n", .{});
                return false;
            }
            opts.gles_major = @intCast(major);
        } else {
            err_out.print("error: unknown argument: {s}\n", .{a});
            usage();
            return false;
        }
    }
    return true;
}

pub fn main() void {
    const allocator = std.heap.page_allocator;
    const out = device.Log{ .fd = 1 };
    const err_out = device.Log{ .fd = 2 };

    var cmdbuf: [4096]u8 = undefined;
    const cmd_len = readCmdline(&cmdbuf);

    var argv_buf: [64][]const u8 = undefined;
    var argv_len: usize = 0;
    var it = std.mem.splitScalar(u8, cmdbuf[0..cmd_len], 0);
    var skipped_prog = false;
    while (it.next()) |arg| {
        if (arg.len == 0) continue;
        if (!skipped_prog) {
            skipped_prog = true;
            continue;
        }
        if (argv_len >= argv_buf.len) break;
        argv_buf[argv_len] = arg;
        argv_len += 1;
    }

    var opts: Options = .{};
    if (!parseArgs(argv_buf[0..argv_len], &opts, err_out)) {
        std.process.exit(64);
    }

    const code: u8 = if (opts.present)
        runDemo(allocator, opts, out, err_out)
    else
        runProbeOnly(opts, out, err_out);

    if (code != 0) std.process.exit(code);
}
