//! Offscreen benchmark for the production GLES3 renderer (`gles_renderer.zig`).
//!
//! Runs the EGL-surfaceless target (`gpu_offscreen.zig`) on Mesa llvmpipe or
//! real hardware and reports per-frame CPU emit (`render_list.build`), GL
//! submit (`GlesRenderer.render` up to the draw call, no finish), `glFinish`
//! (rasterization) and upload bytes for a terminal-sized grid. The scene is a
//! terminal test card plus dense tiled text rows; the cursor and one cell are
//! mutated per frame so nothing is trivially cached by the driver.
//!
//!   cd src/render
//!   LIBGL_ALWAYS_SOFTWARE=1 zig build bench-gpu -- -Doptimize=ReleaseFast
//!   zig build bench-gpu -- --cols 160 --rows 50 --native --frames 150
//!   zig build bench-gpu -- --help
//!
//! On llvmpipe the draw call itself includes software vertex/instance setup
//! (slow for 100k+ quads); those numbers are not representative of Intel i915
//! hardware. CPU emit/upload figures are comparable across drivers.

const std = @import("std");
const c = @import("c_gles");
const render = @import("render.zig");
const grid = @import("grid.zig");
const atlas_mod = @import("atlas.zig");
const font_mod = @import("font.zig");
const rl = @import("render_list.zig");
const gles = @import("gles_renderer.zig");
const offscreen = @import("gpu_offscreen.zig");

const FontKind = enum { fallback, native };

const Options = struct {
    cols: ?u32 = null,
    rows: ?u32 = null,
    kind: FontKind = .fallback,
    family: []const u8 = "DejaVu Sans Mono",
    size_pt: f32 = 14.0,
    frames: usize = 120,
    warmup: usize = 15,
    atlas: u16 = 1024,
    help: bool = false,
};

fn parseU32(s: []const u8) ?u32 {
    return std.fmt.parseInt(u32, s, 10) catch null;
}

fn parseUsize(s: []const u8) ?usize {
    return std.fmt.parseInt(usize, s, 10) catch null;
}

fn parseArgs(args: []const []const u8, opts: *Options) bool {
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            opts.help = true;
        } else if (std.mem.eql(u8, a, "--native")) {
            opts.kind = .native;
        } else if (std.mem.eql(u8, a, "--cols")) {
            i += 1;
            if (i >= args.len) return false;
            opts.cols = parseU32(args[i]) orelse return false;
        } else if (std.mem.eql(u8, a, "--rows")) {
            i += 1;
            if (i >= args.len) return false;
            opts.rows = parseU32(args[i]) orelse return false;
        } else if (std.mem.eql(u8, a, "--frames")) {
            i += 1;
            if (i >= args.len) return false;
            opts.frames = parseUsize(args[i]) orelse return false;
        } else if (std.mem.eql(u8, a, "--warmup")) {
            i += 1;
            if (i >= args.len) return false;
            opts.warmup = parseUsize(args[i]) orelse return false;
        } else if (std.mem.eql(u8, a, "--atlas")) {
            i += 1;
            if (i >= args.len) return false;
            const v = parseU32(args[i]) orelse return false;
            opts.atlas = @intCast(@min(v, 4096));
        } else if (std.mem.eql(u8, a, "--family")) {
            i += 1;
            if (i >= args.len) return false;
            opts.family = args[i];
            opts.kind = .native;
        } else if (std.mem.eql(u8, a, "--size")) {
            i += 1;
            if (i >= args.len) return false;
            opts.size_pt = std.fmt.parseFloat(f32, args[i]) catch return false;
        } else {
            return false;
        }
    }
    return true;
}

const usage =
    \\usage: render-gpu-bench [--cols N --rows N] [--native [--family F] [--size PX]]
    \\                        [--frames N] [--warmup N] [--atlas N]
    \\defaults: without --cols/--rows runs 80x24, 160x50 and 320x120 (fallback)
    \\          or 80x24, 160x50 and 240x64 (native); 120 frames, 15 warmup.
    \\env: LIBGL_ALWAYS_SOFTWARE=1 selects Mesa llvmpipe (EGL surfaceless).
    \\
;

fn nowNs() u64 {
    var ts: c.struct_timespec = undefined;
    if (c.clock_gettime(@intCast(c.CLOCK_MONOTONIC), &ts) != 0) return 0;
    return @as(u64, @intCast(ts.tv_sec)) * 1_000_000_000 + @as(u64, @intCast(ts.tv_nsec));
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000_000.0;
}

fn lessThan(_: void, a: u64, b: u64) bool {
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
        std.mem.sort(u64, view, {}, lessThan);
        return view[self.len / 2];
    }
    fn p95(self: *Series) u64 {
        if (self.len == 0) return 0;
        const view = self.samples[0..self.len];
        std.mem.sort(u64, view, {}, lessThan);
        return view[@min(view.len - 1, (view.len * 95) / 100)];
    }
};

const Scene = struct {
    allocator: std.mem.Allocator,
    cells: []grid.Cell,
    snap: grid.Snapshot,
    theme: grid.Theme,
    cursor: ?grid.Cursor = null,
    selection: ?grid.Selection = null,

    fn deinit(self: *Scene) void {
        self.allocator.free(self.cells);
    }

    fn options(self: *const Scene) grid.RenderOptions {
        return .{ .theme = &self.theme, .cursor = self.cursor, .selection = self.selection };
    }

    fn at(self: *Scene, col: u32, row: u32) *grid.Cell {
        return &self.cells[@as(usize, row) * self.snap.cols + col];
    }
};

fn makeScene(allocator: std.mem.Allocator, cols: u32, rows: u32) !Scene {
    const card = try grid.makeTestCard(allocator, cols, rows);
    const cells = @constCast(card.cells);
    const scene: Scene = .{
        .allocator = allocator,
        .cells = cells,
        .snap = .{ .cells = cells, .cols = cols, .rows = rows },
        .theme = grid.Theme.defaultDark(),
    };
    var y: u32 = 17;
    while (y < rows) : (y += 1) {
        const line = switch (y % 4) {
            0 => "The quick brown fox jumps over the lazy dog 0123456789 !@#$%^&*()_+-=[]{}|;:'\",.<>/?`~",
            1 => "Zig 0.17 GPU glyph atlas: cell backgrounds, alpha masks, cursor, selection, underline, strike, 256/RGB colour",
            2 => "abcdefghijklmnopqrstuvwxyz ABCDEFGHIJKLMNOPQRSTUVWXYZ 0123456789 ~!@#$%^&*()",
            else => "M-x compile RET  ^A^B^C^D^E^F^G  | 0123456789abcdef  | 0123456789abcdef  | 0123456789abcdef",
        };
        var x: u32 = 0;
        while (x < cols) : (x += @intCast(line.len)) {
            grid.putText(scene.cells, cols, rows, x, y, line, .{
                .fg = .fromPalette(@intCast(250 + (y % 4))),
                .bg = if (y % 5 == 0) .fromPalette(235) else .default,
                .attrs = .{ .underline = (y % 7) == 0, .strike = (y % 11) == 0, .bold = (y % 3) == 0 },
            });
        }
    }
    return scene;
}

fn mutate(scene: *Scene, frame: usize) void {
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
    scene.at(cols - 1, rows - 1).* = .{
        .codepoint = 'A' + @as(u21, @intCast(frame % 26)),
        .fg = .fromPalette(@intCast(1 + frame % 14)),
        .bg = .fromPalette(@intCast(232 + frame % 24)),
    };
}

fn diffMax(a: []const u32, b: []const u32) struct { mismatched: usize, max: u8 } {
    var mismatched: usize = 0;
    var max: u8 = 0;
    for (a, b) |pa, pb| {
        if ((pa & 0xFFFFFF) == (pb & 0xFFFFFF)) continue;
        mismatched += 1;
        const dr: i32 = @as(i32, @intCast((pa >> 16) & 0xFF)) - @as(i32, @intCast((pb >> 16) & 0xFF));
        const dg: i32 = @as(i32, @intCast((pa >> 8) & 0xFF)) - @as(i32, @intCast((pb >> 8) & 0xFF));
        const db: i32 = @as(i32, @intCast(pa & 0xFF)) - @as(i32, @intCast(pb & 0xFF));
        const m: u8 = @intCast(@max(@abs(dr), @max(@abs(dg), @abs(db))));
        if (m > max) max = m;
    }
    return .{ .mismatched = mismatched, .max = max };
}

fn benchFont(
    allocator: std.mem.Allocator,
    font: anytype,
    label: []const u8,
    cols: u32,
    rows: u32,
    opts: Options,
) !void {
    const m = font.metrics;
    const width: u32 = @intFromFloat(@ceil(@as(f32, @floatFromInt(cols)) * m.cell_width));
    const height: u32 = @intFromFloat(@ceil(@as(f32, @floatFromInt(rows)) * m.cell_height));
    const frames = @max(opts.frames, 1);

    var scene = try makeScene(allocator, cols, rows);
    defer scene.deinit();
    var off = try offscreen.Offscreen.init(allocator, width, height);
    defer off.deinit();
    var renderer = try gles.GlesRenderer.init(allocator);
    defer renderer.deinit();
    var atlas = try atlas_mod.Atlas.init(allocator, opts.atlas, opts.atlas);
    defer atlas.deinit();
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
    var atlas_bytes_total: u64 = 0;
    var atlas_full_frames: usize = 0;

    const iterations = opts.warmup + frames;
    for (0..iterations) |fi| {
        mutate(&scene, fi);
        const t0 = nowNs();
        try rl.build(&list, &scene.snap, font, &atlas, scene.options());
        const t1 = nowNs();
        off.begin();
        try renderer.render(&list, &atlas, scene.theme.background, width, height);
        const t2 = nowNs();
        c.glFinish();
        const t3 = nowNs();
        if (fi == 0) cold_ns = t3 - t0;
        if (fi >= opts.warmup) {
            t_emit.add(t1 - t0);
            t_submit.add(t2 - t1);
            t_finish.add(t3 - t2);
            t_total.add(t3 - t0);
            atlas_bytes_total += renderer.stats.atlas_bytes;
            if (renderer.stats.atlas_full_upload) atlas_full_frames += 1;
        }
    }

    // One readback/vs-CPU check after the timed loop (not timed).
    const gpu_px = try off.readXrgb(allocator);
    defer allocator.free(gpu_px);
    var frame = try render.frame.Frame.init(allocator, width, height);
    defer frame.deinit(allocator);
    frame.fill(scene.theme.background);
    var cpu_atlas = try atlas_mod.Atlas.init(allocator, opts.atlas, opts.atlas);
    defer cpu_atlas.deinit();
    try grid.render(&frame, &scene.snap, font, &cpu_atlas, scene.options());
    const diff = diffMax(frame.pixels, gpu_px);

    const st = renderer.stats;
    std.debug.print(
        \\
        \\== [{s}] {d}x{d} cells ({d}x{d} px)  {d} frames  GL: {s} | {s} ==
        \\  quads/frame: {d} (solid {d}, glyph {d})  draw calls: {d}  geometry: {d} B/frame (44 B/quad)
        \\  atlas {d}x{d}: avg {d} B/frame uploaded, full-upload frames {d}/{d}, cached glyphs {d}
        \\
    , .{
        label,
        cols,
        rows,
        width,
        height,
        frames,
        off.glVersion(),
        off.glRenderer(),
        st.quad_count,
        st.solid_quads,
        st.glyph_quads,
        st.draw_calls,
        list.uploadBytes(),
        opts.atlas,
        opts.atlas,
        atlas_bytes_total / frames,
        atlas_full_frames,
        frames,
        atlas.count(),
    });
    std.debug.print(
        \\  emit (render_list.build): median {d:.3} ms  p95 {d:.3} ms
        \\  GL submit (clear+atlas sync+upload+draw): median {d:.3} ms  p95 {d:.3} ms
        \\  glFinish (raster; llvmpipe if software): median {d:.3} ms  p95 {d:.3} ms
        \\  total frame: median {d:.3} ms  p95 {d:.3} ms  cold first frame {d:.3} ms
        \\  readback vs CPU grid.render: mismatched {d} px, max channel diff {d}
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
        diff.mismatched,
        diff.max,
    });
}

fn runPreset(allocator: std.mem.Allocator, opts: Options, cols: u32, rows: u32) !void {
    switch (opts.kind) {
        .fallback => {
            var font = render.fallback_font.FallbackFont.init();
            try benchFont(allocator, &font, "fallback 5x7", cols, rows, opts);
        },
        .native => {
            var font = try font_mod.Font.init(allocator, .{
                .family = opts.family,
                .size_pt = opts.size_pt,
                .dpi = 72.0,
                .use_system_fonts = true,
            });
            defer font.deinit();
            try benchFont(allocator, &font, "native", cols, rows, opts);
        },
    }
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const raw_args = try init.minimal.args.toSlice(arena);
    var args_list: std.ArrayListUnmanaged([]const u8) = .empty;
    for (raw_args) |a| try args_list.append(arena, a);
    const args = args_list.items;

    var opts: Options = .{};
    if (!parseArgs(args, &opts)) {
        std.debug.print("{s}", .{usage});
        std.process.exit(2);
    }
    if (opts.help) {
        std.debug.print("{s}", .{usage});
        return;
    }

    if ((opts.cols orelse 0) != 0 or (opts.rows orelse 0) != 0) {
        const cols = opts.cols orelse 80;
        const rows = opts.rows orelse 24;
        try runPreset(arena, opts, cols, rows);
        return;
    }
    // Default matrix: typical 80x24, 160x50 and a dense ~1080p grid.
    const presets_fallback = [_][2]u32{ .{ 80, 24 }, .{ 160, 50 }, .{ 320, 120 } };
    const presets_native = [_][2]u32{ .{ 80, 24 }, .{ 160, 50 }, .{ 240, 64 } };
    const presets: []const [2]u32 = if (opts.kind == .native) &presets_native else &presets_fallback;
    for (presets) |p| try runPreset(arena, opts, p[0], p[1]);
}
