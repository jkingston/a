//! Colour parsing and WCAG 2.x contrast math.

const std = @import("std");

pub const Rgb = struct {
    r: u8,
    g: u8,
    b: u8,

    pub fn eql(a: Rgb, b: Rgb) bool {
        return a.r == b.r and a.g == b.g and a.b == b.b;
    }

    /// Writes the canonical lowercase `#rrggbb` form into `buf`.
    pub fn hex(self: Rgb, buf: *[7]u8) []const u8 {
        return std.fmt.bufPrint(buf, "#{x:0>2}{x:0>2}{x:0>2}", .{ self.r, self.g, self.b }) catch unreachable;
    }
};

fn hexNibble(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

/// Parses strictly `#rrggbb` (7 bytes). Shorthand (`#abc`), names and alpha are
/// rejected so theme files cannot smuggle ambiguous colours past validation.
pub fn parseHex(text: []const u8) ?Rgb {
    if (text.len != 7 or text[0] != '#') return null;
    var channels: [3]u8 = undefined;
    var i: usize = 0;
    while (i < 3) : (i += 1) {
        const hi = hexNibble(text[1 + i * 2]) orelse return null;
        const lo = hexNibble(text[2 + i * 2]) orelse return null;
        channels[i] = hi * 16 + lo;
    }
    return .{ .r = channels[0], .g = channels[1], .b = channels[2] };
}

fn linearize(channel: u8) f64 {
    const c = @as(f64, @floatFromInt(channel)) / 255.0;
    return if (c <= 0.04045) c / 12.92 else std.math.pow(f64, (c + 0.055) / 1.055, 2.4);
}

/// WCAG 2.x relative luminance in [0, 1].
pub fn luminance(c: Rgb) f64 {
    return 0.2126 * linearize(c.r) + 0.7152 * linearize(c.g) + 0.0722 * linearize(c.b);
}

/// WCAG 2.x contrast ratio in [1, 21]. Symmetric: contrastRatio(a, b) ==
/// contrastRatio(b, a).
pub fn contrastRatio(a: Rgb, b: Rgb) f64 {
    const la = luminance(a);
    const lb = luminance(b);
    const hi = @max(la, lb);
    const lo = @min(la, lb);
    return (hi + 0.05) / (lo + 0.05);
}

test "parseHex accepts #rrggbb and rejects anything else" {
    try std.testing.expectEqual(Rgb{ .r = 0x1e, .g = 0x1e, .b = 0x2e }, parseHex("#1e1e2e").?);
    try std.testing.expectEqual(Rgb{ .r = 0xab, .g = 0xcd, .b = 0xef }, parseHex("#ABCDEF").?);
    try std.testing.expect(parseHex("1e1e2e") == null);
    try std.testing.expect(parseHex("#abc") == null);
    try std.testing.expect(parseHex("#1e1e2e2e") == null);
    try std.testing.expect(parseHex("#1e1e2g") == null);
    try std.testing.expect(parseHex("") == null);
}

test "contrast ratio extremes and symmetry" {
    const black = Rgb{ .r = 0, .g = 0, .b = 0 };
    const white = Rgb{ .r = 255, .g = 255, .b = 255 };
    try std.testing.expectApproxEqAbs(@as(f64, 21.0), contrastRatio(black, white), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), contrastRatio(white, white), 1e-12);
    try std.testing.expectApproxEqAbs(contrastRatio(black, white), contrastRatio(white, black), 1e-12);
}

test "contrast ratio matches WCAG reference values" {
    // #767676 on white is the canonical 4.54:1 AA boundary example.
    const grey = parseHex("#767676").?;
    const white = parseHex("#ffffff").?;
    try std.testing.expectApproxEqAbs(@as(f64, 4.54), contrastRatio(grey, white), 0.02);

    // Catppuccin Mocha text on base.
    const mocha_text = parseHex("#cdd6f4").?;
    const mocha_base = parseHex("#1e1e2e").?;
    try std.testing.expectApproxEqAbs(@as(f64, 11.34), contrastRatio(mocha_text, mocha_base), 0.02);

    // Catppuccin Latte text on base.
    const latte_text = parseHex("#4c4f69").?;
    const latte_base = parseHex("#eff1f5").?;
    try std.testing.expectApproxEqAbs(@as(f64, 7.06), contrastRatio(latte_text, latte_base), 0.02);
}
