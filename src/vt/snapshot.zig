//! Owned, renderer-friendly snapshot of one rendered frame.
//!
//! libghostty-vt's render state is a borrowed view whose row/cell data is only
//! valid until the next `ghostty_render_state_update`, and whose per-cell
//! getters require a call per attribute. `Snapshot` copies everything a GPU or
//! CPU renderer needs for one frame into Zig-owned memory:
//!
//!   * fixed-size `Cell` structs in row-major order (no C calls per cell when
//!     drawing),
//!   * grapheme clusters as UTF-8 in one contiguous owned byte buffer
//!     (`Cell.grapheme_off` / `Cell.grapheme_len` index into it),
//!   * resolved foreground/background RGB plus style flags, underline style
//!     and resolved underline colour,
//!   * cursor state, effective default colours and the 256-entry palette,
//!   * image placements (geometry and IDs; pixels stay owned by libghostty-vt
//!     and are fetched separately by image ID),
//!   * the set of rows that changed since the previous capture (`dirty_rows`)
//!     when the update was partial.
//!
//! # Lifetimes
//!
//! A `Snapshot` owns all of its memory through the allocator passed to
//! `Snapshot.init`. It is completely independent of the `Terminal` and its
//! render state: it stays valid across later feeds, resizes and captures until
//! the same `Snapshot` is captured into again or `deinit` is called. Reusing
//! one `Snapshot` across frames keeps its allocations (buffers are only grown,
//! never shrunk, until `deinit`).
//!
//! `Cell.grapheme_off` / `grapheme_len` refer to the snapshot's own grapheme
//! buffer, never to libghostty-vt memory. `snapshot.text(cell)` resolves the
//! slice.

const std = @import("std");
const c = @import("ghostty_vt_c");
const types = @import("types.zig");

const Allocator = std.mem.Allocator;
const Rgb = types.Rgb;
const Dirty = types.Dirty;
const Wide = types.Wide;
const CursorStyle = types.CursorStyle;
const StyleFlags = types.StyleFlags;
const Underline = types.Underline;
const Error = types.Error;

fn rdata(comptime v: c_int) c.GhosttyRenderStateData {
    return @intCast(v);
}
fn rowData(comptime v: c_int) c.GhosttyRenderStateRowData {
    return @intCast(v);
}
fn cellData(comptime v: c_int) c.GhosttyRenderStateRowCellsData {
    return @intCast(v);
}
fn rawCellData(comptime v: c_int) c.GhosttyCellData {
    return @intCast(v);
}
fn imgData(comptime v: c_int) c.GhosttyRenderStateImageData {
    return @intCast(v);
}

/// One screen cell in a `Snapshot`.
///
/// `fg`/`bg` are already resolved: palette indices and cell colours have been
/// flattened to RGB, and cells without their own colour carry the effective
/// default foreground/background from `Snapshot.colors`. `fg_is_default` /
/// `bg_is_default` record which case applied so a renderer can re-resolve
/// against a newer palette if it wants.
///
/// `flags.inverse` is *not* applied to `fg`/`bg`; renderers decide whether to
/// swap (and whether `selected` also swaps or blends).
pub const Cell = struct {
    /// Byte offset of the cell's UTF-8 grapheme cluster in `Snapshot.graphemes`.
    grapheme_off: u32 = 0,
    /// Byte length of the grapheme cluster; 0 for blank and spacer cells.
    grapheme_len: u32 = 0,
    /// Resolved foreground colour (pre-inverse).
    fg: Rgb = .{},
    /// Resolved background colour (pre-inverse).
    bg: Rgb = .{},
    /// Resolved underline colour. When the cell sets no explicit underline
    /// colour this equals `fg`, matching the usual terminal convention that
    /// underlines use the text colour.
    underline_color: Rgb = .{},
    /// True when `underline_color` came from an explicit SGR 58 colour rather
    /// than defaulting to `fg`. Renderers use this to decide whether the
    /// underline follows the resolved foreground (after inverse/dim) or keeps
    /// its explicit colour.
    underline_color_explicit: bool = false,
    /// Horizontal extent: narrow, wide lead, or wide spacer.
    wide: Wide = .narrow,
    /// Bold / italic / faint / blink / inverse / invisible / strike / overline.
    flags: StyleFlags = .{},
    /// SGR underline style (single, double, curly, dotted, dashed).
    underline: Underline = .none,
    /// True when the cell is inside the terminal's active selection.
    selected: bool = false,
    /// True when the cell has an OSC 8 hyperlink attached. The URI itself is
    /// not in the render state; use `Terminal.hyperlinkUri` with a `Point`.
    hyperlink: bool = false,
    /// True when `fg` came from `Snapshot.colors.foreground` rather than a
    /// colour set on the cell.
    fg_is_default: bool = true,
    /// True when `bg` came from `Snapshot.colors.background`.
    bg_is_default: bool = true,
};

/// Cursor state for the rendered viewport.
pub const Cursor = struct {
    /// True when the cursor lies inside the visible viewport. When false,
    /// `x`, `y` and `wide_tail` are meaningless and must not be drawn.
    in_viewport: bool = false,
    /// Viewport column (0-based).
    x: u16 = 0,
    /// Viewport row (0-based).
    y: u16 = 0,
    /// Cursor sits on the trailing cell of a wide grapheme.
    wide_tail: bool = false,
    /// Whether the cursor should be drawn at all (DECTCEM and friends).
    visible: bool = true,
    /// Whether the cursor should blink (DECSCUSR / mode 12).
    blinking: bool = false,
    /// Password-input hint (renderer should hide typed characters if set).
    password_input: bool = false,
    /// Shape requested via DECSCUSR or the default cursor style option.
    style: CursorStyle = .block,
};

/// Effective colours for the frame (libghostty-vt render state `COLORS`).
///
/// `foreground`/`background`/`palette` already include program overrides from
/// OSC 10/11/4, so they are what default-coloured cells and palette indices
/// should be drawn with.
pub const Colors = struct {
    foreground: Rgb = .{},
    background: Rgb = .{},
    /// Explicit cursor colour when `cursor_explicit` is true.
    cursor: Rgb = .{},
    cursor_explicit: bool = false,
    palette: [256]Rgb = std.mem.zeroes([256]Rgb),

    /// Colour to draw the cursor with: the explicit cursor colour if one is
    /// in effect, otherwise the foreground colour.
    pub fn cursorColor(self: *const Colors) Rgb {
        return if (self.cursor_explicit) self.cursor else self.foreground;
    }
};

/// Image protocols reported by `ImagePlacement.protocol`.
pub const ImageProtocol = enum {
    kitty,

    fn fromC(v: c.GhosttyImageProtocol) ImageProtocol {
        return switch (v) {
            c.GHOSTTY_IMAGE_PROTOCOL_KITTY => .kitty,
            else => .kitty,
        };
    }
};

/// Pixel format of a Kitty graphics image returned by
/// `Terminal.fetchImagePixels` / `Terminal.fetchSnapshotImagePixels`.
///
/// The library stores images fully decoded and uncompressed: PNG payloads
/// become `.rgba` (when a PNG decoder is installed), zlib payloads are
/// inflated, and the format reported here is the in-memory layout of the
/// pixels. `.gray` and `.gray_alpha` can only come from a decoder that
/// produced them; raw Kitty transfers are `.rgb` or `.rgba`.
///
/// Pixels are row-major starting at the top-left corner, tightly packed
/// (`stride == width * bytesPerPixel()`, no row padding).
pub const ImageFormat = enum {
    /// 3 bytes per pixel: R, G, B.
    rgb,
    /// 4 bytes per pixel: R, G, B, A (straight, non-premultiplied alpha).
    rgba,
    /// 1 byte per pixel: luminance.
    gray,
    /// 2 bytes per pixel: luminance, alpha.
    gray_alpha,

    /// Number of bytes per pixel in this format.
    pub fn bytesPerPixel(self: ImageFormat) u8 {
        return switch (self) {
            .rgb => 3,
            .rgba => 4,
            .gray => 1,
            .gray_alpha => 2,
        };
    }

    /// Map a libghostty-vt `GhosttyKittyImageFormat`. `PNG` is never reported
    /// for stored images (the library decodes PNG before storage); it and any
    /// future format return `error.Unsupported`.
    pub fn fromC(v: c.GhosttyKittyImageFormat) Error!ImageFormat {
        return switch (v) {
            c.GHOSTTY_KITTY_IMAGE_FORMAT_RGB => .rgb,
            c.GHOSTTY_KITTY_IMAGE_FORMAT_RGBA => .rgba,
            c.GHOSTTY_KITTY_IMAGE_FORMAT_GRAY => .gray,
            c.GHOSTTY_KITTY_IMAGE_FORMAT_GRAY_ALPHA => .gray_alpha,
            else => error.Unsupported,
        };
    }
};

/// Owned copy of one Kitty graphics image's pixels, returned by
/// `Terminal.fetchImagePixels` / `Terminal.fetchSnapshotImagePixels`.
///
/// `pixels` is copied into memory from `gpa` before the call returns, so it
/// stays valid across later feeds, resizes, image replacements, animation
/// ticks and even after the terminal is destroyed. Free it with
/// `deinit(gpa)`; callers using an arena for `gpa` can let the arena release
/// it instead.
///
/// The layout is tightly packed row-major pixels starting at the top-left:
/// `pixels.len == expected_len == stride * height` and
/// `stride == width * format.bytesPerPixel()`. There is no row padding.
pub const ImagePixels = struct {
    /// Image width in pixels.
    width: u32 = 0,
    /// Image height in pixels.
    height: u32 = 0,
    /// Layout of `pixels`.
    format: ImageFormat = .rgba,
    /// Bytes per row in `pixels` (`width * bytesPerPixel()`).
    stride: usize = 0,
    /// Expected pixel byte length reported by the library
    /// (`stride * height`, checked against `pixels.len`).
    expected_len: usize = 0,
    /// Row-major, top-left-origin pixel bytes owned by this value.
    pixels: []u8 = &.{},
    /// Image content generation these pixels came from (matching
    /// `ImagePlacement.image_generation` at fetch time; never 0 for a stored
    /// image). Changes when the image is replaced or an animation advances.
    generation: u64 = 0,

    /// Bytes per pixel of `format`.
    pub fn bytesPerPixel(self: *const ImagePixels) u8 {
        return self.format.bytesPerPixel();
    }

    /// Free the owned pixel buffer and reset all fields. The allocator must
    /// be the one passed to `fetchImagePixels` /
    /// `fetchSnapshotImagePixels`. Safe to call on a zero/default value.
    pub fn deinit(self: *ImagePixels, gpa: Allocator) void {
        if (self.pixels.len > 0) gpa.free(self.pixels);
        self.* = .{};
    }
};

/// Layer an image is drawn in (`GhosttyImageLayer`).
pub const ImageLayer = enum(u8) {
    below_background = 0,
    below_text = 1,
    above_text = 2,

    fn fromC(v: c.GhosttyImageLayer) ImageLayer {
        return switch (v) {
            c.GHOSTTY_IMAGE_LAYER_BELOW_BACKGROUND => .below_background,
            c.GHOSTTY_IMAGE_LAYER_BELOW_TEXT => .below_text,
            c.GHOSTTY_IMAGE_LAYER_ABOVE_TEXT => .above_text,
            else => .above_text,
        };
    }
};

/// Kitty placement kind (virtual placeholder run, relative, or fixed).
pub const KittyPlacementKind = enum {
    virtual,
    relative,
    fixed,

    fn fromC(v: c.GhosttyRenderStateKittyPlacementKind) KittyPlacementKind {
        return switch (v) {
            c.GHOSTTY_RENDER_STATE_KITTY_PLACEMENT_KIND_VIRTUAL => .virtual,
            c.GHOSTTY_RENDER_STATE_KITTY_PLACEMENT_KIND_RELATIVE => .relative,
            c.GHOSTTY_RENDER_STATE_KITTY_PLACEMENT_KIND_FIXED => .fixed,
            else => .fixed,
        };
    }
};

/// One image placement to draw over/under the cell grid.
///
/// This is geometry only. Image pixels live in libghostty-vt's Kitty
/// graphics storage and are identified by `image_id` / `image_generation`;
/// fetch an owned copy with `Terminal.fetchSnapshotImagePixels(gpa, placement)`
/// (or `Terminal.fetchImagePixels(gpa, image_id, expected_generation)`). A
/// renderer caches textures keyed on `(protocol, image_id, image_generation)`
/// and re-reads pixels only when the generation changes. Positions are
/// viewport cells and may be negative for placements that start off-screen,
/// so clip when drawing. `source_*` is the sub-rectangle of the image to
/// sample; `pixel_width/height` is the size to draw it at.
pub const ImagePlacement = struct {
    protocol: ImageProtocol = .kitty,
    image_id: u32 = 0,
    image_generation: u64 = 0,
    layer: ImageLayer = .above_text,
    /// Z-order within `layer`; lower values draw first.
    z: i32 = 0,
    /// Viewport column of the top-left cell (0 = leftmost); may be negative.
    viewport_col: i32 = 0,
    /// Viewport row of the top-left cell (0 = top); may be negative.
    viewport_row: i32 = 0,
    /// Cell footprint of the placement.
    cols: u32 = 0,
    rows: u32 = 0,
    /// Pixel offset from the top-left corner of the top-left cell.
    cell_offset_x: u32 = 0,
    cell_offset_y: u32 = 0,
    /// Size to draw the image at, in pixels.
    pixel_width: u32 = 0,
    pixel_height: u32 = 0,
    /// Source rectangle within the image (image pixels) to scale to
    /// `pixel_width` x `pixel_height`.
    source_x: u32 = 0,
    source_y: u32 = 0,
    source_width: u32 = 0,
    source_height: u32 = 0,
    /// Kitty placement ID (0 if none / default virtual placement).
    placement_id: u32 = 0,
    /// Kitty placement kind; null for non-Kitty protocols.
    kitty_kind: ?KittyPlacementKind = null,
};

/// Row range of dirty rows, inclusive on both ends.
pub const RowRange = struct {
    first: u16,
    last: u16,
};

/// Owned snapshot of one rendered frame. See the file comment for lifetimes.
pub const Snapshot = struct {
    gpa: Allocator,
    /// Viewport size in cells.
    cols: u16 = 0,
    rows: u16 = 0,
    /// Dirty state of the update this snapshot was captured from.
    dirty: Dirty = .none,
    /// Rows that need redrawing (ascending, unique). Populated only when
    /// `dirty == .partial`; empty for `.full` (redraw everything) and `.none`.
    dirty_rows: std.ArrayList(u16) = .empty,
    /// Row-major `cols * rows` cell data (`cellAt(x, y)` indexes it).
    cells: std.ArrayList(Cell) = .empty,
    /// Concatenated UTF-8 grapheme bytes referenced by `Cell.grapheme_off`.
    graphemes: std.ArrayList(u8) = .empty,
    /// Image placements reported by the render state for this frame. This is
    /// *not* draw order: sort by `layer` (`.below_background`, `.below_text`,
    /// `.above_text`) and then by ascending `z` before drawing.
    images: std.ArrayList(ImagePlacement) = .empty,
    cursor: Cursor = .{},
    colors: Colors = .{},
    /// DECSCNM reverse-video mode at capture time.
    reverse_video: bool = false,

    pub fn init(gpa: Allocator) Snapshot {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Snapshot) void {
        self.dirty_rows.deinit(self.gpa);
        self.cells.deinit(self.gpa);
        self.graphemes.deinit(self.gpa);
        self.images.deinit(self.gpa);
        self.* = .{ .gpa = self.gpa };
    }

    /// Cell at viewport column `x`, row `y`. Bounds-checked in safe modes.
    pub fn cellAt(self: *const Snapshot, x: u16, y: u16) *const Cell {
        std.debug.assert(x < self.cols and y < self.rows);
        return &self.cells.items[@as(usize, y) * self.cols + x];
    }

    /// All cells of viewport row `y` (`cols` entries).
    pub fn row(self: *const Snapshot, y: u16) []const Cell {
        std.debug.assert(y < self.rows);
        const start = @as(usize, y) * self.cols;
        return self.cells.items[start .. start + self.cols];
    }

    /// UTF-8 bytes of a cell's grapheme cluster. Empty for blank/spacer cells.
    pub fn text(self: *const Snapshot, cell: *const Cell) []const u8 {
        const start: usize = cell.grapheme_off;
        const end = start + cell.grapheme_len;
        std.debug.assert(end <= self.graphemes.items.len);
        return self.graphemes.items[start..end];
    }

    /// UTF-8 text of the cell at `(x, y)`.
    pub fn cellText(self: *const Snapshot, x: u16, y: u16) []const u8 {
        return self.text(self.cellAt(x, y));
    }

    /// Min/max dirty row when `dirty == .partial` and at least one row is
    /// dirty; null otherwise.
    pub fn dirtyRange(self: *const Snapshot) ?RowRange {
        if (self.dirty != .partial or self.dirty_rows.items.len == 0) return null;
        var first: u16 = std.math.maxInt(u16);
        var last: u16 = 0;
        for (self.dirty_rows.items) |y| {
            if (y < first) first = y;
            if (y > last) last = y;
        }
        return .{ .first = first, .last = last };
    }

    /// Copy the current libghostty-vt render state into this snapshot.
    ///
    /// `src` holds the handles owned by `Terminal`. The caller must have run
    /// `ghostty_render_state_update` for the current frame. Does not clean the
    /// render state; `Terminal.captureSnapshot` does that after this returns.
    pub fn capture(self: *Snapshot, src: Source) Error!void {
        const gpa = self.gpa;
        var rows_iter = src.rows_iter;
        var cells_iter = src.cells_iter;
        var images_iter = src.images_iter;
        // If any getter or allocation fails midway, publish an empty snapshot
        // instead of leaving new dimensions with a partially-filled cell
        // array. Reusing the capacities is preserved.
        errdefer {
            self.cols = 0;
            self.rows = 0;
            self.dirty = .none;
            self.dirty_rows.clearRetainingCapacity();
            self.cells.clearRetainingCapacity();
            self.graphemes.clearRetainingCapacity();
            self.images.clearRetainingCapacity();
            self.cursor = .{};
        }
        // Keep allocations, reset contents.
        self.dirty_rows.clearRetainingCapacity();
        self.cells.clearRetainingCapacity();
        self.graphemes.clearRetainingCapacity();
        self.images.clearRetainingCapacity();
        self.dirty = .none;
        self.cursor = .{};
        self.colors = .{};

        var cols: u16 = 0;
        var rows: u16 = 0;
        try types.check(c.ghostty_render_state_get(src.state, rdata(c.GHOSTTY_RENDER_STATE_DATA_COLS), @ptrCast(&cols)));
        try types.check(c.ghostty_render_state_get(src.state, rdata(c.GHOSTTY_RENDER_STATE_DATA_ROWS), @ptrCast(&rows)));

        var dirty_c: c.GhosttyRenderStateDirty = @intCast(c.GHOSTTY_RENDER_STATE_DIRTY_FALSE);
        try types.check(c.ghostty_render_state_get(src.state, rdata(c.GHOSTTY_RENDER_STATE_DATA_DIRTY), @ptrCast(&dirty_c)));
        const dirty = types.dirtyFromC(dirty_c);

        var colors: c.GhosttyRenderStateColors = std.mem.zeroes(c.GhosttyRenderStateColors);
        colors.size = @sizeOf(c.GhosttyRenderStateColors);
        try types.check(c.ghostty_render_state_get(src.state, rdata(c.GHOSTTY_RENDER_STATE_DATA_COLORS), @ptrCast(&colors)));

        var cursor_c: c.GhosttyRenderStateCursor = std.mem.zeroes(c.GhosttyRenderStateCursor);
        cursor_c.size = @sizeOf(c.GhosttyRenderStateCursor);
        try types.check(c.ghostty_render_state_get(src.state, rdata(c.GHOSTTY_RENDER_STATE_DATA_CURSOR), @ptrCast(&cursor_c)));

        self.dirty = dirty;
        self.colors = .{
            .foreground = colors.foreground,
            .background = colors.background,
            .cursor = colors.cursor,
            .cursor_explicit = colors.cursor_has_value,
            .palette = colors.palette,
        };
        self.cursor = .{
            .in_viewport = cursor_c.viewport_has_value,
            .x = if (cursor_c.viewport_has_value) cursor_c.viewport_x else 0,
            .y = if (cursor_c.viewport_has_value) cursor_c.viewport_y else 0,
            .wide_tail = cursor_c.viewport_has_value and cursor_c.wide_tail,
            .visible = cursor_c.visible,
            .blinking = cursor_c.blinking,
            .password_input = cursor_c.password_input,
            .style = CursorStyle.fromC(cursor_c.visual_style),
        };

        // Dirty row list (partial updates only). Reset the iterator before
        // the full row walk below.
        if (dirty == .partial) {
            try types.check(c.ghostty_render_state_get(src.state, rdata(c.GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR), @ptrCast(&rows_iter)));
            var y: u16 = 0;
            while (c.ghostty_render_state_row_iterator_next_dirty(rows_iter, &y)) {
                try self.dirty_rows.append(gpa, y);
            }
        }

        // Resize the cell storage before publishing the new dimensions so a
        // failed allocation never leaves cols/rows inconsistent with cells.
        const total = @as(usize, cols) * @as(usize, rows);
        try self.cells.resize(gpa, total);
        self.cols = cols;
        self.rows = rows;

        try types.check(c.ghostty_render_state_get(src.state, rdata(c.GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR), @ptrCast(&rows_iter)));

        const palette = &self.colors.palette;
        var y: usize = 0;
        while (c.ghostty_render_state_row_iterator_next(rows_iter)) : (y += 1) {
            if (y >= rows) return error.Unexpected;
            try types.check(c.ghostty_render_state_row_get(rows_iter, rowData(c.GHOSTTY_RENDER_STATE_ROW_DATA_CELLS), @ptrCast(&cells_iter)));

            var x: usize = 0;
            while (c.ghostty_render_state_row_cells_next(cells_iter)) : (x += 1) {
                if (x >= cols) return error.Unexpected;
                self.cells.items[y * cols + x] = try captureCell(self, cells_iter, palette);
            }
            if (x != cols) return error.Unexpected;
        }
        if (y != rows) return error.Unexpected;

        // Image placements.
        try types.check(c.ghostty_render_state_get(src.state, rdata(c.GHOSTTY_RENDER_STATE_DATA_IMAGE_ITERATOR), @ptrCast(&images_iter)));
        while (c.ghostty_render_state_image_iterator_next(images_iter)) {
            try self.images.append(gpa, try captureImage(images_iter));
        }
    }

    fn captureCell(self: *Snapshot, it: c.GhosttyRenderStateRowCells, palette: *const [256]Rgb) Error!Cell {
        var cell: Cell = .{};

        var raw: c.GhosttyCell = 0;
        try types.check(c.ghostty_render_state_row_cells_get(it, cellData(c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW), @ptrCast(&raw)));

        var wide: c.GhosttyCellWide = @intCast(c.GHOSTTY_CELL_WIDE_NARROW);
        try types.check(c.ghostty_cell_get(raw, rawCellData(c.GHOSTTY_CELL_DATA_WIDE), @ptrCast(&wide)));
        cell.wide = Wide.fromC(wide);

        var linked: bool = false;
        if (c.ghostty_cell_get(raw, rawCellData(c.GHOSTTY_CELL_DATA_HAS_HYPERLINK), @ptrCast(&linked)) == c.GHOSTTY_SUCCESS) {
            cell.hyperlink = linked;
        }

        // Grapheme cluster as UTF-8. Usually fits in the stack buffer; longer
        // clusters are fetched straight into the snapshot's grapheme buffer.
        var stack_buf: [64]u8 = undefined;
        var gb: c.GhosttyBuffer = .{ .ptr = &stack_buf, .cap = stack_buf.len, .len = 0 };
        const gres = c.ghostty_render_state_row_cells_get(it, cellData(c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8), @ptrCast(&gb));
        switch (gres) {
            c.GHOSTTY_SUCCESS => {
                if (gb.len > 0) {
                    const off = try self.appendGrapheme(stack_buf[0..gb.len]);
                    cell.grapheme_off = off;
                    cell.grapheme_len = @intCast(gb.len);
                }
            },
            c.GHOSTTY_OUT_OF_SPACE => {
                // gb.len is the required byte count.
                const off = self.graphemes.items.len;
                if (off > std.math.maxInt(u32) or gb.len > std.math.maxInt(u32)) return error.OutOfSpace;
                try self.graphemes.resize(self.gpa, off + gb.len);
                var gb2: c.GhosttyBuffer = .{ .ptr = self.graphemes.items.ptr + off, .cap = gb.len, .len = 0 };
                try types.check(c.ghostty_render_state_row_cells_get(it, cellData(c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8), @ptrCast(&gb2)));
                if (gb2.len != gb.len) return error.Unexpected;
                cell.grapheme_off = @intCast(off);
                cell.grapheme_len = @intCast(gb2.len);
            },
            else => try types.check(gres),
        }

        // Resolved foreground/background; NO_VALUE means "use the default".
        var fg: Rgb = undefined;
        const fg_res = c.ghostty_render_state_row_cells_get(it, cellData(c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR), @ptrCast(&fg));
        if (fg_res == c.GHOSTTY_SUCCESS) {
            cell.fg = fg;
            cell.fg_is_default = false;
        } else {
            if (fg_res != c.GHOSTTY_NO_VALUE) try types.check(fg_res);
            cell.fg = self.colors.foreground;
        }

        var bg: Rgb = undefined;
        const bg_res = c.ghostty_render_state_row_cells_get(it, cellData(c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR), @ptrCast(&bg));
        if (bg_res == c.GHOSTTY_SUCCESS) {
            cell.bg = bg;
            cell.bg_is_default = false;
        } else {
            if (bg_res != c.GHOSTTY_NO_VALUE) try types.check(bg_res);
            cell.bg = self.colors.background;
        }

        var style: c.GhosttyStyle = std.mem.zeroes(c.GhosttyStyle);
        try types.check(c.ghostty_render_state_row_cells_get(it, cellData(c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE), @ptrCast(&style)));
        cell.flags = StyleFlags.fromC(style.flags);
        cell.underline = types.underlineFromFlags(style.flags);

        // Underline colour: explicit RGB/palette value if set, otherwise the
        // resolved foreground colour.
        cell.underline_color = cell.fg;
        cell.underline_color_explicit = false;
        switch (style.underline_color.tag) {
            c.GHOSTTY_STYLE_COLOR_RGB => {
                cell.underline_color = style.underline_color.value.rgb;
                cell.underline_color_explicit = true;
            },
            c.GHOSTTY_STYLE_COLOR_PALETTE => {
                const idx: usize = style.underline_color.value.palette;
                if (idx < palette.len) {
                    cell.underline_color = palette[idx];
                    cell.underline_color_explicit = true;
                }
            },
            else => {},
        }

        var selected: bool = false;
        const sel_res = c.ghostty_render_state_row_cells_get(it, cellData(c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_SELECTED), @ptrCast(&selected));
        if (sel_res == c.GHOSTTY_SUCCESS) {
            cell.selected = selected;
        } else if (sel_res != c.GHOSTTY_NO_VALUE) {
            try types.check(sel_res);
        }

        return cell;
    }

    fn appendGrapheme(self: *Snapshot, bytes: []const u8) Error!u32 {
        const off = self.graphemes.items.len;
        if (off > std.math.maxInt(u32) or bytes.len > std.math.maxInt(u32)) return error.OutOfSpace;
        try self.graphemes.appendSlice(self.gpa, bytes);
        return @intCast(off);
    }

    fn captureImage(it: c.GhosttyRenderStateImageIterator) Error!ImagePlacement {
        var img: ImagePlacement = .{};

        var protocol: c.GhosttyImageProtocol = @intCast(c.GHOSTTY_IMAGE_PROTOCOL_KITTY);
        try types.check(c.ghostty_render_state_image_get(it, imgData(c.GHOSTTY_RENDER_STATE_IMAGE_DATA_PROTOCOL), @ptrCast(&protocol)));
        img.protocol = ImageProtocol.fromC(protocol);
        try types.check(c.ghostty_render_state_image_get(it, imgData(c.GHOSTTY_RENDER_STATE_IMAGE_DATA_IMAGE_ID), @ptrCast(&img.image_id)));
        try types.check(c.ghostty_render_state_image_get(it, imgData(c.GHOSTTY_RENDER_STATE_IMAGE_DATA_IMAGE_GENERATION), @ptrCast(&img.image_generation)));

        var layer: c.GhosttyImageLayer = @intCast(c.GHOSTTY_IMAGE_LAYER_ABOVE_TEXT);
        try types.check(c.ghostty_render_state_image_get(it, imgData(c.GHOSTTY_RENDER_STATE_IMAGE_DATA_LAYER), @ptrCast(&layer)));
        img.layer = ImageLayer.fromC(layer);

        try types.check(c.ghostty_render_state_image_get(it, imgData(c.GHOSTTY_RENDER_STATE_IMAGE_DATA_Z), @ptrCast(&img.z)));
        try types.check(c.ghostty_render_state_image_get(it, imgData(c.GHOSTTY_RENDER_STATE_IMAGE_DATA_VIEWPORT_COL), @ptrCast(&img.viewport_col)));
        try types.check(c.ghostty_render_state_image_get(it, imgData(c.GHOSTTY_RENDER_STATE_IMAGE_DATA_VIEWPORT_ROW), @ptrCast(&img.viewport_row)));
        try types.check(c.ghostty_render_state_image_get(it, imgData(c.GHOSTTY_RENDER_STATE_IMAGE_DATA_GRID_COLS), @ptrCast(&img.cols)));
        try types.check(c.ghostty_render_state_image_get(it, imgData(c.GHOSTTY_RENDER_STATE_IMAGE_DATA_GRID_ROWS), @ptrCast(&img.rows)));
        try types.check(c.ghostty_render_state_image_get(it, imgData(c.GHOSTTY_RENDER_STATE_IMAGE_DATA_CELL_OFFSET_X), @ptrCast(&img.cell_offset_x)));
        try types.check(c.ghostty_render_state_image_get(it, imgData(c.GHOSTTY_RENDER_STATE_IMAGE_DATA_CELL_OFFSET_Y), @ptrCast(&img.cell_offset_y)));
        try types.check(c.ghostty_render_state_image_get(it, imgData(c.GHOSTTY_RENDER_STATE_IMAGE_DATA_PIXEL_WIDTH), @ptrCast(&img.pixel_width)));
        try types.check(c.ghostty_render_state_image_get(it, imgData(c.GHOSTTY_RENDER_STATE_IMAGE_DATA_PIXEL_HEIGHT), @ptrCast(&img.pixel_height)));
        try types.check(c.ghostty_render_state_image_get(it, imgData(c.GHOSTTY_RENDER_STATE_IMAGE_DATA_SOURCE_X), @ptrCast(&img.source_x)));
        try types.check(c.ghostty_render_state_image_get(it, imgData(c.GHOSTTY_RENDER_STATE_IMAGE_DATA_SOURCE_Y), @ptrCast(&img.source_y)));
        try types.check(c.ghostty_render_state_image_get(it, imgData(c.GHOSTTY_RENDER_STATE_IMAGE_DATA_SOURCE_WIDTH), @ptrCast(&img.source_width)));
        try types.check(c.ghostty_render_state_image_get(it, imgData(c.GHOSTTY_RENDER_STATE_IMAGE_DATA_SOURCE_HEIGHT), @ptrCast(&img.source_height)));

        var placement_id: u32 = 0;
        const pid_res = c.ghostty_render_state_image_get(it, imgData(c.GHOSTTY_RENDER_STATE_IMAGE_DATA_KITTY_PLACEMENT_ID), @ptrCast(&placement_id));
        if (pid_res == c.GHOSTTY_SUCCESS) img.placement_id = placement_id else if (pid_res != c.GHOSTTY_NO_VALUE) try types.check(pid_res);

        var kind: c.GhosttyRenderStateKittyPlacementKind = @intCast(c.GHOSTTY_RENDER_STATE_KITTY_PLACEMENT_KIND_FIXED);
        const kind_res = c.ghostty_render_state_image_get(it, imgData(c.GHOSTTY_RENDER_STATE_IMAGE_DATA_KITTY_KIND), @ptrCast(&kind));
        if (kind_res == c.GHOSTTY_SUCCESS) img.kitty_kind = KittyPlacementKind.fromC(kind) else if (kind_res != c.GHOSTTY_NO_VALUE) try types.check(kind_res);

        return img;
    }
};

/// Handles borrowed from the terminal for one capture pass.
pub const Source = struct {
    state: c.GhosttyRenderState,
    rows_iter: c.GhosttyRenderStateRowIterator,
    cells_iter: c.GhosttyRenderStateRowCells,
    images_iter: c.GhosttyRenderStateImageIterator,
};
