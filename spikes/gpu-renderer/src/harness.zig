//! Shared harness: test scenes, CPU reference rendering, GPU pipeline wrapper,
//! pixel diffing and parity verification. Used by `main.zig` (CLI) and
//! `tests.zig` (zig build test).

const std = @import("std");
const c = @import("c");
const render = @import("render_bridge.zig").render;
const native_font = @import("render_bridge.zig").native_font;
const paint = @import("paint.zig");
const rl = @import("render_list.zig");
const egl_ctx = @import("egl_ctx.zig");
const gles = @import("gles_renderer.zig");
const util = @import("util.zig");

pub const Api = egl_ctx.Api;
pub const Frame = render.frame.Frame;
pub const Atlas = render.atlas.Atlas;
pub const FallbackFont = render.fallback_font.FallbackFont;
pub const Cell = render.grid.Cell;
pub const Snapshot = render.grid.Snapshot;
pub const Theme = render.grid.Theme;
pub const Cursor = render.grid.Cursor;
pub const Selection = render.grid.Selection;
pub const RenderOptions = render.grid.RenderOptions;
pub const Rgb = render.color.Rgb;

// ---------------------------------------------------------------------------
// Scenes
// ---------------------------------------------------------------------------

pub const Scene = struct {
    allocator: std.mem.Allocator,
    cells: []Cell,
    snap: Snapshot,
    theme: Theme,
    cursor: ?Cursor = null,
    selection: ?Selection = null,

    pub fn init(allocator: std.mem.Allocator, cols: u32, rows: u32) !Scene {
        const cells = try allocator.alloc(Cell, @as(usize, cols) * @as(usize, rows));
        @memset(cells, Cell{});
        return .{
            .allocator = allocator,
            .cells = cells,
            .snap = .{ .cells = cells, .cols = cols, .rows = rows },
            .theme = Theme.defaultDark(),
        };
    }

    pub fn deinit(self: *Scene) void {
        self.allocator.free(self.cells);
        self.* = undefined;
    }

    /// Owns `card`'s cell buffer (from `grid.makeTestCard`).
    pub fn fromCard(allocator: std.mem.Allocator, card: Snapshot) Scene {
        return .{
            .allocator = allocator,
            .cells = @constCast(card.cells),
            .snap = card,
            .theme = Theme.defaultDark(),
        };
    }

    pub fn options(self: *const Scene) RenderOptions {
        return .{ .theme = &self.theme, .cursor = self.cursor, .selection = self.selection };
    }

    pub fn at(self: *Scene, col: u32, row: u32) *Cell {
        return &self.cells[@as(usize, row) * self.snap.cols + col];
    }

    pub fn text(self: *Scene, x: u32, y: u32, s: []const u8, template: Cell) void {
        render.grid.putText(self.cells, self.snap.cols, self.snap.rows, x, y, s, template);
    }
};

fn setSolid(scene: *Scene, x: u32, y: u32, bg: render.grid.Color) void {
    const cptr = scene.at(x, y);
    cptr.* = .{};
    cptr.bg = bg;
}

/// All parity scenes. Keep in sync with `tests.zig` expectations (names are
/// used in output only; the test checks that every scene matches exactly /
/// within tolerance).
pub fn buildScenes(allocator: std.mem.Allocator) ![]Scene {
    var list: std.ArrayListUnmanaged(Scene) = .empty;
    errdefer {
        for (list.items) |*s| s.deinit();
        list.deinit(allocator);
    }

    // 1. Blank grid: only the theme background.
    {
        var s = try Scene.init(allocator, 2, 2);
        errdefer s.deinit();
        try list.append(allocator, s);
    }
    // 2. Full render test card (80x24) with bar cursor + selection, as in
    //    grid.renderTestCard: exercises ANSI/256/RGB, bold/dim/inverse,
    //    underline/strike, wide chars, box drawing, Nerd Font fallback '?',
    //    selection tint and bar cursor.
    {
        var s = Scene.fromCard(allocator, try render.grid.makeTestCard(allocator, 80, 24));
        s.cursor = .{ .row = 9, .col = 12, .style = .bar };
        s.selection = .{ .start = .{ .row = 10, .col = 6 }, .end = .{ .row = 11, .col = 20 } };
        try list.append(allocator, s);
    }
    // 3. Test card with block cursor + selection overlapping the cursor.
    {
        var s = Scene.fromCard(allocator, try render.grid.makeTestCard(allocator, 80, 24));
        s.cursor = .{ .row = 5, .col = 8, .style = .block };
        s.selection = .{ .start = .{ .row = 5, .col = 6 }, .end = .{ .row = 5, .col = 14 } };
        try list.append(allocator, s);
    }
    // 4. Underline cursor on the continuation cell of a wide char.
    {
        var s = try Scene.init(allocator, 12, 3);
        errdefer s.deinit();
        s.text(0, 0, "A中B", .{ .fg = .fromPalette(15), .attrs = .{ .underline = true } });
        s.text(0, 1, "wide中underline", .{ .fg = .fromHex(0x00FF88) });
        s.cursor = .{ .row = 0, .col = 2, .style = .underline };
        try list.append(allocator, s);
    }
    // 5. Bar cursor on the lead cell of a wide char.
    {
        var s = try Scene.init(allocator, 10, 2);
        errdefer s.deinit();
        s.text(0, 0, "中中ab", .{ .fg = .fromPalette(14), .bg = .fromPalette(236) });
        s.cursor = .{ .row = 0, .col = 2, .style = .bar };
        try list.append(allocator, s);
    }
    // 6. Selection covering only the continuation column of a wide char.
    {
        var s = try Scene.init(allocator, 12, 2);
        errdefer s.deinit();
        s.text(0, 0, "中中中", .{ .fg = .fromPalette(15) });
        s.selection = .{ .start = .{ .row = 0, .col = 1 }, .end = .{ .row = 0, .col = 3 } };
        try list.append(allocator, s);
    }
    // 7. Attribute matrix around block cursor / selection / hidden.
    {
        var s = try Scene.init(allocator, 24, 4);
        errdefer s.deinit();
        s.text(0, 0, "hidden", .{ .attrs = .{ .hidden = true }, .bg = .fromPalette(24), .fg = .fromPalette(15) });
        s.text(7, 0, "inv+sel", .{ .attrs = .{ .inverse = true, .underline = true, .strike = true }, .fg = .fromHex(0x112233), .bg = .fromHex(0xAABBCC) });
        s.text(0, 1, "h", .{ .fg = .fromPalette(2), .attrs = .{ .hidden = true, .underline = true } });
        s.at(1, 1).* = .{ .codepoint = 0x4E2D, .width = 2, .fg = .fromPalette(9), .bg = .fromPalette(236), .attrs = .{ .hidden = true } };
        s.at(2, 1).* = Cell.continuationOf(s.at(1, 1).*);
        s.text(4, 1, "dimX", .{ .fg = .fromHex(0xFFFFFF), .bg = .fromHex(0x000000), .attrs = .{ .dim = true, .bold = true } });
        s.text(0, 2, "default fg on rgb bg", .{ .bg = .fromHex(0x1E3A5F) });
        s.text(0, 3, "rgb fg on 256 bg", .{ .fg = .fromHex(0xFABD2F), .bg = .fromPalette(235), .attrs = .{ .bold = true, .italic = true } });
        s.cursor = .{ .row = 1, .col = 1, .style = .block };
        s.selection = .{ .start = .{ .row = 0, .col = 7 }, .end = .{ .row = 0, .col = 13 } };
        try list.append(allocator, s);
    }
    // 8. 256-colour swatches + truecolor gradient cells.
    {
        var s = try Scene.init(allocator, 32, 4);
        errdefer s.deinit();
        var i: u32 = 0;
        while (i < 32) : (i += 1) {
            const idx: u8 = @intCast(16 + i * 7);
            setSolid(&s, i, 0, .{ .indexed = idx });
            setSolid(&s, i, 1, .{ .rgb = .{ .r = @intCast((i * 8) % 256), .g = @intCast((i * 13 + 40) % 256), .b = @intCast((255 - i * 6) % 256) } });
            const cell = s.at(i, 2);
            cell.codepoint = 'A' + @as(u21, @intCast(i % 26));
            cell.fg = .{ .rgb = .{ .r = @intCast((i * 17) % 256), .g = @intCast((i * 5 + 90) % 256), .b = @intCast((i * 11 + 180) % 256) } };
            cell.bg = .{ .indexed = @intCast(232 + (i % 24)) };
            if (i % 3 == 0) cell.attrs.underline = true;
            if (i % 5 == 0) cell.attrs.strike = true;
        }
        s.cursor = .{ .row = 3, .col = 31, .style = .block };
        try list.append(allocator, s);
    }
    // 9. Blank grid with underline cursor (overlay on default background).
    {
        var s = try Scene.init(allocator, 8, 2);
        errdefer s.deinit();
        s.cursor = .{ .row = 1, .col = 6, .style = .underline };
        try list.append(allocator, s);
    }

    return list.toOwnedSlice(allocator);
}

pub fn freeScenes(allocator: std.mem.Allocator, scenes: []Scene) void {
    for (scenes) |*s| s.deinit();
    allocator.free(scenes);
}

// ---------------------------------------------------------------------------
// CPU reference
// ---------------------------------------------------------------------------

/// CPU reference path: `grid.render` into an XRGB Frame pre-filled with the
/// theme background (same fill as the GPU clear). Returns top-down XRGB.
pub fn cpuReference(
    allocator: std.mem.Allocator,
    width: u32,
    height: u32,
    scene: *const Scene,
    font: anytype,
    atlas: *Atlas,
) ![]u32 {
    var frame = try Frame.init(allocator, width, height);
    defer frame.deinit(allocator);
    frame.fill(scene.theme.background);
    try render.grid.render(&frame, &scene.snap, font, atlas, scene.options());
    return allocator.dupe(u32, frame.pixels);
}

// ---------------------------------------------------------------------------
// GPU pipeline wrapper
// ---------------------------------------------------------------------------

pub const GpuRun = struct {
    allocator: std.mem.Allocator,
    off: egl_ctx.Offscreen,
    renderer: gles.GlesRenderer,
    atlas: rl.GpuAtlas,
    /// Clear colour for the FBO (set to the scene's theme background).
    background: Rgb = Rgb.fromHex(0x000000),

    pub fn init(
        allocator: std.mem.Allocator,
        api: Api,
        width: u32,
        height: u32,
        atlas_w: u16,
        atlas_h: u16,
    ) !GpuRun {
        var off = try egl_ctx.Offscreen.init(allocator, api, width, height);
        errdefer off.deinit();
        var renderer = try gles.GlesRenderer.init(allocator, api);
        errdefer renderer.deinit();
        var atlas = try rl.GpuAtlas.init(allocator, atlas_w, atlas_h);
        errdefer atlas.deinit();
        return .{ .allocator = allocator, .off = off, .renderer = renderer, .atlas = atlas };
    }

    pub fn deinit(self: *GpuRun) void {
        self.off.makeCurrent() catch {};
        self.renderer.deinit();
        self.off.deinit();
        self.atlas.deinit();
        self.* = undefined;
    }

    pub fn paintList(self: *GpuRun, list: *rl.RenderList, scene: *const Scene, font: anytype) !void {
        try emitList(list, &self.atlas, &scene.snap, font, scene.options());
    }

    pub fn setBackground(self: *GpuRun, rgb: Rgb) void {
        self.background = rgb;
    }

    pub fn submit(self: *GpuRun, list: *const rl.RenderList) !void {
        self.off.begin();
        try self.renderer.render(list, &self.atlas, self.background, self.off.width, self.off.height);
    }

    /// Submit + wait for rasterization. Returns readback pixels (top-down XRGB).
    pub fn finishAndRead(self: *GpuRun) ![]u32 {
        c.glFinish();
        return self.off.readXrgb(self.allocator);
    }
};

/// Emit the painter output into a fresh `RenderList` (list is cleared first).
///
/// Atlas-full safety for deferred (GPU) rendering: if the single-page atlas
/// was cleared *during* this frame, quads emitted earlier in the list point at
/// texels that have since been overwritten. In that case emit the whole frame
/// again against the freshly cleared page (`full_upload` makes the renderer
/// re-upload it). If one frame's distinct glyphs cannot fit a single page the
/// second attempt clears again and we fail loudly: production needs a larger
/// page (2048x2048 = 4 MiB holds ~5000+ typical 14 px glyphs) or a multi-page
/// atlas (GLES3 GL_TEXTURE_2D_ARRAY) rather than silent corruption.
pub fn emitList(
    list: *rl.RenderList,
    gpu_atlas: *rl.GpuAtlas,
    snapshot: *const Snapshot,
    font: anytype,
    options: RenderOptions,
) !void {
    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        const clears_before = gpu_atlas.clears;
        list.clear();
        var target: rl.GpuTarget = .{ .list = list, .gpu_atlas = gpu_atlas };
        try paint.paint(target.sink(), target.cache(), &gpu_atlas.atlas, snapshot, font, options);
        if (list.oom) return error.OutOfMemory;
        if (gpu_atlas.clears == clears_before) return;
        if (attempt >= 1) return error.GlyphAtlasOverflow;
    }
}

/// CPU painter output through the sink path into a Frame (used to prove the
/// refactored painter is pixel-identical to `grid.render`).
pub fn cpuPaintViaSink(
    allocator: std.mem.Allocator,
    width: u32,
    height: u32,
    scene: *const Scene,
    font: anytype,
    atlas: *Atlas,
) ![]u32 {
    var frame = try Frame.init(allocator, width, height);
    defer frame.deinit(allocator);
    frame.fill(scene.theme.background);
    var target: paint.CpuTarget = .{ .frame = &frame, .atlas = atlas };
    try paint.paint(target.sink(), target.cache(), atlas, &scene.snap, font, scene.options());
    return allocator.dupe(u32, frame.pixels);
}

// ---------------------------------------------------------------------------
// Diff + verification
// ---------------------------------------------------------------------------

pub const Diff = struct {
    total_pixels: usize = 0,
    mismatched_pixels: usize = 0,
    /// Pixels differing by more than 1 in any 8-bit channel.
    mismatched_gt1: usize = 0,
    max_channel_diff: u8 = 0,
    first_x: u32 = 0,
    first_y: u32 = 0,
    first_a: u32 = 0,
    first_b: u32 = 0,

    pub fn exact(self: Diff) bool {
        return self.mismatched_pixels == 0;
    }
    pub fn within(self: Diff, tol: u8) bool {
        return self.max_channel_diff <= tol;
    }
};

pub fn diffXrgb(a: []const u32, b: []const u32, width: u32, height: u32) Diff {
    var d: Diff = .{};
    const n = @min(@min(a.len, b.len), @as(usize, width) * @as(usize, height));
    d.total_pixels = n;
    for (0..n) |i| {
        const pa = a[i];
        const pb = b[i];
        if ((pa & 0x00FFFFFF) == (pb & 0x00FFFFFF)) continue;
        const dr: u8 = @intCast(@abs(@as(i32, @intCast((pa >> 16) & 0xFF)) - @as(i32, @intCast((pb >> 16) & 0xFF))));
        const dg: u8 = @intCast(@abs(@as(i32, @intCast((pa >> 8) & 0xFF)) - @as(i32, @intCast((pb >> 8) & 0xFF))));
        const db: u8 = @intCast(@abs(@as(i32, @intCast(pa & 0xFF)) - @as(i32, @intCast(pb & 0xFF))));
        const m = @max(dr, @max(dg, db));
        if (d.mismatched_pixels == 0) {
            d.first_x = @intCast(i % width);
            d.first_y = @intCast(i / width);
            d.first_a = pa;
            d.first_b = pb;
        }
        d.mismatched_pixels += 1;
        if (m > 1) d.mismatched_gt1 += 1;
        if (m > d.max_channel_diff) d.max_channel_diff = m;
    }
    return d;
}

pub const SceneReport = struct {
    name: []const u8,
    diff: Diff,
    quads: usize = 0,
    solid: usize = 0,
    glyphs: usize = 0,
    atlas_bytes: usize = 0,
    atlas_full: bool = false,
    draw_calls: usize = 0,
};

pub const scene_names = [_][]const u8{
    "blank-2x2",
    "testcard-80x24-bar-cursor+selection",
    "testcard-80x24-block-cursor+selection",
    "underline-cursor-wide",
    "bar-cursor-wide",
    "selection-wide-partial",
    "attrs-hidden-inverse-dim-block",
    "256-rgb-swatches",
    "blank-underline-cursor",
};

pub const native_scene_names = [_][]const u8{
    "native-testcard-80x24",
    "native-ligatures-unicode-wide",
    "native-dense-text",
};

/// Parity scenes for the real FreeType/HarfBuzz font backend. These exercise
/// the shaped run path in `paint.zig` (cluster -> cell mapping, ligatures,
/// glyph-id atlas keys, fractional metrics) against `grid.render`.
fn buildNativeScenes(allocator: std.mem.Allocator) ![]Scene {
    var list: std.ArrayListUnmanaged(Scene) = .empty;
    errdefer {
        for (list.items) |*s| s.deinit();
        list.deinit(allocator);
    }
    {
        var s = Scene.fromCard(allocator, try render.grid.makeTestCard(allocator, 80, 24));
        s.cursor = .{ .row = 9, .col = 12, .style = .bar };
        s.selection = .{ .start = .{ .row = 10, .col = 6 }, .end = .{ .row = 11, .col = 20 } };
        try list.append(allocator, s);
    }
    {
        var s = try Scene.init(allocator, 70, 12);
        errdefer s.deinit();
        s.text(0, 0, "-> => <- <= != == === !== |> <| :: ++ -- ** // ~~", .{ .fg = .fromPalette(15), .attrs = .{ .bold = true } });
        s.text(0, 1, "-> => <- <= != == === !== |> <| :: ++ -- ** // ~~", .{ .fg = .fromPalette(14), .attrs = .{ .italic = true } });
        s.text(0, 2, "∀x∈ℝ: ∑ α→β ≠ γ ± ∞ ≈ √2 ✓ ⌘ ⏎ ⇥ λ μ π", .{ .fg = .fromPalette(10) });
        s.text(0, 3, "汉字 日本語 한국어 wide+underline αβγδ", .{ .fg = .fromPalette(13), .attrs = .{ .underline = true, .strike = true } });
        s.text(0, 4, "\u{f015} \u{f07b} \u{e0b0} \u{e0b2} nerd icons", .{ .fg = .fromPalette(12) });
        s.text(0, 5, "e\u{0301} combining, ┌──────┐ ├──┼──┤ ░▒▓█", .{ .fg = .fromPalette(11) });
        s.text(0, 6, "256-color on rgb bg 0123456789", .{ .fg = .fromPalette(196), .bg = .fromHex(0x203040), .attrs = .{ .bold = true } });
        s.text(0, 7, "normal bold italic mixed style runs", .{ .fg = .fromPalette(250) });
        s.text(0, 8, "hidden glyphs stay blank", .{ .fg = .fromPalette(9), .bg = .fromPalette(236), .attrs = .{ .hidden = true } });
        s.text(0, 9, "error: expected type 'u32', found 'comptime_int'", .{ .fg = .fromPalette(203), .bg = .fromPalette(235) });
        s.text(0, 10, "warning: unused variable: 'it'", .{ .fg = .fromPalette(214), .bg = .fromPalette(235) });
        s.text(0, 11, "info: rendered by GPU glyph atlas — 24-bit RGB", .{ .fg = .fromHex(0x8BE9FD), .attrs = .{ .underline = true } });
        s.cursor = .{ .row = 3, .col = 2, .style = .block }; // continuation column of wide char
        s.selection = .{ .start = .{ .row = 2, .col = 10 }, .end = .{ .row = 2, .col = 26 } };
        try list.append(allocator, s);
    }
    {
        var s = try Scene.init(allocator, 68, 12);
        errdefer s.deinit();
        const lines = [_][]const u8{
            "The quick brown fox jumps over the lazy dog 0123456789",
            "Zig 0.17 GPU glyph atlas: instanced quads from cell state",
            "abcdefghijklmnopqrstuvwxyz ABCDEFGHIJKLMNOPQRSTUVWXYZ",
            "!@#$%^&*()_+-=[]{}|;:'\",.<>/?`~ 0123456789",
            "ff fi fl ffi ffl st ct ligature candidates -> --> ==>",
        };
        for (lines, 0..) |line, i| {
            const y: u32 = @intCast(i * 2);
            s.text(0, y, line, .{
                .fg = .fromPalette(@intCast(250 + (i % 4))),
                .bg = if (i % 2 == 0) .fromPalette(235) else .default,
                .attrs = .{ .bold = (i == 1), .italic = (i == 3), .underline = (i == 4), .strike = (i == 4) },
            });
        }
        s.cursor = .{ .row = 6, .col = 30, .style = .underline };
        try list.append(allocator, s);
    }
    return list.toOwnedSlice(allocator);
}

pub const VerifySummary = struct {
    api: Api,
    width: u32,
    height: u32,
    reports: std.ArrayListUnmanaged(SceneReport) = .empty,
    failed_scenes: usize = 0,
    max_diff: u8 = 0,
    total_mismatched: usize = 0,
    gl_version_buf: [160]u8 = undefined,
    gl_version_len: usize = 0,
    gl_renderer_buf: [160]u8 = undefined,
    gl_renderer_len: usize = 0,
    font_desc_buf: [256]u8 = undefined,
    font_desc_len: usize = 0,

    pub fn fontDesc(self: *const VerifySummary) []const u8 {
        return self.font_desc_buf[0..self.font_desc_len];
    }

    pub fn glVersion(self: *const VerifySummary) []const u8 {
        return self.gl_version_buf[0..self.gl_version_len];
    }

    pub fn glRenderer(self: *const VerifySummary) []const u8 {
        return self.gl_renderer_buf[0..self.gl_renderer_len];
    }

    pub fn deinit(self: *VerifySummary, allocator: std.mem.Allocator) void {
        self.reports.deinit(allocator);
    }

    /// Pass criterion: no pixel differs by more than `tol` in any channel
    /// (tol = 1 accommodates GPU blend rounding; solid fills must be exact).
    pub fn passed(self: *const VerifySummary, tol: u8) bool {
        for (self.reports.items) |r| {
            if (r.diff.max_channel_diff > tol) return false;
        }
        return true;
    }
};

/// Render every parity scene on `api` and compare against `grid.render`.
/// Uses one EGL context, one persistent GPU atlas and one persistent CPU atlas
/// per call so incremental atlas upload paths are exercised across scenes.
fn verifyScenes(
    allocator: std.mem.Allocator,
    api: Api,
    width: u32,
    height: u32,
    atlas_w: u16,
    atlas_h: u16,
    font: anytype,
    scenes: []const Scene,
    names: []const []const u8,
    summary: *VerifySummary,
) !void {
    var run = try GpuRun.init(allocator, api, width, height, atlas_w, atlas_h);
    defer run.deinit();
    {
        const gv = run.off.glVersion();
        @memcpy(summary.gl_version_buf[0..gv.len], gv);
        summary.gl_version_len = gv.len;
        const gr = run.off.glRenderer();
        @memcpy(summary.gl_renderer_buf[0..gr.len], gr);
        summary.gl_renderer_len = gr.len;
    }
    var cpu_atlas = try Atlas.init(allocator, atlas_w, atlas_h);
    defer cpu_atlas.deinit();
    var list = rl.RenderList.init(allocator);
    defer list.deinit();

    for (scenes, 0..) |*scene, si| {
        // CPU painter-via-sink must equal grid.render exactly: proves the
        // shared painter refactor is faithful.
        const cpu_ref = try cpuReference(allocator, width, height, scene, font, &cpu_atlas);
        defer allocator.free(cpu_ref);
        const cpu_sink = try cpuPaintViaSink(allocator, width, height, scene, font, &cpu_atlas);
        defer allocator.free(cpu_sink);
        const sink_diff = diffXrgb(cpu_ref, cpu_sink, width, height);

        run.setBackground(scene.theme.background);
        try run.paintList(&list, scene, font);
        const quads = list.count();
        const solid = list.solid_count;
        const glyphs = list.glyph_count;
        try run.submit(&list);
        const gpu_px = try run.finishAndRead();
        defer allocator.free(gpu_px);

        const d = diffXrgb(cpu_ref, gpu_px, width, height);
        const st = run.renderer.stats;
        try summary.reports.append(allocator, .{
            .name = if (si < names.len) names[si] else "scene",
            .diff = d,
            .quads = quads,
            .solid = solid,
            .glyphs = glyphs,
            .atlas_bytes = st.atlas_bytes,
            .atlas_full = st.atlas_full_upload,
            .draw_calls = st.draw_calls,
        });
        if (d.max_channel_diff > 1 or sink_diff.max_channel_diff != 0) summary.failed_scenes += 1;
        if (d.max_channel_diff > summary.max_diff) summary.max_diff = d.max_channel_diff;
        summary.total_mismatched += d.mismatched_pixels;
    }
}

/// FallbackFont (pure-Zig bitmap 5x7) parity run: unshaped path.
pub fn verifyApi(
    allocator: std.mem.Allocator,
    api: Api,
    width: u32,
    height: u32,
    atlas_w: u16,
    atlas_h: u16,
) !VerifySummary {
    var summary: VerifySummary = .{ .api = api, .width = width, .height = height };
    errdefer summary.deinit(allocator);
    var font = FallbackFont.init();
    const scenes = try buildScenes(allocator);
    defer freeScenes(allocator, scenes);
    try verifyScenes(allocator, api, width, height, atlas_w, atlas_h, &font, scenes, &scene_names, &summary);
    return summary;
}

/// Native FreeType/HarfBuzz font parity run: shaped run path, ligatures,
/// glyph-id atlas keys, fractional cell metrics. `family` falls back to
/// fontconfig substitution and finally the bitmap font if unavailable.
pub fn verifyNativeApi(
    allocator: std.mem.Allocator,
    api: Api,
    width: u32,
    height: u32,
    atlas_w: u16,
    atlas_h: u16,
    family: []const u8,
    size_px: f32,
) !VerifySummary {
    var summary: VerifySummary = .{ .api = api, .width = width, .height = height };
    errdefer summary.deinit(allocator);
    var font = try native_font.Font.init(allocator, .{
        .family = family,
        .size_px = size_px,
        .use_system_fonts = true,
    });
    defer font.deinit();
    const m = font.metrics;
    summary.font_desc_len = if (std.fmt.bufPrint(
        &summary.font_desc_buf,
        "{s} {d:.1}px: found={} bitmap_fallback={} cell={d:.2}x{d:.2} ascent={d:.2} line={d:.2}",
        .{ family, size_px, font.requested_family_found, font.using_bitmap_fallback, m.cell_width, m.cell_height, m.ascent, m.line_height },
    )) |s| s.len else |_| 0;
    const scenes = try buildNativeScenes(allocator);
    defer freeScenes(allocator, scenes);
    try verifyScenes(allocator, api, width, height, atlas_w, atlas_h, &font, scenes, &native_scene_names, &summary);
    return summary;
}
