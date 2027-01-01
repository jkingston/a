//! Pure-Zig 5x7 ASCII bitmap font used as the always-available fallback.
//!
//! It has no dependencies and is deterministic across platforms, so the grid
//! renderer's unit tests use it everywhere. It is also used at runtime when the
//! native backend is disabled (`Config.use_system_fonts = false`) or when
//! fontconfig/FreeType cannot open any face.
//!
//! Metrics: cell 6x9 px, glyph box 5x7 px sitting on the baseline (ascent 7,
//! descent 2). Bold/italic styles are ignored (no synthetic emboldening).

const std = @import("std");
const font_types = @import("font_types.zig");

pub const Style = font_types.Style;
pub const GlyphMask = font_types.GlyphMask;
pub const Metrics = font_types.Metrics;

pub const first_codepoint: u21 = 0x20;
pub const last_codepoint: u21 = 0x7E;
pub const glyph_width: u16 = 5;
pub const glyph_height: u16 = 7;
pub const cell_width: u16 = 6;
pub const cell_height: u16 = 9;

/// The metric set of `FallbackFont`, exposed as a constant so callers can
/// compute layout without constructing a font.
pub const default_metrics: Metrics = .{
    .ascent = 7,
    .descent = 2,
    .line_height = 9,
    .cell_width = 6,
    .cell_height = 9,
    .underline_position = 1.5, // centre line, 1.5 px below the baseline
    .underline_thickness = 1,
    .strike_position = -4, // centre line, 4 px above the baseline
    .strike_thickness = 1,
};

pub const FallbackFont = struct {
    metrics: Metrics = default_metrics,

    pub fn init() FallbackFont {
        return .{};
    }

    /// Rasterize one codepoint into a freshly allocated 8-bit coverage mask.
    ///
    /// * `' '` and control characters (`< 0x20`, `0x7F`) produce an empty mask
    ///   that still advances one cell.
    /// * Every other non-ASCII codepoint (including wide CJK, emoji, Nerd Font
    ///   private-use glyphs) renders as `'?'`; the grid handles the cell width.
    /// * `style` is required by the font interface but ignored by this bitmap font.
    pub fn rasterizeGlyph(
        self: *FallbackFont,
        allocator: std.mem.Allocator,
        codepoint: u21,
        style: Style,
    ) !GlyphMask {
        _ = self;
        _ = style;
        const rows = glyphRowsFor(codepoint);
        if (rows == null) {
            return .{
                .width = 0,
                .height = 0,
                .left = 0,
                .top = @intCast(glyph_height),
                .advance = @floatFromInt(cell_width),
                .coverage = &.{},
            };
        }

        const coverage = try allocator.alloc(u8, @as(usize, glyph_width) * @as(usize, glyph_height));
        @memset(coverage, 0);
        for (rows.?, 0..) |row, y| {
            for (row.*, 0..) |ch, x| {
                if (ch == '#') coverage[y * glyph_width + x] = 255;
            }
        }
        return .{
            .width = glyph_width,
            .height = glyph_height,
            .left = 0,
            .top = @intCast(glyph_height),
            .advance = @floatFromInt(cell_width),
            .coverage = coverage,
        };
    }
};

/// Rows for a codepoint, or `null` when the codepoint should render blank
/// (space, control characters). Unknown printable codepoints map to `'?'`.
pub fn glyphRowsFor(codepoint: u21) ?*const [glyph_height]*const [glyph_width:0]u8 {
    if (codepoint < first_codepoint or codepoint == 0x7F) return null;
    const cp: u21 = if (codepoint <= last_codepoint) codepoint else '?';
    if (cp == ' ') return null;
    return &glyphs[cp - first_codepoint];
}

/// 5x7 row-major bitmaps for U+0020..U+007E. `#` is an inked pixel.
pub const glyphs: [95][glyph_height]*const [glyph_width:0]u8 = .{
    .{ ".....", ".....", ".....", ".....", ".....", ".....", "....." }, // 0x20 ' '
    .{ "..#..", "..#..", "..#..", "..#..", "..#..", ".....", "..#.." }, // 0x21 '!'
    .{ ".#.#.", ".#.#.", ".#.#.", ".....", ".....", ".....", "....." }, // 0x22 '"'
    .{ ".#.#.", ".#.#.", "#####", ".#.#.", "#####", ".#.#.", ".#.#." }, // 0x23 '#'
    .{ "..#..", ".####", "#.#..", ".###.", "..#.#", "####.", "..#.." }, // 0x24 '$'
    .{ "##..#", "##..#", "...#.", "..#..", ".#...", "#..##", "#..##" }, // 0x25 '%'
    .{ ".##..", "#..#.", "#.#..", ".#...", "#.#.#", "#..#.", ".##.#" }, // 0x26 '&'
    .{ "..#..", "..#..", ".#...", ".....", ".....", ".....", "....." }, // 0x27 '''
    .{ "...#.", "..#..", ".#...", ".#...", ".#...", "..#..", "...#." }, // 0x28 '('
    .{ ".#...", "..#..", "...#.", "...#.", "...#.", "..#..", ".#..." }, // 0x29 ')'
    .{ ".....", "..#..", "#.#.#", ".###.", "#.#.#", "..#..", "....." }, // 0x2a '*'
    .{ ".....", "..#..", "..#..", "#####", "..#..", "..#..", "....." }, // 0x2b '+'
    .{ ".....", ".....", ".....", ".....", ".##..", "..#..", ".#..." }, // 0x2c ','
    .{ ".....", ".....", ".....", "#####", ".....", ".....", "....." }, // 0x2d '-'
    .{ ".....", ".....", ".....", ".....", ".....", ".##..", ".##.." }, // 0x2e '.'
    .{ "....#", "....#", "...#.", "..#..", ".#...", "#....", "#...." }, // 0x2f '/'
    .{ ".###.", "#...#", "#..##", "#.#.#", "##..#", "#...#", ".###." }, // 0x30 '0'
    .{ "..#..", ".##..", "..#..", "..#..", "..#..", "..#..", ".###." }, // 0x31 '1'
    .{ ".###.", "#...#", "....#", "...#.", "..#..", ".#...", "#####" }, // 0x32 '2'
    .{ "####.", "....#", "....#", ".###.", "....#", "....#", "####." }, // 0x33 '3'
    .{ "...#.", "..##.", ".#.#.", "#..#.", "#####", "...#.", "...#." }, // 0x34 '4'
    .{ "#####", "#....", "####.", "....#", "....#", "#...#", ".###." }, // 0x35 '5'
    .{ ".###.", "#....", "#....", "####.", "#...#", "#...#", ".###." }, // 0x36 '6'
    .{ "#####", "....#", "...#.", "..#..", ".#...", ".#...", ".#..." }, // 0x37 '7'
    .{ ".###.", "#...#", "#...#", ".###.", "#...#", "#...#", ".###." }, // 0x38 '8'
    .{ ".###.", "#...#", "#...#", ".####", "....#", "....#", ".###." }, // 0x39 '9'
    .{ ".....", "..#..", "..#..", ".....", "..#..", "..#..", "....." }, // 0x3a ':'
    .{ ".....", "..#..", "..#..", ".....", "..#..", "..#..", ".#..." }, // 0x3b ';'
    .{ "...#.", "..#..", ".#...", "#....", ".#...", "..#..", "...#." }, // 0x3c '<'
    .{ ".....", ".....", "#####", ".....", "#####", ".....", "....." }, // 0x3d '='
    .{ ".#...", "..#..", "...#.", "....#", "...#.", "..#..", ".#..." }, // 0x3e '>'
    .{ ".###.", "#...#", "....#", "...#.", "..#..", ".....", "..#.." }, // 0x3f '?'
    .{ ".###.", "#...#", "#.###", "#.#.#", "#.###", "#....", ".###." }, // 0x40 '@'
    .{ ".###.", "#...#", "#...#", "#####", "#...#", "#...#", "#...#" }, // 0x41 'A'
    .{ "####.", "#...#", "#...#", "####.", "#...#", "#...#", "####." }, // 0x42 'B'
    .{ ".####", "#....", "#....", "#....", "#....", "#....", ".####" }, // 0x43 'C'
    .{ "####.", "#...#", "#...#", "#...#", "#...#", "#...#", "####." }, // 0x44 'D'
    .{ "#####", "#....", "#....", "####.", "#....", "#....", "#####" }, // 0x45 'E'
    .{ "#####", "#....", "#....", "####.", "#....", "#....", "#...." }, // 0x46 'F'
    .{ ".####", "#....", "#....", "#.###", "#...#", "#...#", ".###." }, // 0x47 'G'
    .{ "#...#", "#...#", "#...#", "#####", "#...#", "#...#", "#...#" }, // 0x48 'H'
    .{ "#####", "..#..", "..#..", "..#..", "..#..", "..#..", "#####" }, // 0x49 'I'
    .{ "..###", "...#.", "...#.", "...#.", "...#.", "#..#.", ".##.." }, // 0x4a 'J'
    .{ "#...#", "#..#.", "#.#..", "##...", "#.#..", "#..#.", "#...#" }, // 0x4b 'K'
    .{ "#....", "#....", "#....", "#....", "#....", "#....", "#####" }, // 0x4c 'L'
    .{ "#...#", "##.##", "#.#.#", "#.#.#", "#...#", "#...#", "#...#" }, // 0x4d 'M'
    .{ "#...#", "#...#", "##..#", "#.#.#", "#..##", "#...#", "#...#" }, // 0x4e 'N'
    .{ ".###.", "#...#", "#...#", "#...#", "#...#", "#...#", ".###." }, // 0x4f 'O'
    .{ "####.", "#...#", "#...#", "####.", "#....", "#....", "#...." }, // 0x50 'P'
    .{ ".###.", "#...#", "#...#", "#...#", "#.#.#", "#..#.", ".##.#" }, // 0x51 'Q'
    .{ "####.", "#...#", "#...#", "####.", "#.#..", "#..#.", "#...#" }, // 0x52 'R'
    .{ ".####", "#....", "#....", ".###.", "....#", "....#", "####." }, // 0x53 'S'
    .{ "#####", "..#..", "..#..", "..#..", "..#..", "..#..", "..#.." }, // 0x54 'T'
    .{ "#...#", "#...#", "#...#", "#...#", "#...#", "#...#", ".###." }, // 0x55 'U'
    .{ "#...#", "#...#", "#...#", "#...#", "#...#", ".#.#.", "..#.." }, // 0x56 'V'
    .{ "#...#", "#...#", "#...#", "#.#.#", "#.#.#", "#.#.#", ".#.#." }, // 0x57 'W'
    .{ "#...#", "#...#", ".#.#.", "..#..", ".#.#.", "#...#", "#...#" }, // 0x58 'X'
    .{ "#...#", "#...#", ".#.#.", "..#..", "..#..", "..#..", "..#.." }, // 0x59 'Y'
    .{ "#####", "....#", "...#.", "..#..", ".#...", "#....", "#####" }, // 0x5a 'Z'
    .{ ".###.", ".#...", ".#...", ".#...", ".#...", ".#...", ".###." }, // 0x5b '['
    .{ "#....", ".#...", ".#...", "..#..", "...#.", "...#.", "....#" }, // 0x5c backslash
    .{ ".###.", "...#.", "...#.", "...#.", "...#.", "...#.", ".###." }, // 0x5d ']'
    .{ "..#..", ".#.#.", "#...#", ".....", ".....", ".....", "....." }, // 0x5e '^'
    .{ ".....", ".....", ".....", ".....", ".....", ".....", "#####" }, // 0x5f '_'
    .{ ".#...", "..#..", ".....", ".....", ".....", ".....", "....." }, // 0x60 '`'
    .{ ".....", ".....", ".###.", "....#", ".####", "#...#", ".####" }, // 0x61 'a'
    .{ "#....", "#....", "####.", "#...#", "#...#", "#...#", "####." }, // 0x62 'b'
    .{ ".....", ".....", ".####", "#....", "#....", "#....", ".####" }, // 0x63 'c'
    .{ "....#", "....#", ".####", "#...#", "#...#", "#...#", ".####" }, // 0x64 'd'
    .{ ".....", ".....", ".###.", "#...#", "#####", "#....", ".###." }, // 0x65 'e'
    .{ "..##.", ".#..#", ".#...", "###..", ".#...", ".#...", ".#..." }, // 0x66 'f'
    .{ ".....", ".....", ".####", "#...#", ".####", "....#", ".###." }, // 0x67 'g'
    .{ "#....", "#....", "####.", "#...#", "#...#", "#...#", "#...#" }, // 0x68 'h'
    .{ "..#..", ".....", ".##..", "..#..", "..#..", "..#..", ".###." }, // 0x69 'i'
    .{ "...#.", ".....", "..##.", "...#.", "...#.", "#..#.", ".##.." }, // 0x6a 'j'
    .{ "#....", "#....", "#..#.", "#.#..", "##...", "#.#..", "#..#." }, // 0x6b 'k'
    .{ ".##..", "..#..", "..#..", "..#..", "..#..", "..#..", ".###." }, // 0x6c 'l'
    .{ ".....", ".....", "##.#.", "#.#.#", "#.#.#", "#.#.#", "#...#" }, // 0x6d 'm'
    .{ ".....", ".....", "####.", "#...#", "#...#", "#...#", "#...#" }, // 0x6e 'n'
    .{ ".....", ".....", ".###.", "#...#", "#...#", "#...#", ".###." }, // 0x6f 'o'
    .{ ".....", ".....", "####.", "#...#", "#...#", "####.", "#...." }, // 0x70 'p'
    .{ ".....", ".....", ".####", "#...#", "#...#", ".####", "....#" }, // 0x71 'q'
    .{ ".....", ".....", "#.##.", "##..#", "#....", "#....", "#...." }, // 0x72 'r'
    .{ ".....", ".....", ".####", "#....", ".###.", "....#", "####." }, // 0x73 's'
    .{ ".#...", ".#...", "###..", ".#...", ".#...", ".#..#", "..##." }, // 0x74 't'
    .{ ".....", ".....", "#...#", "#...#", "#...#", "#...#", ".####" }, // 0x75 'u'
    .{ ".....", ".....", "#...#", "#...#", "#...#", ".#.#.", "..#.." }, // 0x76 'v'
    .{ ".....", ".....", "#...#", "#...#", "#.#.#", "#.#.#", ".#.#." }, // 0x77 'w'
    .{ ".....", ".....", "#...#", ".#.#.", "..#..", ".#.#.", "#...#" }, // 0x78 'x'
    .{ ".....", ".....", "#...#", "#...#", ".####", "....#", ".###." }, // 0x79 'y'
    .{ ".....", ".....", "#####", "...#.", "..#..", ".#...", "#####" }, // 0x7a 'z'
    .{ "...#.", "..#..", "..#..", ".#...", "..#..", "..#..", "...#." }, // 0x7b '{'
    .{ "..#..", "..#..", "..#..", "..#..", "..#..", "..#..", "..#.." }, // 0x7c '|'
    .{ ".#...", "..#..", "..#..", "...#.", "..#..", "..#..", ".#..." }, // 0x7d '}'
    .{ ".....", ".....", ".#...", "#.#.#", "...#.", ".....", "....." }, // 0x7e '~'
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "fallback metrics describe a 6x9 cell with a 5x7 glyph box" {
    const m = default_metrics;
    try testing.expectEqual(@as(f32, 6), m.cell_width);
    try testing.expectEqual(@as(f32, 9), m.cell_height);
    try testing.expectEqual(@as(f32, 9), m.line_height);
    try testing.expectEqual(@as(f32, 7), m.ascent);
    try testing.expectEqual(@as(f32, 2), m.descent);
    try testing.expect(m.ascent + m.descent <= m.cell_height);
    try testing.expect(m.underline_thickness >= 1);
    try testing.expect(m.strike_thickness >= 1);
    try testing.expect(m.underline_position > 0 and m.underline_position < m.descent);
    try testing.expect(m.strike_position < 0 and m.strike_position > -m.ascent);
}

test "fallback rasterizes ASCII glyphs with exact coverage" {
    const alloc = testing.allocator;
    var font = FallbackFont.init();
    try testing.expectEqual(default_metrics, font.metrics);

    var mask = try font.rasterizeGlyph(alloc, 'A', .{});
    defer mask.deinit(alloc);
    try testing.expectEqual(@as(u16, 5), mask.width);
    try testing.expectEqual(@as(u16, 7), mask.height);
    try testing.expectEqual(@as(i16, 0), mask.left);
    try testing.expectEqual(@as(i16, 7), mask.top);
    try testing.expectEqual(@as(f32, 6), mask.advance);
    try testing.expectEqual(@as(usize, 35), mask.coverage.len);

    // Row 0 of 'A' is ".###." and row 3 is "#####".
    try testing.expectEqualSlices(u8, &.{ 0, 255, 255, 255, 0 }, mask.coverage[0..5]);
    try testing.expectEqualSlices(u8, &.{ 255, 255, 255, 255, 255 }, mask.coverage[15..20]);
    // Row 6 is "#...#".
    try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 0, 255 }, mask.coverage[30..35]);
    // Count inked pixels: 18 for 'A'.
    var inked: usize = 0;
    for (mask.coverage) |c| {
        try testing.expect(c == 0 or c == 255);
        if (c == 255) inked += 1;
    }
    try testing.expectEqual(@as(usize, 18), inked);
}

test "fallback space and control characters are blank but advance" {
    const alloc = testing.allocator;
    var font = FallbackFont.init();
    for ([_]u21{ ' ', 0, '\t', '\n', '\x1b', 0x7F }) |cp| {
        var mask = try font.rasterizeGlyph(alloc, cp, .{});
        defer mask.deinit(alloc);
        try testing.expectEqual(@as(u16, 0), mask.width);
        try testing.expectEqual(@as(u16, 0), mask.height);
        try testing.expectEqual(@as(usize, 0), mask.coverage.len);
        try testing.expectEqual(@as(f32, 6), mask.advance);
    }
}

test "fallback unknown codepoints render as question mark and styles are accepted" {
    const alloc = testing.allocator;
    var font = FallbackFont.init();

    var q = try font.rasterizeGlyph(alloc, '?', .{});
    defer q.deinit(alloc);
    var cjk = try font.rasterizeGlyph(alloc, 0x4E2D, .{ .bold = true, .italic = true });
    defer cjk.deinit(alloc);
    try testing.expectEqual(q.width, cjk.width);
    try testing.expectEqual(q.height, cjk.height);
    try testing.expectEqualSlices(u8, q.coverage, cjk.coverage);

    var emoji = try font.rasterizeGlyph(alloc, 0x1F600, .{});
    defer emoji.deinit(alloc);
    try testing.expectEqualSlices(u8, q.coverage, emoji.coverage);
}

test "fallback every printable glyph is non-empty and inked except space" {
    const alloc = testing.allocator;
    var font = FallbackFont.init();
    var cp: u21 = 0x20;
    while (cp <= 0x7E) : (cp += 1) {
        var mask = try font.rasterizeGlyph(alloc, cp, .{});
        defer mask.deinit(alloc);
        if (cp == ' ') {
            try testing.expectEqual(@as(u16, 0), mask.width);
            continue;
        }
        try testing.expectEqual(@as(u16, 5), mask.width);
        try testing.expectEqual(@as(u16, 7), mask.height);
        var any = false;
        for (mask.coverage) |c| {
            if (c != 0) any = true;
        }
        try testing.expect(any);
    }
}

test "fallback rows are all 5x7 of '#' and '.'" {
    for (glyphs) |rows| {
        for (rows) |row| {
            for (row.*) |ch| try testing.expect(ch == '#' or ch == '.');
        }
    }
    try testing.expect(glyphRowsFor(' ') == null);
    try testing.expect(glyphRowsFor('\n') == null);
    try testing.expect(glyphRowsFor('A') != null);
    try testing.expect(glyphRowsFor(0x4E2D) == glyphRowsFor('?'));
}
