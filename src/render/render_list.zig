//! GPU-neutral ordered quad list built from the shared painter output.
//!
//! `grid.paint` drives a `grid.PaintSink`; `render_list.Target` is the sink
//! that records every fill and glyph as one compact `Quad` for the GLES3
//! instanced renderer in `gles_renderer.zig`.
//!
//! **Quad layout (40 bytes, 4-byte aligned).** One instance = one rectangle:
//!
//! ```text
//! offset  size  field   meaning
//!   0      16   x,y,w,h destination rect in device pixels (top-left origin)
//!  16      16   u0..v1  normalized atlas UV rect (v=0 is the first atlas row)
//!  32       4   rgba    straight-alpha colour (normalized u8); rgb = fill or
//!                       text colour, a = opacity multiplier
//!  36       1   kind    QuadKind: 0 solid, 1 alpha glyph, 2 RGBA colour glyph
//!  37       1   layer   atlas texture-array layer (per format)
//!  38       2   pad     reserved, zero
//! ```
//!
//! The renderer binds two `GL_TEXTURE_2D_ARRAY` atlases (an `R8` array for
//! `alpha` glyph pages and an `RGBA8` array for `rgba` colour-glyph pages);
//! `kind` selects the shader path and `layer` the array slice, so the whole
//! terminal cell list still draws in a single instanced call. Solid fills keep
//! the historical sentinel `u0 < 0` in addition to `kind == .solid`.
//!
//! **Atlas lifecycle.** `grid.paint` brackets a pass with `Atlas.beginFrame` /
//! `endFrame`: every page it looks up or inserts into is pinned for the pass,
//! so a later miss can only evict pages this frame has not referenced (or
//! fails with `error.AtlasFull` when every page is pinned at the hard cap).
//! `build` surfaces `error.AtlasFull` as `error.GlyphAtlasOverflow`; UVs in the
//! list are never stale. **Layer boundaries** (`clear_end`, `backgrounds_end`)
//! record where the painter emitted its grid-background and cell-background
//! passes so the GPU renderer can interleave image layers (`image_list.zig`)
//! between backgrounds and text.

const std = @import("std");
const color = @import("color.zig");
const grid = @import("grid.zig");
const atlas_mod = @import("atlas.zig");
const font_types = @import("font_types.zig");
const GlyphKey = font_types.GlyphKey;

pub const Rgb = color.Rgb;
pub const Atlas = atlas_mod.Atlas;
pub const AtlasEntry = atlas_mod.Atlas.Entry;

/// What a `Quad` samples (or `solid` for an untextured fill).
pub const QuadKind = enum(u8) {
    solid = 0,
    /// 8-bit coverage from the alpha texture array, tinted with `rgba.rgb`.
    alpha = 1,
    /// Straight-alpha RGBA from the colour texture array (own colours).
    rgba = 2,
};

/// One quad in device pixels (top-left origin, y down). See the file header
/// for the byte layout. `layer` is the texture-array slice within the selected
/// format; `u0 < 0` marks solid fills.
pub const Quad = extern struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    u0: f32,
    v0: f32,
    u1: f32,
    v1: f32,
    rgba: [4]u8,
    kind: QuadKind,
    layer: u8,
    pad: [2]u8,
};

comptime {
    if (@sizeOf(Quad) != 40) @compileError("Quad must stay 40 bytes (instanced attribute layout)");
    if (@offsetOf(Quad, "kind") != 36 or @offsetOf(Quad, "layer") != 37)
        @compileError("Quad meta attribute must stay at byte offset 36");
}

pub const RenderList = struct {
    allocator: std.mem.Allocator,
    quads: std.ArrayListUnmanaged(Quad) = .empty,
    solid_count: usize = 0,
    glyph_count: usize = 0,
    /// Subset of `glyph_count` drawn from `.rgba` (colour) atlas pages.
    color_glyph_count: usize = 0,
    /// Quad index just after the painter's grid-background fill (null when the
    /// list was not produced by `build`/`Target`).
    clear_end: ?usize = null,
    /// Quad index just after all cell backgrounds and before glyphs.
    backgrounds_end: ?usize = null,
    /// Set by the append helpers on allocation failure; `build` and callers
    /// surface it as `error.OutOfMemory` (the sink callbacks return void).
    oom: bool = false,

    pub fn init(allocator: std.mem.Allocator) RenderList {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *RenderList) void {
        self.quads.deinit(self.allocator);
        self.* = undefined;
    }

    /// Empty the list while keeping the backing allocation for reuse.
    pub fn clear(self: *RenderList) void {
        self.quads.clearRetainingCapacity();
        self.solid_count = 0;
        self.glyph_count = 0;
        self.color_glyph_count = 0;
        self.clear_end = null;
        self.backgrounds_end = null;
        self.oom = false;
    }

    pub fn count(self: *const RenderList) usize {
        return self.quads.items.len;
    }

    /// Bytes uploaded per frame for the instanced quad buffer (40 B/quad).
    pub fn uploadBytes(self: *const RenderList) usize {
        return self.quads.items.len * @sizeOf(Quad);
    }

    pub fn appendSolid(self: *RenderList, x: i32, y: i32, w: i32, h: i32, rgb: Rgb) void {
        if (w <= 0 or h <= 0) return;
        self.quads.append(self.allocator, .{
            .x = @floatFromInt(x),
            .y = @floatFromInt(y),
            .w = @floatFromInt(w),
            .h = @floatFromInt(h),
            .u0 = -1,
            .v0 = -1,
            .u1 = -1,
            .v1 = -1,
            .rgba = .{ rgb.r, rgb.g, rgb.b, 255 },
            .kind = .solid,
            .layer = 0,
            .pad = .{ 0, 0 },
        }) catch {
            self.oom = true;
            return;
        };
        self.solid_count += 1;
    }

    /// Append one atlas glyph quad. `atlas` supplies the page dimensions, the
    /// page format (`.alpha` / `.rgba`) and the page's texture-array layer.
    /// `rgb` is the cell foreground (used by `.alpha`; ignored by `.rgba`).
    pub fn appendGlyph(
        self: *RenderList,
        atlas: *const Atlas,
        entry: AtlasEntry,
        x: i32,
        y: i32,
        rgb: Rgb,
    ) void {
        if (entry.w == 0 or entry.h == 0) return;
        if (entry.page >= atlas.pageCount()) return;
        const page = atlas.pageAt(entry.page);
        if (page.layer > std.math.maxInt(u8)) return;
        const fw: f32 = @floatFromInt(atlas.width);
        const fh: f32 = @floatFromInt(atlas.height);
        const uv_u0 = @as(f32, @floatFromInt(entry.x)) / fw;
        const uv_v0 = @as(f32, @floatFromInt(entry.y)) / fh;
        const uv_u1 = @as(f32, @floatFromInt(@as(u32, entry.x) + entry.w)) / fw;
        const uv_v1 = @as(f32, @floatFromInt(@as(u32, entry.y) + entry.h)) / fh;
        const kind: QuadKind = switch (page.format) {
            .alpha => .alpha,
            .rgba => .rgba,
        };
        self.quads.append(self.allocator, .{
            .x = @floatFromInt(x),
            .y = @floatFromInt(y),
            .w = @floatFromInt(entry.w),
            .h = @floatFromInt(entry.h),
            .u0 = uv_u0,
            .v0 = uv_v0,
            .u1 = uv_u1,
            .v1 = uv_v1,
            .rgba = .{ rgb.r, rgb.g, rgb.b, 255 },
            .kind = kind,
            .layer = @intCast(page.layer),
            .pad = .{ 0, 0 },
        }) catch {
            self.oom = true;
            return;
        };
        self.glyph_count += 1;
        if (kind == .rgba) self.color_glyph_count += 1;
    }
};

/// `grid.PaintSink` that records quads into a `RenderList`.
pub const Target = struct {
    list: *RenderList,
    /// Retained for compatibility; pinned-page eviction means atlas texels
    /// referenced earlier in a pass are never invalidated mid-frame.
    cleared_mid_frame: bool = false,

    pub fn init(list: *RenderList) Target {
        return .{ .list = list };
    }

    pub fn sink(self: *Target) grid.PaintSink {
        return .{
            .ctx = self,
            .fill_rect = fillRectFn,
            .glyph = glyphFn,
            .boundary = boundaryFn,
            .flush = flushFn,
        };
    }

    fn fillRectFn(ctx: *anyopaque, x: i32, y: i32, w: i32, h: i32, rgb: Rgb) void {
        const self: *Target = @ptrCast(@alignCast(ctx));
        self.list.appendSolid(x, y, w, h, rgb);
    }

    fn glyphFn(ctx: *anyopaque, atlas: *const Atlas, entry: AtlasEntry, x: i32, y: i32, rgb: Rgb) void {
        const self: *Target = @ptrCast(@alignCast(ctx));
        self.list.appendGlyph(atlas, entry, x, y, rgb);
    }

    fn boundaryFn(ctx: *anyopaque, mark: grid.PaintMark) void {
        const self: *Target = @ptrCast(@alignCast(ctx));
        switch (mark) {
            .grid_background => self.list.clear_end = self.list.quads.items.len,
            .cell_backgrounds => self.list.backgrounds_end = self.list.quads.items.len,
        }
    }

    fn flushFn(ctx: *anyopaque, atlas: *const Atlas) void {
        const self: *Target = @ptrCast(@alignCast(ctx));
        _ = atlas;
        self.cleared_mid_frame = true;
    }
};

/// Build `list` from `snapshot` through the shared painter (`grid.paint`).
///
/// The list is cleared first; atlas lookups/insertions go through the
/// cache-first, frame-pinned `Atlas` API so glyphs already emitted keep their
/// pages for the whole pass. If every atlas page of a format is pinned at the
/// hard cap, the painter's `error.AtlasFull` is surfaced as
/// `error.GlyphAtlasOverflow` (no stale UVs are ever emitted).
pub fn build(
    list: *RenderList,
    snapshot: *const grid.Snapshot,
    font: anytype,
    atlas: *Atlas,
    options: grid.RenderOptions,
) !void {
    list.clear();
    var target = Target.init(list);
    grid.paint(target.sink(), snapshot, font, atlas, options) catch |err| switch (err) {
        error.AtlasFull => return error.GlyphAtlasOverflow,
        else => return err,
    };
    if (list.oom) return error.OutOfMemory;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "RenderList encodes solid/alpha/RGBA quads in 40-byte instances" {
    try testing.expectEqual(@as(usize, 40), @sizeOf(Quad));
    var list = RenderList.init(testing.allocator);
    defer list.deinit();

    list.appendSolid(3, 4, 6, 9, Rgb.fromHex(0x112233));
    try testing.expectEqual(@as(usize, 1), list.count());
    const q = list.quads.items[0];
    try testing.expectEqual(@as(f32, 3), q.x);
    try testing.expectEqual(@as(f32, 4), q.y);
    try testing.expectEqual(@as(f32, 6), q.w);
    try testing.expectEqual(@as(f32, 9), q.h);
    try testing.expect(q.u0 < 0 and q.v0 < 0 and q.u1 < 0 and q.v1 < 0);
    try testing.expectEqual(QuadKind.solid, q.kind);
    try testing.expectEqual(@as(u8, 0), q.layer);
    try testing.expectEqualSlices(u8, &.{ 0x11, 0x22, 0x33, 255 }, &q.rgba);
    try testing.expectEqual(@as(usize, 40), list.uploadBytes());

    // Degenerate fills are skipped.
    list.appendSolid(0, 0, 0, 5, Rgb.fromHex(0));
    list.appendSolid(0, 0, 5, -1, Rgb.fromHex(0));
    try testing.expectEqual(@as(usize, 1), list.count());

    list.clear();
    try testing.expectEqual(@as(usize, 0), list.count());
    try testing.expectEqual(@as(usize, 0), list.uploadBytes());
    try testing.expectEqual(@as(?usize, null), list.clear_end);
    try testing.expectEqual(@as(?usize, null), list.backgrounds_end);

    var atlas = try Atlas.init(testing.allocator, 1024, 512);
    defer atlas.deinit();
    const cov = [_]u8{ 255, 128, 0, 255 };
    const alpha_entry = try atlas.addSynthetic(GlyphKey.forCodepoint('A', .{}), 2, 2, &cov);
    list.appendGlyph(&atlas, .{ .x = 0, .y = 0, .w = 0, .h = 0 }, 0, 0, Rgb.fromHex(0xFFFFFF));
    try testing.expectEqual(@as(usize, 0), list.count());
    list.appendGlyph(&atlas, alpha_entry, 10, 20, Rgb.fromHex(0xABCDEF));
    try testing.expectEqual(@as(usize, 1), list.count());
    const g = list.quads.items[0];
    try testing.expectApproxEqAbs(@as(f32, 0.0 / 1024.0), g.u0, 1e-7);
    try testing.expectApproxEqAbs(@as(f32, 0.0 / 512.0), g.v0, 1e-7);
    try testing.expectApproxEqAbs(@as(f32, 2.0 / 1024.0), g.u1, 1e-7);
    try testing.expectApproxEqAbs(@as(f32, 2.0 / 512.0), g.v1, 1e-7);
    try testing.expectEqual(QuadKind.alpha, g.kind);
    try testing.expectEqual(@as(u8, 0), g.layer);
    try testing.expectEqualSlices(u8, &.{ 0xAB, 0xCD, 0xEF, 255 }, &g.rgba);

    const rgba_px = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
    const rgba_entry = try atlas.addSyntheticRgba(GlyphKey.forCodepoint(0x1F600, .{}), 2, 2, &rgba_px);
    list.appendGlyph(&atlas, rgba_entry, 30, 40, Rgb.fromHex(0));
    const c = list.quads.items[1];
    try testing.expectEqual(QuadKind.rgba, c.kind);
    try testing.expectEqual(@as(u8, 0), c.layer); // layer within RGBA array
    try testing.expectEqual(@as(usize, 0), list.solid_count);
    try testing.expectEqual(@as(usize, 2), list.glyph_count);
    try testing.expectEqual(@as(usize, 1), list.color_glyph_count);
    try testing.expectEqual(@as(usize, 80), list.uploadBytes());
}

const RelTestColorFont = struct {
    metrics: font_types.Metrics = @import("fallback_font.zig").default_metrics,

    pub fn init() RelTestColorFont {
        return .{};
    }

    pub fn rasterizeGlyph(self: *RelTestColorFont, allocator: std.mem.Allocator, codepoint: u21, style: font_types.Style) !font_types.GlyphMask {
        _ = self;
        _ = style;
        if (codepoint == 0x1F600) {
            const px = [_]u8{
                255, 0, 0,   255, 0,   255, 0,   255,
                0,   0, 255, 255, 255, 255, 255, 128,
            };
            const buf = try allocator.dupe(u8, &px);
            return .{ .width = 2, .height = 2, .left = 0, .top = 7, .advance = 12, .coverage = buf, .format = .rgba };
        }
        const cov = try allocator.alloc(u8, 1);
        cov[0] = 255;
        return .{ .width = 1, .height = 1, .left = 0, .top = 7, .advance = 6, .coverage = cov };
    }
};

test "build records layer boundaries and RGBA glyph quads" {
    const fallback_font = @import("fallback_font.zig");
    var font = fallback_font.FallbackFont.init();
    const theme = grid.Theme.defaultDark();
    var list = RenderList.init(testing.allocator);
    defer list.deinit();

    // Row with themed background + one ASCII glyph.
    var cells = [_]grid.Cell{
        .{ .codepoint = 'A', .fg = .fromHex(0xFFFFFF) },
        .{ .codepoint = 'B', .bg = .fromPalette(4), .fg = .fromHex(0x00FF00) },
    };
    var snap: grid.Snapshot = .{ .cells = &cells, .cols = 2, .rows = 1 };
    var atlas = try Atlas.init(testing.allocator, 64, 64);
    defer atlas.deinit();
    try build(&list, &snap, &font, &atlas, .{ .theme = &theme, .cursor = .{ .row = 0, .col = 0, .style = .bar } });
    try testing.expectEqual(@as(usize, 1), list.clear_end.?); // grid background fill
    try testing.expect(list.backgrounds_end.? >= list.clear_end.?);
    try testing.expect(list.backgrounds_end.? <= list.count());
    try testing.expectEqual(@as(usize, 0), list.color_glyph_count);
    try testing.expect(list.glyph_count >= 2);
    try testing.expect(list.solid_count >= 1);

    // Colour glyph came through the RGBA page as a `kind == .rgba` quad.
    var color_font = RelTestColorFont.init();
    var ccells = [_]grid.Cell{
        .{ .codepoint = 0x1F600, .width = 2, .fg = .fromHex(0xFFFFFF) },
        grid.Cell.continuationOf(.{ .codepoint = 0x1F600, .width = 2 }),
    };
    var csnap: grid.Snapshot = .{ .cells = &ccells, .cols = 2, .rows = 1 };
    try build(&list, &csnap, &color_font, &atlas, .{ .theme = &theme });
    try testing.expectEqual(@as(usize, 1), list.color_glyph_count);
    try testing.expectEqual(@as(usize, 1), list.glyph_count);
    var found_rgba = false;
    for (list.quads.items) |q| {
        if (q.kind == .rgba) {
            found_rgba = true;
            try testing.expectEqual(@as(f32, 2), q.w);
            try testing.expectEqual(@as(u8, 0), q.layer);
        }
    }
    try testing.expect(found_rgba);
}

test "build rolls over atlas pages without stale UVs and reports overflow at the pinned hard cap" {
    const fallback_font = @import("fallback_font.zig");
    var font = fallback_font.FallbackFont.init();
    const theme = grid.Theme.defaultDark();
    var list = RenderList.init(testing.allocator);
    defer list.deinit();

    var cells: [12]grid.Cell = undefined;
    for (&cells, 0..) |*c, i| c.* = .{ .codepoint = @as(u21, 'A') + @as(u21, @intCast(i)), .fg = .fromPalette(@intCast(1 + i % 14)) };
    var snap: grid.Snapshot = .{ .cells = &cells, .cols = 12, .rows = 1 };

    // 16x16 page holds 4 fallback glyphs -> 12 glyphs need 3 pages, all kept
    // (no clear, no retry).
    var atlas = try Atlas.init(testing.allocator, 16, 16);
    defer atlas.deinit();
    try build(&list, &snap, &font, &atlas, .{ .theme = &theme });
    try testing.expectEqual(@as(usize, 3), atlas.pageCount());
    try testing.expectEqual(@as(u32, 0), atlas.pageAt(0).generation);
    try testing.expectEqual(@as(u32, 0), atlas.pageAt(1).generation);
    try testing.expectEqual(@as(u32, 0), atlas.pageAt(2).generation);
    try testing.expectEqual(@as(usize, 12), list.glyph_count);
    var layers_seen: [3]bool = .{ false, false, false };
    for (list.quads.items) |q| {
        if (q.kind == .alpha) layers_seen[q.layer] = true;
    }
    try testing.expect(layers_seen[0] and layers_seen[1] and layers_seen[2]);
    try testing.expect(atlas.contains(GlyphKey.forCodepoint('L', .{})));

    // One-page hard cap: fails loudly, referenced page untouched.
    var tiny = try Atlas.initWithLimits(testing.allocator, 16, 16, .{
        .alpha_pages = 1,
        .alpha_pages_hard = 1,
        .rgba_pages = 1,
        .rgba_pages_hard = 1,
    });
    defer tiny.deinit();
    try testing.expectError(error.GlyphAtlasOverflow, build(&list, &snap, &font, &tiny, .{ .theme = &theme }));
    try testing.expectEqual(@as(usize, 1), tiny.pageCount());
    try testing.expectEqual(@as(u32, 0), tiny.pageAt(0).generation);
    try testing.expect(tiny.contains(GlyphKey.forCodepoint('A', .{})));
}
