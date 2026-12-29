//! Pure-Zig XRGB8888 test patterns for dumb-buffer presentation.
//!
//! Pixel word layout (little-endian, DRM_FORMAT_XRGB8888):
//!   bits 31..24 = X (ignored), 23..16 = R, 15..8 = G, 7..0 = B
//! so `pack(r, g, b) == 0x00RRGGBB`.
//!
//! This file has no C dependency and is unit-tested locally.

const std = @import("std");

pub const Fill = enum { solid, bars, gradient };

pub fn pack(r: u8, g: u8, b: u8) u32 {
    return (@as(u32, r) << 16) | (@as(u32, g) << 8) | @as(u32, b);
}

pub fn unpackRed(px: u32) u8 {
    return @intCast((px >> 16) & 0xff);
}
pub fn unpackGreen(px: u32) u8 {
    return @intCast((px >> 8) & 0xff);
}
pub fn unpackBlue(px: u32) u8 {
    return @intCast(px & 0xff);
}

/// Fill one XRGB8888 buffer. `pixels` must hold at least
/// `stride_pixels * height` entries, where `stride_pixels = pitch_bytes / 4`.
/// Padding pixels between `width` and `stride_pixels` are left untouched.
pub fn fill(
    pixels: []u32,
    stride_pixels: usize,
    width: usize,
    height: usize,
    kind: Fill,
    /// 0..255 base color for `.solid`; ignored otherwise.
    color: u32,
) void {
    std.debug.assert(stride_pixels >= width);
    std.debug.assert(pixels.len >= stride_pixels * height);
    if (width == 0 or height == 0) return;

    switch (kind) {
        .solid => {
            var y: usize = 0;
            while (y < height) : (y += 1) {
                @memset(pixels[y * stride_pixels ..][0..width], color);
            }
        },
        .bars => fillBars(pixels, stride_pixels, width, height),
        .gradient => fillGradient(pixels, stride_pixels, width, height),
    }
}

/// 8 SMPTE-style vertical bars (75% amplitude) with a bottom strip of
/// grayscale steps and a white 1/8-height marker strip so orientation and
/// channel order (R/G/B vs BGR) are obvious on a panel.
const bar_colors = [8]u32{
    pack(191, 191, 191), // white
    pack(191, 191, 0), // yellow
    pack(0, 191, 191), // cyan
    pack(0, 191, 0), // green
    pack(191, 0, 191), // magenta
    pack(191, 0, 0), // red
    pack(0, 0, 191), // blue
    pack(0, 0, 0), // black
};

fn fillBars(pixels: []u32, stride_pixels: usize, width: usize, height: usize) void {
    const bars_height = height * 3 / 4;

    var y: usize = 0;
    while (y < height) : (y += 1) {
        const row = pixels[y * stride_pixels ..][0..width];
        if (y < bars_height) {
            for (row, 0..) |*px, x| {
                const bar = x * bar_colors.len / width;
                px.* = bar_colors[bar];
            }
        } else {
            // Bottom quarter: 16-step grayscale ramp, left to right.
            const step_y = y - bars_height;
            for (row, 0..) |*px, x| {
                const step = x * 16 / width;
                const v: u8 = @intCast(step * 255 / 15);
                // Put a small red tick in the first row of the strip so the
                // top edge of the strip is identifiable.
                if (step_y == 0 and (x / @max(1, width / 64)) % 4 == 0) {
                    px.* = pack(255, 0, 0);
                } else {
                    px.* = pack(v, v, v);
                }
            }
        }
    }
}

fn fillGradient(pixels: []u32, stride_pixels: usize, width: usize, height: usize) void {
    const wd: u32 = @intCast(@max(1, width - 1));
    const hd: u32 = @intCast(@max(1, height - 1));
    var y: usize = 0;
    while (y < height) : (y += 1) {
        const row = pixels[y * stride_pixels ..][0..width];
        const gy: u32 = @intCast(y);
        for (row, 0..) |*px, x| {
            const gx: u32 = @intCast(x);
            const r: u8 = @intCast(gx * 255 / wd);
            const g: u8 = @intCast(gy * 255 / hd);
            const b: u8 = @intCast(((gx + gy) * 255) / (wd + hd));
            px.* = pack(r, g, b);
        }
    }
}

/// Convenience: which fill to show for frame index `i` in the demo loop.
pub fn demoFill(i: usize) struct { kind: Fill, color: u32 } {
    return switch (i % 3) {
        0 => .{ .kind = .bars, .color = 0 },
        1 => .{ .kind = .gradient, .color = 0 },
        else => .{ .kind = .solid, .color = pack(0x20, 0x60, 0xa0) },
    };
}

test "pack/unpack channel order is 0x00RRGGBB" {
    try std.testing.expectEqual(@as(u32, 0x00123456), pack(0x12, 0x34, 0x56));
    const px = pack(0xfe, 0x01, 0x80);
    try std.testing.expectEqual(@as(u8, 0xfe), unpackRed(px));
    try std.testing.expectEqual(@as(u8, 0x01), unpackGreen(px));
    try std.testing.expectEqual(@as(u8, 0x80), unpackBlue(px));
    try std.testing.expectEqual(@as(u32, 0), px >> 24);
}

test "solid fill respects pitch padding" {
    // 3 visible pixels, stride 5, 2 rows, prefilled with a canary.
    const canary: u32 = 0xdeadbeef;
    var pixels: [10]u32 = undefined;
    @memset(&pixels, canary);
    const color = pack(10, 20, 30);
    fill(&pixels, 5, 3, 2, .solid, color);
    for (0..2) |y| {
        for (0..3) |x| try std.testing.expectEqual(color, pixels[y * 5 + x]);
        try std.testing.expectEqual(canary, pixels[y * 5 + 3]);
        try std.testing.expectEqual(canary, pixels[y * 5 + 4]);
    }
}

test "bars have expected colors at sample points" {
    const w = 64;
    const h = 32;
    var pixels: [w * h]u32 = undefined;
    fill(&pixels, w, w, h, .bars, 0);
    // Top-left is white bar, x = 8/64 -> second bar (yellow) etc.
    try std.testing.expectEqual(pack(191, 191, 191), pixels[0]);
    try std.testing.expectEqual(pack(191, 191, 0), pixels[9]);
    try std.testing.expectEqual(pack(0, 0, 191), pixels[49]);
    try std.testing.expectEqual(pack(0, 0, 0), pixels[63]);
    // Bottom strip starts at 3/4 height: first row has red ticks, grayscale
    // ramp progresses left->right on the next row.
    try std.testing.expectEqual(pack(255, 0, 0), pixels[24 * w + 0]);
    try std.testing.expectEqual(pack(0, 0, 0), pixels[25 * w + 0]);
    try std.testing.expectEqual(pack(255, 255, 255), pixels[25 * w + 63]);
    // Monotonic grayscale ramp on the strip.
    var prev: u8 = 0;
    for (0..w) |x| {
        const v = unpackRed(pixels[26 * w + x]);
        try std.testing.expect(v >= prev);
        prev = v;
    }
}

test "gradient corners and monotonicity" {
    const w = 16;
    const h = 8;
    var pixels: [w * h]u32 = undefined;
    fill(&pixels, w, w, h, .gradient, 0);
    const tl = pixels[0];
    const tr = pixels[w - 1];
    const bl = pixels[(h - 1) * w];
    const br = pixels[(h - 1) * w + w - 1];
    try std.testing.expectEqual(pack(0, 0, 0), tl);
    try std.testing.expectEqual(pack(255, 0, 173), tr);
    try std.testing.expectEqual(pack(0, 255, 81), bl);
    try std.testing.expectEqual(pack(255, 255, 255), br);
    // Red increases with x only, green with y only.
    for (0..h) |y| {
        var prev_r: u8 = 0;
        for (0..w) |x| {
            const r = unpackRed(pixels[y * w + x]);
            try std.testing.expect(r >= prev_r);
            prev_r = r;
        }
    }
}
