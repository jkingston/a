//! GPU-side atlas bookkeeping + ordered quad list.
//!
//! `GpuAtlas` owns the existing CPU `render.atlas.Atlas` (single-page R8
//! coverage cache) and records dirty texel rectangles (and "page was cleared"
//! events) for incremental texture upload. `GpuTarget` implements the
//! `paint.Sink` / `paint.GlyphCache` interfaces and appends one `Quad` per
//! fill/glyph in painter order. The exact same `Quad` list lands in either
//! renderer:
//!   * GLES3: one instance per quad (`glDrawArraysInstanced`), 36 B/quad
//!   * GLES2: 4 vertices per quad + index buffer (`glDrawElements`), 80 B/quad
//!
//! Solid fills use the sentinel UV `u0 = -1` (no texture fetch in the shader),
//! so backgrounds, selection, underline/strike and cursor share the glyph
//! pipeline/draw call without reserving a white texel in the atlas.

const std = @import("std");
const render = @import("render_bridge.zig").render;
const paint = @import("paint.zig");

pub const Atlas = render.atlas.Atlas;
pub const AtlasEntry = Atlas.Entry;
pub const GlyphKey = render.font_types.GlyphKey;
pub const GlyphMask = render.font_types.GlyphMask;
pub const Rgb = render.color.Rgb;

/// One quad in pixel coordinates (top-left origin, y down). `u0 < 0` means
/// solid fill; otherwise UVs address the R8 glyph atlas (v = 0 is the first
/// atlas row). `rgba` is straight alpha, normalized u8.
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
    if (@sizeOf(Quad) != 36) @compileError("Quad must be 36 bytes (packed instance layout)");
}

pub const Rect = struct {
    x0: u32,
    y0: u32,
    x1: u32,
    y1: u32,

    pub fn unionWith(a: ?Rect, b: Rect) Rect {
        const base = a orelse return b;
        return .{
            .x0 = @min(base.x0, b.x0),
            .y0 = @min(base.y0, b.y0),
            .x1 = @max(base.x1, b.x1),
            .y1 = @max(base.y1, b.y1),
        };
    }

    pub fn width(self: Rect) u32 {
        return self.x1 - self.x0;
    }

    pub fn height(self: Rect) u32 {
        return self.y1 - self.y0;
    }
};

pub const RenderList = struct {
    allocator: std.mem.Allocator,
    quads: std.ArrayListUnmanaged(Quad) = .empty,
    solid_count: usize = 0,
    glyph_count: usize = 0,
    oom: bool = false,

    pub fn init(allocator: std.mem.Allocator) RenderList {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *RenderList) void {
        self.quads.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn clear(self: *RenderList) void {
        self.quads.clearRetainingCapacity();
        self.solid_count = 0;
        self.glyph_count = 0;
        self.oom = false;
    }

    pub fn count(self: *const RenderList) usize {
        return self.quads.items.len;
    }

    /// Bytes the renderer will upload for this list: 36 B/quad instanced,
    /// 80 B/quad (4 vertices) for the GLES2 batch path.
    pub fn uploadBytes(self: *const RenderList, instanced: bool) usize {
        return self.quads.items.len * (if (instanced) @as(usize, @sizeOf(Quad)) else 80);
    }

    pub fn appendSolid(self: *RenderList, x: i32, y: i32, w: i32, h: i32, rgb: Rgb) void {
        if (w <= 0 or h <= 0) return;
        self.push(.{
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
        self.push(.{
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

    fn push(self: *RenderList, q: Quad) !void {
        try self.quads.append(self.allocator, q);
    }
};

/// CPU atlas + GPU upload bookkeeping.
pub const GpuAtlas = struct {
    atlas: Atlas,
    /// Union of atlas texels written since the last upload. `null` when clean.
    dirty: ?Rect = null,
    /// A page clear invalidates every texel: upload the whole page next sync.
    full_upload: bool = true,
    clears: usize = 0,
    inserted: usize = 0,

    pub fn init(allocator: std.mem.Allocator, width: u16, height: u16) !GpuAtlas {
        return .{ .atlas = try Atlas.init(allocator, width, height) };
    }

    pub fn deinit(self: *GpuAtlas) void {
        self.atlas.deinit();
        self.* = undefined;
    }

    /// Look up or insert `mask`; on AtlasFull clear the page once and retry
    /// (same policy as grid.cachedEntry). New glyphs extend the dirty rect.
    pub fn getEntry(self: *GpuAtlas, key: GlyphKey, mask: GlyphMask) anyerror!?AtlasEntry {
        if (self.atlas.lookup(key)) |entry| return entry;
        const entry = self.atlas.insert(key, mask) catch |err| switch (err) {
            error.AtlasFull => blk: {
                self.atlas.clear();
                self.full_upload = true;
                self.dirty = null;
                self.clears += 1;
                break :blk self.atlas.insert(key, mask) catch |err2| switch (err2) {
                    error.GlyphTooLarge => return null,
                    else => return err2,
                };
            },
            error.GlyphTooLarge => return null,
            else => return err,
        };
        self.inserted += 1;
        if (entry.w != 0 and entry.h != 0) {
            self.dirty = Rect.unionWith(self.dirty, .{
                .x0 = entry.x,
                .y0 = entry.y,
                .x1 = @as(u32, entry.x) + entry.w,
                .y1 = @as(u32, entry.y) + entry.h,
            });
        }
        return entry;
    }
};

/// `paint.Sink` / `paint.GlyphCache` implementation that emits quads.
pub const GpuTarget = struct {
    list: *RenderList,
    gpu_atlas: *GpuAtlas,

    pub fn sink(self: *GpuTarget) paint.Sink {
        return .{ .ctx = self, .fill_rect_fn = fillRectFn, .glyph_fn = glyphFn };
    }

    pub fn cache(self: *GpuTarget) paint.GlyphCache {
        return .{ .ctx = self, .get_fn = getEntryFn };
    }

    fn fillRectFn(ctx: *anyopaque, x: i32, y: i32, w: i32, h: i32, rgb: Rgb) void {
        const self: *GpuTarget = @ptrCast(@alignCast(ctx));
        self.list.appendSolid(x, y, w, h, rgb);
    }

    fn glyphFn(ctx: *anyopaque, atlas: *const Atlas, entry: AtlasEntry, x: i32, y: i32, rgb: Rgb) void {
        const self: *GpuTarget = @ptrCast(@alignCast(ctx));
        self.list.appendGlyph(atlas.width, atlas.height, entry, x, y, rgb);
    }

    fn getEntryFn(ctx: *anyopaque, key: GlyphKey, mask: GlyphMask) anyerror!?AtlasEntry {
        const self: *GpuTarget = @ptrCast(@alignCast(ctx));
        return self.gpu_atlas.getEntry(key, mask);
    }
};
