//! Offscreen EGL-surfaceless GPU tests: CPU `grid.render` vs the GLES3
//! `GlesRenderer` on a real EGL/GLES stack (Mesa llvmpipe in CI/containers, or
//! any GLES 3.0 driver). Linux only; run with `zig build test-gpu` from
//! `src/render` (needs EGL + GLESv2 headers/libs and, for the native-font
//! cases, FreeType/HarfBuzz/fontconfig + a font such as DejaVu Sans Mono).
//!
//! The tests render into an RGBA8 FBO via `EGL_PLATFORM_SURFACELESS_MESA`, read
//! the pixels back with `glReadPixels`, flip to top-down XRGB8888 and compare
//! against the CPU reference frame. Solid fills/backgrounds must match
//! bit-exactly; anti-aliased native-font glyph edges may differ by up to 2
//! channel LSBs (GPU fixed-point blend rounding vs CPU integer rounding).
//!
//! This file is test-only; it is never imported by the production renderer.

const std = @import("std");
const render = @import("render.zig");
const grid = @import("grid.zig");
const color = @import("color.zig");
const atlas_mod = @import("atlas.zig");
const font_mod = @import("font.zig");
const rl = @import("render_list.zig");
const gles = @import("gles_renderer.zig");

const testing = std.testing;
const Rgb = color.Rgb;
const Rgba = color.Rgba;
const GlyphKey = render.font_types.GlyphKey;
const image_list = @import("image_list.zig");
const Atlas = atlas_mod.Atlas;
const Cell = grid.Cell;
const Frame = render.frame.Frame;
const FallbackFont = render.fallback_font.FallbackFont;

const offscreen = @import("gpu_offscreen.zig");
const Offscreen = offscreen.Offscreen;

fn logErr(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("gpu_tests: " ++ fmt ++ "\n", args);
}

// ---------------------------------------------------------------------------
// Shared scene + reference helpers
// ---------------------------------------------------------------------------

const Scene = struct {
    allocator: std.mem.Allocator,
    cells: []Cell,
    snap: grid.Snapshot,
    theme: grid.Theme,
    cursor: ?grid.Cursor = null,
    selection: ?grid.Selection = null,
    blending: color.AlphaBlending = .native,
    grapheme_storage: ?[]?[]const u8 = null,

    fn init(allocator: std.mem.Allocator, cols: u32, rows: u32) !Scene {
        const cells = try allocator.alloc(Cell, @as(usize, cols) * @as(usize, rows));
        @memset(cells, Cell{});
        return .{
            .allocator = allocator,
            .cells = cells,
            .snap = .{ .cells = cells, .cols = cols, .rows = rows },
            .theme = grid.Theme.defaultDark(),
        };
    }

    fn fromCard(allocator: std.mem.Allocator, card: grid.Snapshot) Scene {
        return .{
            .allocator = allocator,
            .cells = @constCast(card.cells),
            .snap = card,
            .theme = grid.Theme.defaultDark(),
        };
    }

    fn deinit(self: *Scene) void {
        self.allocator.free(self.cells);
        if (self.grapheme_storage) |g| self.allocator.free(g);
        self.* = undefined;
    }

    fn options(self: *const Scene) grid.RenderOptions {
        return .{ .theme = &self.theme, .cursor = self.cursor, .selection = self.selection, .blending = self.blending };
    }

    fn at(self: *Scene, col: u32, row: u32) *Cell {
        return &self.cells[@as(usize, row) * self.snap.cols + col];
    }

    fn text(self: *Scene, x: u32, y: u32, s: []const u8, template: Cell) void {
        grid.putText(self.cells, self.snap.cols, self.snap.rows, x, y, s, template);
    }

    /// Attach a grapheme overlay (owned by the scene, referenced by `snap`).
    fn setGraphemes(self: *Scene, overlay: []const ?[]const u8) !void {
        const owned = try self.allocator.dupe(?[]const u8, overlay);
        self.grapheme_storage = owned;
        self.snap.graphemes = owned;
    }
};

const Diff = struct {
    total: usize = 0,
    mismatched: usize = 0,
    max_channel_diff: u8 = 0,
    gt2: usize = 0,
};

fn diffXrgb(a: []const u32, b: []const u32, width: u32, height: u32) Diff {
    var d: Diff = .{};
    const n = @min(@min(a.len, b.len), @as(usize, width) * @as(usize, height));
    d.total = n;
    for (0..n) |i| {
        const pa = a[i];
        const pb = b[i];
        if ((pa & 0x00FFFFFF) == (pb & 0x00FFFFFF)) continue;
        const dr: i32 = @as(i32, @intCast((pa >> 16) & 0xFF)) - @as(i32, @intCast((pb >> 16) & 0xFF));
        const dg: i32 = @as(i32, @intCast((pa >> 8) & 0xFF)) - @as(i32, @intCast((pb >> 8) & 0xFF));
        const db: i32 = @as(i32, @intCast(pa & 0xFF)) - @as(i32, @intCast(pb & 0xFF));
        const m: u8 = @intCast(@max(@abs(dr), @max(@abs(dg), @abs(db))));
        d.mismatched += 1;
        if (m > 2) d.gt2 += 1;
        if (m > d.max_channel_diff) d.max_channel_diff = m;
    }
    return d;
}

/// CPU reference: XRGB frame pre-filled with the theme background (same fill
/// as the GPU clear), then `grid.render`.
fn cpuReference(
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
    try grid.render(&frame, &scene.snap, font, atlas, scene.options());
    return allocator.dupe(u32, frame.pixels);
}

/// GPU path: build the quad list, render it into the offscreen FBO, read back.
fn gpuReference(
    allocator: std.mem.Allocator,
    off: *Offscreen,
    renderer: *gles.GlesRenderer,
    list: *rl.RenderList,
    scene: *const Scene,
    font: anytype,
    atlas: *Atlas,
) ![]u32 {
    try rl.build(list, &scene.snap, font, atlas, scene.options());
    off.begin();
    try renderer.renderFrame(.{
        .list = list,
        .atlas = atlas,
        .clear_rgb = scene.theme.background,
        .viewport_w = off.width,
        .viewport_h = off.height,
        .blending = scene.blending,
    });
    return off.readXrgb(allocator);
}

/// Compare one scene on CPU and GPU; returns the diff. Test asserts tolerance.
fn checkScene(
    allocator: std.mem.Allocator,
    off: *Offscreen,
    renderer: *gles.GlesRenderer,
    list: *rl.RenderList,
    scene: *const Scene,
    font: anytype,
    gpu_atlas: *Atlas,
    cpu_atlas: *Atlas,
    name: []const u8,
    tol: u8,
) !Diff {
    const cpu_px = try cpuReference(allocator, off.width, off.height, scene, font, cpu_atlas);
    defer allocator.free(cpu_px);
    const gpu_px = try gpuReference(allocator, off, renderer, list, scene, font, gpu_atlas);
    defer allocator.free(gpu_px);
    const d = diffXrgb(cpu_px, gpu_px, off.width, off.height);
    if (d.max_channel_diff > tol) {
        logErr("{s}: max channel diff {d} > tolerance {d} (mismatched {d}/{d})", .{ name, d.max_channel_diff, tol, d.mismatched, d.total });
    }
    return d;
}

fn buildScenes(allocator: std.mem.Allocator) ![]Scene {
    var list: std.ArrayListUnmanaged(Scene) = .empty;
    errdefer {
        for (list.items) |*s| s.deinit();
        list.deinit(allocator);
    }

    // 1. Blank grid.
    try list.append(allocator, try Scene.init(allocator, 2, 2));

    // 2. Full 80x24 test card with bar cursor + selection (as renderTestCard).
    {
        var s = Scene.fromCard(allocator, try grid.makeTestCard(allocator, 80, 24));
        s.cursor = .{ .row = 9, .col = 12, .style = .bar };
        s.selection = .{ .start = .{ .row = 10, .col = 6 }, .end = .{ .row = 11, .col = 20 } };
        try list.append(allocator, s);
    }
    // 3. Test card with block cursor + selection overlapping the cursor.
    {
        var s = Scene.fromCard(allocator, try grid.makeTestCard(allocator, 80, 24));
        s.cursor = .{ .row = 5, .col = 8, .style = .block };
        s.selection = .{ .start = .{ .row = 5, .col = 6 }, .end = .{ .row = 5, .col = 14 } };
        try list.append(allocator, s);
    }
    // 4. Underline cursor on the continuation cell of a wide char, plus
    //    underline/strike text.
    {
        var s = try Scene.init(allocator, 14, 3);
        errdefer s.deinit();
        s.text(0, 0, "A中B", .{ .fg = .fromPalette(15), .attrs = .{ .underline = true } });
        s.text(0, 1, "wide中underline", .{ .fg = .fromHex(0x00FF88) });
        s.cursor = .{ .row = 0, .col = 2, .style = .underline };
        try list.append(allocator, s);
    }
    // 5. Bar cursor on a wide lead + selection covering half of a wide cell.
    {
        var s = try Scene.init(allocator, 12, 2);
        errdefer s.deinit();
        s.text(0, 0, "中中ab", .{ .fg = .fromPalette(14), .bg = .fromPalette(236) });
        s.cursor = .{ .row = 0, .col = 2, .style = .bar };
        s.selection = .{ .start = .{ .row = 0, .col = 1 }, .end = .{ .row = 0, .col = 3 } };
        try list.append(allocator, s);
    }
    // 6. Attribute matrix: hidden, inverse, dim, bold-bright, 256/RGB colours.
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
        var i: u32 = 0;
        while (i < 24) : (i += 1) {
            s.at(i, 3).* = .{
                .codepoint = 'A' + @as(u21, @intCast(i % 26)),
                .fg = .{ .rgb = .{ .r = @intCast((i * 17) % 256), .g = @intCast((i * 5 + 90) % 256), .b = @intCast((i * 11 + 180) % 256) } },
                .bg = .{ .indexed = @intCast(232 + (i % 24)) },
            };
            if (i % 3 == 0) s.at(i, 3).attrs.underline = true;
            if (i % 5 == 0) s.at(i, 3).attrs.strike = true;
        }
        s.cursor = .{ .row = 1, .col = 1, .style = .block };
        s.selection = .{ .start = .{ .row = 0, .col = 7 }, .end = .{ .row = 0, .col = 13 } };
        try list.append(allocator, s);
    }
    // 7. Grapheme overlay with the bitmap fallback: clusters use their first
    //    codepoint, including a wide ZWJ sequence in a 2-column cell.
    {
        var s = try Scene.init(allocator, 10, 2);
        errdefer s.deinit();
        s.text(0, 0, "ex", .{ .fg = .fromPalette(15) });
        s.text(3, 0, "A", .{ .fg = .fromPalette(14) });
        s.at(4, 0).* = .{ .codepoint = 0x1F468, .width = 2, .fg = .fromPalette(13) };
        s.at(5, 0).* = Cell.continuationOf(s.at(4, 0).*);
        s.text(6, 0, "ab", .{ .fg = .fromPalette(12), .attrs = .{ .underline = true } });
        const overlay = [_]?[]const u8{
            "e\u{0301}", "x",         null, null,
            "👨\u{200D}👩\u{200D}👧",
            null,        "a\u{0308}", "b",  null,
            null,        null,        null, null,
            null,        null,        null, null,
            null,        null,        null, null,
            null,
        };
        try s.setGraphemes(&overlay);
        s.cursor = .{ .row = 0, .col = 4, .style = .block };
        try list.append(allocator, s);
    }
    return list.toOwnedSlice(allocator);
}

fn freeScenes(allocator: std.mem.Allocator, scenes: []Scene) void {
    for (scenes) |*s| s.deinit();
    allocator.free(scenes);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "GLES3 renderer matches CPU grid.render pixel-exactly with the bitmap font" {
    const allocator = testing.allocator;
    var off = try Offscreen.init(allocator, 640, 480);
    defer off.deinit();
    std.debug.print("\ngpu_tests: {s} | {s}\n", .{ off.glVersion(), off.glRenderer() });

    var renderer = try gles.GlesRenderer.init(allocator);
    defer renderer.deinit();
    var list = rl.RenderList.init(allocator);
    defer list.deinit();
    var gpu_atlas = try Atlas.init(allocator, 1024, 1024);
    defer gpu_atlas.deinit();
    var cpu_atlas = try Atlas.init(allocator, 1024, 1024);
    defer cpu_atlas.deinit();
    var font = FallbackFont.init();

    const scenes = try buildScenes(allocator);
    defer freeScenes(allocator, scenes);
    const names = [_][]const u8{
        "blank-2x2",
        "testcard-80x24-bar-cursor+selection",
        "testcard-80x24-block-cursor+selection",
        "underline-cursor-wide",
        "bar-cursor-wide+selection",
        "attrs-hidden-inverse-dim-colours",
        "graphemes-overlay-fallback",
    };
    for (scenes, 0..) |*scene, i| {
        const d = try checkScene(allocator, &off, &renderer, &list, scene, &font, &gpu_atlas, &cpu_atlas, names[i], 0);
        if (d.mismatched != 0 or d.max_channel_diff != 0) {
            logErr("{s}: bitmap parity failed: mismatched={d} max_diff={d} (of {d})", .{ names[i], d.mismatched, d.max_channel_diff, d.total });
        }
        try testing.expectEqual(@as(usize, 0), d.mismatched);
        try testing.expectEqual(@as(u8, 0), d.max_channel_diff);
        try testing.expect(renderer.stats.draw_calls == 1);
        try testing.expectEqual(list.uploadBytes(), renderer.stats.geometry_bytes);
    }
}

test "GLES3 renderer matches CPU with native FreeType/HarfBuzz text (shaped runs)" {
    const allocator = testing.allocator;
    const family = "DejaVu Sans Mono";
    var font = try font_mod.Font.init(allocator, .{ .family = family, .size_pt = 14.0, .dpi = 72.0, .use_system_fonts = true });
    defer font.deinit();
    std.debug.print("\ngpu_tests: native font {s} 14px: requested_family_found={} bitmap_fallback={} cell={d:.2}x{d:.2}\n", .{
        family, font.requested_family_found, font.using_bitmap_fallback, font.metrics.cell_width, font.metrics.cell_height,
    });

    var off = try Offscreen.init(allocator, 1024, 640);
    defer off.deinit();
    var renderer = try gles.GlesRenderer.init(allocator);
    defer renderer.deinit();
    var list = rl.RenderList.init(allocator);
    defer list.deinit();
    var gpu_atlas = try Atlas.init(allocator, 1024, 1024);
    defer gpu_atlas.deinit();
    var cpu_atlas = try Atlas.init(allocator, 1024, 1024);
    defer cpu_atlas.deinit();

    // Scene A: 80x24 test card with selection + bar cursor.
    {
        var s = Scene.fromCard(allocator, try grid.makeTestCard(allocator, 80, 24));
        defer s.deinit();
        s.cursor = .{ .row = 9, .col = 12, .style = .bar };
        s.selection = .{ .start = .{ .row = 10, .col = 6 }, .end = .{ .row = 11, .col = 20 } };
        const d = try checkScene(allocator, &off, &renderer, &list, &s, &font, &gpu_atlas, &cpu_atlas, "native-testcard", 2);
        try testing.expect(d.max_channel_diff <= 2);
        try testing.expectEqual(@as(usize, 0), d.gt2);
    }
    // Scene B: ligatures, Greek, box drawing, CJK/Nerd fallback, combining
    // marks, wide underline+strike, block cursor on wide continuation + selection.
    {
        var s = try Scene.init(allocator, 70, 8);
        defer s.deinit();
        const styles = [_]Cell{
            .{ .fg = .fromPalette(15), .attrs = .{ .bold = true } },
            .{ .fg = .fromPalette(14), .attrs = .{ .italic = true } },
            .{ .fg = .fromPalette(10) },
            .{ .fg = .fromPalette(13), .attrs = .{ .underline = true, .strike = true } },
            .{ .fg = .fromPalette(12), .bg = .fromHex(0x203040) },
            .{ .fg = .fromPalette(11) },
        };
        s.text(0, 0, "-> => <- <= != == === !== |> <| :: ++ -- ** // ~~", styles[0]);
        s.text(0, 1, "-> => <- <= != == === !== |> <| :: ++ -- ** // ~~", styles[1]);
        s.text(0, 2, "∀x∈ℝ: ∑ α→β ≠ γ ± ∞ ≈ √2 ✓ ⌘ ⏎ ⇥ λ μ π", styles[2]);
        s.text(0, 3, "汉字 日本語 한국어 wide+underline αβγδ", styles[3]);
        s.text(0, 4, "\u{f015} \u{f07b} \u{e0b0} \u{e0b2} nerd icons", styles[4]);
        s.text(0, 5, "e\u{0301} combining, ┌──────┐ ├──┼──┤ ░▒▓█", styles[5]);
        s.text(0, 6, "256-color on rgb bg 0123456789", .{ .fg = .fromPalette(196), .bg = .fromHex(0x203040), .attrs = .{ .bold = true } });
        s.text(0, 7, "error: expected type 'u32', found 'comptime_int'", .{ .fg = .fromPalette(203), .bg = .fromPalette(235) });
        s.cursor = .{ .row = 3, .col = 2, .style = .block };
        s.selection = .{ .start = .{ .row = 2, .col = 10 }, .end = .{ .row = 2, .col = 26 } };
        const d = try checkScene(allocator, &off, &renderer, &list, &s, &font, &gpu_atlas, &cpu_atlas, "native-ligatures-unicode", 2);
        try testing.expect(d.max_channel_diff <= 2);
        try testing.expectEqual(@as(usize, 0), d.gt2);
    }
}

test "graphemes overlay: native shaping draws combining marks and matches CPU/GPU" {
    const allocator = testing.allocator;
    var font = try font_mod.Font.init(allocator, .{ .family = "DejaVu Sans Mono", .size_pt = 14.0, .dpi = 72.0, .use_system_fonts = true });
    defer font.deinit();
    var off = try Offscreen.init(allocator, 640, 200);
    defer off.deinit();
    var renderer = try gles.GlesRenderer.init(allocator);
    defer renderer.deinit();
    var list = rl.RenderList.init(allocator);
    defer list.deinit();

    // 6 cells: base+combining clusters shaped as full UTF-8, plus plain cells.
    var base = try Scene.init(allocator, 8, 1);
    defer base.deinit();
    base.text(0, 0, "eaoExyzw", .{ .fg = .fromPalette(252), .bg = .fromPalette(235) });
    const overlay = [_]?[]const u8{ "e\u{0301}", "a\u{0308}", "o\u{0302}", "E", "x\u{0331}", "y", "z", "w" };
    var with_g = Scene.init(allocator, 8, 1) catch |err| return err;
    defer with_g.deinit();
    @memcpy(with_g.cells, base.cells);
    try with_g.setGraphemes(&overlay);

    // CPU: overlay output must differ from the plain single-codepoint render
    // when a real shaping font is active (combining accents are drawn).
    var cpu_atlas = try Atlas.init(allocator, 1024, 1024);
    defer cpu_atlas.deinit();
    const cpu_g = try cpuReference(allocator, off.width, off.height, &with_g, &font, &cpu_atlas);
    defer allocator.free(cpu_g);
    const cpu_plain = try cpuReference(allocator, off.width, off.height, &base, &font, &cpu_atlas);
    defer allocator.free(cpu_plain);
    const cpu_overlay_diff = diffXrgb(cpu_plain, cpu_g, off.width, off.height);
    if (!font.using_bitmap_fallback) {
        try testing.expect(cpu_overlay_diff.mismatched > 0);
    }

    // GPU matches CPU for the grapheme overlay (AA tolerance) and is exact for
    // the fallback font path covered by the bitmap scene test.
    var gpu_atlas = try Atlas.init(allocator, 1024, 1024);
    defer gpu_atlas.deinit();
    const d = try checkScene(allocator, &off, &renderer, &list, &with_g, &font, &gpu_atlas, &cpu_atlas, "native-graphemes", 2);
    std.debug.print("gpu_tests: graphemes overlay: mismatched={d}/{d} max_diff={d} (plain-vs-overlay CPU diff {d})\n", .{ d.mismatched, d.total, d.max_channel_diff, cpu_overlay_diff.mismatched });
    try testing.expect(d.max_channel_diff <= 2);
    try testing.expectEqual(@as(usize, 0), d.gt2);
}

test "atlas sync: full upload, dirty sub-rect, idle frame, mid-frame clear retry, overflow" {
    const allocator = testing.allocator;
    var off = try Offscreen.init(allocator, 640, 480);
    defer off.deinit();
    var renderer = try gles.GlesRenderer.init(allocator);
    defer renderer.deinit();
    var list = rl.RenderList.init(allocator);
    defer list.deinit();
    var gpu_atlas = try Atlas.init(allocator, 128, 128);
    defer gpu_atlas.deinit();
    var cpu_atlas = try Atlas.init(allocator, 128, 128);
    defer cpu_atlas.deinit();
    var font = FallbackFont.init();

    // 1. First frame: no atlas page exists yet, so nothing is uploaded.
    var blank = try Scene.init(allocator, 2, 2);
    defer blank.deinit();
    {
        const px = try gpuReference(allocator, &off, &renderer, &list, &blank, &font, &gpu_atlas);
        defer allocator.free(px);
        try testing.expect(!renderer.stats.atlas_full_upload);
        try testing.expectEqual(@as(usize, 0), renderer.stats.atlas_bytes);
        // A blank grid still emits one background-fill quad (no glyph quads).
        try testing.expectEqual(@as(usize, 1), renderer.stats.draw_calls);
        try testing.expectEqual(@as(usize, 44), renderer.stats.geometry_bytes);
        try testing.expectEqual(@as(usize, 0), renderer.stats.glyph_quads);
    }

    // 2. Test card: the first page is created and uploaded whole; the result
    //    matches the CPU reference exactly.
    var card = Scene.fromCard(allocator, try grid.makeTestCard(allocator, 40, 8));
    defer card.deinit();
    {
        const cpu_px = try cpuReference(allocator, off.width, off.height, &card, &font, &cpu_atlas);
        defer allocator.free(cpu_px);
        const gpu_px = try gpuReference(allocator, &off, &renderer, &list, &card, &font, &gpu_atlas);
        defer allocator.free(gpu_px);
        const d = diffXrgb(cpu_px, gpu_px, off.width, off.height);
        try testing.expectEqual(@as(usize, 0), d.mismatched);
        try testing.expect(renderer.stats.atlas_full_upload);
        try testing.expectEqual(@as(usize, 1), renderer.stats.atlas_full_pages);
        try testing.expectEqual(@as(usize, 128 * 128), renderer.stats.atlas_bytes);
        try testing.expect(gpu_atlas.pageCount() >= 1);
    }

    // 3. Same scene again: nothing new in the atlas, zero atlas bytes, one draw.
    {
        const gpu_px = try gpuReference(allocator, &off, &renderer, &list, &card, &font, &gpu_atlas);
        defer allocator.free(gpu_px);
        try testing.expect(!renderer.stats.atlas_full_upload);
        try testing.expectEqual(@as(usize, 0), renderer.stats.atlas_bytes);
        try testing.expectEqual(@as(usize, 1), renderer.stats.draw_calls);
        try testing.expectEqual(@as(usize, 44), renderer.stats.geometry_bytes / list.count());
    }

    // 4. Multi-page rollover and LRU eviction on a small 64x32 atlas: a page
    //    holds 10 columns x 4 shelves = 40 fallback glyphs.
    {
        // 4a. Frame A fills page 0 with 40 distinct glyphs.
        var scene_a = try Scene.init(allocator, 10, 4);
        defer scene_a.deinit();
        for (scene_a.cells, 0..) |*cell, i| cell.* = .{ .codepoint = 0x0400 + @as(u21, @intCast(i)), .fg = .fromPalette(@intCast(1 + i % 14)) };
        var atlas_mp = try Atlas.initWithLimits(allocator, 64, 32, .{
            .alpha_pages = 1,
            .alpha_pages_hard = 2,
            .rgba_pages = 1,
            .rgba_pages_hard = 1,
        });
        defer atlas_mp.deinit();
        renderer.invalidateAtlas();
        var cpu_mp = try Atlas.initWithLimits(allocator, 64, 32, .{
            .alpha_pages = 1,
            .alpha_pages_hard = 2,
            .rgba_pages = 1,
            .rgba_pages_hard = 1,
        });
        defer cpu_mp.deinit();
        {
            const d = try checkScene(allocator, &off, &renderer, &list, &scene_a, &font, &atlas_mp, &cpu_mp, "mp-page0", 0);
            try testing.expectEqual(@as(usize, 0), d.mismatched);
            try testing.expectEqual(@as(usize, 1), atlas_mp.pageCount());
            try testing.expect(renderer.stats.atlas_full_pages == 1);
        }
        // 4b. Frame B with 40 new glyphs evicts and reuses page 0: full-layer
        //     re-upload (generation bump), still one layer, bit-exact.
        {
            var scene_b = try Scene.init(allocator, 10, 4);
            defer scene_b.deinit();
            for (scene_b.cells, 0..) |*cell, i| cell.* = .{ .codepoint = 0x0500 + @as(u21, @intCast(i)), .fg = .fromPalette(@intCast(1 + i % 14)) };
            const d = try checkScene(allocator, &off, &renderer, &list, &scene_b, &font, &atlas_mp, &cpu_mp, "mp-evict-reuse", 0);
            try testing.expectEqual(@as(usize, 0), d.mismatched);
            try testing.expectEqual(@as(usize, 1), atlas_mp.pageCount());
            try testing.expect(renderer.stats.atlas_full_upload);
            try testing.expectEqual(@as(usize, 1), renderer.stats.atlas_full_pages);
        }
        // 4c. Frame C needs 60 distinct glyphs at once: page 0 is pinned, so a
        //     second layer (hard-cap growth) is appended and both upload whole.
        {
            var scene_c = try Scene.init(allocator, 10, 6);
            defer scene_c.deinit();
            for (scene_c.cells, 0..) |*cell, i| cell.* = .{ .codepoint = 0x0600 + @as(u21, @intCast(i)), .fg = .fromPalette(@intCast(1 + i % 14)) };
            const d = try checkScene(allocator, &off, &renderer, &list, &scene_c, &font, &atlas_mp, &cpu_mp, "mp-two-pages", 0);
            try testing.expectEqual(@as(usize, 0), d.mismatched);
            try testing.expectEqual(@as(usize, 2), atlas_mp.pageCount());
            try testing.expectEqual(@as(usize, 2), renderer.stats.atlas_full_pages);
            var layers_seen = [_]bool{ false, false };
            for (list.quads.items) |q| {
                if (q.kind == .alpha) layers_seen[q.layer] = true;
            }
            try testing.expect(layers_seen[0] and layers_seen[1]);
        }
        // 4d. Next frame touches only page 1's glyphs plus one new glyph:
        //     page 0 (LRU, unpinned) is evicted/reused with a full-layer upload,
        //     page 1 stays valid (no upload of layer 1).
        {
            var scene_d = try Scene.init(allocator, 41, 1);
            defer scene_d.deinit();
            scene_d.cells[0] = .{ .codepoint = 0x0600 + 45, .fg = .fromPalette(2) }; // lives on page 1
            for (scene_d.cells[1..], 0..) |*cell, i| cell.* = .{ .codepoint = 0x0700 + @as(u21, @intCast(i)), .fg = .fromPalette(@intCast(3 + i % 10)) };
            const d = try checkScene(allocator, &off, &renderer, &list, &scene_d, &font, &atlas_mp, &cpu_mp, "mp-lru-pinned", 0);
            try testing.expectEqual(@as(usize, 0), d.mismatched);
            try testing.expectEqual(@as(usize, 2), atlas_mp.pageCount());
            try testing.expectEqual(@as(usize, 1), renderer.stats.atlas_full_pages);
            try testing.expect(renderer.stats.atlas_full_upload);
            try testing.expect(atlas_mp.contains(GlyphKey.forCodepoint(0x0600 + 45, .{})));
        }
    }

    // 5. One pinned hard-capped page cannot hold one frame's glyphs: build
    //    fails loudly with GlyphAtlasOverflow and never clears referenced texels.
    {
        var tiny = try Atlas.initWithLimits(allocator, 64, 64, .{
            .alpha_pages = 1,
            .alpha_pages_hard = 1,
            .rgba_pages = 1,
            .rgba_pages_hard = 1,
        });
        defer tiny.deinit();
        var big = Scene.fromCard(allocator, try grid.makeTestCard(allocator, 80, 24));
        defer big.deinit();
        try testing.expectError(error.GlyphAtlasOverflow, rl.build(&list, &big.snap, &font, &tiny, big.options()));
        try testing.expectEqual(@as(u32, 0), tiny.pageAt(0).generation);
    }
}

test "empty list clears to clear_rgb without issuing a draw" {
    const allocator = testing.allocator;
    var off = try Offscreen.init(allocator, 64, 48);
    defer off.deinit();
    var renderer = try gles.GlesRenderer.init(allocator);
    defer renderer.deinit();
    var list = rl.RenderList.init(allocator);
    defer list.deinit();
    var atlas = try Atlas.init(allocator, 32, 32);
    defer atlas.deinit();

    off.begin();
    try renderer.render(&list, &atlas, Rgb.fromHex(0x123456), off.width, off.height);
    const px = try off.readXrgb(allocator);
    defer allocator.free(px);
    for (px) |p| try testing.expectEqual(@as(u32, 0xFF123456), p);
    try testing.expectEqual(@as(usize, 0), renderer.stats.draw_calls);
    try testing.expectEqual(@as(usize, 0), renderer.stats.geometry_bytes);

    // Invalid viewport is rejected before touching GL state.
    try testing.expectError(error.InvalidViewport, renderer.render(&list, &atlas, Rgb.fromHex(0), 0, 10));
}

// ---------------------------------------------------------------------------
// Color glyphs and image layers
// ---------------------------------------------------------------------------

const ColorGlyphFont = struct {
    metrics: render.font_types.Metrics = @import("fallback_font.zig").default_metrics,
    fallback: FallbackFont = .init(),

    pub fn init() ColorGlyphFont {
        return .{};
    }

    pub fn rasterizeGlyph(self: *ColorGlyphFont, allocator: std.mem.Allocator, codepoint: u21, style: render.font_types.Style) !render.font_types.GlyphMask {
        if (codepoint == 0x1F600) {
            // 3x3 straight-alpha RGBA: red/green/blue/white plus a 50% alpha
            // pixel and a fully transparent hole.
            const px = [_]u8{
                255, 0,   0, 255, 0,   255, 0,   255, 0,   0, 255, 255,
                255, 255, 0, 255, 0,   0,   0,   0,   255, 0, 255, 128,
                0,   0,   0, 255, 255, 255, 255, 255, 0,   0, 0,   0,
            };
            const buf = try allocator.dupe(u8, &px);
            return .{ .width = 3, .height = 3, .left = 0, .top = 7, .advance = 9, .coverage = buf, .format = .rgba };
        }
        return self.fallback.rasterizeGlyph(allocator, codepoint, style);
    }
};

test "GLES3 color glyphs: synthetic RGBA masks match CPU reference" {
    const allocator = testing.allocator;
    var font = ColorGlyphFont.init();
    var off = try Offscreen.init(allocator, 96, 36);
    defer off.deinit();
    var renderer = try gles.GlesRenderer.init(allocator);
    defer renderer.deinit();
    var list = rl.RenderList.init(allocator);
    defer list.deinit();
    var gpu_atlas = try Atlas.init(allocator, 128, 128);
    defer gpu_atlas.deinit();
    var cpu_atlas = try Atlas.init(allocator, 128, 128);
    defer cpu_atlas.deinit();

    var s = try Scene.init(allocator, 8, 2);
    defer s.deinit();
    s.text(0, 0, "A", .{ .fg = .fromHex(0xFFFFFF), .bg = .fromHex(0x102030) });
    s.text(0, 1, "B", .{ .fg = .fromPalette(10), .bg = .fromHex(0x332211) });
    s.at(1, 0).* = .{ .codepoint = 0x1F600, .width = 2, .fg = .fromPalette(14), .bg = .fromHex(0x203040) };
    s.at(2, 0).* = Cell.continuationOf(s.at(1, 0).*);
    s.text(4, 0, "C", .{ .fg = .fromHex(0xFFFFFF), .bg = .fromHex(0x000000) });

    const d = try checkScene(allocator, &off, &renderer, &list, &s, &font, &gpu_atlas, &cpu_atlas, "color-glyph-synth", 2);
    logErr("color glyph synthetic: mismatched={d}/{d} max_diff={d}", .{ d.mismatched, d.total, d.max_channel_diff });
    try testing.expect(d.max_channel_diff <= 2);
    try testing.expectEqual(@as(usize, 0), d.gt2);
    try testing.expectEqual(@as(usize, 1), renderer.stats.color_glyph_quads);
    try testing.expectEqual(@as(usize, 1), gpu_atlas.pageCountOf(.rgba));
    try testing.expectEqual(@as(usize, 1), gpu_atlas.pageCountOf(.alpha));
    const emoji_entry = gpu_atlas.lookup(GlyphKey.forCodepoint(0x1F600, .{})).?;
    try testing.expectEqual(@as(u16, 1), emoji_entry.page);
    try testing.expectEqual(render.font_types.GlyphFormat.rgba, gpu_atlas.entryFormat(emoji_entry));

    // One draw call for the whole cell list (backgrounds + alpha + RGBA).
    try testing.expectEqual(@as(usize, 1), renderer.stats.draw_calls);
}

fn readPixel(px: []const u32, width: u32, x: i32, y: i32) Rgb {
    const ux: usize = @intCast(x);
    const uy: usize = @intCast(y);
    return Rgb.fromXrgb(px[uy * width + ux]);
}

fn expectPixel(px: []const u32, width: u32, x: i32, y: i32, want: Rgb) !void {
    const got = readPixel(px, width, x, y);
    if (!got.eql(want)) {
        logErr("pixel ({d},{d}): got #{x:0>2}{x:0>2}{x:0>2} want #{x:0>2}{x:0>2}{x:0>2}", .{
            x, y, got.r, got.g, got.b, want.r, want.g, want.b,
        });
        return error.TestUnexpectedResult;
    }
}

test "GLES3 images: texture upload, blending, crop, scale, update and z-order" {
    const allocator = testing.allocator;
    var off = try Offscreen.init(allocator, 64, 32);
    defer off.deinit();
    var renderer = try gles.GlesRenderer.init(allocator);
    defer renderer.deinit();
    var list = rl.RenderList.init(allocator);
    defer list.deinit();
    var atlas = try Atlas.init(allocator, 32, 32);
    defer atlas.deinit();
    var images = image_list.ImageList.init(allocator);
    defer images.deinit();

    const black = Rgb.fromHex(0x000000);
    const red = Rgba.init(255, 0, 0, 255);
    const green_half = Rgba.init(0, 255, 0, 128);
    const blue = Rgba.init(0, 0, 255, 255);
    const white = Rgba.init(255, 255, 255, 255);
    const yellow = Rgba.init(255, 255, 0, 255);
    const magenta = Rgba.init(255, 0, 255, 255);

    // 2x2 RGBA texture: row 0 = opaque red, 50% green; row 1 = blue, white.
    const px2x2 = [_]u8{
        255, 0, 0,   255, 0,   255, 0,   128,
        0,   0, 255, 255, 255, 255, 255, 255,
    };
    const tex = try renderer.createImageTexture(2, 2, &px2x2);
    try testing.expect((renderer.imageTextureSize(tex) orelse unreachable).width == 2);
    try testing.expectError(error.InvalidImageData, renderer.createImageTexture(2, 2, px2x2[0..15]));
    try testing.expectError(error.InvalidImageSize, renderer.createImageTexture(0, 2, &px2x2));

    // 1:1 full texture at (2,1): straight-alpha blending over black.
    images.clear();
    images.append(.{ .texture = tex, .dst_x = 2, .dst_y = 1, .layer = .above_text });
    off.begin();
    try renderer.renderFrame(.{ .list = &list, .atlas = &atlas, .clear_rgb = black, .viewport_w = off.width, .viewport_h = off.height, .images = &images });
    var out = try off.readXrgb(allocator);
    defer allocator.free(out);
    try expectPixel(out, off.width, 2, 1, red.toRgb());
    try expectPixel(out, off.width, 3, 1, Rgb.fromXrgb(color.blendOverXrgb(black.toXrgb(), green_half)));
    try expectPixel(out, off.width, 2, 2, blue.toRgb());
    try expectPixel(out, off.width, 3, 2, white.toRgb());
    try expectPixel(out, off.width, 1, 1, black);
    try testing.expectEqual(@as(usize, 1), renderer.stats.image_draws);
    try testing.expectEqual(@as(usize, 0), renderer.stats.draw_calls - renderer.stats.image_draws); // no cell quads

    // Constant opacity multiplies source alpha.
    images.clear();
    images.append(.{ .texture = tex, .dst_x = 6, .dst_y = 1, .opacity = 128, .layer = .above_text });
    off.begin();
    try renderer.renderFrame(.{ .list = &list, .atlas = &atlas, .clear_rgb = black, .viewport_w = off.width, .viewport_h = off.height, .images = &images });
    allocator.free(out);
    out = try off.readXrgb(allocator);
    try expectPixel(out, off.width, 6, 1, Rgb.fromXrgb(color.blendOverXrgb(black.toXrgb(), Rgba.init(255, 0, 0, 128))));
    try expectPixel(out, off.width, 7, 1, Rgb.fromXrgb(color.blendOverXrgb(black.toXrgb(), Rgba.init(0, 255, 0, color.mul255(128, 128)))));

    // Integer crop + scaling: crop the 1x1 red texel to 4x4; crop blue 1x1 1:1.
    images.clear();
    images.append(.{ .texture = tex, .dst_x = 10, .dst_y = 4, .dst_w = 4, .dst_h = 4, .src_x = 0, .src_y = 0, .src_w = 1, .src_h = 1 });
    images.append(.{ .texture = tex, .dst_x = 16, .dst_y = 4, .src_x = 0, .src_y = 1, .src_w = 1, .src_h = 1 });
    off.begin();
    try renderer.renderFrame(.{ .list = &list, .atlas = &atlas, .clear_rgb = black, .viewport_w = off.width, .viewport_h = off.height, .images = &images });
    allocator.free(out);
    out = try off.readXrgb(allocator);
    for (0..4) |dy| {
        for (0..4) |dx| try expectPixel(out, off.width, 10 + @as(i32, @intCast(dx)), 4 + @as(i32, @intCast(dy)), red.toRgb());
    }
    try expectPixel(out, off.width, 16, 4, blue.toRgb());
    try expectPixel(out, off.width, 17, 4, black); // crop is exactly 1x1

    // Sub-rectangle texture update: repaint the red texel yellow.
    const yellow_px = [_]u8{ 255, 255, 0, 255 };
    try renderer.updateImageTextureRect(tex, 0, 0, 1, 1, &yellow_px);
    try testing.expectError(error.UnknownImageTexture, renderer.updateImageTexture(999_999, &yellow_px));
    images.clear();
    images.append(.{ .texture = tex, .dst_x = 20, .dst_y = 5, .src_x = 0, .src_y = 0, .src_w = 1, .src_h = 1 });
    off.begin();
    try renderer.renderFrame(.{ .list = &list, .atlas = &atlas, .clear_rgb = black, .viewport_w = off.width, .viewport_h = off.height, .images = &images });
    allocator.free(out);
    out = try off.readXrgb(allocator);
    try expectPixel(out, off.width, 20, 5, yellow.toRgb());

    // Whole-texture update: 2x2 all blue.
    const all_blue = [_]u8{
        0, 0, 255, 255, 0, 0, 255, 255,
        0, 0, 255, 255, 0, 0, 255, 255,
    };
    try renderer.updateImageTexture(tex, &all_blue);
    images.clear();
    images.append(.{ .texture = tex, .dst_x = 24, .dst_y = 5 });
    off.begin();
    try renderer.renderFrame(.{ .list = &list, .atlas = &atlas, .clear_rgb = black, .viewport_w = off.width, .viewport_h = off.height, .images = &images });
    allocator.free(out);
    out = try off.readXrgb(allocator);
    try expectPixel(out, off.width, 24, 5, blue.toRgb());
    try expectPixel(out, off.width, 25, 6, blue.toRgb());

    // Z-order within a layer: higher z draws later (regardless of append order),
    // equal z keeps append order. Unknown handles are skipped.
    const px_mag = [_]u8{ 255, 0, 255, 255 };
    const px_cyan = [_]u8{ 0, 255, 255, 255 };
    const tex_mag = try renderer.createImageTexture(1, 1, &px_mag);
    const tex_cyan = try renderer.createImageTexture(1, 1, &px_cyan);
    images.clear();
    images.append(.{ .texture = tex, .dst_x = 28, .dst_y = 8, .z = 5 }); // yellow (updated) on top
    images.append(.{ .texture = tex_mag, .dst_x = 28, .dst_y = 8, .z = 0 });
    images.append(.{ .texture = 999_999, .dst_x = 40, .dst_y = 8, .z = 9 });
    images.append(.{ .texture = tex_cyan, .dst_x = 30, .dst_y = 8, .z = 1 });
    images.append(.{ .texture = tex_mag, .dst_x = 30, .dst_y = 8, .z = 1 }); // same z: drawn after cyan
    off.begin();
    try renderer.renderFrame(.{ .list = &list, .atlas = &atlas, .clear_rgb = black, .viewport_w = off.width, .viewport_h = off.height, .images = &images });
    allocator.free(out);
    out = try off.readXrgb(allocator);
    try expectPixel(out, off.width, 28, 8, blue.toRgb());
    try expectPixel(out, off.width, 30, 8, magenta.toRgb());
    try testing.expectEqual(@as(usize, 4), renderer.stats.image_draws);

    // Destroyed handles are skipped and the texture is gone.
    renderer.destroyImageTexture(tex_mag);
    try testing.expect(renderer.imageTextureSize(tex_mag) == null);
    images.clear();
    images.append(.{ .texture = tex_mag, .dst_x = 44, .dst_y = 8 });
    off.begin();
    try renderer.renderFrame(.{ .list = &list, .atlas = &atlas, .clear_rgb = black, .viewport_w = off.width, .viewport_h = off.height, .images = &images });
    allocator.free(out);
    out = try off.readXrgb(allocator);
    try expectPixel(out, off.width, 44, 8, black);
    try testing.expectEqual(@as(usize, 0), renderer.stats.image_draws);
}

test "GLES3 color glyphs: real emoji font matches CPU reference when installed" {
    const allocator = testing.allocator;
    const families = [_][]const u8{ "Noto Color Emoji", "Apple Color Emoji", "Segoe UI Emoji", "Twemoji" };
    var font: ?font_mod.Font = null;
    var picked: []const u8 = "";
    // Prefer the normal terminal font (exercises the emoji fallback face +
    // scaling to the primary cell box); fall back to an emoji family alone.
    {
        var f = try font_mod.Font.init(allocator, .{ .size_pt = 14.0, .dpi = 72.0 });
        if (!f.using_bitmap_fallback) {
            var probe = f.rasterizeGlyph(allocator, 0x1F600, .{}) catch font_mod.GlyphMask{};
            const ok = probe.format == .rgba and !probe.isEmpty();
            probe.deinit(allocator);
            if (ok) {
                font = f;
                picked = "default terminal font fallback";
            } else f.deinit();
        } else f.deinit();
    }
    if (font == null) for (families) |family| {
        var f = try font_mod.Font.init(allocator, .{ .family = family, .size_pt = 16.0, .dpi = 72.0 });
        if (f.using_bitmap_fallback) {
            f.deinit();
            continue;
        }
        var probe = f.rasterizeGlyph(allocator, 0x1F600, .{}) catch {
            f.deinit();
            continue;
        };
        const ok = probe.format == .rgba and !probe.isEmpty();
        probe.deinit(allocator);
        if (!ok) {
            f.deinit();
            continue;
        }
        font = f;
        picked = family;
        break;
    };
    var real_font = font orelse return error.SkipZigTest;
    defer real_font.deinit();
    std.debug.print("\ngpu_tests: real color emoji font {s} cell={d:.2}x{d:.2}\n", .{ picked, real_font.metrics.cell_width, real_font.metrics.cell_height });

    const vw: u32 = @max(640, @as(u32, @intFromFloat(@ceil(real_font.metrics.cell_width * 4.0))) + 16);
    const vh: u32 = @max(360, @as(u32, @intFromFloat(@ceil(real_font.metrics.cell_height * 4.0))) + 16);
    var off = try Offscreen.init(allocator, vw, vh);
    defer off.deinit();
    var renderer = try gles.GlesRenderer.init(allocator);
    defer renderer.deinit();
    var list = rl.RenderList.init(allocator);
    defer list.deinit();
    var gpu_atlas = try Atlas.init(allocator, 1024, 1024);
    defer gpu_atlas.deinit();
    var cpu_atlas = try Atlas.init(allocator, 1024, 1024);
    defer cpu_atlas.deinit();

    var s = try Scene.init(allocator, 4, 2);
    defer s.deinit();
    s.at(0, 0).* = .{ .codepoint = 0x1F600, .width = 2, .fg = .fromPalette(15), .bg = .fromHex(0x203040) };
    s.at(1, 0).* = Cell.continuationOf(s.at(0, 0).*);
    s.at(2, 1).* = .{ .codepoint = 0x1F680, .width = 2, .fg = .fromPalette(14), .bg = .fromHex(0x402030) };
    s.at(3, 1).* = Cell.continuationOf(s.at(2, 1).*);

    const d = try checkScene(allocator, &off, &renderer, &list, &s, &real_font, &gpu_atlas, &cpu_atlas, "real-emoji", 2);
    logErr("real emoji: mismatched={d}/{d} max_diff={d}", .{ d.mismatched, d.total, d.max_channel_diff });
    try testing.expect(d.max_channel_diff <= 2);
    try testing.expectEqual(@as(usize, 0), d.gt2);
    try testing.expect(renderer.stats.color_glyph_quads >= 1);
    try testing.expect(gpu_atlas.pageCountOf(.rgba) >= 1);
}

test "GLES3 image layers interleave with cell backgrounds and text" {
    const allocator = testing.allocator;
    var off = try Offscreen.init(allocator, 32, 18);
    defer off.deinit();
    var renderer = try gles.GlesRenderer.init(allocator);
    defer renderer.deinit();
    var list = rl.RenderList.init(allocator);
    defer list.deinit();
    var atlas = try Atlas.init(allocator, 64, 64);
    defer atlas.deinit();
    var images = image_list.ImageList.init(allocator);
    defer images.deinit();

    const black = Rgb.fromHex(0x000000);
    const red = Rgb.fromHex(0xFF0000);
    const yellow_px = [_]u8{ 255, 255, 0, 255 };
    const cyan_px = [_]u8{ 0, 255, 255, 255 };
    const blue_px = [_]u8{ 0, 0, 255, 255 };
    const yellow = try renderer.createImageTexture(1, 1, &yellow_px);
    const cyan = try renderer.createImageTexture(1, 1, &cyan_px);
    const blue = try renderer.createImageTexture(1, 1, &blue_px);

    // Manual list with explicit painter boundaries:
    //   quad 0: grid background (black 8x8),          clear_end = 1
    //   quad 1: cell background fill (red 4x4),       backgrounds_end = 2
    list.clear();
    list.appendSolid(0, 0, 8, 8, black);
    list.clear_end = list.quads.items.len;
    list.appendSolid(0, 0, 4, 4, red);
    list.backgrounds_end = list.quads.items.len;

    // below_background at (0,0) is covered by the cell background; at (6,6)
    // it stays visible over the grid background.
    // below_text at (0,2) draws over the cell background.
    // above_text at (0,0) draws over the cell background.
    images.clear();
    images.append(.{ .texture = yellow, .dst_x = 0, .dst_y = 0, .layer = .below_background });
    images.append(.{ .texture = yellow, .dst_x = 6, .dst_y = 6, .layer = .below_background });
    images.append(.{ .texture = cyan, .dst_x = 0, .dst_y = 2, .layer = .below_text });
    images.append(.{ .texture = blue, .dst_x = 0, .dst_y = 0, .layer = .above_text });

    off.begin();
    try renderer.renderFrame(.{ .list = &list, .atlas = &atlas, .clear_rgb = Rgb.fromHex(0xFFFFFF), .viewport_w = off.width, .viewport_h = off.height, .images = &images });
    var out = try off.readXrgb(allocator);
    defer allocator.free(out);
    try expectPixel(out, off.width, 0, 0, Rgb.fromHex(0x0000FF)); // above_text wins
    try expectPixel(out, off.width, 0, 1, red); // cell bg over below_background
    try expectPixel(out, off.width, 0, 2, Rgb.fromHex(0x00FFFF)); // below_text over cell bg
    try expectPixel(out, off.width, 1, 3, red); // 1x1 below_text covers only (0,2)
    try expectPixel(out, off.width, 1, 1, red);
    try expectPixel(out, off.width, 6, 6, Rgb.fromHex(0xFFFF00)); // below_background outside cell bg
    try expectPixel(out, off.width, 7, 7, black); // grid background
    try testing.expectEqual(@as(usize, 4), renderer.stats.image_draws);
    // 2 quad ranges + 4 image placements (below_bg has 2) = 6 draw calls.
    try testing.expectEqual(@as(usize, 6), renderer.stats.draw_calls);

    // Real painter output: cell bg red + fallback 'A' white on top of a
    // below_text opaque green image; an above_text magenta pixel covers part
    // of the glyph ink.
    var font = FallbackFont.init();
    var scene = try Scene.init(allocator, 4, 2);
    defer scene.deinit();
    scene.text(0, 0, "A", .{ .fg = .fromHex(0xFFFFFF), .bg = .fromHex(0xFF0000) });
    try rl.build(&list, &scene.snap, &font, &atlas, scene.options());
    const green_px = [_]u8{ 0, 255, 0, 255 };
    const mag_px = [_]u8{ 255, 0, 255, 255 };
    const green = try renderer.createImageTexture(1, 1, &green_px);
    const mag = try renderer.createImageTexture(1, 1, &mag_px);
    images.clear();
    images.append(.{ .texture = green, .dst_x = 0, .dst_y = 0, .dst_w = 6, .dst_h = 9, .layer = .below_text });
    images.append(.{ .texture = mag, .dst_x = 1, .dst_y = 0, .layer = .above_text });
    off.begin();
    try renderer.renderFrame(.{ .list = &list, .atlas = &atlas, .clear_rgb = black, .viewport_w = off.width, .viewport_h = off.height, .images = &images });
    allocator.free(out);
    out = try off.readXrgb(allocator);
    try expectPixel(out, off.width, 0, 0, Rgb.fromHex(0x00FF00)); // below_text covers cell bg, no glyph ink
    try expectPixel(out, off.width, 1, 0, Rgb.fromHex(0xFF00FF)); // above_text over glyph ink
    try expectPixel(out, off.width, 2, 0, Rgb.fromHex(0xFFFFFF)); // 'A' row0 " .###." -> x=2 ink
    try expectPixel(out, off.width, 6, 0, scene.theme.background); // outside cell, grid background
    try testing.expectEqual(@as(usize, 2), renderer.stats.image_draws);
}

test "GLES3 linear-corrected glyph blending matches CPU and differs from native" {
    const allocator = testing.allocator;
    var font = try font_mod.Font.init(allocator, .{ .family = "DejaVu Sans Mono", .size_pt = 14.0, .dpi = 72.0, .use_system_fonts = true });
    defer font.deinit();
    if (font.using_bitmap_fallback) return error.SkipZigTest;

    var off = try Offscreen.init(allocator, 640, 180);
    defer off.deinit();
    var renderer = try gles.GlesRenderer.init(allocator);
    defer renderer.deinit();
    var list = rl.RenderList.init(allocator);
    defer list.deinit();
    var gpu_atlas = try Atlas.init(allocator, 1024, 1024);
    defer gpu_atlas.deinit();
    var cpu_atlas = try Atlas.init(allocator, 1024, 1024);
    defer cpu_atlas.deinit();

    var scene = try Scene.init(allocator, 70, 6);
    defer scene.deinit();
    scene.text(0, 0, "Linear corrected glyph weight 0123456789", .{ .fg = .fromHex(0xC5D1D1), .bg = .fromHex(0x002B36) });
    scene.text(0, 2, "Dark on light theme body text", .{ .fg = .fromHex(0x073642), .bg = .fromHex(0xFDF6E3) });
    scene.text(0, 4, "Red accent on Solarized dark", .{ .fg = .fromHex(0xFF7268), .bg = .fromHex(0x002B36) });
    scene.selection = .{ .start = .{ .row = 0, .col = 4 }, .end = .{ .row = 0, .col = 12 } };

    // Corrected mode must match the CPU reference within LUT/GPU rounding.
    scene.blending = .linear_corrected;
    const d = try checkScene(allocator, &off, &renderer, &list, &scene, &font, &gpu_atlas, &cpu_atlas, "linear-corrected", 4);
    try testing.expect(d.max_channel_diff <= 4);

    // And its antialiased edges must differ measurably from native sRGB blending.
    const corrected = try cpuReference(allocator, off.width, off.height, &scene, &font, &cpu_atlas);
    defer allocator.free(corrected);
    scene.blending = .native;
    const native = try cpuReference(allocator, off.width, off.height, &scene, &font, &cpu_atlas);
    defer allocator.free(native);
    const delta = diffXrgb(corrected, native, off.width, off.height);
    try testing.expect(delta.mismatched > 100);
}
