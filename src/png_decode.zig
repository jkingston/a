//! Process-global PNG decoder callback for libghostty-vt Kitty graphics
//! (`GHOSTTY_SYS_OPT_DECODE_PNG`), backed by libpng's simplified API.
//!
//! The library rejects Kitty `f=100` PNG transfers unless a host decoder is
//! installed before any terminal parses them. The callback returns tightly
//! packed straight-alpha RGBA8888 allocated with `ghostty_alloc`, which the
//! library then owns and frees through the terminal allocator.

const std = @import("std");
const c = @import("c_png");
const vt = @import("vt/root.zig");

const png_image_version: u32 = 1;
const png_format_rgba: c_uint = @intCast(c.PNG_FORMAT_FLAG_COLOR | c.PNG_FORMAT_FLAG_ALPHA);

/// Install the libpng decoder as libghostty-vt's process-global PNG callback.
/// Call once at startup, before creating terminals or feeding PTY data.
pub fn install() bool {
    return vt.raw.ghostty_sys_set(
        @intCast(vt.raw.GHOSTTY_SYS_OPT_DECODE_PNG),
        @ptrCast(&decodePng),
    ) == vt.raw.GHOSTTY_SUCCESS;
}

/// Header-first decode using libpng's simplified API; on success `out.data`
/// is owned by libghostty-vt.
fn decodePng(
    _: ?*anyopaque,
    allocator: [*c]const vt.raw.GhosttyAllocator,
    data: [*c]const u8,
    data_len: usize,
    out: [*c]vt.raw.GhosttySysImage,
) callconv(.c) bool {
    if (out == null or data == null or data_len == 0) return false;
    var image: c.png_image = std.mem.zeroes(c.png_image);
    image.version = png_image_version;
    if (c.png_image_begin_read_from_memory(&image, @ptrCast(data), data_len) == 0) return false;

    const width: u32 = @intCast(image.width);
    const height: u32 = @intCast(image.height);
    if (width == 0 or height == 0) {
        c.png_image_free(&image);
        return false;
    }
    const pixels = std.math.mul(usize, width, height) catch {
        c.png_image_free(&image);
        return false;
    };
    const bytes = std.math.mul(usize, pixels, 4) catch {
        c.png_image_free(&image);
        return false;
    };
    const buf = vt.raw.ghostty_alloc(allocator, bytes);
    if (buf == null) {
        c.png_image_free(&image);
        return false;
    }
    image.format = png_format_rgba;
    if (c.png_image_finish_read(&image, null, buf, 0, null) == 0) {
        c.png_image_free(&image);
        vt.raw.ghostty_free(allocator, buf, bytes);
        return false;
    }
    out[0] = .{
        .width = width,
        .height = height,
        .data = buf,
        .data_len = bytes,
    };
    return true;
}

test "installed libpng callback decodes a Kitty PNG transfer" {
    const testing = std.testing;
    if (!install()) return error.SkipZigTest;
    defer _ = vt.raw.ghostty_sys_set(@intCast(vt.raw.GHOSTTY_SYS_OPT_DECODE_PNG), null);

    var term = try vt.Terminal.init(testing.allocator, .{ .cols = 20, .rows = 5, .kitty_storage_limit = 1024 * 1024 });
    defer term.deinit();
    // 1x1 transparent PNG, base64-encoded for the Kitty transmit sequence.
    const png_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=";
    const seq = try std.fmt.allocPrint(testing.allocator, "\x1b_Ga=T,f=100,i=7,q=2;{s}\x1b\\", .{png_b64});
    defer testing.allocator.free(seq);
    try term.feed(seq);

    var px = (try term.fetchImagePixels(testing.allocator, 7, null)) orelse return error.TestUnexpectedResult;
    defer px.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 1), px.width);
    try testing.expectEqual(@as(u32, 1), px.height);
    try testing.expectEqual(vt.ImageFormat.rgba, px.format);
    try testing.expectEqual(@as(usize, 4), px.pixels.len);
}
