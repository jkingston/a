//! GPU-neutral ordered quad list built from the shared painter output.
//!
//! `grid.paint` drives a `grid.PaintSink`; `render_list.Target` is the sink
//! that records every fill/glyph as one 36-byte `Quad` (oriented for the GLES3
//! instanced renderer in `gles_renderer.zig`). Solid fills use the sentinel
//! `u0 < 0` instead of a texture lookup, so backgrounds, selection, cursor,
//! underline and strike share the single glyph pipeline / single draw call.
//!
//! The painter inserts glyphs into `atlas.Atlas` and extends its dirty
//! rectangle (or bumps `generation` when a full page is cleared). The GPU
//! renderer consumes `atlas.takeDirty()` when syncing the R8 texture; a clear
//! that happens while a frame is being recorded calls the sink's `flush`
//! callback, and `build` throws away the partial list and paints the frame
//! again against the fresh page (or fails with `error.GlyphAtlasOverflow` when
//! one frame's distinct glyphs cannot fit a single atlas page).

const std = @import("std");
const color = @import("color.zig");
const grid = @import("grid.zig");
const atlas_mod = @import("atlas.zig");

pub const Rgb = color.Rgb;
pub const Atlas = atlas_mod.Atlas;
pub const AtlasEntry = atlas_mod.Atlas.Entry;

/// One quad in device pixels (top-left origin, y down). `u0 < 0` means solid
/// fill (the fragment shader skips the atlas fetch); otherwise the UVs address
/// the R8 glyph atlas with `v = 0` at the first atlas row (no flip: row 0 of
/// the atlas maps to `v = 0`, which the quads use for their top edge).
/// `rgba` is straight alpha, normalized u8; the painter currently emits
/// opaque colours only, but translucent overlays work without API changes.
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
};

comptime {
    if (@sizeOf(Quad) != 36) @compileError("Quad must stay 36 bytes (instanced attribute layout)");
}

pub const RenderList = struct {
    allocator: std.mem.Allocator,
    quads: std.ArrayListUnmanaged(Quad) = .empty,
    solid_count: usize = 0,
    glyph_count: usize = 0,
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
        self.oom = false;
    }

    pub fn count(self: *const RenderList) usize {
        return self.quads.items.len;
    }

    /// Bytes uploaded per frame for the instanced quad buffer (36 B/quad).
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
        }) catch {
            self.oom = true;
            return;
        };
        self.solid_count += 1;
    }

    pub fn appendGlyph(
        self: *RenderList,
        atlas_w: u32,
        atlas_h: u32,
        entry: AtlasEntry,
        x: i32,
        y: i32,
        rgb: Rgb,
    ) void {
        if (entry.w == 0 or entry.h == 0) return;
        const fw: f32 = @floatFromInt(atlas_w);
        const fh: f32 = @floatFromInt(atlas_h);
        const uv_u0 = @as(f32, @floatFromInt(entry.x)) / fw;
        const uv_v0 = @as(f32, @floatFromInt(entry.y)) / fh;
        const uv_u1 = @as(f32, @floatFromInt(@as(u32, entry.x) + entry.w)) / fw;
        const uv_v1 = @as(f32, @floatFromInt(@as(u32, entry.y) + entry.h)) / fh;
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
        }) catch {
            self.oom = true;
            return;
        };
        self.glyph_count += 1;
    }
};

/// `grid.PaintSink` that records quads into a `RenderList`.
pub const Target = struct {
    list: *RenderList,
    /// True when the painter had to clear a full atlas page during this pass;
    /// quads recorded before the flush may reference overwritten texels, so
    /// `build` discards the list and paints again.
    cleared_mid_frame: bool = false,

    pub fn init(list: *RenderList) Target {
        return .{ .list = list };
    }

    pub fn sink(self: *Target) grid.PaintSink {
        return .{ .ctx = self, .fill_rect = fillRectFn, .glyph = glyphFn, .flush = flushFn };
    }

    fn fillRectFn(ctx: *anyopaque, x: i32, y: i32, w: i32, h: i32, rgb: Rgb) void {
        const self: *Target = @ptrCast(@alignCast(ctx));
        self.list.appendSolid(x, y, w, h, rgb);
    }

    fn glyphFn(ctx: *anyopaque, atlas: *const Atlas, entry: AtlasEntry, x: i32, y: i32, rgb: Rgb) void {
        const self: *Target = @ptrCast(@alignCast(ctx));
        self.list.appendGlyph(atlas.width, atlas.height, entry, x, y, rgb);
    }

    fn flushFn(ctx: *anyopaque, atlas: *const Atlas) void {
        const self: *Target = @ptrCast(@alignCast(ctx));
        _ = atlas;
        self.cleared_mid_frame = true;
    }
};

/// Build `list` from `snapshot` through the shared painter (`grid.paint`).
///
/// The list is cleared first; atlas insertions go through `atlas.getOrInsert`
/// (cache-first) and extend the atlas dirty rect / generation. If the atlas is
/// cleared mid-frame, the partial list is discarded and the frame is painted
/// once more against the fresh page; a second mid-frame clear means one
/// frame's distinct glyphs cannot fit the atlas page and returns
/// `error.GlyphAtlasOverflow` (size the atlas for the working set rather than
/// emitting stale UVs).
pub fn build(
    list: *RenderList,
    snapshot: *const grid.Snapshot,
    font: anytype,
    atlas: *Atlas,
    options: grid.RenderOptions,
) !void {
    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        list.clear();
        var target = Target.init(list);
        try grid.paint(target.sink(), snapshot, font, atlas, options);
        if (list.oom) return error.OutOfMemory;
        if (!target.cleared_mid_frame) return;
        if (attempt >= 1) return error.GlyphAtlasOverflow;
    }
}

test "RenderList encodes solid sentinel UVs, glyph atlas UVs and 36-byte quads" {
    const testing = std.testing;
    try testing.expectEqual(@as(usize, 36), @sizeOf(Quad));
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
    try testing.expectEqualSlices(u8, &.{ 0x11, 0x22, 0x33, 255 }, &q.rgba);
    try testing.expectEqual(@as(usize, 36), list.uploadBytes());

    // Degenerate fills are skipped.
    list.appendSolid(0, 0, 0, 5, Rgb.fromHex(0));
    list.appendSolid(0, 0, 5, -1, Rgb.fromHex(0));
    try testing.expectEqual(@as(usize, 1), list.count());

    list.clear();
    try testing.expectEqual(@as(usize, 0), list.count());
    try testing.expectEqual(@as(usize, 0), list.uploadBytes());

    // Empty entries are skipped; non-empty entries map to atlas UVs.
    list.appendGlyph(1024, 512, .{ .x = 0, .y = 0, .w = 0, .h = 0 }, 0, 0, Rgb.fromHex(0xFFFFFF));
    try testing.expectEqual(@as(usize, 0), list.count());
    list.appendGlyph(1024, 512, .{ .x = 64, .y = 32, .w = 8, .h = 16, .left = 1, .top = 12 }, 10, 20, Rgb.fromHex(0xABCDEF));
    try testing.expectEqual(@as(usize, 1), list.count());
    const g = list.quads.items[0];
    try testing.expectApproxEqAbs(@as(f32, 64.0 / 1024.0), g.u0, 1e-7);
    try testing.expectApproxEqAbs(@as(f32, 32.0 / 512.0), g.v0, 1e-7);
    try testing.expectApproxEqAbs(@as(f32, 72.0 / 1024.0), g.u1, 1e-7);
    try testing.expectApproxEqAbs(@as(f32, 48.0 / 512.0), g.v1, 1e-7);
    try testing.expectEqual(@as(usize, 0), list.solid_count);
    try testing.expectEqual(@as(usize, 1), list.glyph_count);
}

test "build retries a frame after a mid-frame atlas clear and fails on overflow" {
    const testing = std.testing;
    const fallback_font = @import("fallback_font.zig");
    var font = fallback_font.FallbackFont.init();
    const theme = grid.Theme.defaultDark();
    var list = RenderList.init(testing.allocator);
    defer list.deinit();

    // 128x128 page (~336 glyph slots): fill it with ~300 unique codepoint
    // keys, then paint a card needing ~100 more; the page clears mid-frame.
    const a_cells = try testing.allocator.alloc(grid.Cell, 20 * 15);
    defer testing.allocator.free(a_cells);
    for (a_cells, 0..) |*c, i| c.* = .{ .codepoint = 0x0400 + @as(u21, @intCast(i)), .fg = .fromPalette(@intCast(1 + i % 14)) };
    const a_snap: grid.Snapshot = .{ .cells = a_cells, .cols = 20, .rows = 15 };
    var atlas = try Atlas.init(testing.allocator, 128, 128);
    defer atlas.deinit();
    try build(&list, &a_snap, &font, &atlas, .{ .theme = &theme });
    try testing.expectEqual(@as(u32, 0), atlas.generation);
    try testing.expect(atlas.count() > 250);

    var card = try grid.makeTestCard(testing.allocator, 40, 8);
    defer card.deinit(testing.allocator);
    try build(&list, &card, &font, &atlas, .{ .theme = &theme });
    try testing.expectEqual(@as(u32, 1), atlas.generation);
    try testing.expect(list.count() > 0);

    // GPU would now upload the whole page (generation changed) and draw the
    // retried list; the discarded partial list never reaches the renderer.
    const dirty = atlas.takeDirty();
    try testing.expectEqual(@as(u32, 1), dirty.generation);
    try testing.expect(dirty.rect != null);

    // A 64x64 page cannot hold one 80x24 card's glyphs: fail loudly.
    var tiny = try Atlas.init(testing.allocator, 64, 64);
    defer tiny.deinit();
    var big = try grid.makeTestCard(testing.allocator, 80, 24);
    defer big.deinit(testing.allocator);
    try testing.expectError(error.GlyphAtlasOverflow, build(&list, &big, &font, &tiny, .{ .theme = &theme }));
}
