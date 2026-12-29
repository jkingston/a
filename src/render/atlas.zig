//! Single-page glyph atlas: caches rasterized 8-bit coverage masks keyed by
//! `font_types.GlyphKey` (codepoint or glyph id + bold/italic style) and packs
//! them with a simple shelf (row) packer.
//!
//! The layout is directly usable as an `R8_UNORM` GPU texture: pixels are one
//! byte per texel, row-major, with `padding` empty texels between neighbours.
//! `generation`, `dirty` and `takeDirty()` tell a GPU consumer when to
//! re-upload the whole page (after a clear) or only the changed sub-rectangle;
//! `getOrInsert()` is the cache-first insert with clear-and-retry used by both
//! the CPU and GPU painters. Multi-page atlases / LRU eviction are future work;
//! `clear()` resets the single page when it fills up.

const std = @import("std");
const font_types = @import("font_types.zig");

pub const GlyphKey = font_types.GlyphKey;
pub const GlyphMask = font_types.GlyphMask;
pub const Style = font_types.Style;

/// Default square atlas edge in texels.
pub const default_size: u16 = 1024;

/// Texel rectangle in atlas space, upper bounds exclusive.
pub const Rect = struct {
    x0: u32,
    y0: u32,
    x1: u32,
    y1: u32,

    pub fn width(self: Rect) u32 {
        return self.x1 - self.x0;
    }

    pub fn height(self: Rect) u32 {
        return self.y1 - self.y0;
    }

    pub fn unionWith(a: ?Rect, b: Rect) Rect {
        const base = a orelse return b;
        return .{
            .x0 = @min(base.x0, b.x0),
            .y0 = @min(base.y0, b.y0),
            .x1 = @max(base.x1, b.x1),
            .y1 = @max(base.y1, b.y1),
        };
    }
};

/// Snapshot of what a GPU consumer needs to synchronise its atlas texture:
/// a new `generation` means the page was cleared and must be uploaded whole;
/// otherwise `rect` (if any) is the union of texels written since the last call.
pub const Dirty = struct {
    generation: u32,
    rect: ?Rect,
};

pub const Atlas = struct {
    allocator: std.mem.Allocator,
    width: u16,
    height: u16,
    /// `width * height` coverage bytes, row-major, 0 = transparent.
    pixels: []u8,
    /// Empty texels kept to the right/bottom of every packed glyph.
    padding: u16 = 1,
    shelves: std.ArrayListUnmanaged(Shelf) = .empty,
    entries: std.AutoHashMapUnmanaged(GlyphKey, Entry) = .empty,
    /// Incremented by `clear()`. A GPU atlas texture compares this with the
    /// generation it last uploaded and re-uploads the whole page on mismatch.
    generation: u32 = 0,
    /// Union of texel rectangles written by inserts since `takeDirty()`.
    dirty: ?Rect = null,

    pub const Error = error{ AtlasFull, GlyphTooLarge, InvalidMask, OutOfMemory };

    /// Where a glyph's bitmap lives inside the atlas plus everything the grid
    /// renderer needs to place it. Coordinates `x`, `y` are the bitmap's
    /// top-left corner in the atlas; `left`, `top` and `advance` mirror
    /// `font_types.GlyphMask`.
    pub const Entry = struct {
        x: u16,
        y: u16,
        w: u16,
        h: u16,
        left: i16 = 0,
        top: i16 = 0,
        advance: f32 = 0,

        pub fn isEmpty(self: Entry) bool {
            return self.w == 0 or self.h == 0;
        }
    };

    const Shelf = struct {
        y: u16,
        height: u16,
        next_x: u16,
    };

    /// Allocate a zeroed `width x height` atlas page.
    pub fn init(allocator: std.mem.Allocator, width: u16, height: u16) error{ InvalidDimensions, OutOfMemory }!Atlas {
        if (width == 0 or height == 0) return error.InvalidDimensions;
        const pixels = try allocator.alloc(u8, @as(usize, width) * @as(usize, height));
        @memset(pixels, 0);
        return .{
            .allocator = allocator,
            .width = width,
            .height = height,
            .pixels = pixels,
        };
    }

    pub fn initDefault(allocator: std.mem.Allocator) error{ InvalidDimensions, OutOfMemory }!Atlas {
        return init(allocator, default_size, default_size);
    }

    pub fn deinit(self: *Atlas) void {
        self.shelves.deinit(self.allocator);
        self.entries.deinit(self.allocator);
        self.allocator.free(self.pixels);
        self.* = undefined;
    }

    /// Drop every cached glyph and zero the page, keeping the allocation.
    /// Bumps `generation` (GPU textures re-upload the whole page) and drops
    /// the pending dirty rectangle (subsumed by the full upload).
    pub fn clear(self: *Atlas) void {
        self.shelves.clearRetainingCapacity();
        self.entries.clearRetainingCapacity();
        @memset(self.pixels, 0);
        self.generation +%= 1;
        self.dirty = null;
    }

    /// Take (and reset) the pending dirty rectangle together with the current
    /// generation. Empty/unchanged pages return `rect == null`.
    pub fn takeDirty(self: *Atlas) Dirty {
        const d: Dirty = .{ .generation = self.generation, .rect = self.dirty };
        self.dirty = null;
        return d;
    }

    fn markDirty(self: *Atlas, x: u32, y: u32, w: u32, h: u32) void {
        if (w == 0 or h == 0) return;
        self.dirty = Rect.unionWith(self.dirty, .{ .x0 = x, .y0 = y, .x1 = x + w, .y1 = y + h });
    }

    /// Cache-first glyph insertion used by the painters: returns an existing
    /// entry without touching the page, otherwise inserts `mask`. On
    /// `AtlasFull` the page is cleared once (`generation` bumps, `dirty` is
    /// dropped) and the insert is retried; a glyph that cannot fit the page at
    /// all returns `null` so the caller skips it rather than failing the frame.
    ///
    /// A clear during a frame invalidates atlas texels referenced by output
    /// already emitted for that frame; `PaintSink.flush` (or a frame retry)
    /// handles that for deferred/GPU sinks. See `grid.PaintSink`.
    pub fn getOrInsert(self: *Atlas, key: GlyphKey, mask: GlyphMask) Error!?Entry {
        if (self.lookup(key)) |entry| return entry;
        const entry = self.insert(key, mask) catch |err| switch (err) {
            error.AtlasFull => blk: {
                self.clear();
                break :blk self.insert(key, mask) catch |err2| switch (err2) {
                    error.GlyphTooLarge => return null,
                    else => return err2,
                };
            },
            error.GlyphTooLarge => return null,
            else => return err,
        };
        return entry;
    }

    pub fn count(self: *const Atlas) usize {
        return self.entries.count();
    }

    pub fn lookup(self: *const Atlas, key: GlyphKey) ?Entry {
        return self.entries.get(key);
    }

    pub fn contains(self: *const Atlas, key: GlyphKey) bool {
        return self.entries.contains(key);
    }

    /// Insert `mask` under `key`. If the key already exists its existing entry
    /// is returned unchanged (first writer wins). `mask.coverage` must contain
    /// at least `width * height` bytes, tightly packed.
    ///
    /// Empty masks (`width == 0` or `height == 0`, e.g. space) are cached as an
    /// entry with `w == h == 0` and consume no atlas space.
    pub fn insert(self: *Atlas, key: GlyphKey, mask: GlyphMask) Error!Entry {
        if (self.entries.get(key)) |existing| return existing;

        if (mask.width == 0 or mask.height == 0) {
            const entry: Entry = .{
                .x = 0,
                .y = 0,
                .w = 0,
                .h = 0,
                .left = mask.left,
                .top = mask.top,
                .advance = mask.advance,
            };
            try self.entries.put(self.allocator, key, entry);
            return entry;
        }

        if (mask.coverage.len < @as(usize, mask.width) * @as(usize, mask.height)) {
            return error.InvalidMask;
        }
        return self.insertPacked(
            key,
            mask.width,
            mask.height,
            mask.coverage,
            mask.left,
            mask.top,
            mask.advance,
        );
    }

    /// Convenience wrapper for tests and synthetic masks: tightly packed
    /// `width * height` coverage, `left = 0`, `top = height`, `advance = width`.
    pub fn addSynthetic(
        self: *Atlas,
        key: GlyphKey,
        width: u16,
        height: u16,
        coverage: []const u8,
    ) Error!Entry {
        return self.insertPacked(key, width, height, coverage, 0, @intCast(height), @floatFromInt(width));
    }

    fn insertPacked(
        self: *Atlas,
        key: GlyphKey,
        w: u16,
        h: u16,
        coverage: []const u8,
        left: i16,
        top: i16,
        advance: f32,
    ) Error!Entry {
        if (self.entries.get(key)) |existing| return existing;
        if (w == 0 or h == 0) {
            // Normalise synthetic zero-sized masks to an empty cached entry.
            const empty: Entry = .{ .x = 0, .y = 0, .w = 0, .h = 0, .left = left, .top = top, .advance = advance };
            try self.entries.put(self.allocator, key, empty);
            return empty;
        }
        if (coverage.len < @as(usize, w) * @as(usize, h)) return error.InvalidMask;
        if (w > self.width or h > self.height) return error.GlyphTooLarge;

        const pad: u32 = self.padding;
        var placed_x: ?u32 = null;
        var placed_y: u32 = 0;
        var shelf_index: ?usize = null;

        // First fit: scan shelves from the bottom of the page upwards.
        for (self.shelves.items, 0..) |shelf, i| {
            if (shelf.height < h) continue;
            if (@as(u32, shelf.next_x) + @as(u32, w) > @as(u32, self.width)) continue;
            placed_x = shelf.next_x;
            placed_y = shelf.y;
            shelf_index = i;
            break;
        }

        if (shelf_index == null) {
            // Open a new shelf below the last one.
            const y: u32 = if (self.shelves.items.len == 0)
                0
            else blk: {
                const last = self.shelves.items[self.shelves.items.len - 1];
                break :blk @as(u32, last.y) + @as(u32, last.height);
            };
            const shelf_h: u32 = @as(u32, h) + pad;
            if (y + @as(u32, h) > @as(u32, self.height)) return error.AtlasFull;
            try self.shelves.append(self.allocator, .{
                .y = @intCast(y),
                .height = @intCast(@min(shelf_h, @as(u32, self.height) - y)),
                .next_x = 0,
            });
            shelf_index = self.shelves.items.len - 1;
            placed_x = 0;
            placed_y = y;
        }

        const x: u32 = placed_x.?;
        const y: u32 = placed_y;
        // Mark the shelf consumed: glyph width plus right padding.
        const shelf = &self.shelves.items[shelf_index.?];
        shelf.next_x = @intCast(@min(@as(u32, x) + @as(u32, w) + pad, @as(u32, self.width)));

        // Copy rows into the page.
        var row: u32 = 0;
        while (row < h) : (row += 1) {
            const src = coverage[row * w ..][0..w];
            const dst_start = (y + row) * @as(u32, self.width) + x;
            @memcpy(self.pixels[dst_start .. dst_start + w], src);
        }

        const entry: Entry = .{
            .x = @intCast(x),
            .y = @intCast(y),
            .w = w,
            .h = h,
            .left = left,
            .top = top,
            .advance = advance,
        };
        try self.entries.put(self.allocator, key, entry);
        self.markDirty(x, y, w, h);
        return entry;
    }

    /// Read a coverage byte at atlas coordinates, or `null` when out of bounds.
    pub fn pixelAt(self: *const Atlas, x: u32, y: u32) ?u8 {
        if (x >= self.width or y >= self.height) return null;
        return self.pixels[@as(usize, y) * self.width + x];
    }

    /// Copy one entry's pixels into `dest` (length >= `entry.w * entry.h`),
    /// tightly packed. Returns false if the entry is out of bounds.
    pub fn copyEntry(self: *const Atlas, entry: Entry, dest: []u8) bool {
        if (entry.isEmpty()) return false;
        if (dest.len < @as(usize, entry.w) * @as(usize, entry.h)) return false;
        if (@as(u32, entry.x) + entry.w > self.width) return false;
        if (@as(u32, entry.y) + entry.h > self.height) return false;
        for (0..entry.h) |r| {
            const src = (@as(usize, entry.y) + r) * @as(usize, self.width) + entry.x;
            @memcpy(dest[r * entry.w ..][0..entry.w], self.pixels[src .. src + entry.w]);
        }
        return true;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn cpKey(cp: u21) GlyphKey {
    return GlyphKey.forCodepoint(cp, .{});
}

test "atlas init, zeroed page and deinit" {
    var atlas = try Atlas.init(testing.allocator, 16, 8);
    defer atlas.deinit();
    try testing.expectEqual(@as(u16, 16), atlas.width);
    try testing.expectEqual(@as(u16, 8), atlas.height);
    try testing.expectEqual(@as(usize, 128), atlas.pixels.len);
    for (atlas.pixels) |p| try testing.expectEqual(@as(u8, 0), p);
    try testing.expectEqual(@as(usize, 0), atlas.count());
    try testing.expect(atlas.lookup(cpKey('A')) == null);
    try testing.expectError(error.InvalidDimensions, Atlas.init(testing.allocator, 0, 8));
    var big = try Atlas.initDefault(testing.allocator);
    defer big.deinit();
    try testing.expectEqual(@as(u16, default_size), big.width);
    try testing.expectEqual(@as(usize, 1024 * 1024), big.pixels.len);
}

test "atlas packs glyphs on shelves and copies coverage" {
    var atlas = try Atlas.init(testing.allocator, 16, 16);
    defer atlas.deinit();

    const a = [_]u8{ 1, 2, 3, 4, 5, 6 }; // 3x2
    const e1 = try atlas.addSynthetic(cpKey('A'), 3, 2, &a);
    try testing.expectEqual(@as(u16, 0), e1.x);
    try testing.expectEqual(@as(u16, 0), e1.y);
    try testing.expectEqual(@as(u16, 3), e1.w);
    try testing.expectEqual(@as(u16, 2), e1.h);
    try testing.expectEqual(@as(f32, 3), e1.advance);
    try testing.expectEqual(@as(i16, 2), e1.top);

    // Padding of 1 texel is left after the first glyph.
    const b = [_]u8{ 10, 20, 30, 40, 50, 60, 70, 80, 90 }; // 3x3
    const e2 = try atlas.addSynthetic(GlyphKey.forCodepoint('B', .{ .bold = true }), 3, 3, &b);
    try testing.expectEqual(@as(u16, 4), e2.x); // 3 + padding 1
    try testing.expectEqual(@as(u16, 0), e2.y);
    try testing.expectEqual(@as(u16, 3), e2.w);

    // Pixels landed at the right offsets, padding stays zero.
    try testing.expectEqual(@as(u8, 1), atlas.pixelAt(0, 0).?);
    try testing.expectEqual(@as(u8, 3), atlas.pixelAt(2, 0).?);
    try testing.expectEqual(@as(u8, 4), atlas.pixelAt(0, 1).?);
    try testing.expectEqual(@as(u8, 6), atlas.pixelAt(2, 1).?);
    try testing.expectEqual(@as(u8, 0), atlas.pixelAt(3, 0).?); // padding column
    try testing.expectEqual(@as(u8, 0), atlas.pixelAt(3, 1).?);
    try testing.expectEqual(@as(u8, 0), atlas.pixelAt(0, 2).?); // row below 'A'
    try testing.expectEqual(@as(u8, 10), atlas.pixelAt(4, 0).?);
    try testing.expectEqual(@as(u8, 90), atlas.pixelAt(6, 2).?);

    try testing.expectEqual(@as(usize, 2), atlas.count());
    const found = atlas.lookup(GlyphKey.forCodepoint('B', .{ .bold = true })).?;
    try testing.expectEqual(e2.x, found.x);
    try testing.expectEqual(e2.y, found.y);
    try testing.expect(atlas.contains(cpKey('A')));
    try testing.expect(!atlas.contains(cpKey('B'))); // different style

    var copied: [9]u8 = undefined;
    try testing.expect(atlas.copyEntry(e2, &copied));
    try testing.expectEqualSlices(u8, &b, &copied);
    var too_small: [4]u8 = undefined;
    try testing.expect(!atlas.copyEntry(e2, &too_small));
}

test "atlas key includes style and key kind" {
    var atlas = try Atlas.init(testing.allocator, 16, 16);
    defer atlas.deinit();
    const m = [_]u8{ 1, 2, 3, 4 };
    const plain = try atlas.addSynthetic(GlyphKey.forCodepoint('x', .{}), 2, 2, &m);
    const bold = try atlas.addSynthetic(GlyphKey.forCodepoint('x', .{ .bold = true }), 2, 2, &m);
    const italic = try atlas.addSynthetic(GlyphKey.forCodepoint('x', .{ .italic = true }), 2, 2, &m);
    const bold_italic = try atlas.addSynthetic(GlyphKey.forCodepoint('x', .{ .bold = true, .italic = true }), 2, 2, &m);
    const gid = try atlas.addSynthetic(GlyphKey.forGlyphId('x', .{}), 2, 2, &m);
    try testing.expect(plain.x != bold.x);
    try testing.expect(italic.x != plain.x and italic.x != bold.x and italic.x != bold_italic.x);
    try testing.expect(gid.x != plain.x);
    try testing.expectEqual(@as(usize, 5), atlas.count());
}

test "atlas duplicate insert returns the existing entry without consuming space" {
    var atlas = try Atlas.init(testing.allocator, 16, 16);
    defer atlas.deinit();
    const m1 = [_]u8{ 1, 2, 3, 4 };
    const m2 = [_]u8{ 9, 9, 9, 9 };
    const first = try atlas.addSynthetic(cpKey('A'), 2, 2, &m1);
    const again = try atlas.addSynthetic(cpKey('A'), 2, 2, &m2);
    try testing.expectEqual(first.x, again.x);
    try testing.expectEqual(first.y, again.y);
    try testing.expectEqual(@as(usize, 1), atlas.count());
    // Original pixels are kept.
    try testing.expectEqual(@as(u8, 1), atlas.pixelAt(0, 0).?);
    // Next distinct glyph starts after the first glyph, proving no extra shelf.
    const next = try atlas.addSynthetic(cpKey('B'), 2, 2, &m2);
    try testing.expectEqual(@as(u16, 3), next.x);
    try testing.expectEqual(@as(u16, 0), next.y);
}

test "atlas opens a new shelf when the current row is full and reports AtlasFull" {
    var atlas = try Atlas.init(testing.allocator, 8, 8);
    defer atlas.deinit();
    const m = [_]u8{ 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7 }; // 5x3

    const g1 = try atlas.addSynthetic(cpKey('a'), 5, 3, &m);
    try testing.expectEqual(@as(u16, 0), g1.x);
    try testing.expectEqual(@as(u16, 0), g1.y);
    // 0 + 5 + 1 = 6; another 5-wide glyph does not fit in 8 columns.
    const g2 = try atlas.addSynthetic(cpKey('b'), 5, 3, &m);
    try testing.expectEqual(@as(u16, 0), g2.x);
    try testing.expectEqual(@as(u16, 4), g2.y); // 3 + 1 padding
    // Third shelf would start at y = 8 and cannot fit a 3-tall glyph.
    try testing.expectError(error.AtlasFull, atlas.addSynthetic(cpKey('c'), 5, 3, &m));
    try testing.expect(!atlas.contains(cpKey('c')));

    // A 1x1 glyph fits in the leftover column of the *first* shelf (first fit):
    // after the 5-wide glyphs, its next_x is 6, leaving columns 6 and 7.
    const d = try atlas.addSynthetic(cpKey('d'), 1, 1, m[0..1]);
    try testing.expectEqual(@as(u16, 6), d.x);
    try testing.expectEqual(@as(u16, 0), d.y);
    // The second shelf starts at y=4 and still has columns 6..7 free.
    const e = try atlas.addSynthetic(cpKey('e'), 1, 1, m[0..1]);
    try testing.expectEqual(@as(u16, 6), e.x);
    try testing.expectEqual(@as(u16, 4), e.y);
    // Now both shelves are exhausted: a third shelf would start at y = 8.
    try testing.expectError(error.AtlasFull, atlas.addSynthetic(cpKey('f'), 1, 1, m[0..1]));
    try testing.expect(!atlas.contains(cpKey('f')));

    // clear() reclaims the page and allows packing again.
    atlas.clear();
    try testing.expectEqual(@as(usize, 0), atlas.count());
    for (atlas.pixels) |p| try testing.expectEqual(@as(u8, 0), p);
    const g3 = try atlas.addSynthetic(cpKey('c'), 5, 3, &m);
    try testing.expectEqual(@as(u16, 0), g3.x);
    try testing.expectEqual(@as(u16, 0), g3.y);
}

test "atlas fits glyphs into leftover shelf width and height" {
    var atlas = try Atlas.init(testing.allocator, 10, 10);
    defer atlas.deinit();
    const m: [16]u8 = @splat(1);
    // Shelf 1 opens with a 2x4 glyph at (0,0); leftover width = 10 - 2 - 1 = 7.
    const a = try atlas.addSynthetic(cpKey('a'), 2, 4, m[0..8]);
    try testing.expectEqual(@as(u16, 0), a.x);
    const b = try atlas.addSynthetic(cpKey('b'), 3, 3, m[0..9]); // 2+1=3, fits at x=3
    try testing.expectEqual(@as(u16, 3), b.x);
    try testing.expectEqual(@as(u16, 0), b.y);
    // Shelf 1 next_x = 3+3+1=7; a 4-wide glyph doesn't fit (7+4>10) -> shelf 2 at y=5.
    const c = try atlas.addSynthetic(cpKey('c'), 4, 3, m[0..12]);
    try testing.expectEqual(@as(u16, 0), c.x);
    try testing.expectEqual(@as(u16, 5), c.y); // 4 + 1 padding
    // Shelf 2 (height 3) has room for a 1-tall, 5-wide glyph at x=5.
    const d = try atlas.addSynthetic(cpKey('d'), 5, 1, m[0..5]);
    try testing.expectEqual(@as(u16, 5), d.x);
    try testing.expectEqual(@as(u16, 5), d.y);
}

test "atlas handles empty glyphs, oversized glyphs and invalid masks" {
    var atlas = try Atlas.init(testing.allocator, 8, 8);
    defer atlas.deinit();

    // Space-like empty mask: valid, cached, consumes no space.
    const empty = try atlas.insert(cpKey(' '), .{ .width = 0, .height = 0, .advance = 8.5, .top = 5 });
    try testing.expect(empty.isEmpty());
    try testing.expectEqual(@as(f32, 8.5), empty.advance);
    try testing.expectEqual(@as(usize, 0), atlas.shelves.items.len);
    try testing.expect(atlas.contains(cpKey(' ')));
    try testing.expect(atlas.copyEntry(empty, undefined) == false);

    // A synthetic 0xN mask is also treated as empty.
    const empty2 = try atlas.addSynthetic(cpKey('!'), 0, 3, &.{});
    try testing.expect(empty2.isEmpty());

    // Oversized glyph.
    const m: [81]u8 = @splat(1);
    try testing.expectError(error.GlyphTooLarge, atlas.addSynthetic(cpKey('X'), 9, 9, &m));

    // Truncated coverage.
    try testing.expectError(error.InvalidMask, atlas.addSynthetic(cpKey('Y'), 3, 3, m[0..8]));
    try testing.expectError(error.InvalidMask, atlas.insert(cpKey('Z'), .{ .width = 4, .height = 4, .coverage = m[0..15] }));

    // Size check happens once the mask is valid; invalid masks never allocate.
    try testing.expect(!atlas.contains(cpKey('X')));
    try testing.expect(!atlas.contains(cpKey('Y')));

    // Empty entries did not move the first real glyph from the origin.
    const real = try atlas.addSynthetic(cpKey('A'), 2, 2, m[0..4]);
    try testing.expectEqual(@as(u16, 0), real.x);
    try testing.expectEqual(@as(u16, 0), real.y);
    try testing.expectEqual(@as(usize, 1), atlas.shelves.items.len);
}

test "atlas with zero padding packs tightly" {
    var atlas = try Atlas.init(testing.allocator, 8, 8);
    defer atlas.deinit();
    atlas.padding = 0;
    const m = [_]u8{ 5, 6, 7, 8 };
    const a = try atlas.addSynthetic(cpKey('a'), 2, 2, &m);
    const b = try atlas.addSynthetic(cpKey('b'), 2, 2, &m);
    try testing.expectEqual(@as(u16, 0), a.x);
    try testing.expectEqual(@as(u16, 2), b.x);
    try testing.expectEqual(@as(u16, 0), b.y);
    try testing.expectEqual(@as(u8, 5), atlas.pixelAt(2, 0).?);
    try testing.expectEqual(@as(u8, 8), atlas.pixelAt(3, 1).?);
    // New shelf starts immediately after the 2-row shelf (no padding).
    const wide: [16]u8 = @splat(1);
    const c = try atlas.addSynthetic(cpKey('c'), 8, 2, &wide);
    try testing.expectEqual(@as(u16, 0), c.x);
    try testing.expectEqual(@as(u16, 2), c.y);
}

test "atlas insert carries mask placement metadata" {
    var atlas = try Atlas.init(testing.allocator, 8, 8);
    defer atlas.deinit();
    const cov = [_]u8{ 255, 0, 0, 255 };
    const e = try atlas.insert(GlyphKey.forGlyphId(42, .{ .italic = true }), .{
        .width = 2,
        .height = 2,
        .left = -1,
        .top = 5,
        .advance = 7.25,
        .coverage = &cov,
    });
    try testing.expectEqual(@as(i16, -1), e.left);
    try testing.expectEqual(@as(i16, 5), e.top);
    try testing.expectEqual(@as(f32, 7.25), e.advance);
    const got = atlas.lookup(GlyphKey.forGlyphId(42, .{ .italic = true })).?;
    try testing.expectEqual(e.x, got.x);
    try testing.expectEqual(e.y, got.y);
    try testing.expect(atlas.lookup(GlyphKey.forGlyphId(42, .{})) == null);
}

test "atlas tracks dirty rectangles and generation across inserts and clears" {
    var atlas = try Atlas.init(testing.allocator, 32, 32);
    defer atlas.deinit();
    try testing.expectEqual(@as(?Rect, null), atlas.dirty);
    try testing.expectEqual(@as(u32, 0), atlas.generation);
    const empty = atlas.takeDirty();
    try testing.expectEqual(@as(u32, 0), empty.generation);
    try testing.expectEqual(@as(?Rect, null), empty.rect);

    const m = [_]u8{ 1, 2, 3, 4, 5, 6 }; // 3x2
    const a = try atlas.addSynthetic(cpKey('A'), 3, 2, &m);
    try testing.expectEqual(Rect{ .x0 = 0, .y0 = 0, .x1 = 3, .y1 = 2 }, atlas.dirty.?);
    const d1 = atlas.takeDirty();
    try testing.expectEqual(@as(?Rect, null), atlas.dirty);
    try testing.expectEqual(Rect{ .x0 = 0, .y0 = 0, .x1 = 3, .y1 = 2 }, d1.rect.?);
    try testing.expectEqual(@as(u32, 0), d1.generation);

    // Duplicate insert and empty glyphs do not dirty the page.
    _ = try atlas.addSynthetic(cpKey('A'), 3, 2, &m);
    _ = try atlas.insert(cpKey(' '), .{ .width = 0, .height = 0, .advance = 3 });
    try testing.expectEqual(@as(?Rect, null), atlas.dirty);

    // Another glyph on the same shelf dirties only its own rectangle (the
    // previous one was handed off by takeDirty).
    const b = try atlas.addSynthetic(cpKey('B'), 3, 2, &m);
    try testing.expectEqual(@as(u16, 4), b.x);
    try testing.expectEqual(Rect{ .x0 = 4, .y0 = 0, .x1 = 7, .y1 = 2 }, atlas.dirty.?);
    _ = atlas.takeDirty();
    try testing.expectEqual(a.x, a.x);

    // A clear bumps generation and drops the rectangle: the whole page is dirty.
    atlas.clear();
    try testing.expectEqual(@as(u32, 1), atlas.generation);
    try testing.expectEqual(@as(?Rect, null), atlas.dirty);
    const d2 = atlas.takeDirty();
    try testing.expectEqual(@as(u32, 1), d2.generation);
    try testing.expectEqual(@as(?Rect, null), d2.rect);
}

test "atlas getOrInsert is cache-first, clears once on AtlasFull and skips oversized glyphs" {
    var atlas = try Atlas.init(testing.allocator, 8, 8);
    defer atlas.deinit();
    const m = [_]u8{ 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9 }; // 5x3

    const a = (try atlas.getOrInsert(cpKey('a'), .{ .width = 5, .height = 3, .coverage = &m })).?;
    _ = atlas.takeDirty();
    // Existing key: returned unchanged, no rasterization of a different mask,
    // and no new dirty rectangle.
    const again = (try atlas.getOrInsert(cpKey('a'), .{ .width = 5, .height = 3, .coverage = &m })).?;
    try testing.expectEqual(a.x, again.x);
    try testing.expectEqual(a.y, again.y);
    try testing.expectEqual(@as(?Rect, null), atlas.dirty);
    // A second 5x3 glyph opens a new shelf at y=4.
    const b = (try atlas.getOrInsert(cpKey('b'), .{ .width = 5, .height = 3, .coverage = &m })).?;
    try testing.expectEqual(@as(u16, 4), b.y);
    _ = atlas.takeDirty();

    // The page is now full (two shelves of 4 rows). Inserting a third key
    // clears the page once and retries: generation bumps and old keys vanish.
    const c = (try atlas.getOrInsert(cpKey('c'), .{ .width = 5, .height = 3, .coverage = &m })).?;
    try testing.expectEqual(@as(u32, 1), atlas.generation);
    try testing.expectEqual(@as(u16, 0), c.y);
    try testing.expect(atlas.contains(cpKey('c')));
    try testing.expect(!atlas.contains(cpKey('a')));
    try testing.expectEqual(Rect{ .x0 = 0, .y0 = 0, .x1 = 5, .y1 = 3 }, atlas.dirty.?);
    try testing.expectEqual(@as(usize, 1), atlas.count());

    // Glyphs that cannot fit the page at all return null and leave the atlas
    // untouched (no clear, no entry, no dirty change).
    _ = atlas.takeDirty();
    const gen_before = atlas.generation;
    const big: [81]u8 = @splat(1); // 9x9 > 8x8
    try testing.expect((try atlas.getOrInsert(cpKey('X'), .{ .width = 9, .height = 9, .coverage = &big })) == null);
    try testing.expectEqual(gen_before, atlas.generation);
    try testing.expect(!atlas.contains(cpKey('X')));
    try testing.expectEqual(@as(?Rect, null), atlas.dirty);
    // Space-like empty masks are cached without consuming space or dirtying.
    const empty = (try atlas.getOrInsert(cpKey(' '), .{ .width = 0, .height = 0, .advance = 5 })).?;
    try testing.expect(empty.isEmpty());
    try testing.expectEqual(@as(?Rect, null), atlas.dirty);
    try testing.expect(atlas.contains(cpKey(' ')));
}
