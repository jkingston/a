//! Colours, alpha blending and ANSI palettes for the CPU/headless renderer.
//!
//! Pure Zig: no system libraries, no global state. Buffer helpers understand
//! the two pixel layouts the renderer cares about:
//!
//!   * XRGB8888 (`u32`, `0xFFRRGGBB`) used by `frame.Frame` and DRM dumb buffers.
//!   * RGBA8888 (four bytes `R, G, B, A` in memory) for software overlays and
//!     selection/cursor rectangles.
//!
//! All "over" compositing treats source alpha as straight (non-premultiplied)
//! alpha in `0..255`.

const std = @import("std");

/// Colour space used for glyph alpha blending.
pub const AlphaBlending = enum {
    /// Blend coverage in sRGB space (gamma-incorrect; legacy appearance).
    native,
    /// Blend coverage in linear light, then sRGB-encode the result.
    linear,
    /// Linear-light blending with a luminance-based coverage correction that
    /// matches native apparent stroke weight (Ghostty's `linear-corrected`).
    linear_corrected,

    pub fn name(self: AlphaBlending) []const u8 {
        return switch (self) {
            .native => "native",
            .linear => "linear",
            .linear_corrected => "linear_corrected",
        };
    }

    pub fn fromName(s: []const u8) ?AlphaBlending {
        if (std.mem.eql(u8, s, "native")) return .native;
        if (std.mem.eql(u8, s, "linear")) return .linear;
        if (std.mem.eql(u8, s, "linear_corrected")) return .linear_corrected;
        return null;
    }
};

/// sRGB 8-bit -> linear-light [0,1] lookup.
pub const srgb_linear_lut: [256]f32 = blk: {
    @setEvalBranchQuota(2_000_000);
    var out: [256]f32 = undefined;
    for (0..256) |i| {
        const v: f32 = @as(f32, @floatFromInt(i)) / 255.0;
        out[i] = if (v <= 0.04045)
            v / 12.92
        else
            std.math.pow(f32, (v + 0.055) / 1.055, 2.4);
    }
    break :blk out;
};

/// Linear-light [0,1] -> sRGB byte lookup with 1/4096 resolution.
const linear_srgb_lut: [4097]u8 = blk: {
    @setEvalBranchQuota(20_000_000);
    var out: [4097]u8 = undefined;
    for (0..4097) |i| {
        const v: f32 = @as(f32, @floatFromInt(i)) / 4096.0;
        const e: f32 = if (v <= 0.0031308)
            v * 12.92
        else
            1.055 * std.math.pow(f32, v, 1.0 / 2.4) - 0.055;
        const c = @max(@as(f32, 0.0), @min(@as(f32, 1.0), e));
        out[i] = @intFromFloat(@round(c * 255.0));
    }
    break :blk out;
};

pub fn srgbToLinearByte(v: u8) f32 {
    return srgb_linear_lut[v];
}

pub fn linearToSrgbByte(v: f32) u8 {
    if (!(v > 0.0)) return 0;
    if (v >= 1.0) return 255;
    const idx: usize = @intFromFloat(@round(@min(v, 1.0) * 4096.0));
    return linear_srgb_lut[@min(idx, 4096)];
}

fn srgbToLinearFloat(v: f32) f32 {
    if (v <= 0.04045) return v / 12.92;
    return std.math.pow(f32, (v + 0.055) / 1.055, 2.4);
}

fn linearToSrgbFloat(v: f32) f32 {
    if (v <= 0.0031308) return v * 12.92;
    return 1.055 * std.math.pow(f32, v, 1.0 / 2.4) - 0.055;
}

fn luminanceLinear(rgb_lin: [3]f32) f32 {
    return 0.2126 * rgb_lin[0] + 0.7152 * rgb_lin[1] + 0.0722 * rgb_lin[2];
}

fn linearizeRgb(rgb: Rgb) [3]f32 {
    return .{ srgb_linear_lut[rgb.r], srgb_linear_lut[rgb.g], srgb_linear_lut[rgb.b] };
}

fn encodeLinearRgb(lin: [3]f32) Rgb {
    return .{
        .r = linearToSrgbByte(lin[0]),
        .g = linearToSrgbByte(lin[1]),
        .b = linearToSrgbByte(lin[2]),
    };
}

/// Blend one opaque colour over another in linear light.
pub fn blendRgbLinear(dst: Rgb, src: Rgb, alpha: u8) Rgb {
    if (alpha == 255) return src;
    if (alpha == 0) return dst;
    const t: f32 = @as(f32, @floatFromInt(alpha)) / 255.0;
    const d = linearizeRgb(dst);
    const s = linearizeRgb(src);
    return encodeLinearRgb(.{
        d[0] + (s[0] - d[0]) * t,
        d[1] + (s[1] - d[1]) * t,
        d[2] + (s[2] - d[2]) * t,
    });
}

/// Blend one opaque colour over another with a floating-point alpha in [0,1]
/// in linear light.
pub fn blendRgbLinearAlpha(dst: Rgb, src: Rgb, t_in: f32) Rgb {
    const t = std.math.clamp(t_in, 0.0, 1.0);
    if (t >= 1.0) return src;
    if (t <= 0.0) return dst;
    const d = linearizeRgb(dst);
    const s = linearizeRgb(src);
    return encodeLinearRgb(.{
        d[0] + (s[0] - d[0]) * t,
        d[1] + (s[1] - d[1]) * t,
        d[2] + (s[2] - d[2]) * t,
    });
}

/// Effective linear-blend alpha for a monochrome glyph coverage value.
/// `native` returns the coverage itself (caller handles sRGB blending);
/// `linear` returns coverage/255; `linear_corrected` applies Ghostty's
/// luminance-based weight correction using the foreground and cell background.
pub fn glyphLinearAlpha(fg: Rgb, bg: Rgb, coverage: u8, mode: AlphaBlending) f32 {
    var t: f32 = @as(f32, @floatFromInt(coverage)) / 255.0;
    if (mode != .linear_corrected) return t;
    const fg_lin = linearizeRgb(fg);
    const bg_lin = linearizeRgb(bg);
    const fg_l = luminanceLinear(fg_lin);
    const bg_l = luminanceLinear(bg_lin);
    if (@abs(fg_l - bg_l) > 0.001) {
        const target = srgbToLinearFloat(linearToSrgbFloat(fg_l) * t + linearToSrgbFloat(bg_l) * (1.0 - t));
        t = std.math.clamp((target - bg_l) / (fg_l - bg_l), 0.0, 1.0);
    }
    return t;
}

/// Composite a monochrome glyph coverage mask of `fg` over `bg` using the
/// selected alpha-blending mode. `coverage` is 0..255 (already opacity-scaled).
/// `native` uses sRGB-space interpolation; `linear` uses linear-light
/// interpolation; `linear_corrected` applies Ghostty's luminance-based
/// coverage correction before linear interpolation.
pub fn blendGlyph(fg: Rgb, bg: Rgb, coverage: u8, mode: AlphaBlending) Rgb {
    if (mode == .native) return blendRgb(bg, fg, coverage);
    if (coverage == 255) return fg;
    if (coverage == 0) return bg;
    return blendRgbLinearAlpha(bg, fg, glyphLinearAlpha(fg, bg, coverage, mode));
}

// ---------------------------------------------------------------------------
// Rgb / Rgba
// ---------------------------------------------------------------------------

pub const Rgb = struct {
    r: u8,
    g: u8,
    b: u8,

    pub const black: Rgb = .{ .r = 0, .g = 0, .b = 0 };
    pub const white: Rgb = .{ .r = 255, .g = 255, .b = 255 };

    /// Build from `0xRRGGBB`.
    pub fn fromHex(hex: u32) Rgb {
        return .{
            .r = @intCast((hex >> 16) & 0xFF),
            .g = @intCast((hex >> 8) & 0xFF),
            .b = @intCast(hex & 0xFF),
        };
    }

    /// Pack as `0xRRGGBB`.
    pub fn toHex(self: Rgb) u32 {
        return (@as(u32, self.r) << 16) | (@as(u32, self.g) << 8) | @as(u32, self.b);
    }

    /// Pack as an opaque XRGB8888 pixel (`0xFFRRGGBB`).
    pub fn toXrgb(self: Rgb) u32 {
        return 0xFF000000 | self.toHex();
    }

    /// Unpack an XRGB8888 pixel, ignoring the top byte (which may be garbage on
    /// some hardware buffers).
    pub fn fromXrgb(px: u32) Rgb {
        return fromHex(px & 0x00FFFFFF);
    }

    pub fn eql(a: Rgb, b: Rgb) bool {
        return a.r == b.r and a.g == b.g and a.b == b.b;
    }

    pub fn toRgba(self: Rgb, alpha: u8) Rgba {
        return .{ .r = self.r, .g = self.g, .b = self.b, .a = alpha };
    }

    /// Linear interpolation towards `other`; `t = 0` is `self`, `t = 255` is `other`.
    pub fn lerp(self: Rgb, other: Rgb, t: u8) Rgb {
        return .{
            .r = blendChannel(self.r, other.r, t),
            .g = blendChannel(self.g, other.g, t),
            .b = blendChannel(self.b, other.b, t),
        };
    }
};

pub const Rgba = struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8 = 255,

    pub fn init(r: u8, g: u8, b: u8, a: u8) Rgba {
        return .{ .r = r, .g = g, .b = b, .a = a };
    }

    pub fn fromHex(hex: u32, alpha: u8) Rgba {
        const rgb = Rgb.fromHex(hex);
        return .{ .r = rgb.r, .g = rgb.g, .b = rgb.b, .a = alpha };
    }

    pub fn toRgb(self: Rgba) Rgb {
        return .{ .r = self.r, .g = self.g, .b = self.b };
    }

    pub fn toXrgb(self: Rgba) u32 {
        return self.toRgb().toXrgb();
    }

    /// Pack as `0xAARRGGBB` (the alpha byte is lost when stored in XRGB8888).
    pub fn toU32(self: Rgba) u32 {
        return (@as(u32, self.a) << 24) |
            (@as(u32, self.r) << 16) |
            (@as(u32, self.g) << 8) |
            @as(u32, self.b);
    }

    /// Unpack `0xAARRGGBB`.
    pub fn fromU32(argb: u32) Rgba {
        return .{
            .r = @intCast((argb >> 16) & 0xFF),
            .g = @intCast((argb >> 8) & 0xFF),
            .b = @intCast(argb & 0xFF),
            .a = @intCast((argb >> 24) & 0xFF),
        };
    }

    /// Byte order as stored in an RGBA8888 buffer: `{ R, G, B, A }`.
    pub fn toBytes(self: Rgba) [4]u8 {
        return .{ self.r, self.g, self.b, self.a };
    }

    pub fn fromBytes(bytes: [4]u8) Rgba {
        return .{ .r = bytes[0], .g = bytes[1], .b = bytes[2], .a = bytes[3] };
    }

    pub fn mulAlpha(self: Rgba, factor: u8) Rgba {
        return .{ .r = self.r, .g = self.g, .b = self.b, .a = mul255(self.a, factor) };
    }

    pub fn eql(a: Rgba, b: Rgba) bool {
        return a.r == b.r and a.g == b.g and a.b == b.b and a.a == b.a;
    }
};

/// Marker for pixel formats used by buffer helpers.
pub const PixelFormat = enum {
    /// 32-bit little-endian `0xFFRRGGBB` (top byte ignored / forced opaque).
    xrgb8888,
    /// 4 bytes per pixel, `R, G, B, A` in memory order.
    rgba8888,
};

pub const bytes_per_pixel = struct {
    pub fn of(format: PixelFormat) u8 {
        return switch (format) {
            .xrgb8888, .rgba8888 => 4,
        };
    }
};

// ---------------------------------------------------------------------------
// Blending
// ---------------------------------------------------------------------------

/// `(a * b) / 255`, rounded to nearest.
pub fn mul255(a: u8, b: u8) u8 {
    const product: u32 = @as(u32, a) * @as(u32, b);
    return @intCast((product + 127) / 255);
}

/// Blend one channel: `src` at `alpha/255` over `dst`.
pub fn blendChannel(dst: u8, src: u8, alpha: u8) u8 {
    if (alpha == 0) return dst;
    if (alpha == 255) return src;
    const value: u32 = @as(u32, src) * @as(u32, alpha) +
        @as(u32, dst) * @as(u32, 255 - alpha);
    return @intCast((value + 127) / 255);
}

/// Source `src` at `alpha/255` over opaque `dst`.
pub fn blendRgb(dst: Rgb, src: Rgb, alpha: u8) Rgb {
    if (alpha == 255) return src;
    if (alpha == 0) return dst;
    return .{
        .r = blendChannel(dst.r, src.r, alpha),
        .g = blendChannel(dst.g, src.g, alpha),
        .b = blendChannel(dst.b, src.b, alpha),
    };
}

/// Composite `src` (a colour with per-pixel alpha) over an opaque XRGB8888 pixel.
/// The result is always opaque (`0xFFRRGGBB`).
pub fn blendOverXrgb(dst_xrgb: u32, src: Rgba) u32 {
    if (src.a == 255) return src.toXrgb();
    if (src.a == 0) return 0xFF000000 | (dst_xrgb & 0x00FFFFFF);
    return blendRgb(Rgb.fromXrgb(dst_xrgb), src.toRgb(), src.a).toXrgb();
}

/// Composite `src` at a constant `alpha` over an opaque XRGB8888 pixel.
pub fn blendRgbOverXrgb(dst_xrgb: u32, src: Rgb, alpha: u8) u32 {
    if (alpha == 255) return src.toXrgb();
    if (alpha == 0) return 0xFF000000 | (dst_xrgb & 0x00FFFFFF);
    return blendRgb(Rgb.fromXrgb(dst_xrgb), src, alpha).toXrgb();
}

/// Porter-Duff source-over for straight-alpha RGBA8888 pixels.
pub fn blendOverRgba(dst: Rgba, src: Rgba) Rgba {
    if (src.a == 0) return dst;
    if (src.a == 255) return src;
    if (dst.a == 0) return src;

    const sa: u32 = src.a;
    const da: u32 = dst.a;
    // dst alpha contribution through the source: da * (255 - sa) / 255
    const da_through: u32 = (da * (255 - sa) + 127) / 255;
    const out_a: u32 = sa + da_through;
    const out_r = (@as(u32, src.r) * sa + @as(u32, dst.r) * da_through + out_a / 2) / out_a;
    const out_g = (@as(u32, src.g) * sa + @as(u32, dst.g) * da_through + out_a / 2) / out_a;
    const out_b = (@as(u32, src.b) * sa + @as(u32, dst.b) * da_through + out_a / 2) / out_a;
    return .{
        .r = @intCast(@min(out_r, 255)),
        .g = @intCast(@min(out_g, 255)),
        .b = @intCast(@min(out_b, 255)),
        .a = @intCast(@min(out_a, 255)),
    };
}

/// Same as `blendOverRgba` but operating directly on four RGBA bytes in memory.
pub fn blendOverRgbaBytes(dst: *[4]u8, src: Rgba) void {
    const out = blendOverRgba(Rgba.fromBytes(dst.*), src);
    dst.* = out.toBytes();
}

// ---------------------------------------------------------------------------
// ANSI palettes
// ---------------------------------------------------------------------------

/// Default 16 ANSI colours (xterm values). Index 0..7 are normal, 8..15 bright.
pub const ansi16: [16]Rgb = .{
    Rgb.fromHex(0x000000), // 0 black
    Rgb.fromHex(0xCD0000), // 1 red
    Rgb.fromHex(0x00CD00), // 2 green
    Rgb.fromHex(0xCDCD00), // 3 yellow
    Rgb.fromHex(0x0000EE), // 4 blue
    Rgb.fromHex(0xCD00CD), // 5 magenta
    Rgb.fromHex(0x00CDCD), // 6 cyan
    Rgb.fromHex(0xE5E5E5), // 7 white
    Rgb.fromHex(0x7F7F7F), // 8 bright black (grey)
    Rgb.fromHex(0xFF0000), // 9 bright red
    Rgb.fromHex(0x00FF00), // 10 bright green
    Rgb.fromHex(0xFFFF00), // 11 bright yellow
    Rgb.fromHex(0x5C5CFF), // 12 bright blue
    Rgb.fromHex(0xFF00FF), // 13 bright magenta
    Rgb.fromHex(0x00FFFF), // 14 bright cyan
    Rgb.fromHex(0xFFFFFF), // 15 bright white
};

/// The six levels used by the xterm 6x6x6 colour cube.
pub const cube_levels: [6]u8 = .{ 0, 95, 135, 175, 215, 255 };

/// Standard 256-colour palette entry. Indices 0..15 come from `ansi16`,
/// 16..231 are the 6x6x6 RGB cube, 232..255 are the 24-step grey ramp.
pub fn ansi256(index: u8) Rgb {
    return ansi256WithBase(index, ansi16);
}

/// Like `ansi256` but lets the caller supply the 16 base colours so a theme can
/// recolour 0..15 while keeping the standard cube/grey ramp for 16..255.
pub fn ansi256WithBase(index: u8, base: [16]Rgb) Rgb {
    if (index < 16) return base[index];
    if (index < 232) {
        const i: u32 = index - 16;
        const r = cube_levels[i / 36];
        const g = cube_levels[(i / 6) % 6];
        const b = cube_levels[i % 6];
        return .{ .r = r, .g = g, .b = b };
    }
    const grey: u8 = @intCast(8 + 10 * @as(u32, index - 232));
    return .{ .r = grey, .g = grey, .b = grey };
}

/// A full 256-entry palette. `colors[0..16]` is theme-controlled; the rest is
/// the standard xterm cube/grey ramp unless overridden via `set`.
pub const Palette = struct {
    colors: [256]Rgb,

    pub fn init(base: [16]Rgb) Palette {
        var self: Palette = undefined;
        for (0..16) |i| self.colors[i] = base[i];
        for (16..256) |i| {
            self.colors[i] = ansi256WithBase(@intCast(i), base);
        }
        return self;
    }

    pub fn default() Palette {
        return init(ansi16);
    }

    pub fn get(self: *const Palette, index: u8) Rgb {
        return self.colors[index];
    }

    pub fn set(self: *Palette, index: u8, color: Rgb) void {
        self.colors[index] = color;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "Rgb hex and XRGB packing round trip" {
    const c = Rgb.fromHex(0x12ABEF);
    try testing.expectEqual(@as(u8, 0x12), c.r);
    try testing.expectEqual(@as(u8, 0xAB), c.g);
    try testing.expectEqual(@as(u8, 0xEF), c.b);
    try testing.expectEqual(@as(u32, 0x12ABEF), c.toHex());
    try testing.expectEqual(@as(u32, 0xFF12ABEF), c.toXrgb());
    // Top byte of an XRGB pixel is ignored on unpack.
    try testing.expect(Rgb.fromXrgb(0x0012ABEF).eql(c));
    try testing.expect(Rgb.fromXrgb(0xFF12ABEF).eql(c));
    try testing.expect(c.eql(Rgb.fromXrgb(c.toXrgb())));
}

test "Rgba packing and bytes" {
    const c = Rgba.init(0x11, 0x22, 0x33, 0x44);
    try testing.expectEqual(@as(u32, 0x44112233), c.toU32());
    try testing.expect(std.meta.eql(c, Rgba.fromU32(0x44112233)));
    try testing.expectEqualSlices(u8, &.{ 0x11, 0x22, 0x33, 0x44 }, &c.toBytes());
    try testing.expect(std.meta.eql(c, Rgba.fromBytes(c.toBytes())));
    const dimmed = c.mulAlpha(128);
    try testing.expectEqual(@as(u8, 0x22), dimmed.g); // RGB channels are unchanged
    try testing.expectEqual(@as(u8, 34), dimmed.a); // (0x44 * 128 + 127) / 255
    try testing.expectEqual(@as(u8, 0), c.mulAlpha(0).a);
    try testing.expectEqual(@as(u8, 0x44), c.mulAlpha(255).a);
}

test "blendChannel edge cases and rounding" {
    try testing.expectEqual(@as(u8, 10), blendChannel(10, 200, 0));
    try testing.expectEqual(@as(u8, 200), blendChannel(10, 200, 255));
    // 50% of black->white rounds to 128 with half-up rounding.
    try testing.expectEqual(@as(u8, 128), blendChannel(0, 255, 128));
    try testing.expectEqual(@as(u8, 127), blendChannel(0, 255, 127));
    try testing.expectEqual(@as(u8, 0), blendChannel(0, 0, 200));
    try testing.expectEqual(@as(u8, 255), blendChannel(255, 255, 128));
    // Full coverage via the glyph path (alpha 255) leaves src untouched.
    try testing.expectEqual(@as(u8, 200), blendChannel(33, 200, 255));
}

test "blendRgb and blendOverXrgb" {
    const dst = Rgb.fromHex(0x102030);
    const src = Rgb.fromHex(0xF0E0D0);
    try testing.expect(blendRgb(dst, src, 0).eql(dst));
    try testing.expect(blendRgb(dst, src, 255).eql(src));

    const half = blendOverXrgb(dst.toXrgb(), src.toRgba(128));
    const expected = Rgb{
        .r = blendChannel(0x10, 0xF0, 128),
        .g = blendChannel(0x20, 0xE0, 128),
        .b = blendChannel(0x30, 0xD0, 128),
    };
    try testing.expect(expected.eql(Rgb.fromXrgb(half)));
    try testing.expectEqual(@as(u32, 0xFF000000), half & 0xFF000000);

    // Alpha 0 and 255 are exact identities and always force an opaque top byte.
    try testing.expectEqual(@as(u32, 0xFF102030), blendOverXrgb(0x00102030, src.toRgba(0)));
    try testing.expectEqual(@as(u32, 0xFFF0E0D0), blendOverXrgb(0x00102030, src.toRgba(255)));
    try testing.expectEqual(@as(u32, 0xFF102030), blendRgbOverXrgb(0x00102030, src, 0));
    try testing.expectEqual(@as(u32, 0xFFF0E0D0), blendRgbOverXrgb(0x00102030, src, 255));
}

test "blendOverRgba source-over" {
    const solid = Rgba.init(10, 20, 30, 255);
    const half_red = Rgba.init(255, 0, 0, 128);
    const over_solid = blendOverRgba(solid, half_red);
    try testing.expectEqual(@as(u8, 255), over_solid.a);
    try testing.expectEqual(@as(u8, 133), over_solid.r); // 10 + (255-10)*128/255 ~= 133
    try testing.expectEqual(@as(u8, 10), over_solid.g);
    try testing.expectEqual(@as(u8, 15), over_solid.b);

    // Fully transparent source leaves destination untouched; fully opaque
    // source replaces it.
    const dst = Rgba.init(1, 2, 3, 100);
    try testing.expect(std.meta.eql(dst, blendOverRgba(dst, Rgba.init(9, 9, 9, 0))));
    try testing.expect(std.meta.eql(Rgba.init(9, 9, 9, 255), blendOverRgba(dst, Rgba.init(9, 9, 9, 255))));
    // Transparent destination adopts source.
    try testing.expect(std.meta.eql(half_red, blendOverRgba(Rgba.init(0, 0, 0, 0), half_red)));

    // Two half-transparent layers accumulate alpha.
    const a = Rgba.init(255, 0, 0, 128);
    const b = Rgba.init(0, 0, 255, 128);
    const ab = blendOverRgba(a, b);
    try testing.expect(ab.a > 128 and ab.a < 256);
    try testing.expect(ab.r > 50 and ab.b > 50);

    var bytes = [4]u8{ 10, 20, 30, 255 };
    blendOverRgbaBytes(&bytes, half_red);
    try testing.expectEqual(over_solid.toBytes(), bytes);
}

test "xterm 256 colour palette values" {
    try testing.expect(ansi256(0).eql(Rgb.black));
    try testing.expect(ansi256(15).eql(Rgb.white));
    try testing.expect(ansi256(16).eql(Rgb.fromHex(0x000000)));
    try testing.expect(ansi256(196).eql(Rgb.fromHex(0xFF0000)));
    try testing.expect(ansi256(46).eql(Rgb.fromHex(0x00FF00)));
    try testing.expect(ansi256(21).eql(Rgb.fromHex(0x0000FF)));
    try testing.expect(ansi256(226).eql(Rgb.fromHex(0xFFFF00)));
    try testing.expect(ansi256(231).eql(Rgb.fromHex(0xFFFFFF)));
    try testing.expect(ansi256(232).eql(Rgb.fromHex(0x080808)));
    try testing.expect(ansi256(244).eql(Rgb.fromHex(0x808080)));
    try testing.expect(ansi256(255).eql(Rgb.fromHex(0xEEEEEE)));
    // 17 = (0,0,95), 52 = (95,0,0), 59 = (95,95,95)
    try testing.expect(ansi256(17).eql(.{ .r = 0, .g = 0, .b = 95 }));
    try testing.expect(ansi256(52).eql(.{ .r = 95, .g = 0, .b = 0 }));
    try testing.expect(ansi256(59).eql(.{ .r = 95, .g = 95, .b = 95 }));
    // 16 + 36*5 + 6*5 + 5 = 231 is white (checked above).
    try testing.expectEqual(@as(u8, 231), 16 + 36 * 5 + 6 * 5 + 5);
}

test "Palette honours custom base for 0..15 and keeps standard 16..255" {
    var base = ansi16;
    base[1] = Rgb.fromHex(0x112233);
    var pal = Palette.init(base);
    try testing.expect(pal.get(1).eql(Rgb.fromHex(0x112233)));
    try testing.expect(pal.get(196).eql(Rgb.fromHex(0xFF0000)));
    try testing.expect(pal.get(232).eql(Rgb.fromHex(0x080808)));
    pal.set(196, Rgb.fromHex(0x010203));
    try testing.expect(pal.get(196).eql(Rgb.fromHex(0x010203)));

    const def = Palette.default();
    try testing.expect(def.get(4).eql(ansi16[4]));
    try testing.expect(def.get(244).eql(Rgb.fromHex(0x808080)));
}

test "alpha blending modes: sRGB, linear, linear-corrected" {
    const fg = Rgb.fromHex(0xFFFFFF);
    const bg = Rgb.fromHex(0x000000);
    try testing.expectEqual(@as(u8, 128), blendGlyph(fg, bg, 128, .native).r);
    try testing.expectEqual(@as(u8, 188), blendGlyph(fg, bg, 128, .linear).r);
    const corrected = blendGlyph(fg, bg, 128, .linear_corrected);
    try testing.expect(corrected.r >= 126 and corrected.r <= 130);
    // Light text on a dark themed pair keeps near-native weight.
    const dark_fg = Rgb.fromHex(0xC5D1D1);
    const dark_bg = Rgb.fromHex(0x002B36);
    const n = blendGlyph(dark_fg, dark_bg, 128, .native);
    const l = blendGlyph(dark_fg, dark_bg, 128, .linear);
    const c = blendGlyph(dark_fg, dark_bg, 128, .linear_corrected);
    try testing.expect(@abs(@as(i32, l.g) - @as(i32, n.g)) > 20);
    try testing.expect(@abs(@as(i32, c.g) - @as(i32, n.g)) <= 6);
    try testing.expect(AlphaBlending.fromName("linear_corrected") == .linear_corrected);
    try testing.expect(AlphaBlending.fromName("linear-corrected") == null);
    try testing.expect(std.mem.eql(u8, AlphaBlending.linear_corrected.name(), "linear_corrected"));
}
