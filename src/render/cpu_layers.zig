//! CPU compositor with Kitty-image layer boundaries.
//!
//! `grid.paint` emits a grid background fill, cell backgrounds, then text /
//! decorations / cursor. The GPU renderer splits the recorded quad list at
//! those same boundaries to draw `.below_background` and `.below_text`
//! images. This module provides the CPU equivalent: a `PaintSink` that
//! composites directly into a `Frame` and draws image placements in the same
//! layer order. Used by the DRM CPU fallback and headless/golden rendering.

const std = @import("std");
const grid = @import("grid.zig");
const frame_mod = @import("frame.zig");
const atlas_mod = @import("atlas.zig");
const image_list = @import("image_list.zig");
const color = @import("color.zig");

/// Paint `snapshot` into `frame`, including `images` composited at the layer
/// boundaries. `refs` maps each quad's `texture` handle (a CPU index) to its
/// decoded RGBA pixels.
pub fn paintLayered(
    frame: *frame_mod.Frame,
    snapshot: *const grid.Snapshot,
    font: anytype,
    atlas: *atlas_mod.Atlas,
    options: grid.RenderOptions,
    images: *const image_list.ImageList,
    refs: []const image_list.CpuImage,
) !void {
    var sink: CpuLayerSink = .{ .frame = frame, .images = images, .refs = refs, .blending = options.blending };
    try grid.paint(sink.sink(), snapshot, font, atlas, options);
    sink.drawLayer(.above_text);
}

const CpuLayerSink = struct {
    frame: *frame_mod.Frame,
    images: *const image_list.ImageList,
    refs: []const image_list.CpuImage,
    blending: color.AlphaBlending,

    fn sink(self: *CpuLayerSink) grid.PaintSink {
        return .{
            .ctx = self,
            .fill_rect = fillRectFn,
            .glyph = glyphFn,
            .boundary = boundaryFn,
        };
    }

    fn fillRectFn(ctx: *anyopaque, x: i32, y: i32, w: i32, h: i32, rgb: grid.Rgb) void {
        const self: *CpuLayerSink = @ptrCast(@alignCast(ctx));
        self.frame.fillRect(x, y, w, h, rgb);
    }

    fn glyphFn(ctx: *anyopaque, atlas: *const atlas_mod.Atlas, entry: atlas_mod.Atlas.Entry, x: i32, y: i32, fg: grid.Rgb, bg: grid.Rgb, blending: color.AlphaBlending) void {
        const self: *CpuLayerSink = @ptrCast(@alignCast(ctx));
        if (entry.page >= atlas.pageCount()) return;
        const page = atlas.pageAt(entry.page);
        switch (page.format) {
            .alpha => self.frame.blendMaskRegionMode(
                x,
                y,
                entry.w,
                entry.h,
                page.pixels,
                atlas.width,
                entry.x,
                entry.y,
                fg,
                bg,
                255,
                blending,
            ),
            .rgba => self.frame.blendRgbaRegionMode(
                x,
                y,
                entry.w,
                entry.h,
                page.pixels,
                atlas.width,
                entry.x,
                entry.y,
                255,
                blending,
            ),
        }
    }

    fn boundaryFn(ctx: *anyopaque, mark: grid.PaintMark) void {
        const self: *CpuLayerSink = @ptrCast(@alignCast(ctx));
        switch (mark) {
            .grid_background => self.drawLayer(.below_background),
            .cell_backgrounds => self.drawLayer(.below_text),
        }
    }

    fn drawLayer(self: *CpuLayerSink, layer: image_list.ImageLayer) void {
        for (self.images.layerItems(layer)) |raw| {
            if (raw.texture >= self.refs.len) continue;
            image_list.drawCpuMode(self.frame, raw, self.refs[raw.texture], self.blending);
        }
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const FallbackFont = @import("fallback_font.zig").FallbackFont;
const Theme = grid.Theme;
const Rgb = color.Rgb;

test "CPU layered paint draws images below background, below text and above text" {
    const alloc = testing.allocator;
    var frame = try frame_mod.Frame.init(alloc, 24, 9); // 4 fallback cells wide
    defer frame.deinit(alloc);
    frame.fill(Rgb.white);

    const theme = Theme.defaultDark();
    var cells: [4]grid.Cell = @splat(.{});
    for (&cells) |*c| c.* = .{ .codepoint = ' ', .bg = .fromHex(0x102030) };
    const snap: grid.Snapshot = .{ .cells = &cells, .cols = 4, .rows = 1 };
    var font = FallbackFont.init();
    var atlas = try atlas_mod.Atlas.init(alloc, 64, 64);
    defer atlas.deinit();

    // Three 1x1 opaque images: red below the grid background (invisible where
    // the dark background covers it), green below text (over cell bg, under
    // text), blue above text (on top of everything). Put them at distinct x
    // positions so the final colours prove the draw order.
    const refs = [_]image_list.CpuImage{
        .{ .pixels = &.{ 255, 0, 0, 255 }, .width = 1, .height = 1 },
        .{ .pixels = &.{ 0, 255, 0, 255 }, .width = 1, .height = 1 },
        .{ .pixels = &.{ 0, 0, 255, 255 }, .width = 1, .height = 1 },
    };
    var images = image_list.ImageList.init(alloc);
    defer images.deinit();
    // Handles index `refs`.
    images.append(.{ .texture = 0, .dst_x = 0, .dst_y = 0, .layer = .below_background });
    images.append(.{ .texture = 1, .dst_x = 6, .dst_y = 0, .layer = .below_text });
    images.append(.{ .texture = 2, .dst_x = 12, .dst_y = 0, .layer = .above_text });

    try paintLayered(&frame, &snap, &font, &atlas, .{ .theme = &theme }, &images, &refs);

    // Column 0 has the below_background image, then the opaque cell
    // background is painted over it (matching the GPU layer order).
    try testing.expectEqual(Rgb.fromHex(0x102030).toXrgb(), frame.getPixel(0, 0).?);
    // Column 1 has the green below_text image over the cell background.
    try testing.expectEqual(Rgb.fromHex(0x00FF00).toXrgb(), frame.getPixel(6, 0).?);
    // Column 2 has the blue above_text image.
    try testing.expectEqual(Rgb.fromHex(0x0000FF).toXrgb(), frame.getPixel(12, 0).?);
}
