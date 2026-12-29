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
        return .{ .theme = &self.theme, .cursor = self.cursor, .selection = self.selection };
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
    try renderer.render(list, atlas, scene.theme.background, off.width, off.height);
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
    var font = try font_mod.Font.init(allocator, .{ .family = family, .size_px = 14.0, .use_system_fonts = true });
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
    var font = try font_mod.Font.init(allocator, .{ .family = "DejaVu Sans Mono", .size_px = 14.0, .use_system_fonts = true });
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

    // 1. First frame: whole page uploaded (16 KiB) even though no glyph exists.
    var blank = try Scene.init(allocator, 2, 2);
    defer blank.deinit();
    {
        const px = try gpuReference(allocator, &off, &renderer, &list, &blank, &font, &gpu_atlas);
        defer allocator.free(px);
        try testing.expect(renderer.stats.atlas_full_upload);
        try testing.expectEqual(@as(usize, 128 * 128), renderer.stats.atlas_bytes);
        // A blank grid still emits one background-fill quad (no glyph quads).
        try testing.expectEqual(@as(usize, 1), renderer.stats.draw_calls);
        try testing.expectEqual(@as(usize, 36), renderer.stats.geometry_bytes);
        try testing.expectEqual(@as(usize, 0), renderer.stats.glyph_quads);
    }

    // 2. Test card: new glyphs arrive through a dirty sub-rectangle upload.
    var card = Scene.fromCard(allocator, try grid.makeTestCard(allocator, 40, 8));
    defer card.deinit();
    {
        const cpu_px = try cpuReference(allocator, off.width, off.height, &card, &font, &cpu_atlas);
        defer allocator.free(cpu_px);
        const gpu_px = try gpuReference(allocator, &off, &renderer, &list, &card, &font, &gpu_atlas);
        defer allocator.free(gpu_px);
        const d = diffXrgb(cpu_px, gpu_px, off.width, off.height);
        try testing.expectEqual(@as(usize, 0), d.mismatched);
        try testing.expect(!renderer.stats.atlas_full_upload);
        try testing.expect(renderer.stats.atlas_bytes > 0);
        try testing.expect(renderer.stats.atlas_bytes < 128 * 128);
    }

    // 3. Same scene again: nothing new in the atlas, zero atlas bytes, one draw.
    {
        const gpu_px = try gpuReference(allocator, &off, &renderer, &list, &card, &font, &gpu_atlas);
        defer allocator.free(gpu_px);
        try testing.expect(!renderer.stats.atlas_full_upload);
        try testing.expectEqual(@as(usize, 0), renderer.stats.atlas_bytes);
        try testing.expectEqual(@as(usize, 1), renderer.stats.draw_calls);
        try testing.expectEqual(@as(usize, 36), renderer.stats.geometry_bytes / list.count());
    }

    // 4. Fresh 128x128 page: fill it with ~300 unique codepoint keys, then
    //    paint a card needing ~100 new glyphs. The atlas clears mid-frame,
    //    build() retries against the fresh page, the renderer uploads the
    //    whole page and the result still matches the CPU reference exactly.
    {
        var prefill = try Scene.init(allocator, 20, 15);
        defer prefill.deinit();
        for (prefill.cells, 0..) |*cell, i| cell.* = .{ .codepoint = 0x0400 + @as(u21, @intCast(i)), .fg = .fromPalette(@intCast(1 + i % 14)) };
        var clear_atlas = try Atlas.init(allocator, 128, 128);
        defer clear_atlas.deinit();
        renderer.invalidateAtlas(); // replacing the Atlas instance: force full upload
        {
            const px = try gpuReference(allocator, &off, &renderer, &list, &prefill, &font, &clear_atlas);
            defer allocator.free(px);
            try testing.expectEqual(@as(u32, 0), clear_atlas.generation);
            try testing.expect(clear_atlas.count() > 250);
        }
        {
            // CPU reference with a fresh 128x128 atlas (the card's glyphs fit).
            var fresh_cpu_atlas = try Atlas.init(allocator, 128, 128);
            defer fresh_cpu_atlas.deinit();
            const cpu_px = try cpuReference(allocator, off.width, off.height, &card, &font, &fresh_cpu_atlas);
            defer allocator.free(cpu_px);
            const gpu_px = try gpuReference(allocator, &off, &renderer, &list, &card, &font, &clear_atlas);
            defer allocator.free(gpu_px);
            const d = diffXrgb(cpu_px, gpu_px, off.width, off.height);
            logErr("mid-frame clear retry: mismatched={d} max_diff={d} atlas_gen={d} full_upload={}", .{ d.mismatched, d.max_channel_diff, clear_atlas.generation, renderer.stats.atlas_full_upload });
            try testing.expectEqual(@as(u32, 1), clear_atlas.generation);
            try testing.expectEqual(@as(usize, 0), d.mismatched);
            try testing.expect(renderer.stats.atlas_full_upload);
        }
    }

    // 5. A page too small for one frame's glyphs fails loudly during build.
    {
        var tiny = try Atlas.init(allocator, 64, 64);
        defer tiny.deinit();
        var big = Scene.fromCard(allocator, try grid.makeTestCard(allocator, 80, 24));
        defer big.deinit();
        try testing.expectError(error.GlyphAtlasOverflow, rl.build(&list, &big.snap, &font, &tiny, big.options()));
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
