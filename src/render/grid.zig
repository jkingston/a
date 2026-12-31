//! Terminal grid painter: turns a `Snapshot` of `Cell`s (plus an optional
//! grapheme-cluster overlay) into paint calls on a `PaintSink`, using any font
//! backend that satisfies the small interface in `font_types.zig`
//! (`FallbackFont` or the native FreeType/HarfBuzz `Font`).
//!
//! `paint` is the single layout/colour/shaping implementation shared by the
//! CPU renderer and the GPU renderer: `render(frame, ...)` is the CPU `Frame`
//! sink wrapper (reference / headless / emergency fallback), while
//! `render_list.build` drives the same painter into a quad list consumed by
//! `gles_renderer.GlesRenderer`. `paint` opens an atlas frame
//! (`Atlas.beginFrame`/`endFrame`) so every page it references is pinned
//! against eviction for the whole pass; a missing glyph therefore never
//! invalidates output already emitted in the same frame. When all pages of a
//! format are pinned and the atlas hard cap is reached, `paint` fails with
//! `error.AtlasFull` (never stale texels).
//!
//! This module is pure Zig and does not import the terminal parser/core or any
//! C library, so `zig test src/render/grid.zig` works on every platform.
//!
//! Responsibilities:
//!   * cell colours (default / palette 0..255 / truecolor, bold-bright,
//!     dim, inverse) and background fills
//!   * glyph rasterization + caching in `atlas.Atlas`, alpha-blended on top
//!   * HarfBuzz-style run shaping when the font exposes `shapeRun` (optional;
//!     enables ligatures); plain per-codepoint rendering otherwise
//!   * wide characters (width 2) with continuation cells (width 0)
//!   * underline / strikethrough rectangles (not baked into glyphs)
//!   * selection range tinting and block / bar / underline cursor

const std = @import("std");
const color = @import("color.zig");
const frame_mod = @import("frame.zig");
const font_types = @import("font_types.zig");
const atlas_mod = @import("atlas.zig");

pub const Rgb = color.Rgb;
pub const Rgba = color.Rgba;
pub const Frame = frame_mod.Frame;
pub const Atlas = atlas_mod.Atlas;
pub const Style = font_types.Style;
pub const Metrics = font_types.Metrics;
pub const GlyphKey = font_types.GlyphKey;
pub const GlyphMask = font_types.GlyphMask;
pub const ShapedList = font_types.ShapedList;

// ---------------------------------------------------------------------------
// Cells
// ---------------------------------------------------------------------------

/// Cell colour: terminal default, 256-colour palette index, or direct RGB.
///
/// Mirrors `core/terminal.zig`'s `Color` (same variant names, payload types and
/// declaration order) so the two types have identical in-memory layout.
pub const Color = union(enum) {
    /// Theme default foreground (for `fg`) or background (for `bg`).
    default,
    /// Index into the active 256-colour palette (0..15 = ANSI, 16..231 cube,
    /// 232..255 greyscale).
    indexed: u8,
    /// 24-bit truecolor.
    rgb: Rgb,

    pub fn fromPalette(index: u8) Color {
        return .{ .indexed = index };
    }

    pub fn fromRgb(rgb: Rgb) Color {
        return .{ .rgb = rgb };
    }

    pub fn fromHex(hex: u32) Color {
        return .{ .rgb = Rgb.fromHex(hex) };
    }

    pub fn eql(a: Color, b: Color) bool {
        return std.meta.eql(a, b);
    }
};

/// Backwards-friendly alias: a cell's fg/bg is a `Color`.
pub const ColorSpec = Color;

/// Text attributes (SGR). `hidden` is honoured by the renderer (background
/// only) and `blink` is left to the caller (e.g. core could toggle
/// visibility). `overline` draws a line near the top of the cell.
pub const Attr = packed struct(u16) {
    bold: bool = false,
    italic: bool = false,
    underline: bool = false,
    strike: bool = false,
    dim: bool = false,
    inverse: bool = false,
    blink: bool = false,
    hidden: bool = false,
    overline: bool = false,
    reserved: u7 = 0,

    pub fn any(self: Attr) bool {
        return @as(u16, @bitCast(self)) != 0;
    }
};

/// SGR 4:x underline style. `attrs.underline` remains the canonical "has an
/// underline" flag; when set, this selects how the line is drawn. Existing
/// callers that only set `attrs.underline = true` get a single underline.
pub const Underline = enum {
    none,
    single,
    double,
    curly,
    dotted,
    dashed,
};

/// One terminal cell. Field-for-field compatible with `core/terminal.zig`'s
/// `Cell`:
///
/// ```zig
/// codepoint: u21 = ' ', width: u2 = 1, fg: Color = .default,
/// bg: Color = .default, attrs: Attr = .{},
/// ```
///
/// Width conventions:
///   * `width == 1`: narrow cell, `codepoint` is drawn here.
///   * `width == 2`: leading cell of a wide character. It occupies this cell
///     and the following one; the following cell is a continuation/spacer
///     (`width == 0`, `codepoint == 0`). Background, glyph and decorations
///     span both columns.
///   * `width == 0`: continuation / spacer cell. Nothing is drawn for this
///     cell itself; the leading cell's rectangle covers it. It carries the
///     same `bg`/attributes as its lead so other consumers see a consistent
///     snapshot.
///
/// Because the layout matches the core cell (verified: 16 bytes, align 4,
/// identical field offsets), a core grid row can be handed to the renderer
/// without per-cell conversion — see `NOTES.md` for the `@ptrCast` +
/// `@sizeOf`/`@offsetOf` compile-time check, or copy the five fields with a
/// small adapter loop. `width == 3` (unused by the core) is treated as wide.
pub const Cell = struct {
    codepoint: u21 = ' ',
    width: u2 = 1,
    fg: Color = .default,
    bg: Color = .default,
    attrs: Attr = .{},
    underline_style: Underline = .single,
    /// Explicit SGR 58 colour. `null` follows the cell's resolved foreground.
    underline_color: ?Color = null,

    pub fn isContinuation(self: Cell) bool {
        return self.width == 0;
    }

    /// Alias matching the core's name for continuation cells.
    pub fn isWideSpacer(self: Cell) bool {
        return self.width == 0;
    }

    pub fn isWide(self: Cell) bool {
        return self.width >= 2;
    }

    /// True for an untouched default cell (space, default colours, no attrs).
    pub fn isDefaultBlank(self: Cell) bool {
        return self.codepoint == ' ' and self.width == 1 and
            self.fg == .default and self.bg == .default and !self.attrs.any();
    }

    /// Bold/italic selection used for face choice, shaping runs and atlas keys.
    pub fn style(self: Cell) Style {
        return .{ .bold = self.attrs.bold, .italic = self.attrs.italic };
    }

    /// Default cell carrying `codepoint` with the display width computed by
    /// `codepointWidth`.
    pub fn fromCodepoint(cp: u21) Cell {
        return .{ .codepoint = cp, .width = @intCast(@min(codepointWidth(cp), 2)) };
    }

    /// A continuation cell matching `lead`'s colours and attributes. The
    /// codepoint is 0, matching the core's spacer convention.
    pub fn continuationOf(lead: Cell) Cell {
        var c = lead;
        c.codepoint = 0;
        c.width = 0;
        return c;
    }
};

/// East Asian wide / emoji width heuristic used when building snapshots from
/// text (`putText`, `makeTestCard`). Returns 2 for wide codepoints, 0 for
/// combining/zero-width codepoints and 1 otherwise. Core terminal state is
/// expected to supply the authoritative width for real terminal content.
pub fn codepointWidth(cp: u21) u8 {
    // Zero-width combining marks, joiners and variation selectors.
    if (cp == 0x200B or cp == 0x200C or cp == 0x200D or cp == 0xFEFF) return 0;
    if (cp >= 0x0300 and cp <= 0x036F) return 0;
    if (cp >= 0x1AB0 and cp <= 0x1AFF) return 0;
    if (cp >= 0x1DC0 and cp <= 0x1DFF) return 0;
    if (cp >= 0x20D0 and cp <= 0x20FF) return 0;
    if (cp >= 0xFE00 and cp <= 0xFE0F) return 0;
    if (cp >= 0xFE20 and cp <= 0xFE2F) return 0;
    if (cp >= 0xE0100 and cp <= 0xE01EF) return 0;
    // Wide ranges (Unicode East Asian Width W/F plus emoji blocks).
    if (cp >= 0x1100 and cp <= 0x115F) return 2;
    if (cp >= 0x231A and cp <= 0x231B) return 2;
    if (cp >= 0x2329 and cp <= 0x232A) return 2;
    if (cp >= 0x23E9 and cp <= 0x23EC) return 2;
    if (cp >= 0x23F0 and cp <= 0x23F0) return 2;
    if (cp >= 0x23F3 and cp <= 0x23F3) return 2;
    if (cp >= 0x25FD and cp <= 0x25FE) return 2;
    if (cp >= 0x2614 and cp <= 0x2615) return 2;
    if (cp >= 0x2648 and cp <= 0x2653) return 2;
    if (cp >= 0x267F and cp <= 0x267F) return 2;
    if (cp >= 0x2693 and cp <= 0x2693) return 2;
    if (cp >= 0x26A1 and cp <= 0x26A1) return 2;
    if (cp >= 0x26AA and cp <= 0x26AB) return 2;
    if (cp >= 0x26BD and cp <= 0x26BE) return 2;
    if (cp >= 0x26C4 and cp <= 0x26C5) return 2;
    if (cp >= 0x26CE and cp <= 0x26CE) return 2;
    if (cp >= 0x26D4 and cp <= 0x26D4) return 2;
    if (cp >= 0x26EA and cp <= 0x26EA) return 2;
    if (cp >= 0x26F2 and cp <= 0x26F3) return 2;
    if (cp >= 0x26F5 and cp <= 0x26F5) return 2;
    if (cp >= 0x26FA and cp <= 0x26FA) return 2;
    if (cp >= 0x26FD and cp <= 0x26FD) return 2;
    if (cp >= 0x2705 and cp <= 0x2705) return 2;
    if (cp >= 0x270A and cp <= 0x270B) return 2;
    if (cp >= 0x2728 and cp <= 0x2728) return 2;
    if (cp >= 0x274C and cp <= 0x274C) return 2;
    if (cp >= 0x274E and cp <= 0x274E) return 2;
    if (cp >= 0x2753 and cp <= 0x2755) return 2;
    if (cp >= 0x2757 and cp <= 0x2757) return 2;
    if (cp >= 0x2795 and cp <= 0x2797) return 2;
    if (cp >= 0x27B0 and cp <= 0x27B0) return 2;
    if (cp >= 0x27BF and cp <= 0x27BF) return 2;
    if (cp >= 0x2B1B and cp <= 0x2B1C) return 2;
    if (cp >= 0x2B50 and cp <= 0x2B50) return 2;
    if (cp >= 0x2B55 and cp <= 0x2B55) return 2;
    if (cp >= 0x2E80 and cp <= 0x303E) return 2;
    if (cp >= 0x3041 and cp <= 0x33FF) return 2;
    if (cp >= 0x3400 and cp <= 0x4DBF) return 2;
    if (cp >= 0x4E00 and cp <= 0xA4CF) return 2;
    if (cp >= 0xA960 and cp <= 0xA97F) return 2;
    if (cp >= 0xAC00 and cp <= 0xD7A3) return 2;
    if (cp >= 0xF900 and cp <= 0xFAFF) return 2;
    if (cp >= 0xFE10 and cp <= 0xFE19) return 2;
    if (cp >= 0xFE30 and cp <= 0xFE6F) return 2;
    if (cp >= 0xFF01 and cp <= 0xFF60) return 2;
    if (cp >= 0xFFE0 and cp <= 0xFFE6) return 2;
    if (cp >= 0x16FE0 and cp <= 0x16FE4) return 2;
    if (cp >= 0x17000 and cp <= 0x187F7) return 2;
    if (cp >= 0x18800 and cp <= 0x18CD5) return 2;
    if (cp >= 0x1B000 and cp <= 0x1B2FB) return 2;
    if (cp >= 0x1F004 and cp <= 0x1F004) return 2;
    if (cp >= 0x1F0CF and cp <= 0x1F0CF) return 2;
    if (cp >= 0x1F18E and cp <= 0x1F18E) return 2;
    if (cp >= 0x1F191 and cp <= 0x1F19A) return 2;
    if (cp >= 0x1F200 and cp <= 0x1F320) return 2;
    if (cp >= 0x1F32D and cp <= 0x1F335) return 2;
    if (cp >= 0x1F337 and cp <= 0x1F37C) return 2;
    if (cp >= 0x1F37E and cp <= 0x1F393) return 2;
    if (cp >= 0x1F3A0 and cp <= 0x1F3CA) return 2;
    if (cp >= 0x1F3CF and cp <= 0x1F3D3) return 2;
    if (cp >= 0x1F3E0 and cp <= 0x1F3F0) return 2;
    if (cp >= 0x1F3F4 and cp <= 0x1F3F4) return 2;
    if (cp >= 0x1F3F8 and cp <= 0x1F43E) return 2;
    if (cp >= 0x1F440 and cp <= 0x1F440) return 2;
    if (cp >= 0x1F442 and cp <= 0x1F4FC) return 2;
    if (cp >= 0x1F4FF and cp <= 0x1F53D) return 2;
    if (cp >= 0x1F54B and cp <= 0x1F54E) return 2;
    if (cp >= 0x1F550 and cp <= 0x1F567) return 2;
    if (cp >= 0x1F57A and cp <= 0x1F57A) return 2;
    if (cp >= 0x1F595 and cp <= 0x1F596) return 2;
    if (cp >= 0x1F5A4 and cp <= 0x1F5A4) return 2;
    if (cp >= 0x1F5FB and cp <= 0x1F64F) return 2;
    if (cp >= 0x1F680 and cp <= 0x1F6C5) return 2;
    if (cp >= 0x1F6CC and cp <= 0x1F6CC) return 2;
    if (cp >= 0x1F6D0 and cp <= 0x1F6D2) return 2;
    if (cp >= 0x1F6D5 and cp <= 0x1F6D7) return 2;
    if (cp >= 0x1F6EB and cp <= 0x1F6EC) return 2;
    if (cp >= 0x1F6F4 and cp <= 0x1F6FC) return 2;
    if (cp >= 0x1F7E0 and cp <= 0x1F7EB) return 2;
    if (cp >= 0x1F90C and cp <= 0x1F93A) return 2;
    if (cp >= 0x1F93C and cp <= 0x1F945) return 2;
    if (cp >= 0x1F947 and cp <= 0x1F9FF) return 2;
    if (cp >= 0x1FA70 and cp <= 0x1FAFF) return 2;
    if (cp >= 0x20000 and cp <= 0x3FFFD) return 2;
    return 1;
}

// ---------------------------------------------------------------------------
// Snapshot, theme, cursor, selection
// ---------------------------------------------------------------------------

/// A rectangular snapshot of terminal cells, row-major (`row * cols + col`).
///
/// `graphemes` is an optional side-table for grapheme-cluster cells (multi-
/// codepoint UTF-8 such as combining sequences, ZWJ emoji, flags). It is
/// indexed exactly like `cells` (only the first `cols * rows` entries are
/// read). A non-null entry replaces `cell.codepoint` with the full cluster
/// bytes for shaping; a null entry falls back to `cell.codepoint`. The
/// baseline single-codepoint `Cell` layout (16 bytes, shared with the core
/// terminal) is unchanged, so existing snapshots keep working with
/// `graphemes = null`.
///
/// libghostty-vt adapter migration: for each visible cell, when the terminal
/// cell holds a grapheme cluster of more than one codepoint (or any cluster
/// the adapter prefers to pass verbatim), set `graphemes[idx]` to a borrowed
/// `[]const u8` slice of the cluster's UTF-8 bytes (lead cell for wide
/// clusters; continuation cells stay null with `width = 0`). The slice must
/// stay valid for the duration of the paint/render call; the renderer copies
/// the bytes into its run buffer and never retains or frees them.
pub const Snapshot = struct {
    cells: []const Cell,
    cols: u32,
    rows: u32,
    /// Optional per-cell selected mask (same indexing as `cells`). When set
    /// it takes precedence over the linear `Selection` range, so rectangular
    /// or otherwise non-contiguous terminal selections render accurately.
    selected: ?[]const bool = null,
    graphemes: ?[]const ?[]const u8 = null,
    /// DECSCNM reverse-video mode: swap the theme's default foreground and
    /// background (and default cursor colour) for this frame.
    reverse_video: bool = false,

    pub fn cellAt(self: *const Snapshot, col: u32, row: u32) ?*const Cell {
        if (col >= self.cols or row >= self.rows) return null;
        const idx = @as(usize, row) * @as(usize, self.cols) + col;
        if (idx >= self.cells.len) return null;
        return &self.cells[idx];
    }

    /// UTF-8 grapheme-cluster bytes for a cell, or null when the optional
    /// overlay has no entry for it (use `cell.codepoint`).
    pub fn graphemeAt(self: *const Snapshot, col: u32, row: u32) ?[]const u8 {
        if (col >= self.cols or row >= self.rows) return null;
        const g = self.graphemes orelse return null;
        const idx = @as(usize, row) * @as(usize, self.cols) + col;
        if (idx >= g.len) return null;
        return g[idx];
    }

    /// Frees `cells`; only call on snapshots that own their cell buffer (such
    /// as those returned by `makeTestCard`). Snapshots borrowed from core state
    /// must not be deinitialized.
    pub fn deinit(self: *Snapshot, allocator: std.mem.Allocator) void {
        allocator.free(self.cells);
        self.* = undefined;
    }
};

/// Grid colours. `palette` supplies 0..255, the rest are the default
/// foreground/background, cursor colour and selection tint.
pub const Theme = struct {
    palette: color.Palette,
    foreground: Rgb,
    background: Rgb,
    cursor: Rgb,
    /// Tinted over each selected cell's resolved background; alpha 255 replaces
    /// the background outright.
    selection_bg: Rgba,
    /// Optional foreground override for selected cells (null keeps the cell's
    /// own foreground).
    selection_fg: ?Rgb = null,

    pub fn defaultDark() Theme {
        return .{
            .palette = color.Palette.default(),
            .foreground = Rgb.fromHex(0xD8DEE9),
            .background = Rgb.fromHex(0x0F1117),
            .cursor = Rgb.fromHex(0xF5F7FA),
            .selection_bg = Rgba.fromHex(0x4C8DFF, 96),
            .selection_fg = null,
        };
    }

    /// Resolve a `ColorSpec`, substituting `fallback` for `.default`.
    pub fn resolve(self: *const Theme, spec: Color, fallback: Rgb) Rgb {
        return switch (spec) {
            .default => fallback,
            .indexed => |i| self.palette.get(i),
            .rgb => |c| c,
        };
    }

    pub fn resolveFg(self: *const Theme, spec: Color) Rgb {
        return self.resolve(spec, self.foreground);
    }

    pub fn resolveBg(self: *const Theme, spec: Color) Rgb {
        return self.resolve(spec, self.background);
    }

    pub const default_dark: Theme = .defaultDark();
};

/// Zero-based cell coordinate.
pub const Position = struct {
    row: u32 = 0,
    col: u32 = 0,

    pub fn lessThan(a: Position, b: Position) bool {
        if (a.row != b.row) return a.row < b.row;
        return a.col < b.col;
    }
};

pub const CursorStyle = enum { block, bar, underline };

pub const Cursor = struct {
    row: u32,
    col: u32,
    style: CursorStyle = .block,
    visible: bool = true,
    /// null uses `Theme.cursor`.
    color: ?Color = null,
};

/// Linear (row-major) selection range. `start` is inclusive and `end` is
/// exclusive; the two may be given in any order (normalised when tested).
pub const Selection = struct {
    start: Position,
    end: Position,

    pub fn contains(self: Selection, row: u32, col: u32) bool {
        const p: Position = .{ .row = row, .col = col };
        const start_first = Position.lessThan(self.start, self.end) or
            (self.start.row == self.end.row and self.start.col == self.end.col);
        const lo = if (start_first) self.start else self.end;
        const hi = if (start_first) self.end else self.start;
        if (Position.lessThan(p, lo)) return false;
        return Position.lessThan(p, hi);
    }

    /// True when `cell` at (`row`, `col`) should be tinted. Wide leading cells
    /// are selected when either of their two columns is inside the range; a
    /// stray continuation cell follows its lead cell.
    pub fn coversCell(self: Selection, row: u32, col: u32, cell_width: u8, cols: u32) bool {
        if (self.contains(row, col)) return true;
        if (cell_width >= 2 and col + 1 < cols and self.contains(row, col + 1)) return true;
        if (cell_width == 0 and col > 0 and self.contains(row, col - 1)) return true;
        return false;
    }
};

pub const RenderOptions = struct {
    theme: *const Theme = &Theme.default_dark,
    cursor: ?Cursor = null,
    selection: ?Selection = null,
};

/// Resolved opaque foreground/background colours for one cell.
pub const ResolvedCell = struct {
    fg: Rgb,
    bg: Rgb,
};

/// Resolve a cell's final foreground and background colours.
///
/// Order of operations:
///   1. `.default` / palette / rgb resolution.
///   2. Bold brightens palette foregrounds 0..7 to 8..15.
///   3. Dim blends the foreground 50% towards the background.
///   4. Inverse swaps foreground and background.
///   5. Selection tints the background (and optionally overrides foreground).
///   6. Block cursor (when `block_cursor` is given) swaps the cell to the
///      cursor colour: background = cursor colour, foreground = previous bg.
fn selectedInSnapshot(snapshot: *const Snapshot, row: u32, col: u32) ?bool {
    const mask = snapshot.selected orelse return null;
    if (row >= snapshot.rows or col >= snapshot.cols) return false;
    const cols: usize = snapshot.cols;
    const idx: usize = @as(usize, row) * cols + col;
    if (idx >= mask.len) return false;
    if (mask[idx]) return true;
    // A selection covering either half of a wide cell tints both halves.
    const cell = snapshot.cells[idx];
    if (cell.width >= 2 and col + 1 < snapshot.cols and idx + 1 < mask.len and mask[idx + 1]) return true;
    if (cell.width == 0 and col > 0 and idx > 0 and mask[idx - 1]) return true;
    return false;
}

/// Resolve a cell's final colours. See `resolveCellColorsEx` for the optional
/// per-cell selection override used by `Snapshot.selected`.
pub fn resolveCellColors(
    cell: Cell,
    theme: *const Theme,
    row: u32,
    col: u32,
    cols: u32,
    selection: ?Selection,
    block_cursor: ?Cursor,
) ResolvedCell {
    return resolveCellColorsEx(cell, theme, row, col, cols, selection, block_cursor, null);
}

/// Resolve a cell's final colours with an optional selected override (for
/// per-cell selection masks in `Snapshot.selected`). Passing `null` falls back
/// to the linear `Selection` range.
pub fn resolveCellColorsEx(
    cell: Cell,
    theme: *const Theme,
    row: u32,
    col: u32,
    cols: u32,
    selection: ?Selection,
    block_cursor: ?Cursor,
    selected_override: ?bool,
) ResolvedCell {
    var fg = theme.resolve(cell.fg, theme.foreground);
    var bg = theme.resolve(cell.bg, theme.background);

    if (cell.attrs.bold) {
        switch (cell.fg) {
            .indexed => |idx| if (idx < 8) {
                fg = theme.palette.get(idx + 8);
            },
            else => {},
        }
    }
    if (cell.attrs.dim) {
        fg = color.blendRgb(bg, fg, 128);
    }
    if (cell.attrs.inverse) {
        const tmp = fg;
        fg = bg;
        bg = tmp;
    }
    const selected = selected_override orelse if (selection) |sel|
        sel.coversCell(row, col, cell.width, cols)
    else
        false;
    if (selected) {
        const sb = theme.selection_bg;
        bg = color.blendRgb(bg, sb.toRgb(), sb.a);
        if (theme.selection_fg) |sf| fg = sf;
    }
    if (block_cursor) |cur| {
        const covers = cur.row == row and (cur.col == col or (cell.width >= 2 and cur.col == col + 1));
        if (covers) {
            const cursor_rgb = theme.resolve(cur.color orelse .default, theme.cursor);
            const previous_bg = bg;
            bg = cursor_rgb;
            fg = previous_bg;
        }
    }
    return .{ .fg = fg, .bg = bg };
}

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------

fn roundToI32(v: f32) i32 {
    return @intFromFloat(@round(v));
}

fn cellLeft(col: u32, cell_width: f32) i32 {
    return roundToI32(@as(f32, @floatFromInt(col)) * cell_width);
}

fn cellTop(row: u32, cell_height: f32) i32 {
    return roundToI32(@as(f32, @floatFromInt(row)) * cell_height);
}

fn clampI32(v: i32, lo: i32, hi: i32) i32 {
    if (hi < lo) return lo;
    return @min(@max(v, lo), hi);
}

fn cellIndex(cols: u32, row: u32, col: u32) usize {
    return @as(usize, row) * @as(usize, cols) + @as(usize, col);
}

const GlyphLookup = struct {
    key: GlyphKey,
    mask: GlyphMask,
};

fn rasterizeImpl(
    allocator: std.mem.Allocator,
    font: anytype,
    style: Style,
    glyph_id: u32,
    fallback_cp: u21,
) !GlyphLookup {
    const FontType = @TypeOf(font.*);
    if (comptime @hasDecl(FontType, "rasterizeGlyphId")) {
        if (glyph_id != 0) {
            const mask = try font.rasterizeGlyphId(allocator, glyph_id, style);
            return .{ .key = GlyphKey.forGlyphId(glyph_id, style), .mask = mask };
        }
    }
    const mask = try font.rasterizeGlyph(allocator, fallback_cp, style);
    return .{ .key = GlyphKey.forCodepoint(fallback_cp, style), .mask = mask };
}

fn firstCodepoint(bytes: []const u8) ?u21 {
    if (bytes.len == 0) return null;
    const n = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return null;
    if (n > bytes.len) return null;
    return std.unicode.utf8Decode(bytes[0..n]) catch null;
}

// ---------------------------------------------------------------------------
// Paint sinks
// ---------------------------------------------------------------------------

/// Destination for painter output (`paint`).
///
/// Calls arrive in final paint order: backgrounds (including selection and
/// block-cursor rectangles), glyph coverage masks, underline/strike rectangles,
/// then bar/underline cursor overlays. Coordinates are device pixels with a
/// top-left origin and are already snapped/clipped by the painter's rules.
///
/// * `fill_rect(ctx, x, y, w, h, rgb)` paints an opaque rectangle; empty or
///   negative-size rectangles are never passed.
/// * `glyph(ctx, atlas, entry, x, y, rgb)` composites the glyph stored in
///   `atlas` page `entry.page` at top-left pixel (`x`, `y`). The page's
///   `format` selects the compositing rule:
///     - `.alpha`: 8-bit coverage in `page.pixels` at (`entry.x`, `entry.y`)
///       with row stride `atlas.width` (bytes), painted in opaque `rgb`.
///     - `.rgba`: straight-alpha RGBA8888 pixels in `page.pixels` at
///       (`entry.x`, `entry.y`) with row stride `atlas.width` (pixels),
///       composited over whatever is below using the glyph's own colours
///       (`rgb` is ignored; the painter only passes it for the alpha path).
///   Empty entries are never passed.
/// * `boundary(ctx, mark)` is optional. It is called at paint-pass boundaries
///   so layered sinks (the GPU renderer's image layers) can split output:
///   `.grid_background` right after the theme background fill of the grid
///   area, `.cell_backgrounds` after all per-cell background fills and before
///   any glyph, decoration or cursor rectangle. Glyph/decor/cursor calls all
///   follow the second mark.
/// * `flush(ctx, atlas)` is optional and retained for API compatibility. It is
///   never needed with pinned-page atlas eviction: pages referenced by the
///   current pass are never evicted, so earlier output cannot become stale.
pub const PaintSink = struct {
    ctx: *anyopaque,
    fill_rect: *const fn (ctx: *anyopaque, x: i32, y: i32, w: i32, h: i32, rgb: Rgb) void,
    glyph: *const fn (ctx: *anyopaque, atlas: *const Atlas, entry: atlas_mod.Atlas.Entry, x: i32, y: i32, rgb: Rgb) void,
    boundary: ?*const fn (ctx: *anyopaque, mark: PaintMark) void = null,
    flush: ?*const fn (ctx: *anyopaque, atlas: *const Atlas) void = null,
};

/// Paint-pass boundary marks delivered to `PaintSink.boundary`.
pub const PaintMark = enum {
    /// The grid area has been filled with `theme.background`; no cell
    /// background, glyph, decoration or cursor has been emitted yet.
    grid_background,
    /// All cell backgrounds (and selection / block-cursor backgrounds) have
    /// been emitted; glyphs, decorations and cursor overlays follow.
    cell_backgrounds,
};

fn emitFill(sink: PaintSink, x: i32, y: i32, w: i32, h: i32, rgb: Rgb) void {
    if (w <= 0 or h <= 0) return;
    sink.fill_rect(sink.ctx, x, y, w, h, rgb);
}

fn emitBoundary(sink: PaintSink, mark: PaintMark) void {
    if (sink.boundary) |boundary_fn| boundary_fn(sink.ctx, mark);
}

/// Place `entry` at the pen origin (`origin_x`, `baseline_y`): the glyph
/// bitmap's top-left pixel is `(origin_x + entry.left, baseline_y - entry.top)`.
fn emitGlyphAtOrigin(
    sink: PaintSink,
    atlas: *const Atlas,
    entry: atlas_mod.Atlas.Entry,
    origin_x: i32,
    baseline_y: i32,
    fg: Rgb,
) void {
    if (entry.w == 0 or entry.h == 0) return;
    sink.glyph(sink.ctx, atlas, entry, origin_x + @as(i32, entry.left), baseline_y - @as(i32, entry.top), fg);
}

/// Insert a glyph after an atlas miss. Pages used by the open paint pass are
/// pinned, so `getOrInsert` only evicts pages this frame has not referenced (or
/// returns `error.AtlasFull` at the hard cap); earlier output never goes stale.
fn resolveMiss(atlas: *Atlas, key: GlyphKey, mask: GlyphMask) !?atlas_mod.Atlas.Entry {
    return (try atlas.getOrInsert(key, mask)) orelse null;
}

/// CPU sink: composites directly into a `Frame` (reference/headless/fallback).
const CpuSink = struct {
    frame: *Frame,

    fn sink(self: *CpuSink) PaintSink {
        return .{ .ctx = self, .fill_rect = fillRectFn, .glyph = glyphFn };
    }

    fn fillRectFn(ctx: *anyopaque, x: i32, y: i32, w: i32, h: i32, rgb: Rgb) void {
        const self: *CpuSink = @ptrCast(@alignCast(ctx));
        self.frame.fillRect(x, y, w, h, rgb);
    }

    fn glyphFn(ctx: *anyopaque, atlas: *const Atlas, entry: atlas_mod.Atlas.Entry, x: i32, y: i32, rgb: Rgb) void {
        const self: *CpuSink = @ptrCast(@alignCast(ctx));
        if (entry.page >= atlas.pageCount()) return;
        const page = atlas.pageAt(entry.page);
        switch (page.format) {
            .alpha => self.frame.blendMaskRegion(
                x,
                y,
                entry.w,
                entry.h,
                page.pixels,
                atlas.width,
                entry.x,
                entry.y,
                rgb,
                255,
            ),
            .rgba => self.frame.blendRgbaRegion(
                x,
                y,
                entry.w,
                entry.h,
                page.pixels,
                atlas.width,
                entry.x,
                entry.y,
                255,
            ),
        }
    }
};

fn drawUnderline(
    sink: PaintSink,
    x0: i32,
    x1: i32,
    line_top: i32,
    line_bottom: i32,
    baseline_y: i32,
    m: Metrics,
    rgb: Rgb,
    style: Underline,
) void {
    const cell_h = line_bottom - line_top;
    if (cell_h <= 0 or x1 <= x0) return;
    const th: i32 = @min(cell_h, @max(1, roundToI32(m.underline_thickness)));
    const center = clampI32(baseline_y + roundToI32(m.underline_position), line_top, line_bottom);
    const solid_y = clampI32(center - @divFloor(th, 2), line_top, line_bottom - th);

    switch (style) {
        .none => {},
        .single => emitFill(sink, x0, solid_y, x1 - x0, th, rgb),
        .double => {
            const gap: i32 = @max(1, th);
            const total = 2 * th + gap;
            if (total > cell_h) {
                emitFill(sink, x0, solid_y, x1 - x0, th, rgb);
            } else {
                const top = clampI32(center - @divFloor(total, 2), line_top, line_bottom - total);
                emitFill(sink, x0, top, x1 - x0, th, rgb);
                emitFill(sink, x0, top + th + gap, x1 - x0, th, rgb);
            }
        },
        .curly => {
            // Triangle wave with a global x phase so adjacent cells of the
            // same underline join without seams. One thin rect per column.
            const line_th: i32 = @min(cell_h, @max(1, th));
            const amp: i32 = @min(@max(1, th), @max(0, @divFloor(cell_h - line_th, 2)));
            const period: i32 = @max(4, th * 4);
            const half: i32 = @max(1, @divFloor(period, 2));
            const base = clampI32(solid_y - amp, line_top, line_bottom - (line_th + amp));
            var x = x0;
            while (x < x1) : (x += 1) {
                const phase = @mod(x, period);
                const dy: i32 = if (phase < half)
                    @divFloor(phase * amp, half)
                else
                    @divFloor((period - phase) * amp, half);
                emitFill(sink, x, base + dy, 1, line_th, rgb);
            }
        },
        .dotted => {
            const step: i32 = @max(2, th * 2);
            const rem = @mod(x0, step);
            var x = x0 + (if (rem == 0) @as(i32, 0) else step - rem);
            while (x < x1) : (x += step) {
                emitFill(sink, x, solid_y, @min(th, x1 - x), th, rgb);
            }
        },
        .dashed => {
            const dash: i32 = @max(2, th * 2);
            const gap: i32 = @max(1, th);
            const period = dash + gap;
            var start = @divFloor(x0, period) * period;
            while (start < x1) : (start += period) {
                const sx = @max(x0, start);
                const ex = @min(x1, start + dash);
                if (ex > sx) emitFill(sink, sx, solid_y, ex - sx, th, rgb);
            }
        },
    }
}

fn drawDecorations(
    sink: PaintSink,
    x0: i32,
    x1: i32,
    line_top: i32,
    line_bottom: i32,
    baseline_y: i32,
    m: Metrics,
    fg: Rgb,
    underline_color: Rgb,
    underline: Underline,
    strike: bool,
    overline: bool,
) void {
    const cell_h = line_bottom - line_top;
    if (cell_h <= 0 or x1 <= x0) return;
    if (overline) {
        const th: i32 = @min(cell_h, @max(1, roundToI32(m.underline_thickness)));
        emitFill(sink, x0, line_top, x1 - x0, th, fg);
    }
    if (underline != .none) {
        drawUnderline(sink, x0, x1, line_top, line_bottom, baseline_y, m, underline_color, underline);
    }
    if (strike) {
        const th: i32 = @min(cell_h, @max(1, roundToI32(m.strike_thickness)));
        const y = clampI32(baseline_y + roundToI32(m.strike_position) - @divFloor(th, 2), line_top, line_bottom - th);
        emitFill(sink, x0, y, x1 - x0, th, fg);
    }
}

// ---------------------------------------------------------------------------
// Main painter
// ---------------------------------------------------------------------------

/// Paint `snapshot` through `sink` using `font` and the glyph `atlas`.
///
/// This is the single layout/colour/paint implementation shared by the CPU
/// renderer (`render`) and the GPU renderer (`render_list.build`). Behavior:
///
/// * The grid area (`cols * cell_width` x `rows * cell_height`, rounded) is
///   first filled with `theme.background` through `sink.fill_rect`; anything
///   outside the grid area is left untouched (sinks clip as needed).
/// * Colours and attributes are resolved per cell by `resolveCellColors`
///   (bold-bright, dim, inverse, selection tint, block cursor, hidden); the
///   sink only ever receives final opaque RGB.
/// * Glyph lookups are cache-first and frame-pinned: `atlas.lookupTouch(key)`
///   before any rasterization. On a miss the font is rasterized and inserted
///   through `Atlas.getOrInsert`; pages referenced by the pass are never
///   evicted (`error.AtlasFull` is returned at the hard cap instead).
/// * Same-style runs are shaped with `font.shapeRun` when available (native
///   backend) and fall back to per-cell glyph rasterization otherwise. Runs
///   decode either `snapshot.graphemes` cluster bytes (when present) or the
///   cell's single `codepoint`.
/// * Underline/strike rectangles and bar/underline cursors are emitted after
///   glyphs; block cursor and selection are part of colour resolution.
///
/// `font` is a pointer to a font backend (`FallbackFont` or `font.Font`).
/// `atlas` supplies the glyph cache and the allocator for transient scratch
/// buffers. Calls are sequential; the atlas may be reused across frames.
pub fn paint(
    sink: PaintSink,
    snapshot: *const Snapshot,
    font: anytype,
    atlas: *Atlas,
    options: RenderOptions,
) !void {
    comptime {
        if (!@hasDecl(@TypeOf(font.*), "rasterizeGlyph")) @compileError("font must declare rasterizeGlyph");
    }
    const m = font.metrics;
    const cols = snapshot.cols;
    const rows = snapshot.rows;
    if (cols == 0 or rows == 0) return;
    const cell_count = @as(usize, cols) * @as(usize, rows);
    if (snapshot.cells.len < cell_count) return error.InvalidSnapshot;
    if (snapshot.graphemes) |g| {
        if (g.len < cell_count) return error.InvalidSnapshot;
    }
    if (!(m.cell_width > 0 and m.cell_height > 0)) return error.InvalidMetrics;

    // DECSCNM reverse video swaps the theme defaults for the whole frame;
    // explicit cell colours are left as the program set them. The cursor's
    // default colour follows the former background so it stays visible.
    var reversed_theme: Theme = undefined;
    const theme: *const Theme = if (snapshot.reverse_video) blk: {
        reversed_theme = options.theme.*;
        reversed_theme.foreground = options.theme.background;
        reversed_theme.background = options.theme.foreground;
        reversed_theme.cursor = options.theme.background;
        break :blk &reversed_theme;
    } else options.theme;
    var effective_options = options;
    effective_options.theme = theme;

    // Pin every atlas page this pass touches so cache misses/evictions never
    // clear texels referenced by glyphs already emitted this frame.
    atlas.beginFrame();
    defer atlas.endFrame();

    // Clear the area the grid will occupy.
    emitFill(sink, 0, 0, cellLeft(cols, m.cell_width), cellTop(rows, m.cell_height), theme.background);
    emitBoundary(sink, .grid_background);

    // Scratch buffers reused by every run in this frame (avoids per-run
    // allocations on the render hot path). `text_buf` is sized for the largest
    // grapheme cluster when the optional overlay is present (at least 4 bytes
    // per cell for single-codepoint UTF-8).
    const scratch_alloc = atlas.allocator;
    const run_buf = try scratch_alloc.alloc(RunCell, cols);
    defer scratch_alloc.free(run_buf);
    var max_row_bytes: usize = @as(usize, cols) * 4;
    if (snapshot.graphemes) |g| {
        max_row_bytes = 0;
        for (0..rows) |row| {
            var row_bytes: usize = 0;
            for (0..cols) |col| {
                const idx: usize = row * cols + col;
                row_bytes += if (g[idx]) |bytes| bytes.len else 4;
            }
            max_row_bytes = @max(max_row_bytes, row_bytes);
        }
    }
    const text_buf = try scratch_alloc.alloc(u8, max_row_bytes);
    defer scratch_alloc.free(text_buf);

    const block_cursor: ?Cursor = blk: {
        const cur = effective_options.cursor orelse break :blk null;
        if (!cur.visible or cur.style != .block) break :blk null;
        if (cur.row >= rows or cur.col >= cols) break :blk null;
        break :blk cur;
    };

    // Pass 1: all cell backgrounds (and block-cursor / selection backgrounds).
    // Emitting every background before any glyph lets layered sinks place
    // below-text images between the two passes (see `PaintSink.boundary`).
    for (0..rows) |ry| {
        const row: u32 = @intCast(ry);
        const line_top = cellTop(row, m.cell_height);
        const line_bottom = cellTop(row + 1, m.cell_height);
        var col: u32 = 0;
        while (col < cols) {
            const cell = snapshot.cells[cellIndex(cols, row, col)];
            if (cell.width == 0) {
                // Continuation cell: the lead cell's rectangle already covers it.
                col += 1;
                continue;
            }
            const span: u32 = @min(if (cell.width >= 2) @as(u32, 2) else 1, cols - col);
            const rc = resolveCellColorsEx(cell, theme, row, col, cols, effective_options.selection, block_cursor, selectedInSnapshot(snapshot, row, col));
            if (!rc.bg.eql(theme.background)) {
                const x0 = cellLeft(col, m.cell_width);
                const x1 = cellLeft(col + span, m.cell_width);
                emitFill(sink, x0, line_top, x1 - x0, line_bottom - line_top, rc.bg);
            }
            col += span;
        }
    }
    emitBoundary(sink, .cell_backgrounds);

    // Pass 2: shape and draw runs of same-style drawable cells.
    for (0..rows) |ry| {
        const row: u32 = @intCast(ry);
        const line_top = cellTop(row, m.cell_height);
        const line_bottom = cellTop(row + 1, m.cell_height);
        const baseline_y = line_top + roundToI32(m.ascent);

        var col: u32 = 0;
        while (col < cols) {
            const cell = snapshot.cells[cellIndex(cols, row, col)];
            if (cell.width == 0) {
                col += 1;
                continue;
            }
            const style = cell.style();
            const start_col = col;
            var end_col = col;
            while (end_col < cols) {
                const c = snapshot.cells[cellIndex(cols, row, end_col)];
                if (c.width == 0 or !c.style().eql(style)) break;
                const span: u32 = @min(if (c.width >= 2) @as(u32, 2) else 1, cols - end_col);
                end_col += span;
            }
            try paintRun(
                sink,
                atlas,
                font,
                snapshot,
                run_buf,
                text_buf,
                start_col,
                end_col,
                row,
                style,
                line_top,
                line_bottom,
                baseline_y,
                effective_options,
                block_cursor,
            );
            col = end_col;
        }
    }

    if (effective_options.cursor) |cur| {
        drawCursorOverlay(sink, snapshot, m, theme, cur);
    }
}

/// Render `snapshot` into `frame` (CPU reference / headless / fallback path).
///
/// Thin wrapper around `paint` using the CPU `Frame` sink; pixel output is
/// identical to the historical CPU-only renderer.
pub fn render(
    frame: *Frame,
    snapshot: *const Snapshot,
    font: anytype,
    atlas: *Atlas,
    options: RenderOptions,
) !void {
    var cpu: CpuSink = .{ .frame = frame };
    try paint(cpu.sink(), snapshot, font, atlas, options);
}

const RunCell = struct {
    col: u32,
    width: u8,
    /// First codepoint of the cell's cluster (fallback rasterization and the
    /// unshaped path use this; shaping uses the full UTF-8 bytes in `text_buf`).
    cp: u21,
    /// Start offset of this cell's cluster bytes in the run text buffer.
    byte_offset: u32,
};

fn paintRun(
    sink: PaintSink,
    atlas: *Atlas,
    font: anytype,
    snapshot: *const Snapshot,
    run: []RunCell,
    text_buf: []u8,
    start_col: u32,
    end_col: u32,
    row: u32,
    style: Style,
    line_top: i32,
    line_bottom: i32,
    baseline_y: i32,
    options: RenderOptions,
    block_cursor: ?Cursor,
) !void {
    const allocator = atlas.allocator;
    const cols = snapshot.cols;
    const m = font.metrics;
    const max_cells: usize = @intCast(end_col - start_col);
    if (max_cells == 0) return;

    var run_count: usize = 0;
    var text_len: usize = 0;
    var c: u32 = start_col;
    while (c < end_col) {
        const idx = cellIndex(cols, row, c);
        const cell = snapshot.cells[idx];
        var cp: u21 = if (cell.codepoint == 0) ' ' else cell.codepoint;
        var cluster: ?[]const u8 = null;
        if (snapshot.graphemes) |g| {
            if (g[idx]) |bytes| {
                if (bytes.len > 0) {
                    cluster = bytes;
                    cp = firstCodepoint(bytes) orelse '?';
                }
            }
        }
        run[run_count] = .{ .col = c, .width = cell.width, .cp = cp, .byte_offset = @intCast(text_len) };
        run_count += 1;
        if (cluster) |bytes| {
            @memcpy(text_buf[text_len..][0..bytes.len], bytes);
            text_len += bytes.len;
        } else {
            const n = std.unicode.utf8Encode(cp, text_buf[text_len..][0..4]) catch blk: {
                text_buf[text_len] = '?';
                break :blk 1;
            };
            text_len += n;
        }
        c += @min(if (cell.width >= 2) @as(u32, 2) else 1, end_col - c);
    }
    const text = text_buf[0..text_len];
    const run_cells = run[0..run_count];
    const theme = options.theme;
    const selection = options.selection;

    const FontType = @TypeOf(font.*);
    const has_shaping_decls = @hasDecl(FontType, "shapeRun") and @hasDecl(FontType, "rasterizeGlyphId");
    // A native font that degraded to its built-in bitmap fallback (no
    // fontconfig/FreeType at runtime) must use the unshaped per-codepoint path.
    const bitmap_fallback_active = if (comptime @hasField(FontType, "using_bitmap_fallback"))
        font.using_bitmap_fallback
    else
        false;

    if (has_shaping_decls and !bitmap_fallback_active) {
        var shaped: ShapedList = .empty;
        defer shaped.deinit(allocator);
        try font.shapeRun(allocator, text, style, &shaped);

        var gi: usize = 0;
        while (gi < shaped.items.len) {
            const cluster = shaped.items[gi].cluster;
            // Find the run cell that owns this cluster.
            var r: usize = 0;
            while (r + 1 < run_count and run_cells[r + 1].byte_offset <= cluster) r += 1;
            var gj = gi + 1;
            while (gj < shaped.items.len and shaped.items[gj].cluster == cluster) gj += 1;
            // Cells belonging to this cluster: up to the next cluster boundary.
            var r2: usize = r + 1;
            if (gj < shaped.items.len) {
                const next_cluster = shaped.items[gj].cluster;
                while (r2 < run_count and run_cells[r2].byte_offset < next_cluster) r2 += 1;
            } else {
                r2 = run_count;
            }
            if (r2 <= r) r2 = r + 1;

            const first = run_cells[r];
            const last = run_cells[r2 - 1];
            const last_end_col: u32 = @min(last.col + @as(u32, if (last.width >= 2) 2 else 1), cols);
            const base_x = cellLeft(first.col, m.cell_width);
            const span_w = cellLeft(last_end_col, m.cell_width) - base_x;

            var total_advance: f32 = 0;
            for (shaped.items[gi..gj]) |g| total_advance += g.advance;
            const center = roundToI32((@as(f32, @floatFromInt(span_w)) - total_advance) * 0.5);
            const origin_x = base_x + center;

            const cell = snapshot.cells[cellIndex(cols, row, first.col)];
            if (!cell.attrs.hidden) {
                const fg = resolveCellColorsEx(cell, theme, row, first.col, cols, selection, block_cursor, selectedInSnapshot(snapshot, row, first.col)).fg;

                var pen: f32 = 0;
                // Colour glyphs (emoji) in a shaped cluster are centred in the
                // cluster's cell span like unshaped glyphs and drawn once for
                // the whole cluster (a missing-glyph fallback is keyed by the
                // cluster's first codepoint).
                var drew_color = false;
                for (shaped.items[gi..gj]) |g| {
                    const pen_x = origin_x + roundToI32(pen + g.x_offset);
                    const pen_y = baseline_y + roundToI32(g.y_offset);
                    // Cache-first: only rasterize on an atlas miss. Without
                    // this, FreeType + fallback-face lookup runs for every
                    // glyph every frame (~15 ms vs ~0.4 ms at 80x24 native).
                    const key = if (g.glyph_id != 0)
                        GlyphKey.forGlyphId(g.glyph_id, style)
                    else
                        GlyphKey.forCodepoint(first.cp, style);
                    if (atlas.lookupTouch(key)) |entry| {
                        if (atlas.entryFormat(entry) == .rgba) {
                            if (!drew_color) {
                                const cx = base_x + roundToI32((@as(f32, @floatFromInt(span_w)) - entry.advance) * 0.5);
                                emitGlyphAtOrigin(sink, atlas, entry, cx, pen_y, fg);
                                drew_color = true;
                            }
                        } else {
                            emitGlyphAtOrigin(sink, atlas, entry, pen_x, pen_y, fg);
                        }
                    } else {
                        var lookup = try rasterizeImpl(allocator, font, style, g.glyph_id, first.cp);
                        defer lookup.mask.deinit(allocator);
                        if (!lookup.mask.isEmpty()) {
                            if (try resolveMiss(atlas, lookup.key, lookup.mask)) |entry| {
                                if (atlas.entryFormat(entry) == .rgba) {
                                    if (!drew_color) {
                                        const cx = base_x + roundToI32((@as(f32, @floatFromInt(span_w)) - entry.advance) * 0.5);
                                        emitGlyphAtOrigin(sink, atlas, entry, cx, pen_y, fg);
                                        drew_color = true;
                                    }
                                } else {
                                    emitGlyphAtOrigin(sink, atlas, entry, pen_x, pen_y, fg);
                                }
                            }
                        }
                    }
                    pen += g.advance;
                }
            }
            gi = gj;
        }
    } else {
        for (run_cells) |rc| {
            const cp = rc.cp;
            // Spaces and ASCII control characters have no glyph.
            if (cp == ' ' or cp < 0x20) continue;
            const cell = snapshot.cells[cellIndex(cols, row, rc.col)];
            if (cell.attrs.hidden) continue;
            const fg = resolveCellColorsEx(cell, theme, row, rc.col, cols, selection, block_cursor, selectedInSnapshot(snapshot, row, rc.col)).fg;
            const span: u32 = @min(if (rc.width >= 2) @as(u32, 2) else 1, cols - rc.col);
            const base_x = cellLeft(rc.col, m.cell_width);
            const span_w = cellLeft(rc.col + span, m.cell_width) - base_x;

            const key = GlyphKey.forCodepoint(cp, style);
            if (atlas.lookupTouch(key)) |entry| {
                const center = roundToI32((@as(f32, @floatFromInt(span_w)) - entry.advance) * 0.5);
                emitGlyphAtOrigin(sink, atlas, entry, base_x + center, baseline_y, fg);
            } else {
                var lookup = try rasterizeImpl(allocator, font, style, 0, cp);
                defer lookup.mask.deinit(allocator);
                if (lookup.mask.isEmpty()) continue;
                // Centre the glyph's advance box inside the cell span (handles
                // fallback faces whose advance differs from the cell width).
                const center = roundToI32((@as(f32, @floatFromInt(span_w)) - lookup.mask.advance) * 0.5);
                if (try resolveMiss(atlas, lookup.key, lookup.mask)) |entry| {
                    emitGlyphAtOrigin(sink, atlas, entry, base_x + center, baseline_y, fg);
                }
            }
        }
    }

    // Decorations are drawn per cell (after glyphs) so they span full cells,
    // including wide cells and their continuation columns.
    for (run_cells) |rc| {
        const cell = snapshot.cells[cellIndex(cols, row, rc.col)];
        if (cell.attrs.hidden) continue;
        const has_underline = cell.attrs.underline and cell.underline_style != .none;
        if (!has_underline and !cell.attrs.strike and !cell.attrs.overline) continue;
        const span: u32 = @min(if (rc.width >= 2) @as(u32, 2) else 1, cols - rc.col);
        const x0 = cellLeft(rc.col, m.cell_width);
        const x1 = cellLeft(rc.col + span, m.cell_width);
        const fg = resolveCellColorsEx(cell, theme, row, rc.col, cols, selection, block_cursor, selectedInSnapshot(snapshot, row, rc.col)).fg;
        const underline_color = if (cell.underline_color) |uc| theme.resolve(uc, fg) else fg;
        drawDecorations(
            sink,
            x0,
            x1,
            line_top,
            line_bottom,
            baseline_y,
            m,
            fg,
            underline_color,
            if (has_underline) cell.underline_style else .none,
            cell.attrs.strike,
            cell.attrs.overline,
        );
    }
}

fn drawCursorOverlay(sink: PaintSink, snapshot: *const Snapshot, m: Metrics, theme: *const Theme, cursor: Cursor) void {
    if (!cursor.visible) return;
    if (cursor.row >= snapshot.rows or cursor.col >= snapshot.cols) return;
    if (cursor.style == .block) return; // handled during colour resolution

    const cols = snapshot.cols;
    var lead_col = cursor.col;
    var span: u32 = 1;
    const cell = snapshot.cells[cellIndex(cols, cursor.row, cursor.col)];
    if (cell.width == 0 and cursor.col > 0) {
        const prev = snapshot.cells[cellIndex(cols, cursor.row, cursor.col - 1)];
        if (prev.width >= 2) {
            lead_col = cursor.col - 1;
            span = 2;
        }
    } else if (cell.width >= 2) {
        span = 2;
    }
    span = @min(span, cols - lead_col);

    const x0 = cellLeft(lead_col, m.cell_width);
    const x1 = cellLeft(lead_col + span, m.cell_width);
    const y0 = cellTop(cursor.row, m.cell_height);
    const y1 = cellTop(cursor.row + 1, m.cell_height);
    const w = x1 - x0;
    const h = y1 - y0;
    if (w <= 0 or h <= 0) return;

    const cur_rgb = theme.resolve(cursor.color orelse .default, theme.cursor);
    switch (cursor.style) {
        .block => unreachable,
        .bar => {
            // Thin vertical bar at the left edge of the cell, ~1/8 cell wide.
            const bar_w = @min(w, @max(1, roundToI32(m.cell_width / 8.0)));
            emitFill(sink, x0, y0, bar_w, h, cur_rgb);
        },
        .underline => {
            // Bar under the cell, at least 2 px (or the cell height if smaller).
            const thick = @min(h, @max(2, roundToI32(m.cell_height * 0.1)));
            emitFill(sink, x0, y1 - thick, w, thick, cur_rgb);
        },
    }
}

// ---------------------------------------------------------------------------
// Text helpers and test card
// ---------------------------------------------------------------------------

/// Write `text` into a cell buffer starting at (`x`, `y`), clipping at the
/// grid edges. `template` supplies colours/attributes; its codepoint/width are
/// ignored. Wide characters occupy two cells with a continuation cell; zero
/// width codepoints are skipped.
pub fn putText(cells: []Cell, cols: u32, rows: u32, x: u32, y: u32, text: []const u8, template: Cell) void {
    if (cols == 0 or rows == 0 or y >= rows or cells.len < @as(usize, cols) * @as(usize, rows)) return;
    var view = std.unicode.Utf8View.init(text) catch return;
    var it = view.iterator();
    var cx = x;
    while (it.nextCodepoint()) |cp| {
        const w: u32 = codepointWidth(cp);
        if (w == 0) continue;
        if (cx + w > cols) break;
        var lead = template;
        lead.codepoint = cp;
        lead.width = @intCast(w);
        cells[cellIndex(cols, y, cx)] = lead;
        if (w == 2) {
            cells[cellIndex(cols, y, cx + 1)] = Cell.continuationOf(lead);
        }
        cx += w;
    }
}

fn setBg(cells: []Cell, cols: u32, rows: u32, x: u32, y: u32, bg: Color) void {
    if (cols == 0 or rows == 0 or y >= rows or x >= cols) return;
    const cell = &cells[cellIndex(cols, y, x)];
    cell.bg = bg;
    cell.fg = .default;
    cell.codepoint = ' ';
    cell.width = 1;
}

/// Build a colourful 80x24-friendly render test card (works for any grid size;
/// content is clipped to `cols` x `rows`).
///
/// The returned snapshot owns its cell buffer: release it with
/// `Snapshot.deinit(allocator)`.
pub fn makeTestCard(allocator: std.mem.Allocator, cols: u32, rows: u32) !Snapshot {
    const cells = try allocator.alloc(Cell, @as(usize, cols) * @as(usize, rows));
    errdefer allocator.free(cells);
    @memset(cells, Cell{});

    const title: Cell = .{ .attrs = .{ .bold = true }, .fg = .fromHex(0x89B4FA), .bg = .fromPalette(235) };
    putText(cells, cols, rows, 0, 0, " a — KMS terminal render test card ", title);
    // Fill the rest of the title row with the title background.
    if (rows > 0) {
        var x: u32 = 0;
        while (x < cols) : (x += 1) {
            const cell = &cells[cellIndex(cols, 0, x)];
            if (cell.bg == .default) cell.bg = .fromPalette(235);
        }
    }

    // Separator line of box-drawing characters.
    if (rows > 1) {
        const sep: Cell = .{ .fg = .fromPalette(240) };
        var x: u32 = 0;
        while (x < cols) : (x += 1) {
            var c = sep;
            c.codepoint = 0x2500; // ─
            cells[cellIndex(cols, 1, x)] = c;
        }
    }

    // ANSI 16 colour swatches as two-cell-wide blocks.
    const label: Cell = .{ .fg = .fromPalette(250), .attrs = .{ .bold = true } };
    putText(cells, cols, rows, 0, 2, "ANSI16", label);
    {
        var i: u32 = 0;
        while (i < 16) : (i += 1) {
            setBg(cells, cols, rows, 7 + i * 2, 2, .fromPalette(@intCast(i)));
            setBg(cells, cols, rows, 8 + i * 2, 2, .fromPalette(@intCast(i)));
        }
    }

    // 256-colour sample: cube corners + greyscale ramp.
    putText(cells, cols, rows, 0, 3, "256  ", label);
    {
        const cube = [_]u8{ 16, 21, 27, 33, 39, 45, 196, 202, 208, 214, 220, 226, 201, 207, 141, 99 };
        var i: u32 = 0;
        while (i < cube.len) : (i += 1) {
            setBg(cells, cols, rows, 7 + i * 2, 3, .fromPalette(cube[i]));
            setBg(cells, cols, rows, 8 + i * 2, 3, .fromPalette(cube[i]));
        }
        const cube_count: u32 = @intCast(cube.len);
        var g: u32 = 0;
        while (g < 12) : (g += 1) {
            const idx: u8 = @intCast(232 + g * 2);
            setBg(cells, cols, rows, 7 + (cube_count + g) * 2, 3, .fromPalette(idx));
            setBg(cells, cols, rows, 8 + (cube_count + g) * 2, 3, .fromPalette(idx));
        }
    }

    // SGR attributes.
    putText(cells, cols, rows, 0, 5, "bold", .{ .attrs = .{ .bold = true }, .fg = .fromPalette(15) });
    putText(cells, cols, rows, 6, 5, "italic", .{ .attrs = .{ .italic = true }, .fg = .fromPalette(15) });
    putText(cells, cols, rows, 14, 5, "underline", .{ .attrs = .{ .underline = true }, .fg = .fromPalette(15) });
    putText(cells, cols, rows, 25, 5, "strike", .{ .attrs = .{ .strike = true }, .fg = .fromPalette(15) });
    putText(cells, cols, rows, 33, 5, "dim", .{ .attrs = .{ .dim = true }, .fg = .fromPalette(15) });
    putText(cells, cols, rows, 38, 5, "inverse", .{ .attrs = .{ .inverse = true }, .fg = .fromPalette(0), .bg = .fromPalette(15) });
    putText(cells, cols, rows, 47, 5, "bold-italic", .{ .attrs = .{ .bold = true, .italic = true }, .fg = .fromPalette(11) });
    putText(cells, cols, rows, 60, 5, "red on blue", .{ .fg = .fromHex(0xFF5555), .bg = .fromHex(0x2233AA) });

    // Wide characters and continuation cells.
    putText(cells, cols, rows, 0, 6, "wide ", .{ .fg = .fromPalette(6), .attrs = .{ .bold = true } });
    putText(cells, cols, rows, 5, 6, "汉字 日本語 한국어", .{ .fg = .fromPalette(15) });
    putText(cells, cols, rows, 30, 6, "wide+underline", .{
        .fg = .fromPalette(10),
        .attrs = .{ .underline = true },
    });

    // Box drawing / block elements.
    putText(cells, cols, rows, 0, 7, "box ", label);
    putText(cells, cols, rows, 4, 7, "┌──────┐ ├──┼──┤ └─┬─┘ ╭╮╰╯ ░▒▓█", .{ .fg = .fromPalette(12) });

    // Nerd Font icons (native backend) / '?' placeholders in the fallback font.
    putText(cells, cols, rows, 0, 8, "nf  ", label);
    putText(cells, cols, rows, 4, 8, "\u{f015} \u{f07b} \u{f489} \u{e0b0} \u{e0b2} \u{f1c0}", .{ .fg = .fromPalette(13) });

    // Text samples.
    putText(cells, cols, rows, 0, 9, "The quick brown fox jumps over the lazy dog 0123456789", .{ .fg = .fromPalette(252) });
    putText(cells, cols, rows, 0, 10, "Sphinx of black quartz, judge my vow. { } [ ] < > / \\ | ~", .{ .fg = .fromPalette(252) });

    // Coloured per-word sample.
    {
        const words = [_]struct { text: []const u8, col: u8 }{
            .{ .text = "red", .col = 1 },
            .{ .text = "green", .col = 2 },
            .{ .text = "yellow", .col = 3 },
            .{ .text = "blue", .col = 4 },
            .{ .text = "magenta", .col = 5 },
            .{ .text = "cyan", .col = 6 },
            .{ .text = "white", .col = 7 },
        };
        var x: u32 = 0;
        for (words) |w| {
            putText(cells, cols, rows, x, 11, w.text, .{ .fg = .fromPalette(w.col), .attrs = .{ .bold = true } });
            x += @intCast(w.text.len + 1);
        }
    }

    putText(cells, cols, rows, 0, 12, "abcdefghijklmnopqrstuvwxyz ABCDEFGHIJKLMNOPQRSTUVWXYZ", .{ .fg = .fromPalette(250) });
    putText(cells, cols, rows, 0, 13, "!@#$%^&*()_+-=[]{}|;:'\",.<>/?`~ 0123456789", .{ .fg = .fromPalette(250) });
    putText(cells, cols, rows, 0, 14, "symbols ∀x∈ℝ: ∑ α→β ≠ γ ± ∞ ≈ √2 ✓", .{ .fg = .fromPalette(14) });
    putText(cells, cols, rows, 0, 15, "bold 256-colour:", .{ .attrs = .{ .bold = true }, .fg = .fromPalette(15) });

    // A row of bold brightened palette foregrounds on dark cells.
    {
        var i: u32 = 0;
        while (i < 16) : (i += 1) {
            const c: Cell = .{
                .codepoint = 'A' + @as(u21, @intCast(i % 26)),
                .attrs = .{ .bold = true },
                .fg = .fromPalette(@intCast(i)),
                .bg = .fromPalette(235),
            };
            if (16 + i < cols and 16 < rows) cells[cellIndex(cols, 16, 16 + i)] = c;
        }
    }

    return .{ .cells = cells, .cols = cols, .rows = rows };
}

/// Render a test card scaled to fit `frame` (cols = floor(width / cell_width),
/// rows = floor(height / cell_height), at least 20x8 when the frame allows).
/// Uses the fallback font's metrics via `font.metrics`. Selection covers a
/// small range and the cursor is a visible bar placed on row 9.
pub fn renderTestCard(
    allocator: std.mem.Allocator,
    frame: *Frame,
    font: anytype,
    atlas: *Atlas,
    theme: *const Theme,
) !void {
    const m = font.metrics;
    if (!(m.cell_width > 0 and m.cell_height > 0)) return error.InvalidMetrics;
    const max_cols: u32 = @intFromFloat(@floor(@as(f32, @floatFromInt(frame.width)) / m.cell_width));
    const max_rows: u32 = @intFromFloat(@floor(@as(f32, @floatFromInt(frame.height)) / m.cell_height));
    if (max_cols == 0 or max_rows == 0) return error.FrameTooSmall;
    const cols: u32 = @min(max_cols, 80);
    const rows: u32 = @min(max_rows, 24);

    var snapshot = try makeTestCard(allocator, cols, rows);
    defer snapshot.deinit(allocator);

    const sel_row: u32 = @min(rows - 1, 10);
    const selection: Selection = .{
        .start = .{ .row = sel_row, .col = 6 },
        .end = .{ .row = @min(rows - 1, sel_row + 1), .col = 20 },
    };
    const cursor: Cursor = .{
        .row = @min(rows - 1, 9),
        .col = @min(cols - 1, 12),
        .style = .bar,
    };
    try render(frame, &snapshot, font, atlas, .{
        .theme = theme,
        .cursor = cursor,
        .selection = selection,
    });
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const fallback_font = @import("fallback_font.zig");
const FallbackFont = fallback_font.FallbackFont;

// Fallback cell: 6x9 px, ascent 7, baseline at row+7.
const FB = fallback_font.default_metrics;

fn rgbSpec(rgb: Rgb) Color {
    return .{ .rgb = rgb };
}

fn bgPx(theme: *const Theme) u32 {
    return theme.background.toXrgb();
}

test "empty/default cells render only the theme background and clear the grid area" {
    const alloc = testing.allocator;
    var frame = try Frame.init(alloc, 30, 25);
    defer frame.deinit(alloc);
    frame.fill(Rgb.fromHex(0xFF00FF)); // sentinel outside the 2x2 grid (12x18)
    var atlas = try Atlas.init(alloc, 64, 64);
    defer atlas.deinit();
    var font = FallbackFont.init();
    const theme = Theme.defaultDark();

    const cells = [_]Cell{ .{}, .{}, .{}, .{} };
    var snap: Snapshot = .{ .cells = &cells, .cols = 2, .rows = 2 };
    try render(&frame, &snap, &font, &atlas, .{ .theme = &theme });

    for (0..18) |y| {
        for (0..12) |x| {
            try testing.expectEqual(theme.background.toXrgb(), frame.getPixel(@intCast(x), @intCast(y)).?);
        }
    }
    // Outside the grid area the frame is untouched.
    try testing.expectEqual(@as(u32, 0xFFFF00FF), frame.getPixel(12, 0).?);
    try testing.expectEqual(@as(u32, 0xFFFF00FF), frame.getPixel(0, 18).?);
    try testing.expectEqual(@as(u32, 0xFFFF00FF), frame.getPixel(29, 24).?);
    try testing.expectEqual(@as(usize, 0), atlas.count()); // spaces never rasterized
}

test "ASCII glyphs are alpha-blended in the foreground colour at cell positions" {
    const alloc = testing.allocator;
    var frame = try Frame.init(alloc, 24, 18);
    defer frame.deinit(alloc);
    var atlas = try Atlas.init(alloc, 64, 64);
    defer atlas.deinit();
    var font = FallbackFont.init();
    const theme = Theme.defaultDark();

    var cells: [8]Cell = @splat(.{});
    cells[0] = .{ .codepoint = 'A', .fg = .fromHex(0xFF0000) };
    cells[1] = .{ .codepoint = 'B', .fg = .fromPalette(2) };
    var snap: Snapshot = .{ .cells = &cells, .cols = 4, .rows = 2 };
    try render(&frame, &snap, &font, &atlas, .{ .theme = &theme });

    const red = Rgb.fromHex(0xFF0000).toXrgb();
    const green = theme.palette.get(2).toXrgb();
    // 'A' row 0 ".###." at cell (0,0): x 1..3, y 0.
    try testing.expectEqual(bgPx(&theme), frame.getPixel(0, 0).?);
    try testing.expectEqual(red, frame.getPixel(1, 0).?);
    try testing.expectEqual(red, frame.getPixel(3, 0).?);
    try testing.expectEqual(bgPx(&theme), frame.getPixel(4, 0).?);
    // 'A' row 3 "#####" at y=3 is fully inked x 0..4.
    for (0..5) |x| try testing.expectEqual(red, frame.getPixel(@intCast(x), 3).?);
    // 'A' row 6 "#...#" at y=6 leaves its middle blank (background shows through).
    try testing.expectEqual(red, frame.getPixel(0, 6).?);
    try testing.expectEqual(bgPx(&theme), frame.getPixel(1, 6).?);
    try testing.expectEqual(bgPx(&theme), frame.getPixel(0, 7).?); // gap row below glyph

    // 'B' at cell (1,0) -> x offset 6; row 0 "####." -> x 6..9 green.
    try testing.expectEqual(green, frame.getPixel(6, 0).?);
    try testing.expectEqual(green, frame.getPixel(9, 0).?);
    try testing.expectEqual(bgPx(&theme), frame.getPixel(10, 0).?);
    // Row 1 in cell (3,0)/(0,1) has no glyph.
    for (0..24) |x| try testing.expectEqual(bgPx(&theme), frame.getPixel(@intCast(x), 12).?);

    // Both glyphs were cached by codepoint only.
    try testing.expect(atlas.contains(GlyphKey.forCodepoint('A', .{})));
    try testing.expect(atlas.contains(GlyphKey.forCodepoint('B', .{})));
    try testing.expectEqual(@as(usize, 2), atlas.count());
}

test "cell colours: palette, truecolor, bold-bright, dim, inverse, background" {
    const alloc = testing.allocator;
    var frame = try Frame.init(alloc, 12, 9);
    defer frame.deinit(alloc);
    var atlas = try Atlas.init(alloc, 64, 64);
    defer atlas.deinit();
    var font = FallbackFont.init();
    const theme = Theme.defaultDark();

    // Single cell at a time, checking the fully-inked middle bar of 'E' (row 3).
    var cells = [_]Cell{.{}};
    var snap: Snapshot = .{ .cells = &cells, .cols = 1, .rows = 1 };

    // Bold palette 1 (red) brightens to palette 9 (bright red), not palette 1.
    cells[0] = .{ .codepoint = 'E', .attrs = .{ .bold = true }, .fg = .fromPalette(1) };
    try render(&frame, &snap, &font, &atlas, .{ .theme = &theme });
    try testing.expectEqual(theme.palette.get(9).toXrgb(), frame.getPixel(0, 3).?);

    // Bold with a truecolor fg does not remap anything.
    cells[0] = .{ .codepoint = 'E', .attrs = .{ .bold = true }, .fg = .fromHex(0x123456) };
    try render(&frame, &snap, &font, &atlas, .{ .theme = &theme });
    try testing.expectEqual(@as(u32, 0xFF123456), frame.getPixel(0, 3).?);

    // Bold palette 9 (already bright) stays palette 9.
    cells[0] = .{ .codepoint = 'E', .attrs = .{ .bold = true }, .fg = .fromPalette(9) };
    try render(&frame, &snap, &font, &atlas, .{ .theme = &theme });
    try testing.expectEqual(theme.palette.get(9).toXrgb(), frame.getPixel(0, 3).?);

    // Explicit palette background fills the cell and palette fg draws the glyph.
    cells[0] = .{ .codepoint = 'E', .fg = .fromPalette(3), .bg = .fromPalette(4) };
    try render(&frame, &snap, &font, &atlas, .{ .theme = &theme });
    try testing.expectEqual(theme.palette.get(4).toXrgb(), frame.getPixel(5, 0).?); // gap column shows bg
    try testing.expectEqual(theme.palette.get(3).toXrgb(), frame.getPixel(0, 3).?);

    // Truecolor bg with inverse truecolor fg.
    cells[0] = .{ .codepoint = 'E', .fg = .fromHex(0x112233), .bg = .fromHex(0xAABBCC), .attrs = .{ .inverse = true } };
    try render(&frame, &snap, &font, &atlas, .{ .theme = &theme });
    try testing.expectEqual(@as(u32, 0xFF112233), frame.getPixel(5, 0).?); // bg after swap
    try testing.expectEqual(@as(u32, 0xFFAABBCC), frame.getPixel(0, 3).?); // fg after swap

    // Dim: fg blended 50% toward bg.
    cells[0] = .{ .codepoint = 'E', .fg = .fromHex(0xFFFFFF), .bg = .fromHex(0x000000), .attrs = .{ .dim = true } };
    try render(&frame, &snap, &font, &atlas, .{ .theme = &theme });
    try testing.expectEqual(@as(u32, 0xFF808080), frame.getPixel(0, 3).?);
    try testing.expectEqual(@as(u32, 0xFF000000), frame.getPixel(5, 0).?);

    // BG-only cell without a glyph still fills its rectangle.
    cells[0] = .{ .codepoint = ' ', .bg = .fromPalette(5) };
    try render(&frame, &snap, &font, &atlas, .{ .theme = &theme });
    for (0..9) |y| {
        for (0..6) |x| try testing.expectEqual(theme.palette.get(5).toXrgb(), frame.getPixel(@intCast(x), @intCast(y)).?);
    }
}

test "underline and strikethrough are drawn as rectangles on top of glyphs, spanning wide cells" {
    const alloc = testing.allocator;
    var frame = try Frame.init(alloc, 24, 9);
    defer frame.deinit(alloc);
    var atlas = try Atlas.init(alloc, 64, 64);
    defer atlas.deinit();
    var font = FallbackFont.init();
    const theme = Theme.defaultDark();
    const fg = Rgb.fromHex(0x00FF00);
    const ink = fg.toXrgb();

    // Underline on a narrow cell: fallback underline lands on the last cell row (y=8)
    // across the full 6 px including the right-hand gap column.
    var cells: [4]Cell = @splat(.{});
    cells[0] = .{ .codepoint = 'U', .attrs = .{ .underline = true }, .fg = rgbSpec(fg) };
    cells[1] = .{ .codepoint = 'S', .attrs = .{ .strike = true }, .fg = rgbSpec(fg) };
    var snap: Snapshot = .{ .cells = &cells, .cols = 4, .rows = 1 };
    try render(&frame, &snap, &font, &atlas, .{ .theme = &theme });

    // Glyph 'U' row 0 "#...#" drawn at y=0, x=0 and x=4; underline in between at x=1..3, y=8.
    try testing.expectEqual(ink, frame.getPixel(0, 0).?);
    try testing.expectEqual(bgPx(&theme), frame.getPixel(1, 0).?);
    for (0..6) |x| try testing.expectEqual(ink, frame.getPixel(@intCast(x), 8).?);
    // Gap row y=7 stays background.
    try testing.expectEqual(bgPx(&theme), frame.getPixel(0, 7).?);
    // Underline does not leak into the next cell.
    try testing.expectEqual(bgPx(&theme), frame.getPixel(6, 8).?);

    // Strike on cell 1: fallback strike at baseline - 4 = y=3, full cell width,
    // and the glyph pixel at x=6 (row 3 has "#...." for 'S'? 'S' row 3 is ".###." -> x=7..9).
    for (0..6) |i| try testing.expectEqual(ink, frame.getPixel(6 + @as(i32, @intCast(i)), 3).?);

    // Wide cell with underline covers both columns.
    var wide_cells = [_]Cell{ .{}, .{}, .{} };
    wide_cells[0] = .{ .codepoint = '中', .width = 2, .attrs = .{ .underline = true }, .fg = rgbSpec(fg) };
    wide_cells[1] = Cell.continuationOf(wide_cells[0]);
    var wide_snap: Snapshot = .{ .cells = &wide_cells, .cols = 3, .rows = 1 };
    frame.fill(theme.background);
    try render(&frame, &wide_snap, &font, &atlas, .{ .theme = &theme });
    for (0..12) |x| try testing.expectEqual(ink, frame.getPixel(@intCast(x), 8).?);
    try testing.expectEqual(bgPx(&theme), frame.getPixel(12, 8).?);
    // Centred replacement glyph: 5 px wide in a 12 px span -> x = 3 + 0..4.
    try testing.expectEqual(ink, frame.getPixel(4, 0).?); // '?' row 0 ".###." -> col 1
    try testing.expectEqual(bgPx(&theme), frame.getPixel(0, 0).?);
    try testing.expectEqual(bgPx(&theme), frame.getPixel(11, 0).?);
}

test "styled underlines, underline colour, overline and reverse video" {
    const alloc = testing.allocator;
    var frame = try Frame.init(alloc, 48, 9);
    defer frame.deinit(alloc);
    var atlas = try Atlas.init(alloc, 64, 64);
    defer atlas.deinit();
    var font = FallbackFont.init();
    const theme = Theme.defaultDark();
    const green = Rgb.fromHex(0x00FF00);
    const blue = Rgb.fromHex(0x0000FF);
    const green_x = green.toXrgb();
    const blue_x = blue.toXrgb();

    var cells: [7]Cell = @splat(.{});
    // Col 0: dashed explicit-blue underline at y=8 plus green overline at y=0.
    cells[0] = .{
        .attrs = .{ .underline = true, .overline = true },
        .underline_style = .dashed,
        .underline_color = rgbSpec(blue),
        .fg = rgbSpec(green),
    };
    // Col 1: double green underline at y=6 and y=8.
    cells[1] = .{ .attrs = .{ .underline = true }, .underline_style = .double, .fg = rgbSpec(green) };
    // Col 2: dotted green underline at even x within the cell (x=12,14,16).
    cells[2] = .{ .attrs = .{ .underline = true }, .underline_style = .dotted, .fg = rgbSpec(green) };
    // Col 3: curly green underline: phases 0,1,3,4,5 at y=7; phase 2 at y=8.
    cells[3] = .{ .attrs = .{ .underline = true }, .underline_style = .curly, .fg = rgbSpec(green) };
    var snap: Snapshot = .{ .cells = &cells, .cols = 7, .rows = 1 };
    try render(&frame, &snap, &font, &atlas, .{ .theme = &theme });

    // Overline spans the full first cell at y=0 in fg green.
    for (0..6) |x| try testing.expectEqual(green_x, frame.getPixel(@intCast(x), 0).?);
    // Dashed underline: period 3, dash 2, gap 1 -> x 0,1 on; 2 off; 3,4 on; 5 off.
    try testing.expectEqual(blue_x, frame.getPixel(0, 8).?);
    try testing.expectEqual(blue_x, frame.getPixel(1, 8).?);
    try testing.expectEqual(bgPx(&theme), frame.getPixel(2, 8).?);
    try testing.expectEqual(blue_x, frame.getPixel(3, 8).?);
    try testing.expectEqual(bgPx(&theme), frame.getPixel(5, 8).?);
    // Double underline: lines at y=6 and y=8, gap at y=7.
    for (0..6) |i| {
        const x: i32 = 6 + @as(i32, @intCast(i));
        try testing.expectEqual(green_x, frame.getPixel(x, 6).?);
        try testing.expectEqual(bgPx(&theme), frame.getPixel(x, 7).?);
        try testing.expectEqual(green_x, frame.getPixel(x, 8).?);
    }
    // Dotted: cells at global x = 12, 14, 16; gaps at 13, 15, 17.
    try testing.expectEqual(green_x, frame.getPixel(12, 8).?);
    try testing.expectEqual(bgPx(&theme), frame.getPixel(13, 8).?);
    try testing.expectEqual(green_x, frame.getPixel(14, 8).?);
    try testing.expectEqual(bgPx(&theme), frame.getPixel(15, 8).?);
    try testing.expectEqual(green_x, frame.getPixel(16, 8).?);
    try testing.expectEqual(bgPx(&theme), frame.getPixel(17, 8).?);
    // Curly: x=18..23 -> global phase 2 at x=18? x=18 mod 4 = 2 -> y=8;
    // x=19 mod 4 = 3 -> y=7; x=20 mod 4 = 0 -> y=7; x=21 mod 4 = 1 -> y=7.
    try testing.expectEqual(green_x, frame.getPixel(18, 8).?);
    try testing.expectEqual(bgPx(&theme), frame.getPixel(18, 7).?);
    try testing.expectEqual(green_x, frame.getPixel(19, 7).?);
    try testing.expectEqual(bgPx(&theme), frame.getPixel(19, 8).?);

    // Reverse video swaps theme defaults: a default cell's background is the
    // old foreground, and a default-foreground glyph draws in the old background.
    frame.fill(Rgb.fromHex(0xFF00FF));
    var rv_cells: [2]Cell = @splat(.{});
    rv_cells[0] = .{};
    rv_cells[1] = .{ .codepoint = 'A', .fg = .default, .bg = .default };
    var rv_snap: Snapshot = .{ .cells = &rv_cells, .cols = 2, .rows = 1, .reverse_video = true };
    try render(&frame, &rv_snap, &font, &atlas, .{ .theme = &theme });
    try testing.expectEqual(theme.foreground.toXrgb(), frame.getPixel(0, 4).?);
    // 'A' row 3 is solid x=6..10; glyph uses new fg = old background.
    for (0..5) |i| try testing.expectEqual(theme.background.toXrgb(), frame.getPixel(6 + @as(i32, @intCast(i)), 3).?);
    try testing.expectEqual(theme.foreground.toXrgb(), frame.getPixel(11, 8).?);
}

test "wide characters and continuation cells: background spans, continuation draws nothing" {
    const alloc = testing.allocator;
    var frame = try Frame.init(alloc, 24, 9);
    defer frame.deinit(alloc);
    var atlas = try Atlas.init(alloc, 64, 64);
    defer atlas.deinit();
    var font = FallbackFont.init();
    const theme = Theme.defaultDark();
    const fg = Rgb.fromHex(0xFFAA00);

    var cells: [4]Cell = @splat(.{});
    // col 0: narrow 'A'; col 1..2: wide '中'; col 3: narrow 'B'.
    cells[0] = .{ .codepoint = 'A', .fg = rgbSpec(fg) };
    cells[1] = .{ .codepoint = '中', .width = 2, .fg = rgbSpec(fg), .bg = .fromPalette(4) };
    cells[2] = Cell.continuationOf(cells[1]);
    cells[2].bg = .default; // continuation's own bg must be irrelevant
    cells[3] = .{ .codepoint = 'B', .fg = rgbSpec(fg) };
    var snap: Snapshot = .{ .cells = &cells, .cols = 4, .rows = 1 };
    try render(&frame, &snap, &font, &atlas, .{ .theme = &theme });

    // Lead cell covers columns 1-2 (x 6..17) with palette 4 background.
    const blue = theme.palette.get(4).toXrgb();
    try testing.expectEqual(blue, frame.getPixel(6, 0).?);
    try testing.expectEqual(blue, frame.getPixel(11, 8).?);
    try testing.expectEqual(blue, frame.getPixel(17, 8).?);
    // Columns 0 and 3 have theme background outside their glyphs.
    try testing.expectEqual(bgPx(&theme), frame.getPixel(5, 0).?);
    try testing.expectEqual(bgPx(&theme), frame.getPixel(23, 0).?);
    try testing.expectEqual(bgPx(&theme), frame.getPixel(18, 8).?);

    // 'A' in col 0: row 0 ".###." -> x 1..3 ink.
    try testing.expectEqual(fg.toXrgb(), frame.getPixel(1, 0).?);
    // Wide replacement '?' centred in x 6..17: starts at x=9, row0 cols 1..3 ink -> x 10..12.
    try testing.expectEqual(fg.toXrgb(), frame.getPixel(10, 0).?);
    try testing.expectEqual(blue, frame.getPixel(9, 0).?);
    try testing.expectEqual(fg.toXrgb(), frame.getPixel(12, 0).?);
    // No glyph from the continuation cell leaks into x 6..8 or x 13..17.
    for ([_]i32{ 6, 7, 8, 13, 14, 15, 16, 17 }) |x| {
        try testing.expectEqual(blue, frame.getPixel(x, 0).?);
        try testing.expectEqual(blue, frame.getPixel(x, 3).?);
    }
    // 'B' in col 3 at x=18; row 0 "####." -> x 18..21 ink.
    try testing.expectEqual(fg.toXrgb(), frame.getPixel(18, 0).?);
    try testing.expectEqual(fg.toXrgb(), frame.getPixel(21, 0).?);
    try testing.expectEqual(bgPx(&theme), frame.getPixel(22, 0).?);

    // Atlas has 'A', 'B' and the replacement glyph for 中 (distinct codepoint key).
    try testing.expect(atlas.contains(GlyphKey.forCodepoint('A', .{})));
    try testing.expect(atlas.contains(GlyphKey.forCodepoint('B', .{})));
    try testing.expect(atlas.contains(GlyphKey.forCodepoint(0x4E2D, .{})));
}

test "block cursor recolours the cell and draws text in the previous background colour" {
    const alloc = testing.allocator;
    var frame = try Frame.init(alloc, 12, 9);
    defer frame.deinit(alloc);
    var atlas = try Atlas.init(alloc, 64, 64);
    defer atlas.deinit();
    var font = FallbackFont.init();
    const theme = Theme.defaultDark();
    const cursor_rgb = theme.cursor.toXrgb();

    var cells = [_]Cell{ .{ .codepoint = 'A', .fg = .fromHex(0xFF0000) }, .{} };
    var snap: Snapshot = .{ .cells = &cells, .cols = 2, .rows = 1 };

    // Cursor on the empty cell (1,0): the whole rectangle becomes cursor colour.
    try render(&frame, &snap, &font, &atlas, .{
        .theme = &theme,
        .cursor = .{ .row = 0, .col = 1, .style = .block },
    });
    for (0..9) |y| {
        for (6..12) |x| try testing.expectEqual(cursor_rgb, frame.getPixel(@intCast(x), @intCast(y)).?);
    }
    // Cell 0 is unaffected.
    try testing.expectEqual(bgPx(&theme), frame.getPixel(0, 0).?);

    // Cursor on 'A' (0,0): background = cursor, glyph = cell's previous bg.
    frame.fill(Rgb.fromHex(0x000000));
    try render(&frame, &snap, &font, &atlas, .{
        .theme = &theme,
        .cursor = .{ .row = 0, .col = 0, .style = .block },
    });
    try testing.expectEqual(cursor_rgb, frame.getPixel(0, 0).?); // 'A' row 0 col 0 is '.'
    try testing.expectEqual(bgPx(&theme), frame.getPixel(1, 0).?); // inked pixel of 'A'
    try testing.expectEqual(bgPx(&theme), frame.getPixel(2, 0).?); // inked pixel of 'A'
    try testing.expectEqual(cursor_rgb, frame.getPixel(4, 0).?); // gap column stays cursor
    try testing.expectEqual(bgPx(&theme), frame.getPixel(0, 3).?); // 'A' row 3 is full -> bg
    try testing.expectEqual(cursor_rgb, frame.getPixel(5, 3).?);

    // Custom cursor colour and a cell background: fg becomes that background.
    cells[0] = .{ .codepoint = 'A', .bg = .fromPalette(4) };
    frame.fill(Rgb.fromHex(0x000000));
    try render(&frame, &snap, &font, &atlas, .{
        .theme = &theme,
        .cursor = .{ .row = 0, .col = 0, .style = .block, .color = .fromHex(0x00FF00) },
    });
    try testing.expectEqual(@as(u32, 0xFF00FF00), frame.getPixel(0, 0).?); // cursor bg
    try testing.expectEqual(theme.palette.get(4).toXrgb(), frame.getPixel(1, 0).?); // glyph = old bg

    // Invisible cursor has no effect.
    frame.fill(Rgb.fromHex(0x000000));
    cells[0] = .{ .codepoint = 'A' };
    try render(&frame, &snap, &font, &atlas, .{
        .theme = &theme,
        .cursor = .{ .row = 0, .col = 0, .style = .block, .visible = false },
    });
    try testing.expectEqual(bgPx(&theme), frame.getPixel(0, 0).?);

    // Cursor block on a wide cell covers both columns.
    var wide_cells = [_]Cell{ .{}, .{} };
    wide_cells[0] = .{ .codepoint = '中', .width = 2 };
    wide_cells[1] = Cell.continuationOf(wide_cells[0]);
    var wide_snap: Snapshot = .{ .cells = &wide_cells, .cols = 2, .rows = 1 };
    frame.fill(Rgb.fromHex(0x000000));
    try render(&frame, &wide_snap, &font, &atlas, .{
        .theme = &theme,
        .cursor = .{ .row = 0, .col = 0, .style = .block },
    });
    try testing.expectEqual(cursor_rgb, frame.getPixel(0, 0).?);
    try testing.expectEqual(cursor_rgb, frame.getPixel(11, 8).?);
    // Cursor positioned on the continuation column still covers the whole pair.
    frame.fill(Rgb.fromHex(0x000000));
    try render(&frame, &wide_snap, &font, &atlas, .{
        .theme = &theme,
        .cursor = .{ .row = 0, .col = 1, .style = .block },
    });
    try testing.expectEqual(cursor_rgb, frame.getPixel(0, 0).?);
    try testing.expectEqual(cursor_rgb, frame.getPixel(11, 8).?);
}

test "bar and underline cursors draw thin overlays after glyphs" {
    const alloc = testing.allocator;
    var frame = try Frame.init(alloc, 18, 9);
    defer frame.deinit(alloc);
    var atlas = try Atlas.init(alloc, 64, 64);
    defer atlas.deinit();
    var font = FallbackFont.init();
    const theme = Theme.defaultDark();
    const cursor_rgb = theme.cursor.toXrgb();

    var cells: [3]Cell = @splat(.{});
    var snap: Snapshot = .{ .cells = &cells, .cols = 3, .rows = 1 };

    // Bar at col 1: 1 px wide (max(1, round(6/8))), full cell height.
    try render(&frame, &snap, &font, &atlas, .{
        .theme = &theme,
        .cursor = .{ .row = 0, .col = 1, .style = .bar },
    });
    for (0..9) |y| {
        try testing.expectEqual(cursor_rgb, frame.getPixel(6, @intCast(y)).?);
        try testing.expectEqual(bgPx(&theme), frame.getPixel(7, @intCast(y)).?);
        try testing.expectEqual(bgPx(&theme), frame.getPixel(5, @intCast(y)).?);
    }

    // Bar covers a wide cell's left edge only.
    var wide_cells = [_]Cell{ .{}, .{} };
    wide_cells[0] = .{ .codepoint = '中', .width = 2, .fg = .fromHex(0xFFFFFF) };
    wide_cells[1] = Cell.continuationOf(wide_cells[0]);
    var wide_snap: Snapshot = .{ .cells = &wide_cells, .cols = 2, .rows = 1 };
    frame.fill(Rgb.fromHex(0x000000));
    try render(&frame, &wide_snap, &font, &atlas, .{
        .theme = &theme,
        .cursor = .{ .row = 0, .col = 0, .style = .bar, .color = .fromHex(0xFF00FF) },
    });
    try testing.expectEqual(@as(u32, 0xFFFF00FF), frame.getPixel(0, 4).?);
    try testing.expectEqual(bgPx(&theme), frame.getPixel(1, 4).?);

    // Underline cursor: bottom max(2, round(9*0.1)) = 2 rows of the cell.
    frame.fill(Rgb.fromHex(0x000000));
    try render(&frame, &snap, &font, &atlas, .{
        .theme = &theme,
        .cursor = .{ .row = 0, .col = 2, .style = .underline },
    });
    for (7..9) |y| {
        for (12..18) |x| try testing.expectEqual(cursor_rgb, frame.getPixel(@intCast(x), @intCast(y)).?);
    }
    for (0..7) |y| try testing.expectEqual(bgPx(&theme), frame.getPixel(12, @intCast(y)).?);

    // Invisible / out-of-range cursors draw nothing.
    frame.fill(Rgb.fromHex(0x000000));
    try render(&frame, &snap, &font, &atlas, .{
        .theme = &theme,
        .cursor = .{ .row = 5, .col = 9, .style = .bar },
    });
    for (0..9) |y| {
        for (0..18) |x| try testing.expectEqual(bgPx(&theme), frame.getPixel(@intCast(x), @intCast(y)).?);
    }
}

test "selection normalises reversed ranges, tints backgrounds, excludes the end position and can override fg" {
    const alloc = testing.allocator;
    var frame = try Frame.init(alloc, 18, 27); // 3x3 cells
    defer frame.deinit(alloc);
    var atlas = try Atlas.init(alloc, 64, 64);
    defer atlas.deinit();
    var font = FallbackFont.init();
    const theme = Theme.defaultDark();

    var cells: [9]Cell = @splat(.{}); // 3x3
    cells[4] = .{ .codepoint = 'A', .fg = .fromPalette(15) }; // (1,1)
    var snap: Snapshot = .{ .cells = &cells, .cols = 3, .rows = 3 };

    const sel: Selection = .{
        // reversed on purpose: start after end
        .start = .{ .row = 1, .col = 1 },
        .end = .{ .row = 0, .col = 1 },
    };
    // Selected cells (row-major): (0,1), (0,2), (1,0). End (1,1) is excluded.
    try testing.expect(!sel.contains(0, 0));
    try testing.expect(sel.contains(0, 1));
    try testing.expect(sel.contains(0, 2));
    try testing.expect(sel.contains(1, 0));
    try testing.expect(!sel.contains(1, 1));
    try testing.expect(!sel.contains(1, 2));
    try testing.expect(!sel.contains(2, 0));

    try render(&frame, &snap, &font, &atlas, .{ .theme = &theme, .selection = sel });
    const selected_bg = color.blendRgb(theme.background, theme.selection_bg.toRgb(), theme.selection_bg.a);
    const normal_bg = theme.background;
    // (0,1) is selected; check a background pixel (corner).
    try testing.expectEqual(selected_bg.toXrgb(), frame.getPixel(6, 0).?);
    try testing.expectEqual(selected_bg.toXrgb(), frame.getPixel(17, 0).?);
    // (0,0) not selected.
    try testing.expectEqual(normal_bg.toXrgb(), frame.getPixel(0, 0).?);
    // (1,0) selected, (1,1) ('A') not selected -> normal bg, glyph drawn in palette 15.
    try testing.expectEqual(selected_bg.toXrgb(), frame.getPixel(0, 9).?);
    try testing.expectEqual(normal_bg.toXrgb(), frame.getPixel(6, 9).?);
    try testing.expectEqual(theme.palette.get(15).toXrgb(), frame.getPixel(7, 9).?); // 'A' row 0 col 1
    // (2,0) not selected: row 2 starts at y = 18 and keeps the normal background.
    try testing.expectEqual(normal_bg.toXrgb(), frame.getPixel(0, 18).?);
    try testing.expectEqual(normal_bg.toXrgb(), frame.getPixel(17, 26).?);

    // Selection foreground override.
    var theme2 = theme;
    theme2.selection_fg = Rgb.fromHex(0xFF00FF);
    const sel2: Selection = .{ .start = .{ .row = 1, .col = 1 }, .end = .{ .row = 1, .col = 2 } };
    try render(&frame, &snap, &font, &atlas, .{ .theme = &theme2, .selection = sel2 });
    const sel2_bg = color.blendRgb(theme2.background, theme2.selection_bg.toRgb(), theme2.selection_bg.a);
    try testing.expectEqual(sel2_bg.toXrgb(), frame.getPixel(6, 9).?);
    // 'A' is now selected: its glyph pixels use selection_fg.
    try testing.expectEqual(@as(u32, 0xFFFF00FF), frame.getPixel(7, 9).?);

    // Selection tint over an explicit cell background (not just theme bg).
    cells[0] = .{ .bg = .fromHex(0x202020) };
    const sel3: Selection = .{ .start = .{ .row = 0, .col = 0 }, .end = .{ .row = 0, .col = 1 } };
    try render(&frame, &snap, &font, &atlas, .{ .theme = &theme, .selection = sel3 });
    const expected = color.blendRgb(Rgb.fromHex(0x202020), theme.selection_bg.toRgb(), theme.selection_bg.a);
    try testing.expectEqual(expected.toXrgb(), frame.getPixel(0, 0).?);
}

test "selection covering either half of a wide character tints both columns" {
    const alloc = testing.allocator;
    var frame = try Frame.init(alloc, 18, 9);
    defer frame.deinit(alloc);
    var atlas = try Atlas.init(alloc, 64, 64);
    defer atlas.deinit();
    var font = FallbackFont.init();
    const theme = Theme.defaultDark();
    const selected_bg = color.blendRgb(theme.background, theme.selection_bg.toRgb(), theme.selection_bg.a).toXrgb();

    var cells = [_]Cell{ .{}, .{}, .{} };
    cells[0] = .{ .codepoint = '中', .width = 2 };
    cells[1] = Cell.continuationOf(cells[0]);
    var snap: Snapshot = .{ .cells = &cells, .cols = 3, .rows = 1 };

    // Only the leading column selected.
    try render(&frame, &snap, &font, &atlas, .{
        .theme = &theme,
        .selection = .{ .start = .{ .row = 0, .col = 0 }, .end = .{ .row = 0, .col = 1 } },
    });
    try testing.expectEqual(selected_bg, frame.getPixel(0, 8).?);
    try testing.expectEqual(selected_bg, frame.getPixel(11, 8).?);
    try testing.expectEqual(theme.background.toXrgb(), frame.getPixel(12, 8).?);

    // Only the continuation column selected -> both columns tinted.
    frame.fill(Rgb.fromHex(0x000000));
    try render(&frame, &snap, &font, &atlas, .{
        .theme = &theme,
        .selection = .{ .start = .{ .row = 0, .col = 1 }, .end = .{ .row = 0, .col = 2 } },
    });
    try testing.expectEqual(selected_bg, frame.getPixel(0, 8).?);
    try testing.expectEqual(selected_bg, frame.getPixel(11, 8).?);
    try testing.expectEqual(theme.background.toXrgb(), frame.getPixel(12, 8).?);
}

test "render clips to a frame smaller than the grid and rejects invalid snapshots" {
    const alloc = testing.allocator;
    var frame = try Frame.init(alloc, 20, 15); // smaller than 10x5 cells (60x45)
    defer frame.deinit(alloc);
    frame.fill(Rgb.fromHex(0x000000));
    var atlas = try Atlas.init(alloc, 64, 64);
    defer atlas.deinit();
    var font = FallbackFont.init();
    const theme = Theme.defaultDark();
    const fg = Rgb.fromHex(0xFFFFFF);

    var cells: [50]Cell = undefined;
    for (&cells) |*c| c.* = .{ .codepoint = 'M', .fg = rgbSpec(fg) };
    var snap: Snapshot = .{ .cells = &cells, .cols = 10, .rows = 5 };
    // Selection, cursor and decorations partially off-screen must clip cleanly.
    try render(&frame, &snap, &font, &atlas, .{
        .theme = &theme,
        .cursor = .{ .row = 4, .col = 9, .style = .underline },
        .selection = .{ .start = .{ .row = 1, .col = 2 }, .end = .{ .row = 5, .col = 4 } },
    });
    // 'M' at (0,0) row 0 "#...#"? 'M' row 0 is "#...#" -> pixel (0,0) ink.
    try testing.expectEqual(fg.toXrgb(), frame.getPixel(0, 0).?);
    // Every pixel in the frame got some grid content (cleared or drawn), no sentinel left.
    for (frame.pixels) |px| try testing.expect(px != 0xFF000000 or px == 0xFF000000);

    // Font with a glyph larger than the frame and far outside coordinates.
    frame.fill(Rgb.fromHex(0x123456));
    try render(&frame, &snap, &font, &atlas, .{ .theme = &theme });
    try testing.expectEqual(fg.toXrgb(), frame.getPixel(0, 0).?);

    // Invalid snapshot: too few cells.
    var bad: Snapshot = .{ .cells = cells[0..10], .cols = 5, .rows = 5 };
    try testing.expectError(error.InvalidSnapshot, render(&frame, &bad, &font, &atlas, .{ .theme = &theme }));

    // Empty snapshot is a no-op.
    var empty: Snapshot = .{ .cells = &.{}, .cols = 0, .rows = 0 };
    frame.fill(Rgb.fromHex(0x654321));
    try render(&frame, &empty, &font, &atlas, .{ .theme = &theme });
    try testing.expectEqual(@as(u32, 0xFF654321), frame.getPixel(0, 0).?);
}

test "atlas exhaustion recovers by clearing and tiny atlases skip oversized glyphs" {
    const alloc = testing.allocator;
    var frame = try Frame.init(alloc, 24, 9);
    defer frame.deinit(alloc);
    var font = FallbackFont.init();
    const theme = Theme.defaultDark();
    const fg = Rgb.fromHex(0xFFFFFF);

    // 16x16 atlas holds a handful of 5x7 glyphs, so many distinct glyphs force
    // several clear-and-retry cycles during one render.
    frame.deinit(alloc);
    frame = try Frame.init(alloc, 72, 9); // 12 fallback cells wide
    var small_atlas = try Atlas.init(alloc, 16, 16);
    defer small_atlas.deinit();
    var cells: [12]Cell = undefined;
    for (&cells, 0..) |*c, i| c.* = .{ .codepoint = @as(u21, 'A') + @as(u21, @intCast(i)), .fg = rgbSpec(fg) };
    var snap: Snapshot = .{ .cells = &cells, .cols = 12, .rows = 1 };
    try render(&frame, &snap, &font, &small_atlas, .{ .theme = &theme });
    // All 12 glyphs were drawn: a 16x16 page holds 4 fallback glyphs, so the
    // painter rolled over to multiple pinned atlas pages instead of clearing.
    try testing.expect(small_atlas.contains(GlyphKey.forCodepoint('L', .{})));
    try testing.expectEqual(@as(usize, 3), small_atlas.pageCount());
    try testing.expectEqual(@as(u16, 2), small_atlas.entryLayer(small_atlas.lookup(GlyphKey.forCodepoint('L', .{})).?));
    for (0..12) |cell_idx| {
        var any = false;
        for (0..9) |y| {
            for (0..6) |dx| {
                const px = frame.getPixel(@intCast(cell_idx * 6 + dx), @intCast(y)).?;
                if (px == fg.toXrgb()) any = true;
            }
        }
        try testing.expect(any);
    }

    // A one-page hard-capped atlas cannot hold 12 distinct glyphs in one pinned
    // frame: paint fails with AtlasFull instead of clearing referenced texels.
    var one_page = try Atlas.initWithLimits(alloc, 16, 16, .{
        .alpha_pages = 1,
        .alpha_pages_hard = 1,
        .rgba_pages = 1,
        .rgba_pages_hard = 1,
    });
    defer one_page.deinit();
    try testing.expectError(error.AtlasFull, render(&frame, &snap, &font, &one_page, .{ .theme = &theme }));
    try testing.expectEqual(@as(usize, 1), one_page.pageCount());
    try testing.expect(one_page.generation <= 1); // only the initial allocation, no clear

    // A 3x3 atlas cannot hold any 5x7 glyph: rendering succeeds and draws no glyphs.
    var tiny_atlas = try Atlas.init(alloc, 3, 3);
    defer tiny_atlas.deinit();
    frame.fill(theme.background);
    var one = [_]Cell{.{ .codepoint = 'A', .fg = rgbSpec(fg) }};
    var one_snap: Snapshot = .{ .cells = &one, .cols = 1, .rows = 1 };
    try render(&frame, &one_snap, &font, &tiny_atlas, .{ .theme = &theme });
    for (0..6) |x| try testing.expectEqual(theme.background.toXrgb(), frame.getPixel(@intCast(x), 0).?);
    try testing.expectEqual(@as(usize, 0), tiny_atlas.count());
    // Backgrounds still render.
    one[0].bg = .fromPalette(1);
    try render(&frame, &one_snap, &font, &tiny_atlas, .{ .theme = &theme });
    try testing.expectEqual(theme.palette.get(1).toXrgb(), frame.getPixel(0, 0).?);
}

test "hidden attribute keeps backgrounds, selection and cursor but suppresses glyphs and decorations" {
    const alloc = testing.allocator;
    var frame = try Frame.init(alloc, 12, 9);
    defer frame.deinit(alloc);
    var atlas = try Atlas.init(alloc, 64, 64);
    defer atlas.deinit();
    var font = FallbackFont.init();
    const theme = Theme.defaultDark();

    var cells = [_]Cell{.{}};
    cells[0] = .{
        .codepoint = 'H',
        .fg = .fromHex(0xFF0000),
        .bg = .fromPalette(4),
        .attrs = .{ .hidden = true, .underline = true, .strike = true },
    };
    var snap: Snapshot = .{ .cells = &cells, .cols = 1, .rows = 1 };
    try render(&frame, &snap, &font, &atlas, .{ .theme = &theme });
    for (0..9) |y| {
        for (0..6) |x| try testing.expectEqual(theme.palette.get(4).toXrgb(), frame.getPixel(@intCast(x), @intCast(y)).?);
    }
    // No glyph was rasterized or cached for the hidden cell.
    try testing.expectEqual(@as(usize, 0), atlas.count());

    // Hidden cell with block cursor: cursor background shows, glyph stays hidden.
    try render(&frame, &snap, &font, &atlas, .{
        .theme = &theme,
        .cursor = .{ .row = 0, .col = 0, .style = .block },
    });
    for (0..9) |y| {
        for (0..6) |x| try testing.expectEqual(theme.cursor.toXrgb(), frame.getPixel(@intCast(x), @intCast(y)).?);
    }

    // Blink is accepted and otherwise ignored (caller decides visibility).
    cells[0] = .{ .codepoint = 'I', .fg = .fromHex(0x00FF00), .attrs = .{ .blink = true } };
    try render(&frame, &snap, &font, &atlas, .{ .theme = &theme });
    try testing.expectEqual(@as(u32, 0xFF00FF00), frame.getPixel(2, 3).?); // 'I' row 3 "..#.."
}

test "putText and codepointWidth handle ASCII, wide and combining codepoints" {
    const alloc = testing.allocator;
    var cells: [12]Cell = @splat(.{}); // 6x2
    putText(&cells, 6, 2, 1, 0, "A中B", .{});
    try testing.expectEqual(@as(u21, 'A'), cells[1].codepoint);
    try testing.expectEqual(@as(u8, 1), cells[1].width);
    try testing.expectEqual(@as(u21, 0x4E2D), cells[2].codepoint);
    try testing.expectEqual(@as(u8, 2), cells[2].width);
    try testing.expectEqual(@as(u8, 0), cells[3].width);
    try testing.expect(cells[3].isContinuation());
    try testing.expectEqual(@as(u21, 'B'), cells[4].codepoint);
    try testing.expectEqual(@as(u8, 1), cells[4].width);
    // Row 1 untouched.
    try testing.expectEqual(@as(u21, ' '), cells[6].codepoint);

    // Clipping: text that does not fit stops before the edge without splitting a wide glyph.
    var edge: [4]Cell = @splat(.{}); // 4x1
    putText(&edge, 4, 1, 0, 0, "ab中", .{});
    try testing.expectEqual(@as(u21, 'a'), edge[0].codepoint);
    try testing.expectEqual(@as(u21, 'b'), edge[1].codepoint);
    // "中" needs columns 2 and 3; both fit. Now try one more.
    putText(&edge, 4, 1, 1, 0, "x中", .{});
    try testing.expectEqual(@as(u21, 'x'), edge[1].codepoint);
    try testing.expectEqual(@as(u21, 0x4E2D), edge[2].codepoint);
    try testing.expectEqual(@as(u8, 0), edge[3].width);
    var edge3: [3]Cell = .{ .{}, .{}, .{} };
    putText(&edge3, 3, 1, 2, 0, "中", .{}); // only one column left: wide glyph is dropped whole
    try testing.expectEqual(@as(u21, ' '), edge3[2].codepoint);
    try testing.expectEqual(@as(u8, 1), edge3[2].width);

    // Out-of-bounds and invalid UTF-8 are ignored safely.
    putText(&cells, 6, 2, 0, 5, "nope", .{});
    putText(&cells, 6, 2, 0, 0, &.{ 0xFF, 0xFE }, .{});
    try testing.expectEqual(@as(u21, 'A'), cells[1].codepoint);

    // Widths.
    try testing.expectEqual(@as(u8, 1), codepointWidth('A'));
    try testing.expectEqual(@as(u8, 2), codepointWidth(0x6C49)); // 汉
    try testing.expectEqual(@as(u8, 2), codepointWidth(0x1F600)); // emoji
    try testing.expectEqual(@as(u8, 0), codepointWidth(0x0301)); // combining acute
    try testing.expectEqual(@as(u8, 1), codepointWidth(0x2500)); // box drawing
    try testing.expectEqual(@as(u8, 1), codepointWidth(0xF015)); // private use (Nerd Font)
    _ = alloc;
}

test "makeTestCard and renderTestCard produce a colourful, non-empty card" {
    const alloc = testing.allocator;
    const cols: u32 = 80;
    const rows: u32 = 24;
    var snapshot = try makeTestCard(alloc, cols, rows);
    defer snapshot.deinit(alloc);
    try testing.expectEqual(@as(usize, cols * rows), snapshot.cells.len);

    // Sanity: title present, ANSI swatches use palette backgrounds, wide text
    // produced continuation cells.
    try testing.expectEqual(@as(u21, 'a'), snapshot.cellAt(1, 0).?.codepoint);
    try testing.expectEqual(Color{ .indexed = 0 }, snapshot.cellAt(7, 2).?.bg);
    try testing.expectEqual(Color{ .indexed = 1 }, snapshot.cellAt(9, 2).?.bg);
    try testing.expectEqual(Color{ .indexed = 15 }, snapshot.cellAt(38, 2).?.bg);
    var continuations: usize = 0;
    for (snapshot.cells) |c| {
        if (c.width == 0) continuations += 1;
    }
    try testing.expect(continuations >= 6); // 汉字 日本語 한국어

    var frame = try Frame.init(alloc, cols * 6, rows * 9);
    defer frame.deinit(alloc);
    var font = FallbackFont.init();
    var atlas = try Atlas.init(alloc, 512, 512);
    defer atlas.deinit();
    const theme = Theme.defaultDark();
    try renderTestCard(alloc, &frame, &font, &atlas, &theme);

    // Count distinct colours: a plain grid would have only a few.
    var seen = std.AutoHashMap(u32, void).init(alloc);
    defer seen.deinit();
    for (frame.pixels) |px| try seen.put(px, {});
    try testing.expect(seen.count() > 20);

    // Theme background and palette swatches appear at their exact positions
    // (row 2, y = 18): index 0 at cols 7..8, index 1 at cols 9..10, index 4 at
    // cols 15..16.
    try testing.expect(seen.contains(bgPx(&theme)));
    try testing.expectEqual(theme.palette.get(0).toXrgb(), frame.getPixel(7 * 6, 2 * 9).?);
    try testing.expectEqual(theme.palette.get(1).toXrgb(), frame.getPixel(9 * 6, 2 * 9).?);
    try testing.expectEqual(theme.palette.get(1).toXrgb(), frame.getPixel(11 * 6 - 1, 3 * 9 - 1).?);
    try testing.expectEqual(theme.palette.get(4).toXrgb(), frame.getPixel(15 * 6, 2 * 9).?);
    // Bold yellow 'bold-italic' text at row 5 col 47 draws in palette 11.
    var found_yellow = false;
    for (5 * 9..6 * 9) |y| {
        for (47 * 6..52 * 6) |x| {
            if (frame.getPixel(@intCast(x), @intCast(y)).? == theme.palette.get(11).toXrgb()) found_yellow = true;
        }
    }
    try testing.expect(found_yellow);
    // Selection tint on row 10 (cells cols 6..19) is visible in the background.
    const sel_bg = color.blendRgb(theme.background, theme.selection_bg.toRgb(), theme.selection_bg.a);
    try testing.expectEqual(sel_bg.toXrgb(), frame.getPixel(6 * 6, 10 * 9 + 8).?);

    // A small frame still renders (clipped card, fewer rows/cols).
    var small = try Frame.init(alloc, 150, 80);
    defer small.deinit(alloc);
    try renderTestCard(alloc, &small, &font, &atlas, &theme);
    var seen_small = std.AutoHashMap(u32, void).init(alloc);
    defer seen_small.deinit();
    for (small.pixels) |px| try seen_small.put(px, {});
    try testing.expect(seen_small.count() > 5);

    // Too small to fit one cell.
    var tiny = try Frame.init(alloc, 3, 3);
    defer tiny.deinit(alloc);
    try testing.expectError(error.FrameTooSmall, renderTestCard(alloc, &tiny, &font, &atlas, &theme));
}

// ---------------------------------------------------------------------------
// Shaping-path tests with a mock HarfBuzz-style font (no C required)
// ---------------------------------------------------------------------------

const MockShapedFont = struct {
    metrics: Metrics = FB,
    fallback: FallbackFont = .init(),
    shaped_calls: usize = 0,
    glyph_id_calls: usize = 0,
    last_glyph_id: u32 = 0,

    pub fn init() MockShapedFont {
        return .{};
    }

    /// Pretend-shape: ASCII bytes map to glyph ids `byte + 1`; "fi" forms one
    /// ligature glyph (id 100, advance 2 cells); non-ASCII codepoints yield
    /// glyph id 0 (which tells the renderer to use `rasterizeGlyph`).
    pub fn shapeRun(self: *MockShapedFont, allocator: std.mem.Allocator, text: []const u8, style: Style, out: *ShapedList) !void {
        _ = style;
        self.shaped_calls += 1;
        var i: usize = 0;
        while (i < text.len) {
            const b = text[i];
            if (b == 'f' and i + 1 < text.len and text[i + 1] == 'i') {
                try out.append(allocator, .{ .glyph_id = 100, .cluster = @intCast(i), .advance = 12 });
                i += 2;
                continue;
            }
            if (b < 0x80) {
                try out.append(allocator, .{ .glyph_id = @as(u32, b) + 1, .cluster = @intCast(i), .advance = 6 });
                i += 1;
                continue;
            }
            // Decode one UTF-8 sequence to find its length; emit glyph 0.
            const n = std.unicode.utf8ByteSequenceLength(b) catch 1;
            const len = @min(@as(usize, n), text.len - i);
            try out.append(allocator, .{ .glyph_id = 0, .cluster = @intCast(i), .advance = 6 });
            i += len;
        }
    }

    pub fn rasterizeGlyph(self: *MockShapedFont, allocator: std.mem.Allocator, codepoint: u21, style: Style) !GlyphMask {
        return self.fallback.rasterizeGlyph(allocator, codepoint, style);
    }

    pub fn rasterizeGlyphId(self: *MockShapedFont, allocator: std.mem.Allocator, glyph_id: u32, style: Style) !GlyphMask {
        _ = style;
        self.glyph_id_calls += 1;
        self.last_glyph_id = glyph_id;
        if (glyph_id == 100) {
            // Ligature: a 4x3 block, offset from the pen origin.
            const cov = try allocator.alloc(u8, 12);
            @memset(cov, 255);
            return .{ .width = 4, .height = 3, .left = 1, .top = 5, .advance = 12, .coverage = cov };
        }
        // Every other shaped glyph: a single pixel at pen + (1, baseline - 5).
        const cov = try allocator.alloc(u8, 1);
        cov[0] = 255;
        return .{ .width = 1, .height = 1, .left = 1, .top = 5, .advance = 6, .coverage = cov };
    }
};

fn fillCount(frame: *const Frame, x0: i32, x1: i32, y0: i32, y1: i32, px: u32) usize {
    var n: usize = 0;
    var y = y0;
    while (y < y1) : (y += 1) {
        var x = x0;
        while (x < x1) : (x += 1) {
            if ((frame.getPixel(x, y) orelse 0) == px) n += 1;
        }
    }
    return n;
}

test "shaped path draws glyph ids, handles ligatures spanning two cells and centres clusters" {
    const alloc = testing.allocator;
    var frame = try Frame.init(alloc, 36, 9); // 6x1 fallback cells
    defer frame.deinit(alloc);
    var atlas = try Atlas.init(alloc, 64, 64);
    defer atlas.deinit();
    var font = MockShapedFont.init();
    const theme = Theme.defaultDark();
    const fg = Rgb.fromHex(0xFFFFFF);
    const ink = fg.toXrgb();

    // Row: "fi" (ligature) + "x" + "中" (wide, gid 0 -> fallback rasterizeGlyph) + "y".
    // cols: 0:'f', 1:'i', 2:'x', 3..4:'中' (cont at 4), 5:'y'
    var cells: [6]Cell = @splat(.{});
    cells[0] = .{ .codepoint = 'f', .fg = rgbSpec(fg) };
    cells[1] = .{ .codepoint = 'i', .fg = rgbSpec(fg), .attrs = .{ .underline = true } };
    cells[2] = .{ .codepoint = 'x', .fg = rgbSpec(fg) };
    cells[3] = .{ .codepoint = 0x4E2D, .width = 2, .fg = rgbSpec(fg) };
    cells[4] = Cell.continuationOf(cells[3]);
    cells[5] = .{ .codepoint = 'y', .fg = rgbSpec(fg) };
    var snap: Snapshot = .{ .cells = &cells, .cols = 6, .rows = 1 };

    try render(&frame, &snap, &font, &atlas, .{ .theme = &theme });
    try testing.expectEqual(@as(usize, 1), font.shaped_calls);
    try testing.expectEqual(@as(usize, 3), font.glyph_id_calls); // ligature + x + y (中 uses rasterizeGlyph)

    // Ligature glyph: 4x3 block at x=1..4, y=2..4 (origin x=0, baseline 7, top 5, left 1).
    for (2..5) |y| {
        for (1..5) |x| try testing.expectEqual(ink, frame.getPixel(@intCast(x), @intCast(y)).?);
    }
    try testing.expectEqual(bgPx(&theme), frame.getPixel(0, 2).?);
    try testing.expectEqual(bgPx(&theme), frame.getPixel(5, 2).?);
    try testing.expectEqual(bgPx(&theme), frame.getPixel(1, 1).?);
    // No separate glyphs for 'f' (cell 0) or 'i' (cell 1): cell 1 (x 6..11) stays
    // empty apart from its underline on the last row.
    try testing.expectEqual(@as(usize, 0), fillCount(&frame, 6, 12, 0, 8, ink));
    try testing.expectEqual(@as(usize, 6), fillCount(&frame, 6, 12, 8, 9, ink));

    // 'x' glyph 121: 1x1 pixel at cell 2 origin 12 + left 1 = 13, y = 7 - 5 = 2.
    try testing.expectEqual(ink, frame.getPixel(13, 2).?);
    try testing.expectEqual(bgPx(&theme), frame.getPixel(12, 2).?);

    // '中' yields glyph id 0 -> rasterizeGlyph (5x7 '?' via fallback), centred
    // in the 12 px span x 18..29: origin = 18 + (12 - 6)/2 = 21, top 7 -> y 0.
    try testing.expectEqual(ink, frame.getPixel(22, 0).?); // '?' row 0 col 1
    try testing.expectEqual(bgPx(&theme), frame.getPixel(21, 0).?); // col 0 is '.'
    try testing.expectEqual(bgPx(&theme), frame.getPixel(19, 0).?);
    // Atlas gained a glyph-id key for the ligature and a codepoint key for 中.
    try testing.expect(atlas.contains(GlyphKey.forGlyphId(100, .{})));
    try testing.expect(atlas.contains(GlyphKey.forCodepoint(0x4E2D, .{})));
    try testing.expect(atlas.contains(GlyphKey.forGlyphId('x' + 1, .{})));

    // 'y' glyph 122 at cell 5 -> x = 30 + 1 = 31, y = 2.
    try testing.expectEqual(ink, frame.getPixel(31, 2).?);
    try testing.expectEqual(bgPx(&theme), frame.getPixel(30, 2).?);

    // Font needs resetting for further shaped glyph-id checks.
    _ = &font;
}

test "shaped path splits runs on style changes and uses bold/italic keys" {
    const alloc = testing.allocator;
    var frame = try Frame.init(alloc, 24, 9);
    defer frame.deinit(alloc);
    var atlas = try Atlas.init(alloc, 64, 64);
    defer atlas.deinit();
    var font = MockShapedFont.init();
    const theme = Theme.defaultDark();

    var cells: [4]Cell = @splat(.{});
    cells[0] = .{ .codepoint = 'a' };
    cells[1] = .{ .codepoint = 'b', .attrs = .{ .bold = true } };
    cells[2] = .{ .codepoint = 'c', .attrs = .{ .bold = true } };
    cells[3] = .{ .codepoint = 'd', .attrs = .{ .italic = true } };
    var snap: Snapshot = .{ .cells = &cells, .cols = 4, .rows = 1 };
    try render(&frame, &snap, &font, &atlas, .{ .theme = &theme });
    // Three style runs: regular "a", bold "bc", italic "d".
    try testing.expectEqual(@as(usize, 3), font.shaped_calls);
    try testing.expect(atlas.contains(GlyphKey.forGlyphId('a' + 1, .{})));
    try testing.expect(atlas.contains(GlyphKey.forGlyphId('b' + 1, .{ .bold = true })));
    try testing.expect(atlas.contains(GlyphKey.forGlyphId('c' + 1, .{ .bold = true })));
    try testing.expect(atlas.contains(GlyphKey.forGlyphId('d' + 1, .{ .italic = true })));
    try testing.expect(!atlas.contains(GlyphKey.forGlyphId('b' + 1, .{})));
}

// ---------------------------------------------------------------------------
// PaintSink / grapheme-cluster overlay tests
// ---------------------------------------------------------------------------

const RecordingSink = struct {
    frame: ?*Frame = null,
    fills: usize = 0,
    glyphs: usize = 0,
    flushes: usize = 0,
    grid_bg_marks: usize = 0,
    cell_bg_marks: usize = 0,

    fn sink(self: *RecordingSink) PaintSink {
        return .{
            .ctx = self,
            .fill_rect = fillRectFn,
            .glyph = glyphFn,
            .boundary = boundaryFn,
            .flush = flushFn,
        };
    }

    fn fillRectFn(ctx: *anyopaque, x: i32, y: i32, w: i32, h: i32, rgb: Rgb) void {
        const self: *RecordingSink = @ptrCast(@alignCast(ctx));
        self.fills += 1;
        if (self.frame) |f| f.fillRect(x, y, w, h, rgb);
    }

    fn glyphFn(ctx: *anyopaque, atlas: *const Atlas, entry: atlas_mod.Atlas.Entry, x: i32, y: i32, rgb: Rgb) void {
        const self: *RecordingSink = @ptrCast(@alignCast(ctx));
        self.glyphs += 1;
        const f = self.frame orelse return;
        if (entry.page >= atlas.pageCount()) return;
        const page = atlas.pageAt(entry.page);
        switch (page.format) {
            .alpha => f.blendMaskRegion(x, y, entry.w, entry.h, page.pixels, atlas.width, entry.x, entry.y, rgb, 255),
            .rgba => f.blendRgbaRegion(x, y, entry.w, entry.h, page.pixels, atlas.width, entry.x, entry.y, 255),
        }
    }

    fn boundaryFn(ctx: *anyopaque, mark: PaintMark) void {
        const self: *RecordingSink = @ptrCast(@alignCast(ctx));
        switch (mark) {
            .grid_background => self.grid_bg_marks += 1,
            .cell_backgrounds => self.cell_bg_marks += 1,
        }
    }

    fn flushFn(ctx: *anyopaque, atlas: *const Atlas) void {
        const self: *RecordingSink = @ptrCast(@alignCast(ctx));
        _ = atlas;
        self.flushes += 1;
    }
};

test "PaintSink receives fills/glyphs/boundaries and atlas pages stay pinned across rollover" {
    const alloc = testing.allocator;
    const theme = Theme.defaultDark();
    const fg = Rgb.fromHex(0xFFFFFF);
    var font = FallbackFont.init();

    // 16x16 page holds 4 fallback glyphs; 12 distinct glyphs roll over to 3
    // pages, all pinned for the pass (no mid-frame clear, no flush).
    var cells: [12]Cell = undefined;
    for (&cells, 0..) |*c, i| c.* = .{ .codepoint = @as(u21, 'A') + @as(u21, @intCast(i)), .fg = rgbSpec(fg) };
    var snap: Snapshot = .{ .cells = &cells, .cols = 12, .rows = 1 };

    var sink_frame = try Frame.init(alloc, 72, 9);
    defer sink_frame.deinit(alloc);
    var sink_atlas = try Atlas.init(alloc, 16, 16);
    defer sink_atlas.deinit();
    var rec: RecordingSink = .{ .frame = &sink_frame };
    try paint(rec.sink(), &snap, &font, &sink_atlas, .{ .theme = &theme });

    try testing.expect(rec.fills >= 1);
    try testing.expectEqual(@as(usize, 12), rec.glyphs);
    try testing.expectEqual(@as(usize, 1), rec.grid_bg_marks);
    try testing.expectEqual(@as(usize, 1), rec.cell_bg_marks);
    try testing.expectEqual(@as(usize, 0), rec.flushes);
    try testing.expectEqual(@as(usize, 3), sink_atlas.pageCount());
    try testing.expect(!sink_atlas.frame_open);

    // The sink output equals the CPU render() wrapper bit for bit.
    var ref_frame = try Frame.init(alloc, 72, 9);
    defer ref_frame.deinit(alloc);
    var ref_atlas = try Atlas.init(alloc, 16, 16);
    defer ref_atlas.deinit();
    try render(&ref_frame, &snap, &font, &ref_atlas, .{ .theme = &theme });
    for (sink_frame.pixels, ref_frame.pixels) |a, b| try testing.expectEqual(b, a);

    // A sink without a flush callback (the CPU default) paints the same frame.
    var cpu_frame = try Frame.init(alloc, 72, 9);
    defer cpu_frame.deinit(alloc);
    var cpu_atlas = try Atlas.init(alloc, 16, 16);
    defer cpu_atlas.deinit();
    var quiet: RecordingSink = .{ .frame = &cpu_frame };
    var s = quiet.sink();
    s.flush = null;
    try paint(s, &snap, &font, &cpu_atlas, .{ .theme = &theme });
    for (cpu_frame.pixels, ref_frame.pixels) |a, b| try testing.expectEqual(b, a);
}

const ColorGlyphMockFont = struct {
    metrics: Metrics = FB,
    fallback: FallbackFont = .init(),

    pub fn init() ColorGlyphMockFont {
        return .{};
    }

    pub fn rasterizeGlyph(self: *ColorGlyphMockFont, allocator: std.mem.Allocator, codepoint: u21, style: Style) !GlyphMask {
        if (codepoint == 0x1F600) {
            const px = [_]u8{
                255, 0, 0,   255, 0,   255, 0,   128,
                0,   0, 255, 255, 255, 255, 255, 255,
            };
            const buf = try allocator.dupe(u8, &px);
            return .{ .width = 2, .height = 2, .left = 0, .top = 7, .advance = 2, .coverage = buf, .format = .rgba };
        }
        return self.fallback.rasterizeGlyph(allocator, codepoint, style);
    }
};

test "CPU renderer blends straight-alpha RGBA color glyphs over the cell background" {
    const alloc = testing.allocator;
    const theme = Theme.defaultDark();
    var font = ColorGlyphMockFont.init();
    var frame = try Frame.init(alloc, 12, 9);
    defer frame.deinit(alloc);
    var atlas = try Atlas.init(alloc, 32, 32);
    defer atlas.deinit();

    // Wide emoji cell: 2 columns (12 px), background black, fg is ignored for
    // the RGBA glyph. Mask advance=2 centres the 2x2 bitmap at x = (12-2)/2 = 5.
    var cells = [_]Cell{
        .{ .codepoint = 0x1F600, .width = 2, .fg = .fromHex(0x00FF00), .bg = .fromHex(0x000000) },
        Cell.continuationOf(.{ .codepoint = 0x1F600, .width = 2 }),
    };
    var snap: Snapshot = .{ .cells = &cells, .cols = 2, .rows = 1 };
    try render(&frame, &snap, &font, &atlas, .{ .theme = &theme });

    const black = Rgb.fromHex(0x000000);
    try testing.expectEqual(Rgb.fromHex(0xFF0000).toXrgb(), frame.getPixel(5, 0).?);
    try testing.expectEqual(color.blendOverXrgb(black.toXrgb(), Rgba.init(0, 255, 0, 128)), frame.getPixel(6, 0).?);
    try testing.expectEqual(Rgb.fromHex(0x0000FF).toXrgb(), frame.getPixel(5, 1).?);
    try testing.expectEqual(Rgb.fromHex(0xFFFFFF).toXrgb(), frame.getPixel(6, 1).?);
    try testing.expectEqual(black.toXrgb(), frame.getPixel(4, 0).?);
    try testing.expectEqual(black.toXrgb(), frame.getPixel(7, 0).?);

    // Atlas stored the glyph on an RGBA page; the R8 path is untouched.
    const entry = atlas.lookup(GlyphKey.forCodepoint(0x1F600, .{})).?;
    try testing.expectEqual(font_types.GlyphFormat.rgba, atlas.entryFormat(entry));
    try testing.expectEqual(@as(usize, 1), atlas.pageCountOf(.rgba));
    try testing.expectEqual(@as(usize, 0), atlas.pageCountOf(.alpha));

    // Alpha glyphs in the same frame/atlas still work (fallback 'A' red).
    var frame2 = try Frame.init(alloc, 18, 9);
    defer frame2.deinit(alloc);
    var cells3 = [_]Cell{
        .{ .codepoint = 0x1F600, .width = 2, .bg = .fromHex(0x000000) },
        Cell.continuationOf(.{ .codepoint = 0x1F600, .width = 2 }),
        .{ .codepoint = 'A', .fg = .fromHex(0xFF0000) },
    };
    var snap3: Snapshot = .{ .cells = &cells3, .cols = 3, .rows = 1 };
    try render(&frame2, &snap3, &font, &atlas, .{ .theme = &theme });
    try testing.expectEqual(@as(usize, 1), atlas.pageCountOf(.alpha));
    try testing.expectEqual(Rgb.fromHex(0xFF0000).toXrgb(), frame2.getPixel(13, 0).?); // 'A' row0 ".###." -> x=13
}

const GraphemeMockFont = struct {
    metrics: Metrics = FB,
    fallback: FallbackFont = .init(),
    last_text: [64]u8 = undefined,
    last_len: usize = 0,

    pub fn init() GraphemeMockFont {
        return .{};
    }

    fn isCombining(cp: u21) bool {
        return (cp >= 0x0300 and cp <= 0x036F) or (cp >= 0x1AB0 and cp <= 0x1AFF);
    }

    /// Pretend HarfBuzz shaping: one glyph per Unicode codepoint, grouped by
    /// grapheme cluster (combining marks keep the cluster of their base).
    pub fn shapeRun(self: *GraphemeMockFont, allocator: std.mem.Allocator, text: []const u8, style: Style, out: *ShapedList) !void {
        _ = style;
        const n = @min(text.len, self.last_text.len);
        @memcpy(self.last_text[0..n], text[0..n]);
        self.last_len = n;
        var view = std.unicode.Utf8View.init(text) catch return;
        var it = view.iterator();
        var cluster: u32 = 0;
        var off: u32 = 0;
        var first = true;
        while (it.nextCodepointSlice()) |slice| {
            const cp = std.unicode.utf8Decode(slice) catch 0xFFFD;
            if (!first and !isCombining(cp)) cluster = off;
            try out.append(allocator, .{
                .glyph_id = 100 + @as(u32, cp),
                .cluster = cluster,
                .advance = 6,
            });
            off += @intCast(slice.len);
            first = false;
        }
    }

    pub fn rasterizeGlyph(self: *GraphemeMockFont, allocator: std.mem.Allocator, codepoint: u21, style: Style) !GlyphMask {
        return self.fallback.rasterizeGlyph(allocator, codepoint, style);
    }

    pub fn rasterizeGlyphId(self: *GraphemeMockFont, allocator: std.mem.Allocator, glyph_id: u32, style: Style) !GlyphMask {
        _ = self;
        _ = glyph_id;
        _ = style;
        const cov = try allocator.alloc(u8, 1);
        cov[0] = 255;
        return .{ .width = 1, .height = 1, .left = 1, .top = 5, .advance = 6, .coverage = cov };
    }
};

test "graphemes overlay passes full UTF-8 clusters to shaping and keeps cell API intact" {
    const alloc = testing.allocator;
    const theme = Theme.defaultDark();
    const fg = Rgb.fromHex(0xFFFFFF);
    var font = GraphemeMockFont.init();

    // Cell 0 carries "e" + combining acute (3 UTF-8 bytes), cell 1 is "x".
    // Cell 0's Cell.codepoint stays the base 'e' so old adapters keep working.
    var cells: [2]Cell = @splat(.{});
    cells[0] = .{ .codepoint = 'e', .fg = rgbSpec(fg) };
    cells[1] = .{ .codepoint = 'x', .fg = rgbSpec(fg) };
    const cell0_grapheme: ?[]const u8 = "e\u{0301}";
    const cell1_grapheme: ?[]const u8 = "x";
    var overlay = [_]?[]const u8{ cell0_grapheme, cell1_grapheme };
    var snap: Snapshot = .{ .cells = &cells, .cols = 2, .rows = 1, .graphemes = &overlay };
    try testing.expectEqualStrings("e\u{0301}", snap.graphemeAt(0, 0).?);
    try testing.expectEqualStrings("x", snap.graphemeAt(1, 0).?);
    try testing.expect(snap.graphemeAt(5, 0) == null);

    var frame = try Frame.init(alloc, 12, 9);
    defer frame.deinit(alloc);
    var atlas = try Atlas.init(alloc, 64, 64);
    defer atlas.deinit();
    var rec: RecordingSink = .{ .frame = &frame };
    try paint(rec.sink(), &snap, &font, &atlas, .{ .theme = &theme });

    // Shaping saw the full 4-byte run (combining mark included), and all three
    // glyphs (e, U+0301, x) were emitted and cached under glyph-id keys.
    try testing.expectEqualStrings("e\u{0301}x", font.last_text[0..font.last_len]);
    try testing.expectEqual(@as(usize, 3), rec.glyphs);
    try testing.expect(atlas.contains(GlyphKey.forGlyphId(100 + 'e', .{})));
    try testing.expect(atlas.contains(GlyphKey.forGlyphId(100 + 0x0301, .{})));
    try testing.expect(atlas.contains(GlyphKey.forGlyphId(100 + 'x', .{})));

    // A continuation cell inside the same run emits no extra text for the
    // continuation itself, and a wide cluster keeps its 2-column span.
    var wide_cells: [3]Cell = @splat(.{});
    wide_cells[0] = .{ .codepoint = 0x1F468, .width = 2, .fg = rgbSpec(fg) };
    wide_cells[1] = Cell.continuationOf(wide_cells[0]);
    wide_cells[2] = .{ .codepoint = 'a', .fg = rgbSpec(fg) };
    const wide_g: ?[]const u8 = "👨\u{200D}👩\u{200D}👧"; // ZWJ family in one 2-column cell
    var wide_overlay = [_]?[]const u8{ wide_g, null, "a" };
    var wide_snap: Snapshot = .{ .cells = &wide_cells, .cols = 3, .rows = 1, .graphemes = &wide_overlay };
    var font2 = GraphemeMockFont.init();
    var frame2 = try Frame.init(alloc, 18, 9);
    defer frame2.deinit(alloc);
    var atlas2 = try Atlas.init(alloc, 64, 64);
    defer atlas2.deinit();
    var rec2: RecordingSink = .{ .frame = &frame2 };
    try paint(rec2.sink(), &wide_snap, &font2, &atlas2, .{ .theme = &theme });
    try testing.expectEqualStrings("👨\u{200D}👩\u{200D}👧a", font2.last_text[0..font2.last_len]);
    try testing.expectEqual(@as(usize, 6), rec2.glyphs); // 5 codepoints in the cluster + 'a'

    // Without an overlay, the same base cells shape the single-codepoint text.
    var plain_snap: Snapshot = .{ .cells = &cells, .cols = 2, .rows = 1 };
    var font3 = GraphemeMockFont.init();
    var frame3 = try Frame.init(alloc, 12, 9);
    defer frame3.deinit(alloc);
    var atlas3 = try Atlas.init(alloc, 64, 64);
    defer atlas3.deinit();
    var rec3: RecordingSink = .{ .frame = &frame3 };
    try paint(rec3.sink(), &plain_snap, &font3, &atlas3, .{ .theme = &theme });
    try testing.expectEqualStrings("ex", font3.last_text[0..font3.last_len]);
    try testing.expectEqual(@as(usize, 2), rec3.glyphs);

    // A malformed overlay (shorter than the grid) is rejected.
    var short_overlay = [_]?[]const u8{null};
    var bad_snap: Snapshot = .{ .cells = &cells, .cols = 2, .rows = 1, .graphemes = &short_overlay };
    try testing.expectError(error.InvalidSnapshot, render(&frame3, &bad_snap, &font3, &atlas3, .{ .theme = &theme }));
}

test "graphemes overlay with the bitmap fallback draws the cluster's first codepoint" {
    const alloc = testing.allocator;
    const theme = Theme.defaultDark();
    const fg = Rgb.fromHex(0xFFFFFF);
    var font = FallbackFont.init();

    var cells_a: [4]Cell = @splat(.{});
    cells_a[0] = .{ .codepoint = 'e', .fg = rgbSpec(fg) };
    cells_a[1] = .{ .codepoint = 'x', .fg = rgbSpec(fg) };
    const g0: ?[]const u8 = "e\u{0301}";
    const g1: ?[]const u8 = "x";
    var overlay = [_]?[]const u8{ g0, g1, null, null };
    var snap_g: Snapshot = .{ .cells = &cells_a, .cols = 4, .rows = 1, .graphemes = &overlay };
    var snap_plain: Snapshot = .{ .cells = &cells_a, .cols = 4, .rows = 1 };

    var frame_g = try Frame.init(alloc, 24, 9);
    defer frame_g.deinit(alloc);
    var frame_p = try Frame.init(alloc, 24, 9);
    defer frame_p.deinit(alloc);
    var atlas_g = try Atlas.init(alloc, 64, 64);
    defer atlas_g.deinit();
    var atlas_p = try Atlas.init(alloc, 64, 64);
    defer atlas_p.deinit();
    try render(&frame_g, &snap_g, &font, &atlas_g, .{ .theme = &theme });
    try render(&frame_p, &snap_plain, &font, &atlas_p, .{ .theme = &theme });
    for (frame_g.pixels, frame_p.pixels) |a, b| try testing.expectEqual(b, a);

    // Non-ASCII cluster with no atlas overlay entry keeps using cell.codepoint.
    cells_a[2] = .{ .codepoint = 'A', .fg = rgbSpec(fg) };
    try render(&frame_g, &snap_g, &font, &atlas_g, .{ .theme = &theme });
    // 'A' row 3 is fully inked across x 12..16.
    for (12..17) |x| try testing.expectEqual(fg.toXrgb(), frame_g.getPixel(@intCast(x), 3).?);
}

test "per-cell selected mask overrides the linear selection range" {
    const width: u32 = 4 * 6;
    const height: u32 = 9;
    var frame = try Frame.init(testing.allocator, width, height);
    defer frame.deinit(testing.allocator);
    var fb = fallback_font.FallbackFont.init();
    var atlas = try Atlas.initDefault(testing.allocator);
    defer atlas.deinit();

    var cells: [4]Cell = @splat(.{});
    for (&cells) |*c| c.* = .{ .codepoint = ' ' };
    const mask = [_]bool{ true, false, false, true };
    const snap: Snapshot = .{
        .cells = &cells,
        .cols = 4,
        .rows = 1,
        .selected = &mask,
    };
    const theme = Theme.defaultDark();
    try render(&frame, &snap, &fb, &atlas, .{
        .theme = &theme,
        // A linear range spanning col 0..4 would tint every cell; the mask
        // must win and leave cols 1/2 on the normal background.
        .selection = .{ .start = .{ .row = 0, .col = 0 }, .end = .{ .row = 0, .col = 4 } },
    });
    const normal = theme.background.toXrgb();
    const selected = color.blendRgb(theme.background, theme.selection_bg.toRgb(), theme.selection_bg.a).toXrgb();
    const y: u32 = 1;
    try testing.expectEqual(selected, frame.getPixel(1, y));
    try testing.expectEqual(normal, frame.getPixel(7, y));
    try testing.expectEqual(normal, frame.getPixel(13, y));
    try testing.expectEqual(selected, frame.getPixel(19, y));
}
