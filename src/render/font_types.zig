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

/// Pixel format of one rasterized glyph / atlas page / GPU atlas layer.
///
/// * `alpha` — 1 byte per texel, 8-bit coverage (monochrome / greyscale text).
/// * `rgba`  — 4 bytes per texel, straight-alpha `R, G, B, A` row-major
///   (FreeType `FT_PIXEL_MODE_BGRA` color glyphs: emoji, COLR, CBDT, ...).
pub const GlyphFormat = enum(u8) {
    alpha,
    rgba,

    pub fn bytesPerPixel(self: GlyphFormat) u8 {
        return switch (self) {
            .alpha => 1,
            .rgba => 4,
        };
    }
};

/// A single rasterized glyph: pixel data plus placement relative to the pen
/// position on the baseline. `coverage` is owned by the caller (allocated with
/// the allocator passed to `rasterizeGlyph`).
///
/// Despite its historical name, `coverage` holds the glyph's pixels:
///   * `format == .alpha`: `width * height` bytes, 0 = transparent, 255 = opaque.
///   * `format == .rgba`: `width * height * 4` bytes, straight-alpha RGBA8888
///     (not premultiplied; glyph colours are used as-is, not tinted by the
///     cell foreground).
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
    /// Row-major pixel data in `format`; see the struct docs.
    coverage: []const u8 = &.{},
    /// Pixel format of `coverage`. Defaults to `.alpha` so all existing
    /// coverage-only producers keep working unchanged.
    format: GlyphFormat = .alpha,

    pub fn deinit(self: *GlyphMask, allocator: std.mem.Allocator) void {
        if (self.coverage.len != 0) allocator.free(self.coverage);
        self.* = .{};
    }

    pub fn isEmpty(self: *const GlyphMask) bool {
        return self.width == 0 or self.height == 0;
    }

    /// Number of bytes required for a `width x height` mask in `format`.
    pub fn pixelLen(width: u16, height: u16, format: GlyphFormat) usize {
        return @as(usize, width) * @as(usize, height) * @as(usize, format.bytesPerPixel());
    }

    /// Expected byte length of `coverage` for this mask.
    pub fn expectedLen(self: *const GlyphMask) usize {
        return pixelLen(self.width, self.height, self.format);
    }

    /// True when `coverage` holds exactly/at least the pixels this mask
    /// describes. Callers of `rasterizeGlyph` may check this defensively.
    pub fn isValid(self: *const GlyphMask) bool {
        if (self.isEmpty()) return true;
        return self.coverage.len >= self.expectedLen();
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
pub const default_dpi: f32 = 96.0;

/// Convert a point size to pixels at `dpi` (1 pt = 1/72 inch).
pub fn pixelsFromPoints(points: f32, dpi: f32) f32 {
    return points * dpi / 72.0;
}

/// Derive a physical diagonal PPI from a mode resolution and connector
/// millimetre dimensions. Returns null for missing/implausible EDID values.
pub fn ppiFromPhysical(width_px: u32, height_px: u32, width_mm: u32, height_mm: u32) ?f32 {
    if (width_px == 0 or height_px == 0 or width_mm == 0 or height_mm == 0) return null;
    const w: f64 = @floatFromInt(width_px);
    const h: f64 = @floatFromInt(height_px);
    const wm: f64 = @floatFromInt(width_mm);
    const hm: f64 = @floatFromInt(height_mm);
    const inches = @sqrt(wm * wm + hm * hm) / 25.4;
    if (!(inches > 0.5)) return null;
    const ppi = @sqrt(w * w + h * h) / inches;
    if (!std.math.isFinite(ppi) or ppi < 50.0 or ppi > 800.0) return null;
    return @floatCast(ppi);
}

pub const Config = struct {
    /// Fontconfig family name. The default matches the Nerd Font "Mono"
    /// variant (fixed advance width, patched for icons).
    family: []const u8 = "CaskaydiaCove NFM",
    /// Em size in points (1 pt = 1/72 inch).
    size_pt: f32 = 12.0,
    /// Output DPI used to convert `size_pt` to pixels. DRM sets this from the
    /// panel's physical PPI; headless/unknown displays use 96.
    dpi: f32 = default_dpi,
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
    /// Tried (after `fallback_families`, before generic `monospace`) for
    /// codepoints missing from the primary face, to find colour emoji faces
    /// (Noto Color Emoji, Apple Color Emoji, ...). A candidate is only used
    /// when it actually maps the requested codepoint.
    emoji_families: []const []const u8 = &.{
        "Noto Color Emoji",
        "Apple Color Emoji",
        "Segoe UI Emoji",
        "Twemoji",
        "Noto Emoji",
    },
    /// TrueType hinting: `false` requests `FT_LOAD_NO_HINTING` (unhinted,
    /// fractional advances), `true` uses FreeType's default bytecode hinting.
    hinting: bool = true,
    /// Load colour glyphs (`FT_LOAD_COLOR`): colour emoji / COLR / CBDT
    /// bitmaps are rasterized into straight-alpha RGBA `GlyphMask`s (and RGBA
    /// atlas pages). When false, colour glyphs rasterize as blank/fallback.
    color_glyphs: bool = true,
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

test "GlyphFormat byte sizes and GlyphMask validity" {
    const testing = std.testing;
    try testing.expectEqual(@as(u8, 1), GlyphFormat.alpha.bytesPerPixel());
    try testing.expectEqual(@as(u8, 4), GlyphFormat.rgba.bytesPerPixel());
    try testing.expectEqual(@as(usize, 12), GlyphMask.pixelLen(3, 4, .alpha));
    try testing.expectEqual(@as(usize, 48), GlyphMask.pixelLen(3, 4, .rgba));

    const alpha_bytes = [_]u8{ 1, 2, 3, 4 };
    const a: GlyphMask = .{ .width = 2, .height = 2, .coverage = &alpha_bytes };
    try testing.expectEqual(GlyphFormat.alpha, a.format);
    try testing.expect(a.isValid());
    try testing.expectEqual(@as(usize, 4), a.expectedLen());
    const short: GlyphMask = .{ .width = 2, .height = 2, .coverage = alpha_bytes[0..3] };
    try testing.expect(!short.isValid());

    // RGBA needs 4 bytes per pixel.
    const bad_rgba: GlyphMask = .{ .width = 2, .height = 2, .format = .rgba, .coverage = &alpha_bytes };
    try testing.expect(!bad_rgba.isValid());
    const rgba_bytes: [16]u8 = @splat(255);
    const c: GlyphMask = .{ .width = 2, .height = 2, .format = .rgba, .coverage = &rgba_bytes };
    try testing.expect(c.isValid());
    // Empty masks are always valid (no pixels required).
    const empty: GlyphMask = .{ .width = 0, .height = 0, .format = .rgba };
    try testing.expect(empty.isValid());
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

test "physical PPI and point-to-pixel conversion" {
    const ppi = ppiFromPhysical(1920, 1080, 508, 286) orelse return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(@as(f32, 96.0), ppi, 0.5);
    try std.testing.expect(ppiFromPhysical(1920, 1080, 0, 0) == null);
    try std.testing.expect(ppiFromPhysical(1920, 1080, 1, 1) == null);
    try std.testing.expectEqual(@as(f32, 16.0), pixelsFromPoints(12.0, 96.0));
    try std.testing.expectApproxEqAbs(@as(f32, 27.0), pixelsFromPoints(13.5, 144.0), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 30.96), pixelsFromPoints(12.0, 185.76), 0.01);
}
