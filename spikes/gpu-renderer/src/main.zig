//! CLI for the GPU renderer spike.
//!
//!   gpu-renderer-spike info
//!   gpu-renderer-spike verify [--api es3|es2|all] [--tol 0|1]
//!   gpu-renderer-spike demo [--api es3|es2|cpu] [--cols 80 --rows 24]
//!                           [--width W --height H] [--atlas 1024] [--out file.ppm]
//!   gpu-renderer-spike bench [--api es3|es2|cpu|all] [--cols 80 --rows 24]
//!                            [--frames 120] [--warmup 15]
//!
//! Linux + EGL surfaceless (Mesa). Works on llvmpipe with no /dev/dri:
//!   LIBGL_ALWAYS_SOFTWARE=1 ./zig-out/bin/gpu-renderer-spike verify

const std = @import("std");
const c = @import("c");
const render = @import("render_bridge.zig").render;
const util = @import("util.zig");
const harness = @import("harness.zig");
const rl = @import("render_list.zig");
const bench = @import("bench.zig");
const native_font = @import("render_bridge.zig").native_font;
const egl_ctx = @import("egl_ctx.zig");

const Api = egl_ctx.Api;

const help_text =
    \\gpu-renderer-spike — GPU glyph-atlas terminal renderer spike (EGL surfaceless)
    \\
    \\usage:
    \\  gpu-renderer-spike info
    \\  gpu-renderer-spike verify [--api es3|es2|all] [--tol 1] [--atlas 1024]
    \\                            [--no-native] [--family "DejaVu Sans Mono"] [--size 14]
    \\  gpu-renderer-spike demo [--api es3|es2|cpu] [--cols 80] [--rows 24]
    \\                          [--width W] [--height H] [--atlas 1024] [--native]
    \\                          [--family F] [--size PX] [--out FILE.ppm] [--cpu-out FILE.ppm]
    \\  gpu-renderer-spike bench [--api es3|es2|cpu|all] [--cols 80] [--rows 24]
    \\                           [--frames 120] [--warmup 15] [--atlas 1024] [--native]
    \\                           [--family F] [--size PX]
    \\
    \\commands:
    \\  info    EGL/GLES version, renderer, limits, relevant extensions (ES3 and ES2)
    \\  verify  pixel parity vs src/render grid.render (FallbackFont + native font)
    \\  demo    render the terminal test card to a PPM (GPU and/or CPU)
    \\  bench   emit/submit/finish timings, upload bytes, GPU memory estimate
    \\
    \\environment:
    \\  LIBGL_ALWAYS_SOFTWARE=1         force Mesa llvmpipe
    \\  MESA_GLES_VERSION_OVERRIDE=2.0  make --api es2 run on a true ES 2.0 context
    \\
;

fn parseU32(s: []const u8) ?u32 {
    return std.fmt.parseInt(u32, s, 10) catch null;
}

fn parseUsize(s: []const u8) ?usize {
    return std.fmt.parseInt(usize, s, 10) catch null;
}

fn parseApiArg(args: []const []const u8, default_all: bool) ?[2]?Api {
    const v = util.argValue(args, "--api") orelse {
        if (default_all) return .{ null, null };
        return .{ .gles3, null };
    };
    if (std.mem.eql(u8, v, "all")) return .{ null, null };
    if (Api.parse(v)) |a| return .{ a, null };
    return null;
}

fn cmdInfo(allocator: std.mem.Allocator) !u8 {
    var any_ok = false;
    for ([_]Api{ .gles3, .gles2 }) |api| {
        std.debug.print("\n== EGL/GLES info: requesting {s} context ==\n", .{api.label()});
        var off = egl_ctx.Offscreen.init(allocator, api, 64, 64) catch |err| {
            std.debug.print("  FAILED: {s}\n", .{@errorName(err)});
            continue;
        };
        defer off.deinit();
        any_ok = true;
        var max_tex: c.GLint = 0;
        var max_attribs: c.GLint = 0;
        var max_units: c.GLint = 0;
        c.glGetIntegerv(@intCast(c.GL_MAX_TEXTURE_SIZE), &max_tex);
        c.glGetIntegerv(@intCast(c.GL_MAX_VERTEX_ATTRIBS), &max_attribs);
        c.glGetIntegerv(@intCast(c.GL_MAX_TEXTURE_IMAGE_UNITS), &max_units);
        std.debug.print(
            \\  {s}
            \\  GL_VERSION:  {s}
            \\  GL_RENDERER: {s}
            \\  GL_VENDOR:   {s}
            \\  GLSL:        {s}
            \\  extensions:  {d}
            \\  GL_MAX_TEXTURE_SIZE={d} GL_MAX_VERTEX_ATTRIBS={d} GL_MAX_TEXTURE_IMAGE_UNITS={d}
            \\  GL_OES_element_index_uint:      {s}
            \\  GL_EXT_instanced_arrays:        {s}
            \\  GL_ANGLE_instanced_arrays:      {s}
            \\  GL_EXT_draw_instanced:          {s}
            \\  GL_OES_mapbuffer:               {s}
            \\  GL_EXT_texture_rg:              {s}
            \\  GL_EXT_sRGB:                    {s}
            \\  GL_OES_surfaceless_context:     {s}
            \\
        , .{
            off.eglVersion(),
            off.glVersion(),
            off.glRenderer(),
            off.glVendor(),
            off.glslVersion(),
            off.extensionCount(),
            max_tex,
            max_attribs,
            max_units,
            @as([]const u8, if (off.hasExtension("GL_OES_element_index_uint")) "yes" else "no"),
            @as([]const u8, if (off.hasExtension("GL_EXT_instanced_arrays")) "yes" else "no"),
            @as([]const u8, if (off.hasExtension("GL_ANGLE_instanced_arrays")) "yes" else "no"),
            @as([]const u8, if (off.hasExtension("GL_EXT_draw_instanced")) "yes" else "no"),
            @as([]const u8, if (off.hasExtension("GL_OES_mapbuffer")) "yes" else "no"),
            @as([]const u8, if (off.hasExtension("GL_EXT_texture_rg")) "yes" else "no"),
            @as([]const u8, if (off.hasExtension("GL_EXT_sRGB")) "yes" else "no"),
            @as([]const u8, if (off.hasExtension("GL_OES_surfaceless_context")) "yes" else "no"),
        });
    }
    return if (any_ok) 0 else 1;
}

fn printVerifySummary(sum: *harness.VerifySummary, tol: u8) bool {
    if (sum.font_desc_len > 0) std.debug.print("  font: {s}\n", .{sum.fontDesc()});
    for (sum.reports.items) |r| {
        std.debug.print(
            "  {s:<42} quads={d:<5} (solid {d:<4} glyph {d:<5}) atlas_up={d:<6} B{s}  mismatched={d:<5} maxdiff={d}\n",
            .{
                r.name,
                r.quads,
                r.solid,
                r.glyphs,
                r.atlas_bytes,
                if (r.atlas_full) " FULL" else "",
                r.diff.mismatched_pixels,
                r.diff.max_channel_diff,
            },
        );
    }
    const ok = sum.passed(tol);
    std.debug.print(
        "  {s}: scenes={d} failed={d} total mismatched px={d} max channel diff={d} (tolerance {d})\n",
        .{ if (ok) "PASS" else "FAIL", sum.reports.items.len, sum.failed_scenes, sum.total_mismatched, sum.max_diff, tol },
    );
    return ok;
}

fn cmdVerify(allocator: std.mem.Allocator, args: []const []const u8) !u8 {
    const sel = parseApiArg(args, true) orelse {
        std.debug.print("verify: --api must be es3, es2 or all\n", .{});
        return 2;
    };
    const tol: u8 = if (util.argValue(args, "--tol")) |s| @intCast(parseU32(s) orelse 1) else 1;
    const atlas: u16 = if (util.argValue(args, "--atlas")) |s| @intCast(parseU32(s) orelse 1024) else 1024;
    const family = util.argValue(args, "--family") orelse "DejaVu Sans Mono";
    const size_px: f32 = if (util.argValue(args, "--size")) |s| std.fmt.parseFloat(f32, s) catch 14.0 else 14.0;
    const apis: []const Api = if (sel[0]) |a| &[_]Api{a} else &[_]Api{ .gles3, .gles2 };
    const atlases = [_][2]u16{ .{ atlas, atlas }, .{ 128, 128 } };

    var all_ok = true;
    for (apis) |api| {
        for (atlases) |dim| {
            std.debug.print(
                "\n== verify {s}: EGL surfaceless FBO, 640x480, persistent atlas {d}x{d} (pass: max channel diff <= {d}) ==\n",
                .{ api.label(), dim[0], dim[1], tol },
            );
            var sum = harness.verifyApi(allocator, api, 640, 480, dim[0], dim[1]) catch |err| {
                std.debug.print("  {s} context/render failed: {s}\n", .{ api.label(), @errorName(err) });
                all_ok = false;
                continue;
            };
            defer sum.deinit(allocator);
            std.debug.print("  GL: {s} | {s}\n", .{ sum.glVersion(), sum.glRenderer() });
            if (!printVerifySummary(&sum, tol)) all_ok = false;
        }

        // Native FreeType/HarfBuzz font: shaped runs, ligatures, glyph-id keys.
        if (!util.hasFlag(args, "--no-native")) {
            std.debug.print("\n== verify {s} (native font): 1024x640, atlas {d}x{d} ==\n", .{ api.label(), atlas, atlas });
            var nsum = harness.verifyNativeApi(allocator, api, 1024, 640, atlas, atlas, family, size_px) catch |err| {
                std.debug.print("  native font verify failed to start: {s}\n", .{@errorName(err)});
                all_ok = false;
                continue;
            };
            defer nsum.deinit(allocator);
            std.debug.print("  GL: {s} | {s}\n", .{ nsum.glVersion(), nsum.glRenderer() });
            if (!printVerifySummary(&nsum, tol)) all_ok = false;
        }
    }
    return if (all_ok) 0 else 1;
}

fn demoRender(
    allocator: std.mem.Allocator,
    api_s: []const u8,
    cols: u32,
    rows: u32,
    width_opt: ?u32,
    height_opt: ?u32,
    atlas: u16,
    out_path: []const u8,
    cpu_out: ?[]const u8,
    font: anytype,
) !u8 {
    const m = font.metrics;
    const width: u32 = width_opt orelse @intFromFloat(@ceil(@as(f32, @floatFromInt(cols)) * m.cell_width));
    const height: u32 = height_opt orelse @intFromFloat(@ceil(@as(f32, @floatFromInt(rows)) * m.cell_height));
    if (width == 0 or height == 0 or cols == 0 or rows == 0) {
        std.debug.print("demo: dimensions must be non-zero\n", .{});
        return 2;
    }

    var scene = harness.Scene.fromCard(allocator, try render.grid.makeTestCard(allocator, cols, rows));
    defer scene.deinit();
    // Mirror grid.renderTestCard: selection on row 10 and a bar cursor on row 9.
    const sel_row = @min(rows - 1, 10);
    scene.selection = .{
        .start = .{ .row = sel_row, .col = @min(cols - 1, 6) },
        .end = .{ .row = @min(rows - 1, sel_row + 1), .col = @min(cols, 20) },
    };
    scene.cursor = .{ .row = @min(rows - 1, 9), .col = @min(cols - 1, 12), .style = .bar };

    if (std.mem.eql(u8, api_s, "cpu")) {
        var frame = try harness.Frame.init(allocator, width, height);
        defer frame.deinit(allocator);
        var atlas_cpu = try harness.Atlas.init(allocator, atlas, atlas);
        defer atlas_cpu.deinit();
        frame.fill(scene.theme.background);
        const t0 = util.nowNs();
        try render.grid.render(&frame, &scene.snap, font, &atlas_cpu, scene.options());
        const t1 = util.nowNs();
        try util.writePpm(allocator, out_path, frame.pixels, width, height);
        std.debug.print(
            "demo cpu: {d}x{d} cells in {d}x{d} px, {d} glyphs cached, paint {d:.3} ms -> {s}\n",
            .{ cols, rows, width, height, atlas_cpu.count(), util.nsToMs(t1 - t0), out_path },
        );
        return 0;
    }
    const api = Api.parse(api_s) orelse {
        std.debug.print("demo: --api must be es3, es2 or cpu\n", .{});
        return 2;
    };

    var run = try harness.GpuRun.init(allocator, api, width, height, atlas, atlas);
    defer run.deinit();
    var list = rl.RenderList.init(allocator);
    defer list.deinit();
    run.setBackground(scene.theme.background);
    const t0 = util.nowNs();
    try run.paintList(&list, &scene, font);
    const t1 = util.nowNs();
    try run.submit(&list);
    const gpu_px = try run.finishAndRead();
    defer allocator.free(gpu_px);
    const t2 = util.nowNs();
    try util.writePpm(allocator, out_path, gpu_px, width, height);

    // CPU reference (pre-filled background like the GPU clear).
    var cpu_atlas = try harness.Atlas.init(allocator, atlas, atlas);
    defer cpu_atlas.deinit();
    const cpu_px = try harness.cpuReference(allocator, width, height, &scene, font, &cpu_atlas);
    defer allocator.free(cpu_px);
    const diff = harness.diffXrgb(cpu_px, gpu_px, width, height);
    if (cpu_out) |co| {
        try util.writePpm(allocator, co, cpu_px, width, height);
    }
    const st = run.renderer.stats;
    std.debug.print(
        \\demo {s}: {d}x{d} cells in {d}x{d} px -> {s}
        \\  GL: {s} | {s} | {s}
        \\  quads={d} (solid {d}, glyph {d}), draw calls={d}, geometry {d} B, atlas upload {d} B (full={})
        \\  emit {d:.3} ms, submit+raster+readback {d:.3} ms
        \\  vs CPU grid.render: mismatched px {d}/{d}, max channel diff {d}
        \\
    , .{
        api.label(),
        cols,
        rows,
        width,
        height,
        out_path,
        run.off.eglVersion(),
        run.off.glVersion(),
        run.off.glRenderer(),
        st.quad_count,
        st.solid_quads,
        st.glyph_quads,
        st.draw_calls,
        list.uploadBytes(api == .gles3),
        st.atlas_bytes,
        st.atlas_full_upload,
        util.nsToMs(t1 - t0),
        util.nsToMs(t2 - t1),
        diff.mismatched_pixels,
        diff.total_pixels,
        diff.max_channel_diff,
    });
    return if (diff.max_channel_diff <= 1) 0 else 1;
}

fn cmdDemo(allocator: std.mem.Allocator, args: []const []const u8) !u8 {
    const api_s = util.argValue(args, "--api") orelse "es3";
    const cols: u32 = parseU32(util.argValue(args, "--cols") orelse "80") orelse 80;
    const rows: u32 = parseU32(util.argValue(args, "--rows") orelse "24") orelse 24;
    const width_opt: ?u32 = if (util.argValue(args, "--width")) |s| parseU32(s) else null;
    const height_opt: ?u32 = if (util.argValue(args, "--height")) |s| parseU32(s) else null;
    const atlas: u16 = @intCast(parseU32(util.argValue(args, "--atlas") orelse "1024") orelse 1024);
    const out_path = util.argValue(args, "--out") orelse switch (Api.parse(api_s) orelse .gles3) {
        .gles3 => "demo-es3.ppm",
        .gles2 => "demo-es2.ppm",
    };
    const cpu_out = util.argValue(args, "--cpu-out");
    const use_native = util.hasFlag(args, "--native") or util.argValue(args, "--family") != null;

    if (use_native) {
        const family = util.argValue(args, "--family") orelse "DejaVu Sans Mono";
        const size_px: f32 = if (util.argValue(args, "--size")) |s| std.fmt.parseFloat(f32, s) catch 14.0 else 14.0;
        var font = try native_font.Font.init(allocator, .{
            .family = family,
            .size_px = size_px,
            .use_system_fonts = true,
        });
        defer font.deinit();
        std.debug.print(
            "font: {s} {d:.1}px found={} bitmap_fallback={} cell={d:.2}x{d:.2} ascent={d:.2}\n",
            .{ family, size_px, font.requested_family_found, font.using_bitmap_fallback, font.metrics.cell_width, font.metrics.cell_height, font.metrics.ascent },
        );
        return demoRender(allocator, api_s, cols, rows, width_opt, height_opt, atlas, out_path, cpu_out, &font);
    }
    var font = harness.FallbackFont.init();
    return demoRender(allocator, api_s, cols, rows, width_opt, height_opt, atlas, out_path, cpu_out, &font);
}

fn cmdBench(allocator: std.mem.Allocator, args: []const []const u8) !u8 {
    const api_s = util.argValue(args, "--api") orelse "all";
    var opts: bench.Options = .{
        .cols = parseU32(util.argValue(args, "--cols") orelse "80") orelse 80,
        .rows = parseU32(util.argValue(args, "--rows") orelse "24") orelse 24,
        .frames = parseUsize(util.argValue(args, "--frames") orelse "120") orelse 120,
        .warmup = parseUsize(util.argValue(args, "--warmup") orelse "15") orelse 15,
    };
    if (util.argValue(args, "--atlas")) |s| {
        const a: u16 = @intCast(parseU32(s) orelse 1024);
        opts.atlas_w = a;
        opts.atlas_h = a;
    }
    if (util.argValue(args, "--family")) |s| opts.family = s;
    if (util.argValue(args, "--size")) |s| opts.size_px = std.fmt.parseFloat(f32, s) catch 14.0;
    const kind: bench.FontKind = if (util.hasFlag(args, "--native") or util.argValue(args, "--family") != null) .native else .fallback;

    if (std.mem.eql(u8, api_s, "all")) {
        try bench.benchGpu(allocator, .gles3, opts, kind);
        try bench.benchGpu(allocator, .gles2, opts, kind);
        try bench.benchCpu(allocator, opts, kind);
    } else if (std.mem.eql(u8, api_s, "cpu") or std.mem.eql(u8, api_s, "cpu+upload")) {
        try bench.benchCpu(allocator, opts, kind);
    } else if (Api.parse(api_s)) |api| {
        try bench.benchGpu(allocator, api, opts, kind);
    } else {
        std.debug.print("bench: --api must be es3, es2, cpu or all\n", .{});
        return 2;
    }
    return 0;
}

pub fn main() void {
    const allocator = std.heap.c_allocator;
    var cmd = util.readCmdline(allocator) catch |err| {
        std.debug.print("cannot read /proc/self/cmdline: {s}\n", .{@errorName(err)});
        c.exit(2);
    };
    defer cmd.deinit(allocator);
    const args = cmd.args;
    const command: []const u8 = if (args.len > 1) args[1] else "help";

    var code: u8 = 0;
    if (std.mem.eql(u8, command, "help") or std.mem.eql(u8, command, "--help") or std.mem.eql(u8, command, "-h")) {
        std.debug.print("{s}", .{help_text});
    } else if (std.mem.eql(u8, command, "info")) {
        code = cmdInfo(allocator) catch |err| blk: {
            std.debug.print("info failed: {s}\n", .{@errorName(err)});
            break :blk 1;
        };
    } else if (std.mem.eql(u8, command, "verify")) {
        code = cmdVerify(allocator, args) catch |err| blk: {
            std.debug.print("verify failed: {s}\n", .{@errorName(err)});
            break :blk 1;
        };
    } else if (std.mem.eql(u8, command, "demo")) {
        code = cmdDemo(allocator, args) catch |err| blk: {
            std.debug.print("demo failed: {s}\n", .{@errorName(err)});
            break :blk 1;
        };
    } else if (std.mem.eql(u8, command, "bench")) {
        code = cmdBench(allocator, args) catch |err| blk: {
            std.debug.print("bench failed: {s}\n", .{@errorName(err)});
            break :blk 1;
        };
    } else {
        std.debug.print("unknown command '{s}'\n\n{s}", .{ command, help_text });
        code = 2;
    }
    c.exit(@intCast(code));
}
