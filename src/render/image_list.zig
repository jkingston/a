//! Ordered RGBA image placements for the GPU renderer (Kitty graphics).
//!
//! Pure Zig, no GL and no terminal dependency: a `ImageList` is a small sorted
//! list of `ImageQuad`s that the app builds from `vt.Snapshot.images` plus
//! texture handles returned by `GlesRenderer.createImageTexture`. The renderer
//! draws each layer at the matching point of the cell pipeline:
//!
//!   * `.below_background` — after the theme background fill, before cell
//!     backgrounds;
//!   * `.below_text` — after all cell backgrounds, before glyphs/underlines/
//!     cursor;
//!   * `.above_text` — after text, decorations, cursor and any appended quads.
//!
//! Within a layer, items are kept in ascending `z` order (stable for equal
//! `z`, so the VT snapshot's order is preserved). All rectangles are in device
//! pixels with a top-left origin; negative destinations are legal (the GPU
//! clips at the viewport) and `src_*` is an integer texel crop. `dst_w` /
//! `dst_h` of 0 mean "draw at the source size" (no scaling); `src_w` / `src_h`
//! of 0 mean "from `src_x`/`src_y` to the texture edge". Textures are tightly
//! packed straight-alpha RGBA8888 owned by the renderer once uploaded.

const std = @import("std");
const frame_mod = @import("frame.zig");
const color = @import("color.zig");

pub const ImageLayer = enum(u8) {
    below_background = 0,
    below_text = 1,
    above_text = 2,
};

pub const ImageQuad = struct {
    /// Handle returned by `GlesRenderer.createImageTexture` (owned by the
    /// renderer; invalid after `destroyImageTexture` / renderer `deinit`).
    texture: u32 = 0,
    /// Destination rectangle in device pixels, top-left origin.
    dst_x: i32 = 0,
    dst_y: i32 = 0,
    dst_w: u32 = 0,
    dst_h: u32 = 0,
    /// Source texel rectangle inside the texture (integer crop).
    src_x: u32 = 0,
    src_y: u32 = 0,
    src_w: u32 = 0,
    src_h: u32 = 0,
    layer: ImageLayer = .above_text,
    z: i32 = 0,
    /// Constant opacity multiplier applied to the source alpha (255 = as-is).
    opacity: u8 = 255,
};

/// A quad with zero/default crops resolved against the texture size. All
/// fields are concrete positive sizes; `opts.opacity` may still be 0 (skip).
pub const ResolvedQuad = struct {
    texture: u32,
    dst_x: i32,
    dst_y: i32,
    dst_w: u32,
    dst_h: u32,
    src_x: u32,
    src_y: u32,
    src_w: u32,
    src_h: u32,
    layer: ImageLayer,
    z: i32,
    opacity: u8,
};

/// Resolve default crops/sizes for `quad` against a `tex_w x tex_h` texture.
/// Returns null when nothing would be drawn (zero source/destination size,
/// zero opacity, or an out-of-range crop).
pub fn resolve(quad: ImageQuad, tex_w: u32, tex_h: u32) ?ResolvedQuad {
    if (quad.opacity == 0 or tex_w == 0 or tex_h == 0) return null;
    if (quad.src_x >= tex_w or quad.src_y >= tex_h) return null;
    const max_w = tex_w - quad.src_x;
    const max_h = tex_h - quad.src_y;
    const sw = if (quad.src_w == 0) max_w else @min(quad.src_w, max_w);
    const sh = if (quad.src_h == 0) max_h else @min(quad.src_h, max_h);
    if (sw == 0 or sh == 0) return null;
    const dw = if (quad.dst_w == 0) sw else quad.dst_w;
    const dh = if (quad.dst_h == 0) sh else quad.dst_h;
    if (dw == 0 or dh == 0) return null;
    return .{
        .texture = quad.texture,
        .dst_x = quad.dst_x,
        .dst_y = quad.dst_y,
        .dst_w = dw,
        .dst_h = dh,
        .src_x = quad.src_x,
        .src_y = quad.src_y,
        .src_w = sw,
        .src_h = sh,
        .layer = quad.layer,
        .z = quad.z,
        .opacity = quad.opacity,
    };
}

/// Sorted list of image placements. `append` keeps items ordered by
/// `(layer, z)` (stable), so iterating a layer in list order is the exact draw
/// order. `oom` is set on allocation failure (the callback-style append cannot
/// return an error); callers check it before rendering.
pub const ImageList = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayListUnmanaged(ImageQuad) = .empty,
    oom: bool = false,

    pub fn init(allocator: std.mem.Allocator) ImageList {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ImageList) void {
        self.items.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn clear(self: *ImageList) void {
        self.items.clearRetainingCapacity();
        self.oom = false;
    }

    pub fn count(self: *const ImageList) usize {
        return self.items.items.len;
    }

    fn less(a: ImageQuad, b: ImageQuad) bool {
        const la = @backingInt(a.layer);
        const lb = @backingInt(b.layer);
        if (la != lb) return la < lb;
        return a.z < b.z;
    }

    /// Insert `quad` in `(layer, z)` order. Equal keys keep insertion order
    /// (new items go after existing ones with the same key).
    pub fn append(self: *ImageList, quad: ImageQuad) void {
        var idx: usize = self.items.items.len;
        while (idx > 0 and less(quad, self.items.items[idx - 1])) idx -= 1;
        self.items.insert(self.allocator, idx, quad) catch {
            self.oom = true;
        };
    }

    /// Put the list in `(layer, z)` order after direct `items` mutation.
    /// Stable insertion sort; placement counts are small (tens per frame).
    pub fn sort(self: *ImageList) void {
        const items = self.items.items;
        var i: usize = 1;
        while (i < items.len) : (i += 1) {
            const key = items[i];
            var j = i;
            while (j > 0 and less(key, items[j - 1])) : (j -= 1) items[j] = items[j - 1];
            items[j] = key;
        }
    }

    /// Append all items of `layer` in order. Used by the renderer.
    pub fn layerItems(self: *const ImageList, layer: ImageLayer) []const ImageQuad {
        var start: usize = 0;
        while (start < self.items.items.len and @backingInt(self.items.items[start].layer) < @backingInt(layer)) start += 1;
        var end = start;
        while (end < self.items.items.len and self.items.items[end].layer == layer) end += 1;
        return self.items.items[start..end];
    }
};

/// Convert a VT snapshot image placement (`vt.Snapshot.images`, see
/// `src/vt/snapshot.zig`: `ImagePlacement`) into an `ImageQuad` laid out with
/// the terminal's cell metrics.
///
/// Position: `dst_x = round(viewport_col * cell_width) + cell_offset_x`,
/// `dst_y = round(viewport_row * cell_height) + cell_offset_y`;
/// destination size is `pixel_width x pixel_height` (0 falls back to the
/// source crop size); `source_*` maps directly to the integer texel crop.
/// The placement `layer` enum must have the same numeric tags as `ImageLayer`
/// (`below_background = 0`, `below_text = 1`, `above_text = 2` — the VT enum
/// matches). `texture` is the handle from `GlesRenderer.createImageTexture`.
/// Returns null when the placement is degenerate (zero cols/size and crop).
pub fn quadFromPlacement(
    placement: anytype,
    cell_width: f32,
    cell_height: f32,
    texture: u32,
    tex_w: u32,
    tex_h: u32,
) ?ImageQuad {
    if (placement.cols == 0 or placement.rows == 0) return null;
    const layer_tag: u8 = @intCast(@backingInt(placement.layer));
    if (layer_tag > @backingInt(ImageLayer.above_text)) return null;
    const col_f: f64 = @floatFromInt(placement.viewport_col);
    const row_f: f64 = @floatFromInt(placement.viewport_row);
    const dst_x_f = @round(col_f * @as(f64, cell_width)) + @as(f64, @floatFromInt(placement.cell_offset_x));
    const dst_y_f = @round(row_f * @as(f64, cell_height)) + @as(f64, @floatFromInt(placement.cell_offset_y));
    // Hostile or corrupt placement coordinates must never trigger a safety
    // panic in @intFromFloat. Reject values far outside any plausible surface
    // (clients may place images partially off-screen).
    const coord_limit: f64 = 1 << 24;
    if (!std.math.isFinite(dst_x_f) or !std.math.isFinite(dst_y_f) or
        @abs(dst_x_f) > coord_limit or @abs(dst_y_f) > coord_limit) return null;
    const dst_x: i32 = @intFromFloat(dst_x_f);
    const dst_y: i32 = @intFromFloat(dst_y_f);

    const src_x: u32 = placement.source_x;
    const src_y: u32 = placement.source_y;
    var src_w: u32 = placement.source_width;
    var src_h: u32 = placement.source_height;
    // Validate against the texture up front; `resolve` also handles defaults.
    if (tex_w > 0 and tex_h > 0) {
        if (src_x >= tex_w or src_y >= tex_h) return null;
        if (src_w == 0) src_w = tex_w - src_x;
        if (src_h == 0) src_h = tex_h - src_y;
        src_w = @min(src_w, tex_w - src_x);
        src_h = @min(src_h, tex_h - src_y);
    }
    if (src_w == 0 or src_h == 0) return null;

    const dst_w: u32 = if (placement.pixel_width == 0) src_w else placement.pixel_width;
    const dst_h: u32 = if (placement.pixel_height == 0) src_h else placement.pixel_height;
    if (dst_w == 0 or dst_h == 0) return null;

    return .{
        .texture = texture,
        .dst_x = dst_x,
        .dst_y = dst_y,
        .dst_w = dst_w,
        .dst_h = dst_h,
        .src_x = src_x,
        .src_y = src_y,
        .src_w = src_w,
        .src_h = src_h,
        .layer = @fromBackingInt(@intCast(layer_tag)),
        .z = placement.z,
        .opacity = 255,
    };
}

/// Decoded RGBA8888 pixels for a CPU-side image handle. `pixels` is tightly
/// packed row-major (`width * height * 4` bytes), straight alpha, top-left
/// origin. The caller owns the bytes and must keep them alive for the draw.
pub const CpuImage = struct {
    pixels: []const u8,
    width: u32,
    height: u32,
};

/// Draw one CPU image placement into `frame`, applying default crop/size
/// resolution, nearest-neighbor scaling and source-alpha opacity. Out-of-range
/// crops or degenerate quads are skipped. Used by the CPU fallback/headless
/// compositor (`cpu_layers.zig`).
pub fn drawCpuMode(frame: *frame_mod.Frame, quad: ImageQuad, image: CpuImage, blending: color.AlphaBlending) void {
    const r = resolve(quad, image.width, image.height) orelse return;
    frame.blendRgbaScaledNearestMode(
        r.dst_x,
        r.dst_y,
        r.dst_w,
        r.dst_h,
        image.pixels,
        image.width,
        image.height,
        r.src_x,
        r.src_y,
        r.src_w,
        r.src_h,
        r.opacity,
        blending,
    );
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "ImageList keeps (layer, z) order stable and slices layers" {
    var list = ImageList.init(testing.allocator);
    defer list.deinit();
    list.append(.{ .texture = 1, .layer = .above_text, .z = 5 });
    list.append(.{ .texture = 2, .layer = .above_text, .z = -1 });
    list.append(.{ .texture = 3, .layer = .below_text, .z = 2 });
    list.append(.{ .texture = 4, .layer = .below_background, .z = 0 });
    list.append(.{ .texture = 5, .layer = .above_text, .z = 5 }); // equal key: after 1

    try testing.expectEqual(@as(usize, 5), list.count());
    const order = [_]u32{ 4, 3, 2, 1, 5 };
    for (list.items.items, order) |q, want| try testing.expectEqual(want, q.texture);

    const bg = list.layerItems(.below_background);
    try testing.expectEqual(@as(usize, 1), bg.len);
    try testing.expectEqual(@as(u32, 4), bg[0].texture);
    const bt = list.layerItems(.below_text);
    try testing.expectEqual(@as(usize, 1), bt.len);
    try testing.expectEqual(@as(u32, 3), bt[0].texture);
    const at = list.layerItems(.above_text);
    try testing.expectEqual(@as(usize, 3), at.len);
    try testing.expectEqual(@as(u32, 2), at[0].texture);
    try testing.expectEqual(@as(u32, 1), at[1].texture);
    try testing.expectEqual(@as(u32, 5), at[2].texture);

    list.clear();
    try testing.expectEqual(@as(usize, 0), list.count());
    try testing.expectEqual(@as(usize, 0), list.layerItems(.above_text).len);
}

test "ImageList resolve handles default crops, integer scaling and degenerate quads" {
    const full = resolve(.{ .texture = 7 }, 8, 4).?;
    try testing.expectEqual(@as(u32, 8), full.src_w);
    try testing.expectEqual(@as(u32, 4), full.src_h);
    try testing.expectEqual(@as(u32, 8), full.dst_w); // no scaling by default
    try testing.expectEqual(@as(u32, 4), full.dst_h);

    // Crop 4x2 at (2,1), scaled to 8x6, offset destination.
    const crop = resolve(.{
        .texture = 9,
        .dst_x = -3,
        .dst_y = 5,
        .dst_w = 8,
        .dst_h = 6,
        .src_x = 2,
        .src_y = 1,
        .src_w = 4,
        .src_h = 2,
        .layer = .below_text,
        .z = 3,
        .opacity = 200,
    }, 8, 4).?;
    try testing.expectEqual(@as(i32, -3), crop.dst_x);
    try testing.expectEqual(@as(i32, 5), crop.dst_y);
    try testing.expectEqual(@as(u32, 8), crop.dst_w);
    try testing.expectEqual(@as(u32, 6), crop.dst_h);
    try testing.expectEqual(@as(u32, 2), crop.src_x);
    try testing.expectEqual(@as(u32, 1), crop.src_y);
    try testing.expectEqual(@as(u32, 4), crop.src_w);
    try testing.expectEqual(@as(u32, 2), crop.src_h);
    try testing.expectEqual(ImageLayer.below_text, crop.layer);
    try testing.expectEqual(@as(u8, 200), crop.opacity);

    // src_w == 0 extends to the texture edge; oversized crops clamp.
    const tail = resolve(.{ .texture = 1, .src_x = 5, .src_w = 100 }, 8, 4).?;
    try testing.expectEqual(@as(u32, 3), tail.src_w);
    try testing.expectEqual(@as(u32, 4), tail.src_h);
    try testing.expectEqual(@as(u32, 3), tail.dst_w);

    // Degenerate cases.
    try testing.expect(resolve(.{ .texture = 1, .opacity = 0 }, 8, 4) == null);
    try testing.expect(resolve(.{ .texture = 1, .src_x = 8 }, 8, 4) == null);
    try testing.expect(resolve(.{ .texture = 1, .src_w = 2, .dst_w = 1, .dst_h = 0 }, 8, 4) != null);
    try testing.expect(resolve(.{ .texture = 1 }, 0, 4) == null);
}

const TestPlacement = struct {
    const Layer = enum(u8) { below_background = 0, below_text = 1, above_text = 2 };
    layer: Layer = .above_text,
    z: i32 = 0,
    viewport_col: i32 = 0,
    viewport_row: i32 = 0,
    cols: u32 = 1,
    rows: u32 = 1,
    cell_offset_x: u32 = 0,
    cell_offset_y: u32 = 0,
    pixel_width: u32 = 0,
    pixel_height: u32 = 0,
    source_x: u32 = 0,
    source_y: u32 = 0,
    source_width: u32 = 0,
    source_height: u32 = 0,
};

test "ImageList quadFromPlacement maps VT placement geometry to pixels" {
    const p: TestPlacement = .{
        .layer = .below_text,
        .z = -4,
        .viewport_col = 3,
        .viewport_row = 2,
        .cols = 4,
        .rows = 2,
        .cell_offset_x = 2,
        .cell_offset_y = 1,
        .pixel_width = 40,
        .pixel_height = 20,
        .source_x = 10,
        .source_y = 4,
        .source_width = 20,
        .source_height = 10,
    };
    const q = quadFromPlacement(p, 9.0, 18.0, 77, 100, 50).?;
    try testing.expectEqual(@as(u32, 77), q.texture);
    try testing.expectEqual(@as(i32, 3 * 9 + 2), q.dst_x);
    try testing.expectEqual(@as(i32, 2 * 18 + 1), q.dst_y);
    try testing.expectEqual(@as(u32, 40), q.dst_w);
    try testing.expectEqual(@as(u32, 20), q.dst_h);
    try testing.expectEqual(@as(u32, 10), q.src_x);
    try testing.expectEqual(@as(u32, 4), q.src_y);
    try testing.expectEqual(@as(u32, 20), q.src_w);
    try testing.expectEqual(@as(u32, 10), q.src_h);
    try testing.expectEqual(ImageLayer.below_text, q.layer);
    try testing.expectEqual(@as(i32, -4), q.z);

    // Zero destination size falls back to the crop size; zero source size to
    // the remaining texture; negative viewport cells are allowed.
    const p2: TestPlacement = .{
        .viewport_col = -2,
        .viewport_row = -1,
        .source_x = 90,
        .source_y = 40,
    };
    const q2 = quadFromPlacement(p2, 8.0, 16.0, 1, 100, 50).?;
    try testing.expectEqual(@as(i32, -16), q2.dst_x);
    try testing.expectEqual(@as(i32, -16), q2.dst_y);
    try testing.expectEqual(@as(u32, 10), q2.src_w);
    try testing.expectEqual(@as(u32, 10), q2.src_h);
    try testing.expectEqual(@as(u32, 10), q2.dst_w);
    try testing.expectEqual(@as(u32, 10), q2.dst_h);

    // Zero footprint or out-of-range crop is rejected.
    const p3: TestPlacement = .{ .cols = 0 };
    try testing.expect(quadFromPlacement(p3, 8.0, 16.0, 1, 100, 50) == null);
    const p4: TestPlacement = .{ .source_x = 100 };
    try testing.expect(quadFromPlacement(p4, 8.0, 16.0, 1, 100, 50) == null);
}

test "quadFromPlacement rejects extreme coordinates and accepts partial offscreen" {
    const Base = struct {
        viewport_col: i32 = 0,
        viewport_row: i32 = 0,
        cell_offset_x: i32 = 0,
        cell_offset_y: i32 = 0,
        cols: u32 = 1,
        rows: u32 = 1,
        pixel_width: u32 = 8,
        pixel_height: u32 = 8,
        source_x: u32 = 0,
        source_y: u32 = 0,
        source_width: u32 = 8,
        source_height: u32 = 8,
        layer: enum(u8) { below_background = 0, below_text = 1, above_text = 2 } = .above_text,
        z: i32 = 0,
    };
    const ok = quadFromPlacement(Base{ .viewport_col = -1, .viewport_row = 2 }, 8.0, 16.0, 1, 8, 8);
    try testing.expect(ok != null);
    try testing.expectEqual(@as(i32, -8), ok.?.dst_x);
    try testing.expectEqual(@as(i32, 32), ok.?.dst_y);

    const huge_col = quadFromPlacement(Base{ .viewport_col = std.math.maxInt(i32) }, 8.0, 16.0, 1, 8, 8);
    try testing.expect(huge_col == null);
    const huge_off = quadFromPlacement(Base{ .cell_offset_x = std.math.maxInt(i32) }, 8.0, 16.0, 1, 8, 8);
    try testing.expect(huge_off == null);
    const zero = quadFromPlacement(Base{ .cols = 0 }, 8.0, 16.0, 1, 8, 8);
    try testing.expect(zero == null);
}
