//! Shared, C-free types for the font subsystem and the generic grid renderer.
//!
//! Both the native backend (`font.zig`: fontconfig + FreeType + HarfBuzz) and
//! the pure-Zig bitmap fallback (`fallback_font.zig`) speak this interface:
//!
//! ```zig
//! // Required on a font value:
//! metrics: font_types.Metrics,
//! fn rasterizeGlyph(self: *Font, allocator: Allocator, codepoint: u21, style: Style) !GlyphMask,
//! // Optional (enables run shaping / sharp glyph-id rasterization):
//! fn shapeRun(self: *Font, allocator: Allocator, text: []const u8, style: Style, out: *ShapedList) !void,
//! fn rasterizeGlyphId(self: *Font, allocator: Allocator, glyph_id: u32, style: Style) !GlyphMask,
//! ```
//!
//! `grid.zig` is generic over that interface, so it never imports C code.

const std = @import("std");

pub const Style = struct {
    bold: bool = false,
    italic: bool = false,

    pub const count: usize = 4;

    /// Dense index in `0..4`: bit 1 = bold, bit 0 = italic.
    pub fn index(self: Style) usize {
        return (@as(usize, @intFromBool(self.bold)) << 1) | @as(usize, @intFromBool(self.italic));
    }

    pub fn fromIndex(i: usize) Style {
        return .{
            .bold = (i & 2) != 0,
            .italic = (i & 1) != 0,
        };
    }

    pub fn eql(a: Style, b: Style) bool {
        return a.bold == b.bold and a.italic == b.italic;
    }
};

/// All values are in device pixels at the configured font size.
/// `underline_position` and `strike_position` locate the *centre line* of the
/// decoration as an offset from the baseline where positive is downward:
/// underlines normally use a small positive value (just below the baseline),
/// strikethroughs a negative value (above the baseline, mid x-height).
pub const Metrics = struct {
    ascent: f32,
    descent: f32,
    /// Distance between consecutive baselines; equals `cell_height` unless a
    /// backend distinguishes the two.
    line_height: f32,
    /// Advance width of the monospace cell. May be fractional (e.g. 8.4297).
    cell_width: f32,
    /// Vertical grid pitch in pixels (integer for crisp row placement).
    cell_height: f32,
    underline_position: f32,
    underline_thickness: f32,
    strike_position: f32,
    strike_thickness: f32,
};

/// A single rasterized glyph: 8-bit coverage bitmap plus placement relative to
/// the pen position on the baseline. `coverage` is owned by the caller
/// (allocated with the allocator passed to `rasterizeGlyph`).
pub const GlyphMask = struct {
    width: u16 = 0,
    height: u16 = 0,
    /// Left edge of the bitmap relative to the pen origin, in pixels.
    left: i16 = 0,
    /// Top edge of the bitmap relative to the baseline, in pixels; positive
    /// values are above the baseline (FreeType `bitmap_top` convention).
    top: i16 = 0,
    /// Horizontal advance in pixels.
    advance: f32 = 0,
    /// `width * height` bytes, row-major, 0 = transparent, 255 = opaque.
    coverage: []const u8 = &.{},

    pub fn deinit(self: *GlyphMask, allocator: std.mem.Allocator) void {
        if (self.coverage.len != 0) allocator.free(self.coverage);
        self.* = .{};
    }

    pub fn isEmpty(self: *const GlyphMask) bool {
        return self.width == 0 or self.height == 0;
    }
};

pub const GlyphKeyKind = enum(u8) {
    /// `value` is a Unicode codepoint (unshaped / fallback-font path).
    codepoint,
    /// `value` is a backend glyph id (shaped path; supports ligature glyphs).
    glyph,
};

/// Cache key for the glyph atlas. Codepoint keys and glyph-id keys never
/// collide because `kind` is part of the key.
pub const GlyphKey = struct {
    value: u32,
    kind: GlyphKeyKind = .codepoint,
    style: Style = .{},

    pub fn forCodepoint(codepoint: u21, style: Style) GlyphKey {
        return .{ .value = codepoint, .kind = .codepoint, .style = style };
    }

    pub fn forGlyphId(glyph_id: u32, style: Style) GlyphKey {
        return .{ .value = glyph_id, .kind = .glyph, .style = style };
    }

    pub fn eql(a: GlyphKey, b: GlyphKey) bool {
        return a.value == b.value and a.kind == b.kind and a.style.eql(b.style);
    }
};

/// One glyph produced by shaping a UTF-8 run. Units are pixels; `cluster` is
/// the byte offset into the shaped UTF-8 text at which this glyph's cluster
/// starts.
pub const ShapedGlyph = struct {
    glyph_id: u32,
    cluster: u32,
    advance: f32,
    x_offset: f32 = 0,
    y_offset: f32 = 0,
};

pub const ShapedList = std.ArrayListUnmanaged(ShapedGlyph);

/// Font selection/configuration shared by the native and fallback backends.
pub const Config = struct {
    /// Fontconfig family name. The default matches the Nerd Font "Mono"
    /// variant (fixed advance width, patched for icons).
    family: []const u8 = "CaskaydiaMono NFM",
    /// Em size in pixels at 72 DPI (1 pt == 1 px).
    size_px: f32 = 14.0,
    /// CSS-style font weight (100..900, 400 = regular). Matches the terminal
    /// `font.weight` setting. Bold cells request at least weight 700 on top of
    /// this base weight. Values outside 100..900 are clamped.
    weight: u16 = 400,
    /// Multiplier applied to the natural line height (>= ~0.5).
    line_height_scale: f32 = 1.0,
    /// Enable OpenType ligatures/calt during shaping. When false, `liga`,
    /// `clig`, `calt` and `dlig` are disabled for the run.
    ligatures: bool = true,
    /// When false, skip fontconfig/FreeType entirely and use the built-in 5x7
    /// bitmap font (useful for headless tests and recovery).
    use_system_fonts: bool = true,
    /// Tried in order when the requested family cannot be opened at all.
    /// Fontconfig normally substitutes automatically; this is the last resort
    /// list before dropping to the bitmap font.
    fallback_families: []const []const u8 = &.{
        "Noto Sans Symbols 2",
        "Symbols Nerd Font",
        "DejaVu Sans",
        "Arial Unicode MS",
        "monospace",
    },
    /// TrueType hinting: `false` requests `FT_LOAD_NO_HINTING` (unhinted,
    /// fractional advances), `true` uses FreeType's default bytecode hinting.
    hinting: bool = true,
};

test "Style index round trip" {
    const testing = std.testing;
    const all = [_]Style{
        .{},
        .{ .italic = true },
        .{ .bold = true },
        .{ .bold = true, .italic = true },
    };
    for (all, 0..) |s, i| {
        try testing.expectEqual(i, s.index());
        try testing.expect(Style.fromIndex(i).eql(s));
    }
}

test "GlyphKey distinguishes kinds and styles" {
    const testing = std.testing;
    const a = GlyphKey.forCodepoint('A', .{});
    const b = GlyphKey.forCodepoint('A', .{ .bold = true });
    const c = GlyphKey.forGlyphId('A', .{});
    try testing.expect(a.eql(GlyphKey.forCodepoint('A', .{})));
    try testing.expect(!a.eql(b));
    try testing.expect(!a.eql(c));
    var map = std.AutoHashMap(GlyphKey, u32).init(testing.allocator);
    defer map.deinit();
    try map.put(a, 1);
    try map.put(b, 2);
    try map.put(c, 3);
    try testing.expectEqual(@as(?u32, 1), map.get(a));
    try testing.expectEqual(@as(?u32, 2), map.get(b));
    try testing.expectEqual(@as(?u32, 3), map.get(c));
}
