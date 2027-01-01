//! CPU framebuffer: a strided XRGB8888 (`0xFFRRGGBB`) pixel buffer with
//! clipped rectangle filling, alpha blending, mask blending, blitting and
//! copying. Pure Zig; the same `Frame` can wrap a DRM dumb-buffer mapping via
//! `initBorrowed`.

const std = @import("std");
const color = @import("color.zig");

const Rgb = color.Rgb;
const Rgba = color.Rgba;

/// Integer pixel rectangle used for clipping results.
pub const ClipRect = struct {
    x: u32,
    y: u32,
    w: u32,
    h: u32,
};

/// Clip an arbitrary (possibly negative / oversized) pixel rectangle against a
/// `bounds_w x bounds_h` target. Returns `null` when nothing remains visible.
pub fn clipRect(x: i32, y: i32, w: i32, h: i32, bounds_w: u32, bounds_h: u32) ?ClipRect {
    if (w <= 0 or h <= 0) return null;
    const x0: i64 = @max(@as(i64, x), 0);
    const y0: i64 = @max(@as(i64, y), 0);
    const x1: i64 = @min(@as(i64, x) + @as(i64, w), @as(i64, bounds_w));
    const y1: i64 = @min(@as(i64, y) + @as(i64, h), @as(i64, bounds_h));
    if (x1 <= x0 or y1 <= y0) return null;
    return .{
        .x = @intCast(x0),
        .y = @intCast(y0),
        .w = @intCast(x1 - x0),
        .h = @intCast(y1 - y0),
    };
}

pub const Frame = struct {
    width: u32,
    height: u32,
    /// Pixels per row; always `>= width`. Extra pixels are padding and are
    /// never touched by drawing operations.
    stride: u32,
    /// Row-major XRGB8888 pixels, length `stride * height`.
    pixels: []u32,
    /// False for frames created with `initBorrowed` (e.g. an mmap'ed DRM
    /// framebuffer); `deinit` then does not free `pixels`.
    owns_pixels: bool = true,

    pub const InitError = error{ InvalidDimensions, OutOfMemory };

    /// Checked allocation: fails on zero dimensions or `stride < width`.
    pub fn initWithStride(allocator: std.mem.Allocator, width: u32, height: u32, stride: u32) InitError!Frame {
        if (width == 0 or height == 0 or stride < width) return error.InvalidDimensions;
        const total = std.math.mul(u32, stride, height) catch return error.InvalidDimensions;
        const pixels = try allocator.alloc(u32, total);
        @memset(pixels, 0xFF000000);
        return .{
            .width = width,
            .height = height,
            .stride = stride,
            .pixels = pixels,
            .owns_pixels = true,
        };
    }

    /// Allocate a tightly packed frame (`stride == width`).
    pub fn init(allocator: std.mem.Allocator, width: u32, height: u32) InitError!Frame {
        return initWithStride(allocator, width, height, width);
    }

    /// Wrap an existing pixel buffer (for example a mapped KMS/DRM buffer).
    /// The buffer must hold at least `stride * height` pixels; it is not freed
    /// by `deinit`.
    pub fn initBorrowed(pixels: []u32, width: u32, height: u32, stride: u32) InitError!Frame {
        if (width == 0 or height == 0 or stride < width) return error.InvalidDimensions;
        const total = std.math.mul(usize, stride, height) catch return error.InvalidDimensions;
        if (pixels.len < total) return error.InvalidDimensions;
        return .{
            .width = width,
            .height = height,
            .stride = stride,
            .pixels = pixels[0..total],
            .owns_pixels = false,
        };
    }

    pub fn deinit(self: *Frame, allocator: std.mem.Allocator) void {
        if (self.owns_pixels) allocator.free(self.pixels);
        self.* = undefined;
    }

    /// Opaque black clear.
    pub fn clear(self: *Frame) void {
        self.fillPixel(0xFF000000);
    }

    /// Fill the whole frame with a raw XRGB8888 value.
    pub fn fillPixel(self: *Frame, px: u32) void {
        for (0..self.height) |y| {
            @memset(self.rowSlice(@intCast(y)), px);
        }
    }

    pub fn fill(self: *Frame, rgb: Rgb) void {
        self.fillPixel(rgb.toXrgb());
    }

    /// One row slice (without padding).
    pub fn rowSlice(self: *Frame, y: u32) []u32 {
        const start = @as(usize, y) * @as(usize, self.stride);
        return self.pixels[start .. start + self.width];
    }

    pub fn rowSliceConst(self: *const Frame, y: u32) []const u32 {
        const start = @as(usize, y) * @as(usize, self.stride);
        return self.pixels[start .. start + self.width];
    }

    pub fn getPixel(self: *const Frame, x: i32, y: i32) ?u32 {
        if (x < 0 or y < 0) return null;
        const ux: u32 = @intCast(x);
        const uy: u32 = @intCast(y);
        if (ux >= self.width or uy >= self.height) return null;
        return self.pixels[@as(usize, uy) * self.stride + ux];
    }

    pub fn getPixelRgb(self: *const Frame, x: i32, y: i32) ?Rgb {
        return Rgb.fromXrgb(self.getPixel(x, y) orelse return null);
    }

    /// Unclipped-free single pixel write; out-of-bounds writes are ignored.
    pub fn putPixel(self: *Frame, x: i32, y: i32, rgb: Rgb) void {
        if (x < 0 or y < 0) return;
        const ux: u32 = @intCast(x);
        const uy: u32 = @intCast(y);
        if (ux >= self.width or uy >= self.height) return;
        self.pixels[@as(usize, uy) * self.stride + ux] = rgb.toXrgb();
    }

    /// Alpha-blend `rgb` at `alpha/255` over the existing pixel. Ignored when
    /// out of bounds or `alpha == 0`.
    pub fn blendPixel(self: *Frame, x: i32, y: i32, rgb: Rgb, alpha: u8) void {
        if (alpha == 0 or x < 0 or y < 0) return;
        const ux: u32 = @intCast(x);
        const uy: u32 = @intCast(y);
        if (ux >= self.width or uy >= self.height) return;
        const idx = @as(usize, uy) * self.stride + ux;
        self.pixels[idx] = color.blendRgbOverXrgb(self.pixels[idx], rgb, alpha);
    }

    /// Composite a straight-alpha RGBA colour over an existing pixel.
    pub fn blendPixelRgba(self: *Frame, x: i32, y: i32, rgba: Rgba) void {
        if (rgba.a == 0 or x < 0 or y < 0) return;
        const ux: u32 = @intCast(x);
        const uy: u32 = @intCast(y);
        if (ux >= self.width or uy >= self.height) return;
        const idx = @as(usize, uy) * self.stride + ux;
        self.pixels[idx] = color.blendOverXrgb(self.pixels[idx], rgba);
    }

    /// Opaque filled rectangle, clipped to the frame.
    pub fn fillRect(self: *Frame, x: i32, y: i32, w: i32, h: i32, rgb: Rgb) void {
        const c = clipRect(x, y, w, h, self.width, self.height) orelse return;
        const px = rgb.toXrgb();
        for (0..c.h) |r| {
            const row_slice = self.pixels[@as(usize, c.y + @as(u32, @intCast(r))) * self.stride ..];
            @memset(row_slice[c.x .. c.x + c.w], px);
        }
    }

    /// Semi-transparent filled rectangle: `rgba` at its own alpha over the
    /// existing pixels, clipped to the frame.
    pub fn fillRectRgba(self: *Frame, x: i32, y: i32, w: i32, h: i32, rgba: Rgba) void {
        const c = clipRect(x, y, w, h, self.width, self.height) orelse return;
        if (rgba.a == 0) return;
        const solid = rgba.toRgb().toXrgb();
        for (0..c.h) |r| {
            const y_row = @as(usize, c.y + @as(u32, @intCast(r))) * self.stride;
            const row_slice = self.pixels[y_row + c.x .. y_row + c.x + c.w];
            if (rgba.a == 255) {
                @memset(row_slice, solid);
            } else {
                for (row_slice) |*p| p.* = color.blendOverXrgb(p.*, rgba);
            }
        }
    }

    /// Blend a solid colour at a constant alpha over a clipped rectangle.
    pub fn fillRectAlpha(self: *Frame, x: i32, y: i32, w: i32, h: i32, rgb: Rgb, alpha: u8) void {
        self.fillRectRgba(x, y, w, h, rgb.toRgba(alpha));
    }

    /// Blend an 8-bit coverage mask (e.g. a glyph bitmap) in `rgb` at `alpha`.
    /// `mask` is row-major `w x h` with `mask_stride` bytes per row (pass `w`
    /// for tightly packed masks). Fully clipped: pixels outside the frame are
    /// skipped, so callers may pass negative origins.
    pub fn blendMask(
        self: *Frame,
        x: i32,
        y: i32,
        w: u32,
        h: u32,
        mask: []const u8,
        mask_stride: u32,
        rgb: Rgb,
        alpha: u8,
    ) void {
        self.blendMaskRegion(x, y, w, h, mask, mask_stride, 0, 0, rgb, alpha);
    }

    /// Gamma-aware variant of `blendMaskRegion`: `rgb` is the glyph foreground,
    /// `bg` is the resolved cell background, and `blending` selects sRGB,
    /// linear or linear-corrected coverage compositing. `linear` and
    /// `linear_corrected` composite over `bg` (matching the GPU pipeline).
    pub fn blendMaskRegionMode(
        self: *Frame,
        x: i32,
        y: i32,
        w: u32,
        h: u32,
        mask: []const u8,
        mask_stride: u32,
        src_x: u32,
        src_y: u32,
        rgb: Rgb,
        bg: Rgb,
        alpha: u8,
        blending: color.AlphaBlending,
    ) void {
        if (blending == .native) {
            self.blendMaskRegion(x, y, w, h, mask, mask_stride, src_x, src_y, rgb, alpha);
            return;
        }
        if (alpha == 0 or w == 0 or h == 0) return;
        if (mask.len < @as(usize, mask_stride) * @as(usize, h)) return;
        if (@as(u64, src_x) + w > mask_stride) return;
        if (@as(usize, src_y) + h > mask.len / mask_stride) return;
        const c = clipRect(x, y, @intCast(w), @intCast(h), self.width, self.height) orelse return;
        const cw: usize = c.w;
        const ch: usize = c.h;
        const off_x: usize = @intCast(@as(i64, c.x) - @as(i64, x));
        const off_y: usize = @intCast(@as(i64, c.y) - @as(i64, y));
        for (0..ch) |r| {
            const src_row = @as(usize, src_y + off_y + @as(u32, @intCast(r))) * mask_stride + src_x + off_x;
            const dst_row = @as(usize, c.y + @as(u32, @intCast(r))) * self.stride + c.x;
            const src = mask[src_row .. src_row + cw];
            const dst = self.pixels[dst_row .. dst_row + cw];
            for (src, dst) |cov, *p| {
                if (cov == 0) continue;
                const a: u8 = if (alpha == 255) cov else color.mul255(cov, alpha);
                const t = color.glyphLinearAlpha(rgb, bg, a, blending);
                p.* = color.blendRgbLinearAlpha(Rgb.fromXrgb(p.*), rgb, t).toXrgb();
            }
        }
    }

    /// Like `blendMask`, but reads the `w x h` source region starting at
    /// (`src_x`, `src_y`) inside `mask` (for drawing a glyph out of an atlas
    /// page without copying). Destination clipping is identical.
    pub fn blendMaskRegion(
        self: *Frame,
        x: i32,
        y: i32,
        w: u32,
        h: u32,
        mask: []const u8,
        mask_stride: u32,
        src_x: u32,
        src_y: u32,
        rgb: Rgb,
        alpha: u8,
    ) void {
        if (alpha == 0 or w == 0 or h == 0) return;
        if (mask.len < @as(usize, mask_stride) * @as(usize, h)) return;
        // Source region must lie inside the mask.
        if (@as(u64, src_x) + w > mask_stride) return;
        if (@as(usize, src_y) + h > mask.len / mask_stride) return;
        const c = clipRect(x, y, @intCast(w), @intCast(h), self.width, self.height) orelse return;
        const cw: usize = c.w;
        const ch: usize = c.h;
        const off_x: usize = @intCast(@as(i64, c.x) - @as(i64, x));
        const off_y: usize = @intCast(@as(i64, c.y) - @as(i64, y));
        for (0..ch) |r| {
            const src_row = @as(usize, src_y + off_y + @as(u32, @intCast(r))) * mask_stride + src_x + off_x;
            const dst_row = @as(usize, c.y + @as(u32, @intCast(r))) * self.stride + c.x;
            const src = mask[src_row .. src_row + cw];
            const dst = self.pixels[dst_row .. dst_row + cw];
            for (src, dst) |cov, *p| {
                if (cov == 0) continue;
                const a: u8 = if (alpha == 255) cov else color.mul255(cov, alpha);
                p.* = color.blendRgbOverXrgb(p.*, rgb, a);
            }
        }
    }

    /// Blend a straight-alpha RGBA8888 source region over the frame.
    ///
    /// `pixels` is a row-major RGBA8 buffer with `pixels_stride` pixels per
    /// row (pass the image/atlas width). The `w x h` region at (`src_x`,
    /// `src_y`) is composited at top-left (`x`, `y`) with a constant `opacity`
    /// multiplier (0 = skip, 255 = use source alpha as-is). Fully clipped, so
    /// negative destinations are fine. Used for colour glyphs (atlas pages in
    /// RGBA format) and CPU image reference drawing.
    pub fn blendRgbaRegion(
        self: *Frame,
        x: i32,
        y: i32,
        w: u32,
        h: u32,
        pixels: []const u8,
        pixels_stride: u32,
        src_x: u32,
        src_y: u32,
        opacity: u8,
    ) void {
        self.blendRgbaRegionMode(x, y, w, h, pixels, pixels_stride, src_x, src_y, opacity, .native);
    }

    pub fn blendRgbaRegionMode(
        self: *Frame,
        x: i32,
        y: i32,
        w: u32,
        h: u32,
        pixels: []const u8,
        pixels_stride: u32,
        src_x: u32,
        src_y: u32,
        opacity: u8,
        blending: color.AlphaBlending,
    ) void {
        if (opacity == 0 or w == 0 or h == 0) return;
        if (pixels_stride < w or @as(u64, src_x) + w > pixels_stride) return;
        const stride_bytes = @as(usize, pixels_stride) * 4;
        if (pixels.len < stride_bytes * @as(usize, h)) return;
        if (@as(usize, src_y) + h > pixels.len / stride_bytes) return;
        const c = clipRect(x, y, @intCast(w), @intCast(h), self.width, self.height) orelse return;
        const cw: usize = c.w;
        const ch: usize = c.h;
        const off_x: usize = @intCast(@as(i64, c.x) - @as(i64, x));
        const off_y: usize = @intCast(@as(i64, c.y) - @as(i64, y));
        for (0..ch) |r| {
            const src_row = @as(usize, src_y + off_y + @as(u32, @intCast(r))) * stride_bytes +
                (@as(usize, src_x) + off_x) * 4;
            const dst_row = @as(usize, c.y + @as(u32, @intCast(r))) * self.stride + c.x;
            for (0..cw) |i| {
                const s = pixels[src_row + i * 4 ..][0..4];
                const a = if (opacity == 255) s[3] else color.mul255(s[3], opacity);
                if (a == 0) continue;
                const dst = &self.pixels[dst_row + i];
                const src_rgb: Rgb = .{ .r = s[0], .g = s[1], .b = s[2] };
                if (a == 255) {
                    dst.* = src_rgb.toXrgb();
                } else if (blending == .native) {
                    dst.* = color.blendRgbOverXrgb(dst.*, src_rgb, a);
                } else {
                    dst.* = color.blendRgbLinear(Rgb.fromXrgb(dst.*), src_rgb, a).toXrgb();
                }
            }
        }
    }

    /// Composite a straight-alpha RGBA8888 source region (`src_w x src_h` at
    /// `src_x`, `src_y` inside a `tex_w x tex_h` texture) into the destination
    /// rectangle (`dst_x`, `dst_y`, `dst_w`, `dst_h`), clipped to the frame.
    /// Scaling uses nearest-neighbor sampling (matching the GPU renderer's
    /// `GL_NEAREST` image filtering) and `opacity` multiplies source alpha.
    pub fn blendRgbaScaledNearest(
        self: *Frame,
        dst_x: i32,
        dst_y: i32,
        dst_w: u32,
        dst_h: u32,
        pixels: []const u8,
        tex_w: u32,
        tex_h: u32,
        src_x: u32,
        src_y: u32,
        src_w: u32,
        src_h: u32,
        opacity: u8,
    ) void {
        self.blendRgbaScaledNearestMode(dst_x, dst_y, dst_w, dst_h, pixels, tex_w, tex_h, src_x, src_y, src_w, src_h, opacity, .native);
    }

    pub fn blendRgbaScaledNearestMode(
        self: *Frame,
        dst_x: i32,
        dst_y: i32,
        dst_w: u32,
        dst_h: u32,
        pixels: []const u8,
        tex_w: u32,
        tex_h: u32,
        src_x: u32,
        src_y: u32,
        src_w: u32,
        src_h: u32,
        opacity: u8,
        blending: color.AlphaBlending,
    ) void {
        if (opacity == 0 or dst_w == 0 or dst_h == 0 or src_w == 0 or src_h == 0) return;
        if (tex_w == 0 or tex_h == 0) return;
        if (@as(u64, src_x) + src_w > tex_w or @as(u64, src_y) + src_h > tex_h) return;
        const need = std.math.mul(usize, @as(usize, tex_w) * @as(usize, tex_h), 4) catch return;
        if (pixels.len < need) return;
        const c = clipRectI64(dst_x, dst_y, dst_w, dst_h, self.width, self.height) orelse return;
        const off_x: u64 = @intCast(@as(i64, c.x) - @as(i64, dst_x));
        const off_y: u64 = @intCast(@as(i64, c.y) - @as(i64, dst_y));
        const stride_bytes = @as(usize, tex_w) * 4;
        for (0..c.h) |r| {
            const dy: u64 = off_y + r;
            const sy_rel: u32 = @intCast(@min(
                @as(u128, src_h) - 1,
                ((@as(u128, dy) * 2 + 1) * @as(u128, src_h)) / (@as(u128, dst_h) * 2),
            ));
            const src_row = @as(usize, src_y + sy_rel) * stride_bytes;
            const dst_row = @as(usize, c.y + @as(u32, @intCast(r))) * self.stride + c.x;
            for (0..c.w) |i| {
                const dx: u64 = off_x + i;
                const sx_rel: u32 = @intCast(@min(
                    @as(u128, src_w) - 1,
                    ((@as(u128, dx) * 2 + 1) * @as(u128, src_w)) / (@as(u128, dst_w) * 2),
                ));
                const s = pixels[src_row + (@as(usize, src_x) + sx_rel) * 4 ..][0..4];
                const a = if (opacity == 255) s[3] else color.mul255(s[3], opacity);
                if (a == 0) continue;
                const rgb: Rgb = .{ .r = s[0], .g = s[1], .b = s[2] };
                const dst = &self.pixels[dst_row + i];
                if (a == 255) {
                    dst.* = rgb.toXrgb();
                } else if (blending == .native) {
                    dst.* = color.blendRgbOverXrgb(dst.*, rgb, a);
                } else {
                    dst.* = color.blendRgbLinearAlpha(Rgb.fromXrgb(dst.*), rgb, @as(f32, @floatFromInt(a)) / 255.0).toXrgb();
                }
            }
        }
    }

    /// Copy pixels from `src` (top-left `dst_x`, `dst_y`), clipped. Overlapping
    /// regions of the same frame are handled with memmove semantics.
    pub fn blit(self: *Frame, dst_x: i32, dst_y: i32, src: *const Frame) void {
        self.blitRegion(dst_x, dst_y, src, 0, 0, @intCast(src.width), @intCast(src.height), 255);
    }

    /// Like `blit`, but blend the source at a constant `alpha`.
    pub fn blitAlpha(self: *Frame, dst_x: i32, dst_y: i32, src: *const Frame, alpha: u8) void {
        self.blitRegion(dst_x, dst_y, src, 0, 0, @intCast(src.width), @intCast(src.height), alpha);
    }

    /// Copy a rectangular region of `src` to (`dst_x`, `dst_y`) in this frame,
    /// clipping against both frames. `src` may be `self`.
    pub fn copyRect(self: *Frame, dst_x: i32, dst_y: i32, src: *const Frame, src_x: i32, src_y: i32, w: i32, h: i32) void {
        self.blitRegion(dst_x, dst_y, src, src_x, src_y, w, h, 255);
    }

    /// Implementation for blit/copyRect. `alpha == 255` means raw copy.
    fn blitRegion(self: *Frame, dst_x: i32, dst_y: i32, src: *const Frame, src_x: i32, src_y: i32, w: i32, h: i32, alpha: u8) void {
        if (alpha == 0 or w <= 0 or h <= 0) return;

        // Clip the source rectangle against the source frame first.
        const sc = clipRect(src_x, src_y, w, h, src.width, src.height) orelse return;
        // Destination offset of the clipped source origin.
        const dx: i64 = @as(i64, dst_x) + (@as(i64, sc.x) - @as(i64, src_x));
        const dy: i64 = @as(i64, dst_y) + (@as(i64, sc.y) - @as(i64, src_y));
        // Then clip against the destination frame.
        const dc = clipRectI64(dx, dy, sc.w, sc.h, self.width, self.height) orelse return;
        const off_x: u32 = @intCast(@as(i64, dc.x) - dx);
        const off_y: u32 = @intCast(@as(i64, dc.y) - dy);
        const sx0: usize = @as(usize, sc.x) + off_x;
        const sy0: usize = @as(usize, sc.y) + off_y;
        const cw: usize = dc.w;
        const ch: usize = dc.h;

        const same_buffer = @intFromPtr(self.pixels.ptr) == @intFromPtr(src.pixels.ptr);
        const src_stride: usize = src.stride;
        const dst_stride: usize = self.stride;

        if (alpha == 255) {
            if (same_buffer) {
                // Self-copy. Rows are visited starting from the side nearest the
                // destination when moving vertically; within a row the copy
                // direction depends on the horizontal offset.
                const dest_above = @as(usize, dc.y) < sy0;
                var step: usize = 0;
                while (step < ch) : (step += 1) {
                    const r = if (dest_above) step else ch - 1 - step;
                    const si = (sy0 + r) * src_stride + sx0;
                    const di = (@as(usize, dc.y) + r) * dst_stride + dc.x;
                    if (di <= si) {
                        std.mem.copyForwards(u32, self.pixels[di .. di + cw], self.pixels[si .. si + cw]);
                    } else {
                        std.mem.copyBackwards(u32, self.pixels[di .. di + cw], self.pixels[si .. si + cw]);
                    }
                }
            } else {
                for (0..ch) |r| {
                    const si = (sy0 + r) * src_stride + sx0;
                    const di = (@as(usize, dc.y) + r) * dst_stride + dc.x;
                    @memcpy(self.pixels[di .. di + cw], src.pixels[si .. si + cw]);
                }
            }
        } else {
            for (0..ch) |r| {
                const si = (sy0 + r) * src_stride + sx0;
                const di = (@as(usize, dc.y) + r) * dst_stride + dc.x;
                for (0..cw) |i| {
                    const src_px = src.pixels[si + i];
                    // If src aliases self, read before write per pixel.
                    self.pixels[di + i] = color.blendRgbOverXrgb(self.pixels[di + i], Rgb.fromXrgb(src_px), alpha);
                }
            }
        }
    }
};

fn clipRectI64(x: i64, y: i64, w: u32, h: u32, bounds_w: u32, bounds_h: u32) ?ClipRect {
    if (w == 0 or h == 0) return null;
    const x0: i64 = @max(x, 0);
    const y0: i64 = @max(y, 0);
    const x1: i64 = @min(x + @as(i64, w), @as(i64, bounds_w));
    const y1: i64 = @min(y + @as(i64, h), @as(i64, bounds_h));
    if (x1 <= x0 or y1 <= y0) return null;
    return .{ .x = @intCast(x0), .y = @intCast(y0), .w = @intCast(x1 - x0), .h = @intCast(y1 - y0) };
}

/// Fill an RGBA8888 byte buffer (four bytes per pixel, `R, G, B, A` in memory)
/// with a solid colour. `stride` is in bytes and must be `>= width * 4`.
pub fn fillRgbaBuffer(buffer: []u8, width: u32, height: u32, stride: u32, rgba: Rgba) void {
    if (width == 0 or height == 0 or stride < width * 4) return;
    if (buffer.len < @as(usize, stride) * height) return;
    const bytes = rgba.toBytes();
    for (0..height) |y| {
        const row_start = y * stride;
        var x: u32 = 0;
        while (x < width) : (x += 1) {
            @memcpy(buffer[row_start + x * 4 ..][0..4], &bytes);
        }
    }
}

/// Alpha-composite `src` over the RGBA8888 pixel at `buffer[offset..offset+4]`.
pub fn blendRgbaPixel(buffer: []u8, offset: usize, src: Rgba) void {
    if (offset + 4 > buffer.len) return;
    var px = [4]u8{ buffer[offset], buffer[offset + 1], buffer[offset + 2], buffer[offset + 3] };
    color.blendOverRgbaBytes(&px, src);
    @memcpy(buffer[offset..][0..4], &px);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "clipRect handles negative, partial, outside and overflowing rectangles" {
    try testing.expect(clipRect(0, 0, 10, 10, 100, 100) != null);
    try testing.expectEqual(ClipRect{ .x = 0, .y = 0, .w = 10, .h = 10 }, clipRect(0, 0, 10, 10, 100, 100).?);
    try testing.expectEqual(ClipRect{ .x = 0, .y = 0, .w = 6, .h = 6 }, clipRect(-4, -3, 10, 9, 100, 100).?);
    try testing.expectEqual(ClipRect{ .x = 8, .y = 8, .w = 2, .h = 2 }, clipRect(8, 8, 50, 50, 10, 10).?);
    try testing.expect(clipRect(10, 0, 5, 5, 10, 10) == null);
    try testing.expect(clipRect(0, 10, 5, 5, 10, 10) == null);
    try testing.expect(clipRect(-5, 0, 5, 5, 10, 10) == null);
    try testing.expect(clipRect(0, 0, 0, 5, 10, 10) == null);
    try testing.expect(clipRect(0, 0, 5, -1, 10, 10) == null);
    // x + w overflowing i32 must not wrap into a bogus visible rectangle.
    try testing.expectEqual(ClipRect{ .x = 0, .y = 0, .w = 10, .h = 10 }, clipRect(0, 0, std.math.maxInt(i32), std.math.maxInt(i32), 10, 10).?);
    try testing.expect(clipRect(std.math.maxInt(i32) - 1, 0, 100, 10, 10, 10) == null);
}

test "Frame allocation, initial state, padding and validation" {
    const allocator = testing.allocator;
    var frame = try Frame.init(allocator, 4, 3);
    defer frame.deinit(allocator);
    try testing.expectEqual(@as(u32, 4), frame.width);
    try testing.expectEqual(@as(u32, 4), frame.stride);
    try testing.expectEqual(@as(usize, 12), frame.pixels.len);
    for (frame.pixels) |px| try testing.expectEqual(@as(u32, 0xFF000000), px);

    // Padding pixels beyond `width` are never touched by drawing operations.
    var wide = try Frame.initWithStride(allocator, 3, 2, 5);
    defer wide.deinit(allocator);
    @memset(wide.pixels, 0xDEADBEEF);
    wide.fill(Rgb.fromHex(0x102030));
    wide.fillRect(0, 0, 10, 10, Rgb.fromHex(0xFFFFFF));
    for (0..2) |y| {
        const base = y * 5;
        try testing.expectEqual(@as(u32, 0xFFFFFFFF), wide.pixels[base + 0]);
        try testing.expectEqual(@as(u32, 0xFFFFFFFF), wide.pixels[base + 2]);
        try testing.expectEqual(@as(u32, 0xDEADBEEF), wide.pixels[base + 3]);
        try testing.expectEqual(@as(u32, 0xDEADBEEF), wide.pixels[base + 4]);
    }

    try testing.expectError(error.InvalidDimensions, Frame.init(allocator, 0, 4));
    try testing.expectError(error.InvalidDimensions, Frame.init(allocator, 4, 0));
    try testing.expectError(error.InvalidDimensions, Frame.initWithStride(allocator, 4, 2, 3));
    try testing.expectError(error.InvalidDimensions, Frame.init(allocator, 0xFFFFFFFF, 0xFFFFFFFF));
}

test "Frame borrowed buffer is not owned" {
    var backing: [8]u32 = @splat(0);
    var frame = try Frame.initBorrowed(&backing, 3, 2, 4);
    try testing.expect(!frame.owns_pixels);
    frame.fill(Rgb.fromHex(0xABCDEF));
    try testing.expectEqual(@as(u32, 0xFFABCDEF), backing[0]);
    try testing.expectEqual(@as(u32, 0xFFABCDEF), backing[6]);
    // The fourth column is stride padding and stays untouched.
    try testing.expectEqual(@as(u32, 0), backing[3]);
    try testing.expectEqual(@as(u32, 0), backing[7]);
    try testing.expectError(error.InvalidDimensions, Frame.initBorrowed(&backing, 3, 2, 2));
    try testing.expectError(error.InvalidDimensions, Frame.initBorrowed(&backing, 3, 3, 4));
}

test "fillRect clips on all sides and is exact inside" {
    const allocator = testing.allocator;
    var frame = try Frame.init(allocator, 6, 4);
    defer frame.deinit(allocator);
    frame.fill(Rgb.fromHex(0x000000));

    frame.fillRect(-2, -1, 4, 3, Rgb.fromHex(0xFF0000));
    // Visible part is x 0..1, y 0..1.
    try testing.expectEqual(@as(u32, 0xFFFF0000), frame.getPixel(0, 0).?);
    try testing.expectEqual(@as(u32, 0xFFFF0000), frame.getPixel(1, 1).?);
    try testing.expectEqual(@as(u32, 0xFF000000), frame.getPixel(2, 1).?);
    try testing.expectEqual(@as(u32, 0xFF000000), frame.getPixel(0, 2).?);

    frame.fillRect(4, 2, 10, 10, Rgb.fromHex(0x00FF00));
    try testing.expectEqual(@as(u32, 0xFF00FF00), frame.getPixel(4, 2).?);
    try testing.expectEqual(@as(u32, 0xFF00FF00), frame.getPixel(5, 3).?);
    try testing.expectEqual(@as(u32, 0xFF000000), frame.getPixel(3, 2).?);

    // Completely outside: no effect.
    frame.fillRect(100, 100, 5, 5, Rgb.white);
    frame.fillRect(-100, 0, 5, 5, Rgb.white);
    frame.fillRect(0, 0, 0, 5, Rgb.white);
    try testing.expectEqual(@as(u32, 0xFF000000), frame.getPixel(0, 3).?);
    try testing.expectEqual(@as(u32, 0xFF000000), frame.getPixel(3, 0).?);
}

test "fillRectAlpha and blendPixel blend correctly and clip" {
    const allocator = testing.allocator;
    var frame = try Frame.init(allocator, 2, 1);
    defer frame.deinit(allocator);
    frame.fill(Rgb.black);

    frame.fillRectAlpha(-1, -1, 4, 4, Rgb.white, 128);
    try testing.expectEqual(@as(u32, 0xFF808080), frame.getPixel(0, 0).?);
    try testing.expectEqual(@as(u32, 0xFF808080), frame.getPixel(1, 0).?);

    // Full replacement with opaque fillRectRgba.
    frame.fillRectRgba(0, 0, 1, 1, Rgba.init(1, 2, 3, 255));
    try testing.expectEqual(@as(u32, 0xFF010203), frame.getPixel(0, 0).?);
    // Zero alpha is a no-op.
    frame.fillRectRgba(0, 0, 2, 1, Rgba.init(255, 255, 255, 0));
    try testing.expectEqual(@as(u32, 0xFF808080), frame.getPixel(1, 0).?);

    // blendPixel out-of-bounds is ignored, in-bounds works.
    frame.blendPixel(-1, 0, Rgb.white, 255);
    frame.blendPixel(2, 0, Rgb.white, 255);
    frame.blendPixel(0, 5, Rgb.white, 255);
    frame.blendPixel(0, 0, Rgb.fromHex(0xFFFFFF), 255);
    try testing.expectEqual(@as(u32, 0xFFFFFFFF), frame.getPixel(0, 0).?);
    frame.blendPixelRgba(1, 0, Rgba.init(0, 0, 0, 255));
    try testing.expectEqual(@as(u32, 0xFF000000), frame.getPixel(1, 0).?);
    try testing.expectEqual(@as(?u32, null), frame.getPixel(2, 0));
    try testing.expectEqual(@as(?Rgb, null), frame.getPixelRgb(-1, 0));
}

test "blendMask composites synthetic coverage with clipping" {
    const allocator = testing.allocator;
    var frame = try Frame.init(allocator, 4, 3);
    defer frame.deinit(allocator);
    frame.fill(Rgb.black);

    // 2x2 mask: [0, 255; 128, 255] drawn at (-1, -1).
    const mask = [_]u8{ 0, 255, 128, 255 };
    frame.blendMask(-1, -1, 2, 2, &mask, 2, Rgb.fromHex(0xFFFFFF), 255);
    // mask(1,1)=255 lands at (0,0); mask(1,0)=255 at (0,-1) is clipped;
    // mask(0,1)=128 lands at (-1,0) clipped; mask(0,0)=0 at (-1,-1).
    try testing.expectEqual(@as(u32, 0xFFFFFFFF), frame.getPixel(0, 0).?);
    try testing.expectEqual(@as(u32, 0xFF000000), frame.getPixel(1, 0).?);
    try testing.expectEqual(@as(u32, 0xFF000000), frame.getPixel(0, 1).?);
    try testing.expectEqual(@as(u32, 0xFF000000), frame.getPixel(1, 1).?);

    // Strided mask (padded rows) and 50% constant alpha.
    const strided = [_]u8{ 255, 255, 0, 255, 0, 0 };
    frame.fill(Rgb.black);
    frame.blendMask(0, 0, 2, 2, &strided, 3, Rgb.white, 128);
    try testing.expectEqual(@as(u32, 0xFF808080), frame.getPixel(0, 0).?);
    try testing.expectEqual(@as(u32, 0xFF808080), frame.getPixel(1, 0).?);
    try testing.expectEqual(@as(u32, 0xFF808080), frame.getPixel(0, 1).?);
    try testing.expectEqual(@as(u32, 0xFF000000), frame.getPixel(1, 1).?);

    // Truncated mask buffer is rejected rather than read out of bounds.
    frame.blendMask(0, 0, 2, 2, &mask, 2, Rgb.white, 255);
}

test "blit clipping details" {
    const allocator = testing.allocator;
    var src = try Frame.init(allocator, 3, 2);
    defer src.deinit(allocator);
    var i: u32 = 1;
    for (0..2) |y| {
        for (0..3) |x| {
            src.putPixel(@intCast(x), @intCast(y), Rgb.fromHex(i));
            i += 1;
        }
    }
    // src rows: [1 2 3], [4 5 6] where colour = 0x00000N.

    var dst = try Frame.init(allocator, 5, 4);
    defer dst.deinit(allocator);
    dst.fill(Rgb.black);

    dst.blit(-1, -1, &src);
    // Visible: dst(0,0)=src(1,1)=5, dst(1,0)=src(2,1)=6; nothing else.
    try testing.expectEqual(@as(u32, 0xFF000005), dst.getPixel(0, 0).?);
    try testing.expectEqual(@as(u32, 0xFF000006), dst.getPixel(1, 0).?);
    try testing.expectEqual(@as(u32, 0xFF000000), dst.getPixel(2, 0).?);
    try testing.expectEqual(@as(u32, 0xFF000000), dst.getPixel(0, 1).?);

    dst.fill(Rgb.black);
    dst.blit(3, 2, &src);
    // Visible: dst(3,2)=src(0,0)=1, dst(4,2)=2, dst(3,3)=4, dst(4,3)=5.
    try testing.expectEqual(@as(u32, 0xFF000001), dst.getPixel(3, 2).?);
    try testing.expectEqual(@as(u32, 0xFF000002), dst.getPixel(4, 2).?);
    try testing.expectEqual(@as(u32, 0xFF000004), dst.getPixel(3, 3).?);
    try testing.expectEqual(@as(u32, 0xFF000005), dst.getPixel(4, 3).?);
    try testing.expectEqual(@as(u32, 0xFF000000), dst.getPixel(2, 2).?);

    // Entirely off-screen: no-op.
    dst.fill(Rgb.black);
    dst.blit(10, 0, &src);
    dst.blit(0, 10, &src);
    dst.blit(-10, 0, &src);
    for (dst.pixels) |px| try testing.expectEqual(@as(u32, 0xFF000000), px);

    // blitAlpha at 50% white source over black -> grey.
    var white_src = try Frame.init(allocator, 2, 2);
    defer white_src.deinit(allocator);
    white_src.fill(Rgb.white);
    dst.blitAlpha(1, 1, &white_src, 128);
    try testing.expectEqual(@as(u32, 0xFF808080), dst.getPixel(1, 1).?);
    try testing.expectEqual(@as(u32, 0xFF808080), dst.getPixel(2, 2).?);
    try testing.expectEqual(@as(u32, 0xFF000000), dst.getPixel(0, 0).?);
    try testing.expectEqual(@as(u32, 0xFF000000), dst.getPixel(3, 1).?);
}

test "copyRect copies a sub-region and supports overlapping self copy" {
    const allocator = testing.allocator;
    var frame = try Frame.init(allocator, 5, 1);
    defer frame.deinit(allocator);
    for (0..5) |x| frame.putPixel(@intCast(x), 0, Rgb.fromHex(@intCast(x + 1)));
    // [1 2 3 4 5] -> copy [0..3) to offset 2 -> [1 2 1 2 3]
    frame.copyRect(2, 0, &frame, 0, 0, 3, 1);
    const expect1 = [_]u32{ 1, 2, 1, 2, 3 };
    for (expect1, 0..) |v, x| try testing.expectEqual(@as(u32, 0xFF000000) | v, frame.getPixel(@intCast(x), 0).?);

    // Copy [2..5) = [1 2 3] to offset 0 (forward overlap: dst before src) -> [1 2 3 2 3]
    frame.copyRect(0, 0, &frame, 2, 0, 3, 1);
    const expect2 = [_]u32{ 1, 2, 3, 2, 3 };
    for (expect2, 0..) |v, x| try testing.expectEqual(@as(u32, 0xFF000000) | v, frame.getPixel(@intCast(x), 0).?);

    // Source region partly outside the source frame is clipped.
    var other = try Frame.init(allocator, 2, 2);
    defer other.deinit(allocator);
    other.fill(Rgb.fromHex(0x00FF00));
    frame.fill(Rgb.black);
    frame.copyRect(1, 0, &other, -1, 0, 2, 2);
    // src_x=-1 means src(0,0) maps to dest(2,0); the two visible rows clip to one.
    try testing.expectEqual(@as(u32, 0xFF00FF00), frame.getPixel(2, 0).?);
    try testing.expectEqual(@as(u32, 0xFF000000), frame.getPixel(1, 0).?);
    try testing.expectEqual(@as(u32, 0xFF000000), frame.getPixel(0, 0).?);
}

test "RGBA buffer helpers" {
    var buf: [3 * 4 * 2]u8 = undefined;
    fillRgbaBuffer(&buf, 3, 2, 2 * 4 + 4, Rgba.init(1, 2, 3, 4));
    // Row 0 pixels 0..2 and one padding pixel, row 1 pixels at stride 12.
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 1, 2, 3, 4, 1, 2, 3, 4 }, buf[0..12]);
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 1, 2, 3, 4, 1, 2, 3, 4 }, buf[12..24]);

    var pixel = [4]u8{ 0, 0, 0, 255 };
    blendRgbaPixel(&pixel, 0, Rgba.init(255, 0, 0, 128));
    try testing.expectEqual(@as(u8, 128), pixel[0]);
    try testing.expectEqual(@as(u8, 255), pixel[3]);
    // Out-of-range offset is a no-op.
    blendRgbaPixel(&pixel, 2, Rgba.init(255, 255, 255, 255));
    try testing.expectEqual(@as(u8, 128), pixel[0]);
}

test "row accessors" {
    const allocator = testing.allocator;
    var frame = try Frame.initWithStride(allocator, 3, 2, 5);
    defer frame.deinit(allocator);
    frame.fill(Rgb.fromHex(0x112233));
    const r0 = frame.rowSlice(0);
    try testing.expectEqual(@as(usize, 3), r0.len);
    try testing.expectEqual(@as(u32, 0xFF112233), r0[2]);
    frame.rowSlice(1)[1] = 0xFF445566;
    try testing.expectEqual(@as(u32, 0xFF445566), frame.pixels[5 + 1]);
    try testing.expectEqual(@as(u32, 0xFF445566), frame.rowSliceConst(1)[1]);
}

test "blendRgbaScaledNearest matches GPU nearest sampling, crops, opacity and clipping" {
    const allocator = testing.allocator;
    // 2x2 texture: red, green / blue, white (all opaque).
    const tex = [_]u8{
        255, 0,   0,   255,
        0,   255, 0,   255,
        0,   0,   255, 255,
        255, 255, 255, 255,
    };
    var frame = try Frame.init(allocator, 8, 6);
    defer frame.deinit(allocator);
    frame.fill(Rgb.black);

    // 1:1 top-left at (0,0).
    frame.blendRgbaScaledNearest(0, 0, 2, 2, &tex, 2, 2, 0, 0, 2, 2, 255);
    try testing.expectEqual(Rgb.fromHex(0xFF0000).toXrgb(), frame.getPixel(0, 0).?);
    try testing.expectEqual(Rgb.fromHex(0x00FF00).toXrgb(), frame.getPixel(1, 0).?);
    try testing.expectEqual(Rgb.fromHex(0x0000FF).toXrgb(), frame.getPixel(0, 1).?);
    try testing.expectEqual(Rgb.fromHex(0xFFFFFF).toXrgb(), frame.getPixel(1, 1).?);

    // Crop top-left texel and scale to 2x2 at (3,0): all red.
    frame.blendRgbaScaledNearest(3, 0, 2, 2, &tex, 2, 2, 0, 0, 1, 1, 255);
    for (0..2) |y| for (0..2) |x| {
        try testing.expectEqual(Rgb.fromHex(0xFF0000).toXrgb(), frame.getPixel(@intCast(3 + x), @intCast(y)).?);
    };

    // Scaled 2x2 -> 4x4 at (0,2): nearest duplicates each texel into 2x2.
    frame.blendRgbaScaledNearest(0, 2, 4, 4, &tex, 2, 2, 0, 0, 2, 2, 255);
    try testing.expectEqual(Rgb.fromHex(0xFF0000).toXrgb(), frame.getPixel(0, 2).?);
    try testing.expectEqual(Rgb.fromHex(0xFF0000).toXrgb(), frame.getPixel(1, 2).?);
    try testing.expectEqual(Rgb.fromHex(0x00FF00).toXrgb(), frame.getPixel(2, 2).?);
    try testing.expectEqual(Rgb.fromHex(0x0000FF).toXrgb(), frame.getPixel(0, 4).?);
    try testing.expectEqual(Rgb.fromHex(0xFFFFFF).toXrgb(), frame.getPixel(3, 5).?);

    // 50% opacity white over black -> 127/128 gray (matches blend rounding).
    frame.blendRgbaScaledNearest(6, 0, 1, 1, &tex, 2, 2, 1, 1, 1, 1, 128);
    const p = frame.getPixel(6, 0).?;
    const r = (p >> 16) & 0xFF;
    try testing.expect(r >= 127 and r <= 128);

    // Negative destination clips: the bottom-right white texel lands at (0,0).
    frame.fill(Rgb.black);
    frame.blendRgbaScaledNearest(-1, -1, 2, 2, &tex, 2, 2, 0, 0, 2, 2, 255);
    try testing.expectEqual(Rgb.fromHex(0xFFFFFF).toXrgb(), frame.getPixel(0, 0).?);

    // Degenerate / out-of-range sources and zero opacity are no-ops.
    frame.fill(Rgb.black);
    frame.blendRgbaScaledNearest(0, 0, 2, 2, &tex, 2, 2, 2, 0, 1, 1, 255);
    frame.blendRgbaScaledNearest(0, 0, 2, 2, &tex, 2, 2, 0, 0, 2, 2, 0);
    frame.blendRgbaScaledNearest(0, 0, 0, 2, &tex, 2, 2, 0, 0, 2, 2, 255);
    try testing.expectEqual(@as(u32, 0xFF000000), frame.getPixel(0, 0).?);
}
