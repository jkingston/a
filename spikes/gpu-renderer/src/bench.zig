//! Benchmarks: GLES3 instanced quads vs GLES2 batched quads vs CPU raster +
//! full-frame texture upload. All run offscreen on the same EGL surfaceless
//! context so numbers compare CPU-side work (emit, upload, draw submission)
//! and (on llvmpipe) software rasterization time.

const std = @import("std");
const c = @import("c");
const render = @import("render_bridge.zig").render;
const native_font = @import("render_bridge.zig").native_font;
const harness = @import("harness.zig");
const rl = @import("render_list.zig");
const gles = @import("gles_renderer.zig");
const util = @import("util.zig");

pub const FontKind = enum { fallback, native };

pub const Options = struct {
    cols: u32 = 80,
    rows: u32 = 24,
    frames: usize = 120,
    warmup: usize = 15,
    atlas_w: u16 = 1024,
    atlas_h: u16 = 1024,
    family: []const u8 = "DejaVu Sans Mono",
    size_px: f32 = 14.0,
};

fn lessThanU64(_: void, a: u64, b: u64) bool {
    return a < b;
}

const Series = struct {
    samples: []u64,
    len: usize = 0,

    fn init(allocator: std.mem.Allocator, cap: usize) !Series {
        return .{ .samples = try allocator.alloc(u64, cap) };
    }
    fn deinit(self: *Series, allocator: std.mem.Allocator) void {
        allocator.free(self.samples);
    }
    fn add(self: *Series, v: u64) void {
        self.samples[self.len] = v;
        self.len += 1;
    }
    fn median(self: *Series) u64 {
        if (self.len == 0) return 0;
        const view = self.samples[0..self.len];
        std.mem.sort(u64, view, {}, lessThanU64);
        return view[self.len / 2];
    }
    fn p95(self: *Series) u64 {
        if (self.len == 0) return 0;
        const view = self.samples[0..self.len];
        std.mem.sort(u64, view, {}, lessThanU64);
        const idx = @min(view.len - 1, (view.len * 95) / 100);
        return view[idx];
    }
};

fn ms(ns: u64) f64 {
    return util.nsToMs(ns);
}

fn kb(bytes: usize) f64 {
    return @as(f64, @floatFromInt(bytes)) / 1024.0;
}

/// Benchmark scene: test card + repeated text rows so large grids have
/// realistic glyph coverage. Mutated per frame (cursor + one cell) so nothing
/// is trivially cached by the driver between frames.
fn makeBenchScene(allocator: std.mem.Allocator, cols: u32, rows: u32) !harness.Scene {
    const scene = harness.Scene.fromCard(allocator, try render.grid.makeTestCard(allocator, cols, rows));
    var y: u32 = 17;
    while (y < rows) : (y += 1) {
        const line = switch (y % 4) {
            0 => "The quick brown fox jumps over the lazy dog 0123456789 !@#$%^&*()_+-=[]{}|;:'\",.<>/?`~",
            1 => "Zig 0.17 GPU glyph atlas: cell backgrounds, alpha masks, cursor, selection, underline, strike, 256/RGB colour",
            2 => "abcdefghijklmnopqrstuvwxyz ABCDEFGHIJKLMNOPQRSTUVWXYZ 0123456789 ~!@#$%^&*()",
            else => "M-x compile RET  ^A^B^C^D^E^F^G  | 0123456789abcdef  | 0123456789abcdef  | 0123456789abcdef",
        };
        // Tile the line across the full row width so wide grids exercise dense
        // glyph coverage (typical `cat`/build-log output).
        var x: u32 = 0;
        while (x < cols) : (x += @intCast(line.len)) {
            render.grid.putText(scene.cells, cols, rows, x, y, line, .{
                .fg = .fromPalette(@intCast(250 + (y % 4))),
                .bg = if (y % 5 == 0) .fromPalette(235) else .default,
                .attrs = .{ .underline = (y % 7) == 0, .strike = (y % 11) == 0, .bold = (y % 3) == 0 },
            });
        }
    }
    return scene;
}

fn mutateScene(scene: *harness.Scene, frame: usize) void {
    const cols = scene.snap.cols;
    const rows = scene.snap.rows;
    if (cols == 0 or rows == 0) return;
    const fi: u32 = @intCast(frame);
    scene.cursor = .{
        .row = (fi * 3) % rows,
        .col = (fi * 7) % cols,
        .style = switch (fi % 3) {
            0 => .bar,
            1 => .block,
            else => .underline,
        },
    };
    const cp: u21 = 'A' + @as(u21, @intCast(frame % 26));
    scene.at(cols - 1, rows - 1).* = .{
        .codepoint = cp,
        .fg = .fromPalette(@intCast(1 + frame % 14)),
        .bg = .fromPalette(@intCast(232 + frame % 24)),
    };
}

/// Launch the benchmark with either the bitmap fallback or the native font.
pub fn benchGpu(allocator: std.mem.Allocator, api: harness.Api, opts: Options, kind: FontKind) !void {
    switch (kind) {
        .fallback => {
            var font = harness.FallbackFont.init();
            return benchGpuFont(allocator, api, opts, &font, "fallback 5x7");
        },
        .native => {
            var font = try native_font.Font.init(allocator, .{
                .family = opts.family,
                .size_px = opts.size_px,
                .use_system_fonts = true,
            });
            defer font.deinit();
            return benchGpuFont(allocator, api, opts, &font, "native");
        },
    }
}

pub fn benchCpu(allocator: std.mem.Allocator, opts: Options, kind: FontKind) !void {
    switch (kind) {
        .fallback => {
            var font = harness.FallbackFont.init();
            return benchCpuFont(allocator, opts, &font, "fallback 5x7");
        },
        .native => {
            var font = try native_font.Font.init(allocator, .{
                .family = opts.family,
                .size_px = opts.size_px,
                .use_system_fonts = true,
            });
            defer font.deinit();
            return benchCpuFont(allocator, opts, &font, "native");
        },
    }
}

fn benchGpuFont(
    allocator: std.mem.Allocator,
    api: harness.Api,
    opts: Options,
    font: anytype,
    font_label: []const u8,
) !void {
    const m = font.metrics;
    const width: u32 = @intFromFloat(@ceil(@as(f32, @floatFromInt(opts.cols)) * m.cell_width));
    const height: u32 = @intFromFloat(@ceil(@as(f32, @floatFromInt(opts.rows)) * m.cell_height));
    const frames = @max(opts.frames, 1);

    var scene = try makeBenchScene(allocator, opts.cols, opts.rows);
    defer scene.deinit();
    var run = try harness.GpuRun.init(allocator, api, width, height, opts.atlas_w, opts.atlas_h);
    defer run.deinit();
    var list = rl.RenderList.init(allocator);
    defer list.deinit();

    var t_emit = try Series.init(allocator, frames);
    defer t_emit.deinit(allocator);
    var t_submit = try Series.init(allocator, frames);
    defer t_submit.deinit(allocator);
    var t_finish = try Series.init(allocator, frames);
    defer t_finish.deinit(allocator);
    var t_total = try Series.init(allocator, frames);
    defer t_total.deinit(allocator);

    var cold_ns: u64 = 0;
    var atlas_cold_bytes: usize = 0;
    var atlas_steady_bytes: usize = 0;
    var atlas_total_bytes: u64 = 0;

    const iterations = opts.warmup + frames;
    for (0..iterations) |fi| {
        mutateScene(&scene, fi);
        run.setBackground(scene.theme.background);

        const t0 = util.nowNs();
        try run.paintList(&list, &scene, font);
        const t1 = util.nowNs();
        run.off.begin();
        try run.renderer.render(&list, &run.atlas, run.background, width, height);
        const t2 = util.nowNs();
        c.glFinish();
        const t3 = util.nowNs();

        if (fi == 0) {
            cold_ns = t3 - t0;
            atlas_cold_bytes = run.renderer.stats.atlas_bytes;
        }
        if (fi >= opts.warmup) {
            t_emit.add(t1 - t0);
            t_submit.add(t2 - t1);
            t_finish.add(t3 - t2);
            t_total.add(t3 - t0);
            atlas_total_bytes += run.renderer.stats.atlas_bytes;
        }
        if (fi == opts.warmup) atlas_steady_bytes = run.renderer.stats.atlas_bytes;
    }

    // Readback at the end (not timed) so the pipeline really produced the
    // frame and it can be compared against the CPU reference.
    const gpu_px = try run.finishAndRead();
    defer allocator.free(gpu_px);
    var cpu_atlas = try harness.Atlas.init(allocator, opts.atlas_w, opts.atlas_h);
    defer cpu_atlas.deinit();
    const cpu_px = try harness.cpuReference(allocator, width, height, &scene, font, &cpu_atlas);
    defer allocator.free(cpu_px);
    const diff = harness.diffXrgb(cpu_px, gpu_px, width, height);
    const st = run.renderer.stats;
    const instanced = api == .gles3;
    const geom_bytes = list.uploadBytes(instanced);
    const atlas_avg = atlas_total_bytes / frames;

    std.debug.print(
        \\
        \\== {s}  [{s}]  {d}x{d} cells ({d}x{d} px)  {d} frames (warmup {d}) ==
        \\  GL: {s} | {s}
        \\  quads/frame: {d} (solid {d}, glyph {d})  draw calls: {d}
        \\  geometry upload: {d:.1} KB/frame ({d} B/quad)  atlas: cold {d:.1} KB, steady {d} B/frame, avg {d} B/frame over run
        \\
    , .{
        api.label(),
        font_label,
        opts.cols,
        opts.rows,
        width,
        height,
        frames,
        opts.warmup,
        run.off.glVersion(),
        run.off.glRenderer(),
        st.quad_count,
        st.solid_quads,
        st.glyph_quads,
        st.draw_calls,
        kb(geom_bytes),
        if (instanced) @as(usize, @sizeOf(rl.Quad)) else 80,
        kb(atlas_cold_bytes),
        atlas_steady_bytes,
        atlas_avg,
    });
    std.debug.print(
        \\  CPU emit (paint -> list): median {d:.3} ms  p95 {d:.3} ms
        \\  GL submit (clear+atlas+upload+draw): median {d:.3} ms  p95 {d:.3} ms
        \\  glFinish (raster, llvmpipe if software): median {d:.3} ms  p95 {d:.3} ms
        \\  frame total: median {d:.3} ms  p95 {d:.3} ms  cold first frame: {d:.3} ms
        \\  last-frame submit split: buffer upload {d:.3} ms, draw call {d:.3} ms
        \\  readback parity vs CPU: max channel diff {d}, mismatched px {d}/{d}
        \\  GPU memory (typical): atlas {d:.1} KB, quad buffer cap {d:.1} KB, FBO color {d:.1} MB
        \\  atlas glyphs cached: {d}; atlas clears: {d}
        \\
    , .{
        ms(t_emit.median()),
        ms(t_emit.p95()),
        ms(t_submit.median()),
        ms(t_submit.p95()),
        ms(t_finish.median()),
        ms(t_finish.p95()),
        ms(t_total.median()),
        ms(t_total.p95()),
        ms(cold_ns),
        util.nsToMs(st.buffer_ns),
        util.nsToMs(st.draw_ns),
        diff.max_channel_diff,
        diff.mismatched_pixels,
        diff.total_pixels,
        kb(@as(usize, opts.atlas_w) * @as(usize, opts.atlas_h)),
        kb(if (instanced) list.quads.capacity * @as(usize, @sizeOf(rl.Quad)) else (list.quads.capacity * 80 + 196596)),
        @as(f64, @floatFromInt(@as(usize, width) * @as(usize, height) * 4)) / (1024.0 * 1024.0),
        run.atlas.atlas.count(),
        run.atlas.clears,
    });
}

fn benchCpuFont(
    allocator: std.mem.Allocator,
    opts: Options,
    font: anytype,
    font_label: []const u8,
) !void {
    const m = font.metrics;
    const width: u32 = @intFromFloat(@ceil(@as(f32, @floatFromInt(opts.cols)) * m.cell_width));
    const height: u32 = @intFromFloat(@ceil(@as(f32, @floatFromInt(opts.rows)) * m.cell_height));
    const frames = @max(opts.frames, 1);

    var scene = try makeBenchScene(allocator, opts.cols, opts.rows);
    defer scene.deinit();

    // CPU raster + full-frame RGBA upload bridge needs an EGL context too.
    var off = try @import("egl_ctx.zig").Offscreen.init(allocator, .gles3, width, height);
    defer off.deinit();
    var cup = try gles.CpuUploadRenderer.init(allocator, .gles3, width, height);
    defer cup.deinit();
    var frame = try harness.Frame.init(allocator, width, height);
    defer frame.deinit(allocator);
    var atlas = try harness.Atlas.init(allocator, opts.atlas_w, opts.atlas_h);
    defer atlas.deinit();

    var t_render = try Series.init(allocator, frames);
    defer t_render.deinit(allocator);
    var t_upload = try Series.init(allocator, frames);
    defer t_upload.deinit(allocator);
    var t_finish = try Series.init(allocator, frames);
    defer t_finish.deinit(allocator);
    var t_total = try Series.init(allocator, frames);
    defer t_total.deinit(allocator);

    var cold_ns: u64 = 0;
    const iterations = opts.warmup + frames;
    for (0..iterations) |fi| {
        mutateScene(&scene, fi);
        const t0 = util.nowNs();
        frame.fill(scene.theme.background);
        try render.grid.render(&frame, &scene.snap, font, &atlas, scene.options());
        const t1 = util.nowNs();
        off.begin();
        try cup.render(frame.pixels);
        const t2 = util.nowNs();
        c.glFinish();
        const t3 = util.nowNs();
        if (fi == 0) cold_ns = t3 - t0;
        if (fi >= opts.warmup) {
            t_render.add(t1 - t0);
            t_upload.add(t2 - t1);
            t_finish.add(t3 - t2);
            t_total.add(t3 - t0);
        }
    }

    std.debug.print(
        \\
        \\== cpu+upload  [{s}]  {d}x{d} cells ({d}x{d} px)  {d} frames (warmup {d}) ==
        \\  GL: {s} | {s}
        \\  cpu paint (grid.render into XRGB frame): median {d:.3} ms  p95 {d:.3} ms
        \\  swizzle + glTexImage2D RGBA full frame + quad: median {d:.3} ms  p95 {d:.3} ms
        \\  glFinish (texture upload + raster): median {d:.3} ms  p95 {d:.3} ms
        \\  frame total: median {d:.3} ms  p95 {d:.3} ms  cold first frame: {d:.3} ms
        \\  frame bytes uploaded: {d:.1} KB/frame (W*H*4 = {d} B); plus CPU frame + RGBA scratch ({d:.1} KB each)
        \\  GPU memory (typical): atlas {d:.1} KB, full RGB texture {d:.1} MB, FBO color {d:.1} MB
        \\
    , .{
        font_label,
        opts.cols,
        opts.rows,
        width,
        height,
        frames,
        opts.warmup,
        off.glVersion(),
        off.glRenderer(),
        ms(t_render.median()),
        ms(t_render.p95()),
        ms(t_upload.median()),
        ms(t_upload.p95()),
        ms(t_finish.median()),
        ms(t_finish.p95()),
        ms(t_total.median()),
        ms(t_total.p95()),
        ms(cold_ns),
        kb(cup.upload_bytes),
        cup.upload_bytes,
        kb(@as(usize, width) * @as(usize, height) * 4),
        kb(@as(usize, opts.atlas_w) * @as(usize, opts.atlas_h)),
        @as(f64, @floatFromInt(cup.upload_bytes)) / (1024.0 * 1024.0),
        @as(f64, @floatFromInt(@as(usize, width) * @as(usize, height) * 4)) / (1024.0 * 1024.0),
    });
    std.debug.print("  atlas glyphs cached: {d}\n", .{atlas.count()});
}
