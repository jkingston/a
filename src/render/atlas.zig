//! Multi-page glyph atlas with per-page pixel formats, dirty tracking and
//! LRU page eviction.
//!
//! Each page is a `width x height` pixel buffer in one of two formats
//! (`font_types.GlyphFormat`):
//!
//!   * `alpha` — 1 byte per texel, 8-bit coverage, directly usable as an
//!     `R8_UNORM` GPU texture (or one layer of a `GL_TEXTURE_2D_ARRAY`).
//!   * `rgba`  — 4 bytes per texel, straight-alpha `R, G, B, A` (colour glyphs
//!     such as emoji), directly usable as `RGBA8` / a texture-array layer.
//!
//! Pages are numbered by insertion order and never move: a `Page` keeps its
//! `format` and `layer` (index within its format's GPU texture array) for its
//! whole lifetime. Glyphs are packed with a shelf (row) packer; `Entry.page`
//! is the page index, so every glyph survives page rollover with a stable
//! location until its page is evicted.
//!
//! **Eviction / pinning.** A paint pass brackets itself with `beginFrame()` /
//! `endFrame()`; every lookup/insertion made while a frame is open marks the
//! glyph's page as used in that frame ("pinned"). When a glyph does not fit:
//!
//!   1. try every existing page of the glyph's format (first fit);
//!   2. if the format has fewer than `limits.<fmt>_pages` pages, append one;
//!   3. otherwise evict the least-recently-used page of that format that is
//!      **not pinned by the open frame** (clear it, bump that page's
//!      `generation`, remove its keys), and pack the glyph there;
//!   4. if every page is pinned, append a page beyond the soft cap up to
//!      `limits.<fmt>_pages_hard`;
//!   5. only when the hard cap is reached with every page pinned does
//!      insertion fail with `error.AtlasFull`. A referenced page is never
//!      cleared mid-frame, so outputs already emitted for the frame can never
//!      point at overwritten texels.
//!
//! `generation` / `takePageDirty()` are per page: a generation change means
//! "upload this whole layer"; otherwise the optional dirty rectangle is the
//! union of texels written since the last call (sub-rectangle upload). The
//! top-level `generation` field is a global epoch bumped by `clear()` and by
//! page evictions, useful for coarse "did anything change" checks.

const std = @import("std");
const font_types = @import("font_types.zig");

pub const GlyphKey = font_types.GlyphKey;
pub const GlyphMask = font_types.GlyphMask;
pub const GlyphFormat = font_types.GlyphFormat;
pub const Style = font_types.Style;

/// Default square atlas page edge in texels.
pub const default_size: u16 = 1024;

/// Default page pool limits. Alpha text pages are cheap (1 MiB at 1024^2);
/// RGBA colour pages are 4 MiB each and are only allocated on demand.
pub const default_max_alpha_pages: u16 = 4;
pub const default_max_rgba_pages: u16 = 2;
pub const default_hard_alpha_pages: u16 = 8;
pub const default_hard_rgba_pages: u16 = 4;

/// Page pool configuration. `*_pages` is the soft cap (LRU eviction kicks in
/// once the format owns this many pages); `*_pages_hard` is the absolute cap
/// used only while every page is pinned by the active frame.
pub const Limits = struct {
    alpha_pages: u16 = default_max_alpha_pages,
    rgba_pages: u16 = default_max_rgba_pages,
    alpha_pages_hard: u16 = default_hard_alpha_pages,
    rgba_pages_hard: u16 = default_hard_rgba_pages,

    pub fn soft(self: Limits, format: GlyphFormat) u16 {
        return switch (format) {
            .alpha => self.alpha_pages,
            .rgba => self.rgba_pages,
        };
    }

    pub fn hard(self: Limits, format: GlyphFormat) u16 {
        return switch (format) {
            .alpha => self.alpha_pages_hard,
            .rgba => self.rgba_pages_hard,
        };
    }

    pub fn isValid(self: Limits) bool {
        return self.alpha_pages >= 1 and self.rgba_pages >= 1 and
            self.alpha_pages_hard >= self.alpha_pages and
            self.rgba_pages_hard >= self.rgba_pages;
    }
};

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

/// Snapshot of what a GPU consumer needs to synchronise one atlas layer:
/// a new `generation` means the page was cleared (or freshly allocated) and
/// must be uploaded whole; otherwise `rect` (if any) is the union of texels
/// written since the last call.
pub const Dirty = struct {
    generation: u32,
    rect: ?Rect,
};

const Shelf = struct {
    y: u16,
    height: u16,
    next_x: u16,
};

const Spot = struct {
    x: u16,
    y: u16,
    shelf_index: usize,
};

const Placement = struct {
    x: u16,
    y: u16,
};

/// One atlas page: a pixel buffer in a single format, its shelf packer, the
/// keys currently stored in it and its GPU synchronisation state.
pub const Page = struct {
    format: GlyphFormat,
    /// Index of this page within its format's GPU texture array. Stable for
    /// the lifetime of the page (pages are reused in place after eviction).
    layer: u16,
    /// `width * height * format.bytesPerPixel()` bytes, row-major, zeroed.
    pixels: []u8,
    shelves: std.ArrayListUnmanaged(Shelf) = .empty,
    keys: std.ArrayListUnmanaged(GlyphKey) = .empty,
    /// Bumped whenever the page is cleared or evicted: the GPU must re-upload
    /// the whole layer when this differs from the last uploaded generation.
    generation: u32 = 0,
    /// Union of texel rectangles written by inserts since `takePageDirty()`.
    dirty: ?Rect = null,
    /// `Atlas.frame` value when this page was last used (pin test).
    last_used: u32 = 0,
    /// Monotonic LRU stamp, larger = more recently used.
    used_seq: u64 = 0,
};

pub const Atlas = struct {
    allocator: std.mem.Allocator,
    /// Page edge in texels (all pages share the same dimensions).
    width: u16,
    height: u16,
    /// Empty texels kept to the right/bottom of every packed glyph.
    padding: u16 = 1,
    limits: Limits = .{},
    pages: std.ArrayListUnmanaged(Page) = .empty,
    entries: std.AutoHashMapUnmanaged(GlyphKey, Entry) = .empty,
    /// Global epoch bumped by `clear()` and by page evictions.
    generation: u32 = 0,
    /// Paint-pass clock (`beginFrame` bumps it; pages used during the pass are
    /// pinned against eviction until `endFrame`).
    frame: u32 = 0,
    frame_open: bool = false,
    touch_seq: u64 = 0,

    pub const Error = error{ AtlasFull, GlyphTooLarge, InvalidMask, OutOfMemory };

    /// Where a glyph's bitmap lives inside the atlas plus everything the grid
    /// renderer needs to place it. Coordinates `x`, `y` are the bitmap's
    /// top-left corner inside page `page`; `left`, `top` and `advance` mirror
    /// `font_types.GlyphMask`.
    pub const Entry = struct {
        x: u16,
        y: u16,
        w: u16,
        h: u16,
        left: i16 = 0,
        top: i16 = 0,
        advance: f32 = 0,
        /// Index into `Atlas.pages` (0 for empty cached glyphs, which are
        /// never drawn).
        page: u16 = 0,

        pub fn isEmpty(self: Entry) bool {
            return self.w == 0 or self.h == 0;
        }
    };

    /// Allocate a zeroed `width x height` atlas with no pages yet (pages are
    /// created on demand per glyph format).
    pub fn init(allocator: std.mem.Allocator, width: u16, height: u16) error{ InvalidDimensions, OutOfMemory }!Atlas {
        return initWithLimits(allocator, width, height, .{});
    }

    pub fn initWithLimits(
        allocator: std.mem.Allocator,
        width: u16,
        height: u16,
        limits: Limits,
    ) error{ InvalidDimensions, OutOfMemory }!Atlas {
        if (width == 0 or height == 0) return error.InvalidDimensions;
        std.debug.assert(limits.isValid());
        return .{
            .allocator = allocator,
            .width = width,
            .height = height,
            .limits = limits,
        };
    }

    pub fn initDefault(allocator: std.mem.Allocator) error{ InvalidDimensions, OutOfMemory }!Atlas {
        return init(allocator, default_size, default_size);
    }

    pub fn deinit(self: *Atlas) void {
        for (self.pages.items) |*page| {
            page.shelves.deinit(self.allocator);
            page.keys.deinit(self.allocator);
            self.allocator.free(page.pixels);
        }
        self.pages.deinit(self.allocator);
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    // -- page lifecycle -----------------------------------------------------

    pub fn pageCount(self: *const Atlas) usize {
        return self.pages.items.len;
    }

    pub fn pageCountOf(self: *const Atlas, format: GlyphFormat) u16 {
        var n: u16 = 0;
        for (self.pages.items) |p| {
            if (p.format == format) n += 1;
        }
        return n;
    }

    pub fn pageAt(self: *const Atlas, index: u16) *const Page {
        return &self.pages.items[index];
    }

    /// Format of the page that backs `entry` (empty entries report `.alpha`).
    pub fn entryFormat(self: *const Atlas, entry: Entry) GlyphFormat {
        if (entry.isEmpty() or entry.page >= self.pages.items.len) return .alpha;
        return self.pages.items[entry.page].format;
    }

    /// Texture-array layer of the page that backs `entry`.
    pub fn entryLayer(self: *const Atlas, entry: Entry) u16 {
        if (entry.isEmpty() or entry.page >= self.pages.items.len) return 0;
        return self.pages.items[entry.page].layer;
    }

    fn createPage(self: *Atlas, format: GlyphFormat) Error!u16 {
        const bpp: usize = format.bytesPerPixel();
        const len = @as(usize, self.width) * @as(usize, self.height) * bpp;
        const pixels = try self.allocator.alloc(u8, len);
        errdefer self.allocator.free(pixels);
        @memset(pixels, 0);
        try self.pages.ensureUnusedCapacity(self.allocator, 1);
        const layer = self.pageCountOf(format);
        const index: u16 = @intCast(self.pages.items.len);
        self.pages.appendAssumeCapacity(.{
            .format = format,
            .layer = layer,
            .pixels = pixels,
        });
        return index;
    }

    /// Remove every entry from `page_index`, zero its pixels and bump its
    /// generation (GPU re-uploads the layer whole). The page keeps its format,
    /// layer, pixel allocation and capacity for reuse.
    fn resetPage(self: *Atlas, page_index: u16) void {
        const page = &self.pages.items[page_index];
        for (page.keys.items) |key| _ = self.entries.remove(key);
        page.keys.clearRetainingCapacity();
        page.shelves.clearRetainingCapacity();
        @memset(page.pixels, 0);
        page.generation +%= 1;
        page.dirty = null;
        self.generation +%= 1;
    }

    fn canEvict(self: *const Atlas, page: *const Page) bool {
        return !(self.frame_open and page.last_used == self.frame);
    }

    /// Evict the least-recently-used page of `format` that is not pinned by
    /// the currently open frame, or `null` when every page is pinned.
    fn evictLru(self: *Atlas, format: GlyphFormat) ?u16 {
        var victim: ?u16 = null;
        var best_seq: u64 = std.math.maxInt(u64);
        for (self.pages.items, 0..) |*page, i| {
            if (page.format != format or !self.canEvict(page)) continue;
            if (victim == null or page.used_seq < best_seq) {
                victim = @intCast(i);
                best_seq = page.used_seq;
            }
        }
        if (victim) |idx| self.resetPage(idx);
        return victim;
    }

    // -- frame pinning ------------------------------------------------------

    /// Open a paint pass: pages touched until `endFrame()` are pinned against
    /// eviction so glyphs already emitted this frame never lose their texels.
    pub fn beginFrame(self: *Atlas) void {
        self.frame +%= 1;
        if (self.frame == 0) self.frame = 1;
        self.frame_open = true;
    }

    pub fn endFrame(self: *Atlas) void {
        self.frame_open = false;
    }

    fn touchPage(self: *Atlas, page_index: u16) void {
        self.touch_seq +%= 1;
        const page = &self.pages.items[page_index];
        page.last_used = self.frame;
        page.used_seq = self.touch_seq;
    }

    /// Mark the page holding `key` as used by the current frame. Returns false
    /// when `key` is not cached. Purely an eviction hint; the data is unchanged.
    pub fn touch(self: *Atlas, key: GlyphKey) bool {
        const entry = self.entries.get(key) orelse return false;
        if (entry.page < self.pages.items.len) self.touchPage(entry.page);
        return true;
    }

    // -- clearing / dirty sync ---------------------------------------------

    /// Drop every cached glyph and zero all pages, keeping allocations. Bumps
    /// every page generation (GPU re-uploads each layer whole).
    pub fn clear(self: *Atlas) void {
        self.entries.clearRetainingCapacity();
        for (self.pages.items, 0..) |_, i| {
            const page = &self.pages.items[i];
            page.keys.clearRetainingCapacity();
            page.shelves.clearRetainingCapacity();
            @memset(page.pixels, 0);
            page.generation +%= 1;
            page.dirty = null;
        }
        self.generation +%= 1;
    }

    /// Take (and reset) page `page_index`'s pending dirty rectangle together
    /// with its generation. Returns generation 0 / no rect when out of range.
    pub fn takePageDirty(self: *Atlas, page_index: u16) Dirty {
        if (page_index >= self.pages.items.len) return .{ .generation = 0, .rect = null };
        const page = &self.pages.items[page_index];
        const d: Dirty = .{ .generation = page.generation, .rect = page.dirty };
        page.dirty = null;
        return d;
    }

    /// Compatibility wrapper for page 0 (the common single-page case).
    pub fn takeDirty(self: *Atlas) Dirty {
        return self.takePageDirty(0);
    }

    fn markDirty(self: *Atlas, page_index: u16, x: u32, y: u32, w: u32, h: u32) void {
        if (w == 0 or h == 0) return;
        const page = &self.pages.items[page_index];
        page.dirty = Rect.unionWith(page.dirty, .{ .x0 = x, .y0 = y, .x1 = x + w, .y1 = y + h });
    }

    // -- lookup / insertion -------------------------------------------------

    pub fn count(self: *const Atlas) usize {
        return self.entries.count();
    }

    pub fn lookup(self: *const Atlas, key: GlyphKey) ?Entry {
        return self.entries.get(key);
    }

    /// Lookup that also marks the entry's page as used by the current frame
    /// (used by the painters' cache-first path).
    pub fn lookupTouch(self: *Atlas, key: GlyphKey) ?Entry {
        const entry = self.entries.get(key) orelse return null;
        if (entry.page < self.pages.items.len) self.touchPage(entry.page);
        return entry;
    }

    pub fn contains(self: *const Atlas, key: GlyphKey) bool {
        return self.entries.contains(key);
    }

    /// Cache-first glyph insertion used by the painters: returns an existing
    /// entry without touching the page, otherwise inserts `mask`. On
    /// `AtlasFull` (all pages of the format pinned and hard-capped) the error
    /// is returned rather than evicting referenced texels; a glyph larger than
    /// a page returns `null` so the caller skips it instead of failing the
    /// frame.
    pub fn getOrInsert(self: *Atlas, key: GlyphKey, mask: GlyphMask) Error!?Entry {
        if (self.lookupTouch(key)) |entry| return entry;
        const entry = self.insert(key, mask) catch |err| switch (err) {
            error.GlyphTooLarge => return null,
            else => return err,
        };
        return entry;
    }

    /// Insert `mask` under `key`. If the key already exists its existing entry
    /// is returned unchanged (first writer wins). `mask.coverage` must contain
    /// at least `width * height * format.bytesPerPixel()` bytes, tightly packed.
    ///
    /// Empty masks (`width == 0` or `height == 0`, e.g. space) are cached as an
    /// entry with `w == h == 0` and consume no atlas space.
    pub fn insert(self: *Atlas, key: GlyphKey, mask: GlyphMask) Error!Entry {
        if (self.entries.get(key)) |existing| return existing;
        if (!mask.isValid()) return error.InvalidMask;
        return self.insertPacked(
            key,
            mask.width,
            mask.height,
            mask.coverage,
            mask.format,
            mask.left,
            mask.top,
            mask.advance,
        );
    }

    /// Convenience wrapper for tests and synthetic masks: tightly packed
    /// `width * height` alpha coverage, `left = 0`, `top = height`,
    /// `advance = width`.
    pub fn addSynthetic(
        self: *Atlas,
        key: GlyphKey,
        width: u16,
        height: u16,
        coverage: []const u8,
    ) Error!Entry {
        return self.insertPacked(key, width, height, coverage, .alpha, 0, @intCast(height), @floatFromInt(width));
    }

    /// Like `addSynthetic` but stores straight-alpha RGBA8888 pixels
    /// (`width * height * 4` bytes). The mask is centred on the cell with
    /// `advance = width`.
    pub fn addSyntheticRgba(
        self: *Atlas,
        key: GlyphKey,
        width: u16,
        height: u16,
        rgba: []const u8,
    ) Error!Entry {
        return self.insertPacked(key, width, height, rgba, .rgba, 0, @intCast(height), @floatFromInt(width));
    }

    fn placeOnPage(
        self: *Atlas,
        page_index: u16,
        w: u16,
        h: u16,
        data: []const u8,
        placed: *Placement,
    ) Error!bool {
        const page = &self.pages.items[page_index];
        const pad: u32 = self.padding;
        var spot: ?Spot = null;

        for (page.shelves.items, 0..) |shelf, i| {
            if (shelf.height < h) continue;
            if (@as(u32, shelf.next_x) + @as(u32, w) > @as(u32, self.width)) continue;
            spot = .{ .x = shelf.next_x, .y = shelf.y, .shelf_index = i };
            break;
        }
        if (spot == null) {
            const y: u32 = if (page.shelves.items.len == 0)
                0
            else blk: {
                const last = page.shelves.items[page.shelves.items.len - 1];
                break :blk @as(u32, last.y) + @as(u32, last.height);
            };
            if (y + @as(u32, h) > @as(u32, self.height)) return false;
            try page.shelves.ensureUnusedCapacity(self.allocator, 1);
            const shelf_h: u32 = @as(u32, h) + pad;
            page.shelves.appendAssumeCapacity(.{
                .y = @intCast(y),
                .height = @intCast(@min(shelf_h, @as(u32, self.height) - y)),
                .next_x = 0,
            });
            spot = .{ .x = 0, .y = @intCast(y), .shelf_index = page.shelves.items.len - 1 };
        }

        const x: u32 = spot.?.x;
        const y: u32 = spot.?.y;
        const shelf = &page.shelves.items[spot.?.shelf_index];
        shelf.next_x = @intCast(@min(@as(u32, x) + @as(u32, w) + pad, @as(u32, self.width)));

        const bpp: usize = page.format.bytesPerPixel();
        const row_bytes: usize = @as(usize, w) * bpp;
        const page_stride: usize = @as(usize, self.width) * bpp;
        var row: usize = 0;
        while (row < h) : (row += 1) {
            const src = data[row * row_bytes ..][0..row_bytes];
            const dst_start = (@as(usize, y) + row) * page_stride + @as(usize, x) * bpp;
            @memcpy(page.pixels[dst_start .. dst_start + row_bytes], src);
        }
        placed.* = .{ .x = @intCast(x), .y = @intCast(y) };
        return true;
    }

    fn insertPacked(
        self: *Atlas,
        key: GlyphKey,
        w: u16,
        h: u16,
        data: []const u8,
        format: GlyphFormat,
        left: i16,
        top: i16,
        advance: f32,
    ) Error!Entry {
        if (self.entries.get(key)) |existing| return existing;
        if (w == 0 or h == 0) {
            const empty: Entry = .{ .x = 0, .y = 0, .w = 0, .h = 0, .left = left, .top = top, .advance = advance };
            try self.entries.put(self.allocator, key, empty);
            return empty;
        }
        if (data.len < GlyphMask.pixelLen(w, h, format)) return error.InvalidMask;
        if (w > self.width or h > self.height) return error.GlyphTooLarge;

        // Reserve map capacity up front so a successful placement cannot fail
        // allocation half-way through.
        try self.entries.ensureUnusedCapacity(self.allocator, 1);

        var page_index: ?u16 = null;
        var placed: Placement = .{ .x = 0, .y = 0 };

        // 1. First fit across existing pages of this format.
        for (self.pages.items, 0..) |p, i| {
            if (p.format != format) continue;
            const idx: u16 = @intCast(i);
            if (try self.placeOnPage(idx, w, h, data, &placed)) {
                page_index = idx;
                break;
            }
        }

        // 2. No space in existing pages: open a new page, evict LRU, or grow.
        if (page_index == null) {
            const n_pages = self.pageCountOf(format);
            if (n_pages < self.limits.soft(format)) {
                const idx = try self.createPage(format);
                std.debug.assert(try self.placeOnPage(idx, w, h, data, &placed));
                page_index = idx;
            } else if (self.evictLru(format)) |idx| {
                std.debug.assert(try self.placeOnPage(idx, w, h, data, &placed));
                page_index = idx;
            } else if (n_pages < self.limits.hard(format)) {
                const idx = try self.createPage(format);
                std.debug.assert(try self.placeOnPage(idx, w, h, data, &placed));
                page_index = idx;
            } else {
                return error.AtlasFull;
            }
        }

        const pid = page_index.?;
        const page = &self.pages.items[pid];
        try page.keys.ensureUnusedCapacity(self.allocator, 1);
        page.keys.appendAssumeCapacity(key);

        const entry: Entry = .{
            .x = placed.x,
            .y = placed.y,
            .w = w,
            .h = h,
            .left = left,
            .top = top,
            .advance = advance,
            .page = pid,
        };
        self.entries.putAssumeCapacity(key, entry);
        self.touchPage(pid);
        self.markDirty(pid, placed.x, placed.y, w, h);
        return entry;
    }

    // -- pixel access helpers ----------------------------------------------

    /// Read a byte at (`x`, `y`) in page 0 (channel 0 for RGBA pages), or
    /// `null` when out of bounds. Convenience for tests.
    pub fn pixelAt(self: *const Atlas, x: u32, y: u32) ?u8 {
        return self.pagePixelAt(0, x, y);
    }

    pub fn pagePixelAt(self: *const Atlas, page_index: u16, x: u32, y: u32) ?u8 {
        if (page_index >= self.pages.items.len) return null;
        const page = &self.pages.items[page_index];
        if (x >= self.width or y >= self.height) return null;
        const bpp: usize = page.format.bytesPerPixel();
        return page.pixels[(@as(usize, y) * self.width + x) * bpp];
    }

    /// Copy one entry's pixels into `dest` (length >= `w * h * bpp`), tightly
    /// packed. Returns false if the entry is out of bounds or `dest` is small.
    pub fn copyEntry(self: *const Atlas, entry: Entry, dest: []u8) bool {
        if (entry.isEmpty() or entry.page >= self.pages.items.len) return false;
        const page = &self.pages.items[entry.page];
        const bpp: usize = page.format.bytesPerPixel();
        const row_bytes: usize = @as(usize, entry.w) * bpp;
        if (dest.len < row_bytes * @as(usize, entry.h)) return false;
        if (@as(u32, entry.x) + entry.w > self.width) return false;
        if (@as(u32, entry.y) + entry.h > self.height) return false;
        const stride: usize = @as(usize, self.width) * bpp;
        for (0..entry.h) |r| {
            const src = (@as(usize, entry.y) + r) * stride + @as(usize, entry.x) * bpp;
            @memcpy(dest[r * row_bytes ..][0..row_bytes], page.pixels[src .. src + row_bytes]);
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

test "atlas init, lazy pages and limits" {
    var atlas = try Atlas.init(testing.allocator, 16, 8);
    defer atlas.deinit();
    try testing.expectEqual(@as(u16, 16), atlas.width);
    try testing.expectEqual(@as(u16, 8), atlas.height);
    try testing.expectEqual(@as(usize, 0), atlas.pageCount());
    try testing.expectEqual(@as(usize, 0), atlas.count());
    try testing.expect(atlas.lookup(cpKey('A')) == null);
    try testing.expectError(error.InvalidDimensions, Atlas.init(testing.allocator, 0, 8));

    var big = try Atlas.initDefault(testing.allocator);
    defer big.deinit();
    try testing.expectEqual(@as(u16, default_size), big.width);
    try testing.expectEqual(@as(usize, 0), big.pageCount());
    // Pages are allocated on demand in the glyph's format.
    const m = [_]u8{ 1, 2, 3, 4 };
    _ = try big.addSynthetic(cpKey('A'), 2, 2, &m);
    try testing.expectEqual(@as(usize, 1), big.pageCount());
    try testing.expectEqual(@as(u16, 0), big.entryLayer(big.lookup(cpKey('A')).?));
    try testing.expectEqual(GlyphFormat.alpha, big.entryFormat(big.lookup(cpKey('A')).?));

    const default_limits: Limits = .{};
    try testing.expect(default_limits.isValid());
    const bad_limits: Limits = .{ .alpha_pages = 4, .alpha_pages_hard = 2 };
    try testing.expect(!bad_limits.isValid());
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
    try testing.expectEqual(@as(u16, 4), e2.x);
    try testing.expectEqual(@as(u16, 0), e2.y);
    try testing.expectEqual(@as(u16, 3), e2.w);

    try testing.expectEqual(@as(u8, 1), atlas.pixelAt(0, 0).?);
    try testing.expectEqual(@as(u8, 3), atlas.pixelAt(2, 0).?);
    try testing.expectEqual(@as(u8, 6), atlas.pixelAt(2, 1).?);
    try testing.expectEqual(@as(u8, 0), atlas.pixelAt(3, 0).?); // padding
    try testing.expectEqual(@as(u8, 0), atlas.pixelAt(0, 2).?); // row below
    try testing.expectEqual(@as(u8, 10), atlas.pixelAt(4, 0).?);
    try testing.expectEqual(@as(u8, 90), atlas.pixelAt(6, 2).?);

    try testing.expectEqual(@as(usize, 2), atlas.count());
    const found = atlas.lookup(GlyphKey.forCodepoint('B', .{ .bold = true })).?;
    try testing.expectEqual(e2.x, found.x);
    try testing.expect(atlas.contains(cpKey('A')));
    try testing.expect(!atlas.contains(cpKey('B')));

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
    try testing.expectEqual(@as(u8, 1), atlas.pixelAt(0, 0).?);
    const next = try atlas.addSynthetic(cpKey('B'), 2, 2, &m2);
    try testing.expectEqual(@as(u16, 3), next.x);
    try testing.expectEqual(@as(u16, 0), next.y);
}

test "atlas shelf rollover, leftover first-fit and clear" {
    var atlas = try Atlas.initWithLimits(testing.allocator, 8, 8, .{
        .alpha_pages = 1,
        .alpha_pages_hard = 1,
        .rgba_pages = 1,
        .rgba_pages_hard = 1,
    });
    defer atlas.deinit();
    atlas.beginFrame(); // pin pages so a full page reports AtlasFull
    const m: [15]u8 = @splat(7); // 5x3

    const g1 = try atlas.addSynthetic(cpKey('a'), 5, 3, &m);
    try testing.expectEqual(@as(u16, 0), g1.x);
    try testing.expectEqual(@as(u16, 0), g1.y);
    // 0 + 5 + 1 = 6; another 5-wide glyph does not fit in 8 columns.
    const g2 = try atlas.addSynthetic(cpKey('b'), 5, 3, &m);
    try testing.expectEqual(@as(u16, 0), g2.x);
    try testing.expectEqual(@as(u16, 4), g2.y); // 3 + 1 padding
    // Third shelf would start at y = 8 and cannot fit a 3-tall glyph (pinned,
    // single-page hard cap): AtlasFull, key not cached.
    try testing.expectError(error.AtlasFull, atlas.addSynthetic(cpKey('c'), 5, 3, &m));
    try testing.expect(!atlas.contains(cpKey('c')));

    // A 1x1 glyph fits in the leftover column of the *first* shelf.
    const d = try atlas.addSynthetic(cpKey('d'), 1, 1, m[0..1]);
    try testing.expectEqual(@as(u16, 6), d.x);
    try testing.expectEqual(@as(u16, 0), d.y);
    const e = try atlas.addSynthetic(cpKey('e'), 1, 1, m[0..1]);
    try testing.expectEqual(@as(u16, 6), e.x);
    try testing.expectEqual(@as(u16, 4), e.y);
    try testing.expectError(error.AtlasFull, atlas.addSynthetic(cpKey('f'), 1, 1, m[0..1]));
    try testing.expect(!atlas.contains(cpKey('f')));

    // clear() reclaims the page, bumps generation and allows packing again.
    atlas.clear();
    try testing.expectEqual(@as(usize, 0), atlas.count());
    for (atlas.pageAt(0).pixels) |p| try testing.expectEqual(@as(u8, 0), p);
    try testing.expectEqual(@as(u32, 1), atlas.pageAt(0).generation);
    const g3 = try atlas.addSynthetic(cpKey('c'), 5, 3, &m);
    try testing.expectEqual(@as(u16, 0), g3.x);
    try testing.expectEqual(@as(u16, 0), g3.y);
}

test "atlas fits glyphs into leftover shelf width and height" {
    var atlas = try Atlas.initWithLimits(testing.allocator, 10, 10, .{
        .alpha_pages = 1,
        .alpha_pages_hard = 1,
        .rgba_pages = 1,
        .rgba_pages_hard = 1,
    });
    defer atlas.deinit();
    const m: [20]u8 = @splat(1);
    const a = try atlas.addSynthetic(cpKey('a'), 2, 4, m[0..8]);
    try testing.expectEqual(@as(u16, 0), a.x);
    const b = try atlas.addSynthetic(cpKey('b'), 3, 3, m[0..9]);
    try testing.expectEqual(@as(u16, 3), b.x);
    try testing.expectEqual(@as(u16, 0), b.y);
    const c = try atlas.addSynthetic(cpKey('c'), 4, 3, m[0..12]);
    try testing.expectEqual(@as(u16, 0), c.x);
    try testing.expectEqual(@as(u16, 5), c.y); // 4 + 1 padding
    const d = try atlas.addSynthetic(cpKey('d'), 5, 1, m[0..5]);
    try testing.expectEqual(@as(u16, 5), d.x);
    try testing.expectEqual(@as(u16, 5), d.y);
}

test "atlas handles empty glyphs, oversized glyphs and invalid masks" {
    var atlas = try Atlas.init(testing.allocator, 8, 8);
    defer atlas.deinit();

    const empty = try atlas.insert(cpKey(' '), .{ .width = 0, .height = 0, .advance = 8.5, .top = 5 });
    try testing.expect(empty.isEmpty());
    try testing.expectEqual(@as(f32, 8.5), empty.advance);
    try testing.expectEqual(@as(usize, 0), atlas.pageCount());
    try testing.expect(atlas.contains(cpKey(' ')));
    try testing.expect(!atlas.copyEntry(empty, undefined));

    const empty2 = try atlas.addSynthetic(cpKey('!'), 0, 3, &.{});
    try testing.expect(empty2.isEmpty());

    const m: [81]u8 = @splat(1);
    try testing.expectError(error.GlyphTooLarge, atlas.addSynthetic(cpKey('X'), 9, 9, &m));
    try testing.expectError(error.InvalidMask, atlas.addSynthetic(cpKey('Y'), 3, 3, m[0..8]));
    try testing.expectError(error.InvalidMask, atlas.insert(cpKey('Z'), .{ .width = 4, .height = 4, .coverage = m[0..15] }));
    // RGBA mask must provide 4 bytes per pixel.
    try testing.expectError(error.InvalidMask, atlas.insert(cpKey('R'), .{
        .width = 2,
        .height = 2,
        .format = .rgba,
        .coverage = m[0..15],
    }));

    try testing.expect(!atlas.contains(cpKey('X')));
    try testing.expect(!atlas.contains(cpKey('Y')));

    const real = try atlas.addSynthetic(cpKey('A'), 2, 2, m[0..4]);
    try testing.expectEqual(@as(u16, 0), real.x);
    try testing.expectEqual(@as(u16, 0), real.y);
    try testing.expectEqual(@as(usize, 1), atlas.pageCount());
    try testing.expectEqual(@as(usize, 1), atlas.pageAt(0).shelves.items.len);
}

test "atlas with zero padding packs tightly" {
    var atlas = try Atlas.initWithLimits(testing.allocator, 8, 8, .{
        .alpha_pages = 1,
        .alpha_pages_hard = 1,
        .rgba_pages = 1,
        .rgba_pages_hard = 1,
    });
    defer atlas.deinit();
    atlas.padding = 0;
    const m = [_]u8{ 5, 6, 7, 8 };
    const a = try atlas.addSynthetic(cpKey('a'), 2, 2, &m);
    const b = try atlas.addSynthetic(cpKey('b'), 2, 2, &m);
    try testing.expectEqual(@as(u16, 0), a.x);
    try testing.expectEqual(@as(u16, 2), b.x);
    try testing.expectEqual(@as(u8, 5), atlas.pixelAt(2, 0).?);
    const wide: [16]u8 = @splat(1);
    const c = try atlas.addSynthetic(cpKey('c'), 8, 2, &wide);
    try testing.expectEqual(@as(u16, 0), c.x);
    try testing.expectEqual(@as(u16, 2), c.y);
}

test "atlas insert carries placement metadata and page index" {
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
    try testing.expectEqual(@as(u16, 0), e.page);
    const got = atlas.lookup(GlyphKey.forGlyphId(42, .{ .italic = true })).?;
    try testing.expectEqual(e.x, got.x);
    try testing.expectEqual(e.page, got.page);
    try testing.expect(atlas.lookup(GlyphKey.forGlyphId(42, .{})) == null);
}

test "atlas tracks per-page dirty rectangles and generations across inserts and clears" {
    var atlas = try Atlas.init(testing.allocator, 32, 32);
    defer atlas.deinit();
    try testing.expectEqual(@as(?Rect, null), atlas.takeDirty().rect);
    try testing.expectEqual(@as(u32, 0), atlas.takeDirty().generation);

    const m = [_]u8{ 1, 2, 3, 4, 5, 6 }; // 3x2
    const a = try atlas.addSynthetic(cpKey('A'), 3, 2, &m);
    try testing.expectEqual(Rect{ .x0 = 0, .y0 = 0, .x1 = 3, .y1 = 2 }, atlas.pageAt(0).dirty.?);
    const d1 = atlas.takeDirty();
    try testing.expectEqual(@as(?Rect, null), atlas.pageAt(0).dirty);
    try testing.expectEqual(Rect{ .x0 = 0, .y0 = 0, .x1 = 3, .y1 = 2 }, d1.rect.?);
    try testing.expectEqual(@as(u32, 0), d1.generation);

    // Duplicate insert and empty glyphs do not dirty the page.
    _ = try atlas.addSynthetic(cpKey('A'), 3, 2, &m);
    _ = try atlas.insert(cpKey(' '), .{ .width = 0, .height = 0, .advance = 3 });
    try testing.expectEqual(@as(?Rect, null), atlas.pageAt(0).dirty);

    const b = try atlas.addSynthetic(cpKey('B'), 3, 2, &m);
    try testing.expectEqual(@as(u16, 4), b.x);
    try testing.expectEqual(Rect{ .x0 = 4, .y0 = 0, .x1 = 7, .y1 = 2 }, atlas.pageAt(0).dirty.?);
    _ = atlas.takeDirty();
    _ = a;

    // clear() bumps the page generation and drops the rectangle.
    atlas.clear();
    try testing.expectEqual(@as(u32, 1), atlas.pageAt(0).generation);
    try testing.expectEqual(@as(?Rect, null), atlas.pageAt(0).dirty);
    const d2 = atlas.takePageDirty(0);
    try testing.expectEqual(@as(u32, 1), d2.generation);
    try testing.expectEqual(@as(?Rect, null), d2.rect);
}

test "atlas getOrInsert is cache-first, skips oversized glyphs, propagates AtlasFull when pinned" {
    var atlas = try Atlas.initWithLimits(testing.allocator, 8, 8, .{
        .alpha_pages = 1,
        .alpha_pages_hard = 1,
        .rgba_pages = 1,
        .rgba_pages_hard = 1,
    });
    defer atlas.deinit();
    atlas.beginFrame(); // pin pages so a full page reports AtlasFull
    const m: [15]u8 = @splat(9); // 5x3

    const a = (try atlas.getOrInsert(cpKey('a'), .{ .width = 5, .height = 3, .coverage = &m })).?;
    _ = atlas.takeDirty();
    const again = (try atlas.getOrInsert(cpKey('a'), .{ .width = 5, .height = 3, .coverage = &m })).?;
    try testing.expectEqual(a.x, again.x);
    try testing.expectEqual(a.page, again.page);
    try testing.expectEqual(@as(?Rect, null), atlas.pageAt(0).dirty);

    const b = (try atlas.getOrInsert(cpKey('b'), .{ .width = 5, .height = 3, .coverage = &m })).?;
    try testing.expectEqual(@as(u16, 4), b.y);
    _ = atlas.takeDirty();

    // Page is full, single-page hard cap: a third key fails with AtlasFull
    // instead of clearing texels that may already be referenced this frame.
    try testing.expectError(error.AtlasFull, atlas.getOrInsert(cpKey('c'), .{ .width = 5, .height = 3, .coverage = &m }));
    try testing.expect(!atlas.contains(cpKey('c')));
    try testing.expect(atlas.contains(cpKey('a')));
    try testing.expect(atlas.contains(cpKey('b')));

    // Glyphs larger than a page return null and leave the atlas untouched.
    const big: [81]u8 = @splat(1); // 9x9 > 8x8
    try testing.expect((try atlas.getOrInsert(cpKey('X'), .{ .width = 9, .height = 9, .coverage = &big })) == null);
    try testing.expect(!atlas.contains(cpKey('X')));
    // Space-like empty masks are cached without consuming space or dirtying.
    const empty = (try atlas.getOrInsert(cpKey(' '), .{ .width = 0, .height = 0, .advance = 5 })).?;
    try testing.expect(empty.isEmpty());
    try testing.expect(atlas.pageAt(0).dirty == null);
}

test "atlas multi-page rollover, LRU eviction and pinned-frame overflow" {
    var atlas = try Atlas.initWithLimits(testing.allocator, 8, 8, .{
        .alpha_pages = 2,
        .alpha_pages_hard = 3,
        .rgba_pages = 1,
        .rgba_pages_hard = 1,
    });
    defer atlas.deinit();
    const m: [15]u8 = @splat(5); // 5x3; one glyph per shelf, two shelves per page

    // Frame 1: 4 glyphs fill page 0 (2 shelves) and page 1 (2 shelves).
    atlas.beginFrame();
    const g0 = try atlas.addSynthetic(cpKey('a'), 5, 3, &m);
    const g1 = try atlas.addSynthetic(cpKey('b'), 5, 3, &m);
    const g2 = try atlas.addSynthetic(cpKey('c'), 5, 3, &m);
    const g3 = try atlas.addSynthetic(cpKey('d'), 5, 3, &m);
    try testing.expectEqual(@as(u16, 0), g0.page);
    try testing.expectEqual(@as(u16, 0), g1.page);
    try testing.expectEqual(@as(u16, 1), g2.page);
    try testing.expectEqual(@as(u16, 1), g3.page);
    try testing.expectEqual(@as(u16, 1), atlas.entryLayer(g2));
    try testing.expectEqual(@as(usize, 2), atlas.pageCount());

    // Frame 2: touch only page 0 keys; insert 'e' -> evicts LRU unpinned page 1.
    atlas.endFrame();
    atlas.beginFrame();
    _ = atlas.lookupTouch(cpKey('a'));
    const gen_page1_before = atlas.pageAt(1).generation;
    const g4 = try atlas.addSynthetic(cpKey('e'), 5, 3, &m);
    try testing.expectEqual(@as(u16, 1), g4.page); // reused page index/layer
    try testing.expectEqual(@as(u32, gen_page1_before + 1), atlas.pageAt(1).generation);
    try testing.expect(atlas.contains(cpKey('a')));
    try testing.expect(atlas.contains(cpKey('e')));
    // Page 1's old keys were evicted; only 'e' lives there now.
    try testing.expect(!atlas.contains(cpKey('c')));
    try testing.expect(!atlas.contains(cpKey('d')));
    try testing.expect(atlas.contains(cpKey('a')));
    try testing.expect(atlas.contains(cpKey('b')));

    // Still frame 2: both pages are pinned (page 0 touched by lookup, page 1
    // by insertion). Growing beyond the soft cap uses the hard cap (page 2).
    const g5 = try atlas.addSynthetic(cpKey('f'), 5, 3, &m);
    try testing.expectEqual(@as(u16, 1), g5.page); // second shelf of page 1
    const g6 = try atlas.addSynthetic(cpKey('g'), 5, 3, &m);
    try testing.expectEqual(@as(u16, 2), g6.page); // hard-cap growth
    try testing.expectEqual(@as(u16, 2), atlas.entryLayer(g6)); // third alpha layer
    {
        const g6b = try atlas.addSynthetic(cpKey('i'), 5, 3, &m);
        try testing.expectEqual(@as(u16, 2), g6b.page);
    }
    try testing.expectEqual(@as(usize, 3), atlas.pageCount());
    // Hard cap reached and every page pinned: AtlasFull, nothing evicted.
    try testing.expectError(error.AtlasFull, atlas.addSynthetic(cpKey('h'), 5, 3, &m));
    try testing.expect(atlas.contains(cpKey('f')));
    try testing.expect(atlas.contains(cpKey('g')));
    atlas.endFrame();

    // Frame 3: only page 0 is touched; next insert evicts the LRU page (1).
    atlas.beginFrame();
    _ = atlas.lookupTouch(cpKey('a'));
    const g7 = try atlas.addSynthetic(cpKey('h'), 5, 3, &m);
    try testing.expectEqual(@as(u16, 1), g7.page);
    try testing.expect(!atlas.contains(cpKey('e')));
    try testing.expect(!atlas.contains(cpKey('f')));
    try testing.expect(atlas.contains(cpKey('g')));
    atlas.endFrame();
}

test "atlas RGBA pages are separate from alpha pages and copy 4-byte pixels" {
    var atlas = try Atlas.init(testing.allocator, 8, 8);
    defer atlas.deinit();
    const cov = [_]u8{ 255, 0, 0, 255 };
    const a = try atlas.addSynthetic(cpKey('A'), 2, 2, &cov);
    const rgba_px = [_]u8{
        10, 20, 30, 255, 40,  50,  60,  128,
        70, 80, 90, 0,   100, 110, 120, 255,
    };
    const e = try atlas.addSyntheticRgba(cpKey(0x1F600), 2, 2, &rgba_px);
    try testing.expectEqual(GlyphFormat.alpha, atlas.entryFormat(a));
    try testing.expectEqual(GlyphFormat.rgba, atlas.entryFormat(e));
    try testing.expectEqual(@as(u16, 0), atlas.entryLayer(a));
    try testing.expectEqual(@as(u16, 0), atlas.entryLayer(e)); // layer per format
    try testing.expectEqual(@as(usize, 2), atlas.pageCount());
    try testing.expectEqual(@as(u16, 0), a.page);
    try testing.expectEqual(@as(u16, 1), e.page);
    try testing.expectEqual(@as(usize, 8 * 8), atlas.pageAt(0).pixels.len);
    try testing.expectEqual(@as(usize, 8 * 8 * 4), atlas.pageAt(1).pixels.len);

    var out: [16]u8 = undefined;
    try testing.expect(atlas.copyEntry(e, &out));
    try testing.expectEqualSlices(u8, &rgba_px, &out);
    var small: [15]u8 = undefined;
    try testing.expect(!atlas.copyEntry(e, &small));
    // RGBA dirty rectangle is tracked in texels, like alpha pages.
    const d = atlas.takePageDirty(e.page);
    try testing.expectEqual(Rect{ .x0 = 0, .y0 = 0, .x1 = 2, .y1 = 2 }, d.rect.?);
    try testing.expectEqual(GlyphFormat.rgba, atlas.pageAt(1).format);
    // Alpha lookups never resolve an RGBA key and vice versa.
    try testing.expect(atlas.lookup(cpKey(0x1F600)) != null);
    try testing.expect(atlas.lookup(cpKey('A')) != null);
}
