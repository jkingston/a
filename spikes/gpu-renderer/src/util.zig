//! Tiny libc-backed helpers: monotonic clock, PPM writer, /proc/self/cmdline.

const std = @import("std");
const c = @import("c");

pub fn nowNs() u64 {
    var ts: c.struct_timespec = undefined;
    if (c.clock_gettime(@intCast(c.CLOCK_MONOTONIC), &ts) != 0) return 0;
    return @as(u64, @intCast(ts.tv_sec)) * 1_000_000_000 + @as(u64, @intCast(ts.tv_nsec));
}

pub fn nsToMs(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000_000.0;
}

pub fn nsToUs(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000.0;
}

fn writeAll(fd: c_int, bytes: []const u8) bool {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = c.write(fd, bytes.ptr + off, bytes.len - off);
        if (n <= 0) return false;
        off += @intCast(n);
    }
    return true;
}

/// Write top-down XRGB8888 pixels as binary PPM (P6).
pub fn writePpm(allocator: std.mem.Allocator, path: []const u8, pixels: []const u32, w: u32, h: u32) !void {
    if (pixels.len < @as(usize, w) * @as(usize, h)) return error.ShortBuffer;
    var path_buf: [1024]u8 = undefined;
    if (path.len >= path_buf.len) return error.PathTooLong;
    @memcpy(path_buf[0..path.len], path);
    path_buf[path.len] = 0;
    const fd = c.open(@ptrCast(&path_buf), c.O_WRONLY | c.O_CREAT | c.O_TRUNC, @as(c_uint, 0o644));
    if (fd < 0) return error.OpenFailed;
    defer _ = c.close(fd);

    var hdr_buf: [64]u8 = undefined;
    const hdr = std.fmt.bufPrint(&hdr_buf, "P6\n{d} {d}\n255\n", .{ w, h }) catch return error.HeaderFailed;
    if (!writeAll(fd, hdr)) return error.WriteFailed;

    const row = try allocator.alloc(u8, @as(usize, w) * 3);
    defer allocator.free(row);
    for (0..h) |y| {
        for (0..w) |x| {
            const px = pixels[y * @as(usize, w) + x];
            row[x * 3 + 0] = @intCast((px >> 16) & 0xFF);
            row[x * 3 + 1] = @intCast((px >> 8) & 0xFF);
            row[x * 3 + 2] = @intCast(px & 0xFF);
        }
        if (!writeAll(fd, row)) return error.WriteFailed;
    }
}

pub const Cmdline = struct {
    buf: []u8,
    args: [][]const u8,

    pub fn deinit(self: *Cmdline, allocator: std.mem.Allocator) void {
        allocator.free(self.args);
        allocator.free(self.buf);
        self.* = undefined;
    }
};

/// Arguments from /proc/self/cmdline (Zig 0.17.0 release has no stable
/// std.process.argsAlloc; this spike is Linux-only anyway).
pub fn readCmdline(allocator: std.mem.Allocator) !Cmdline {
    const fd = c.open("/proc/self/cmdline", c.O_RDONLY | c.O_CLOEXEC);
    if (fd < 0) return error.CmdlineUnavailable;
    defer _ = c.close(fd);

    var list: std.ArrayListUnmanaged(u8) = .empty;
    errdefer list.deinit(allocator);
    var tmp: [4096]u8 = undefined;
    while (true) {
        const n = c.read(fd, &tmp, tmp.len);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        try list.appendSlice(allocator, tmp[0..@intCast(n)]);
    }
    const buf = try list.toOwnedSlice(allocator);
    errdefer allocator.free(buf);

    var count: usize = 0;
    var i: usize = 0;
    while (i < buf.len) : (i += 1) {
        if (buf[i] == 0) count += 1;
    }
    // Buffer normally ends with NUL; tolerate a missing terminator.
    if (buf.len > 0 and buf[buf.len - 1] != 0) count += 1;

    const args = try allocator.alloc([]const u8, count);
    var a: usize = 0;
    var start: usize = 0;
    i = 0;
    while (i < buf.len) : (i += 1) {
        if (buf[i] == 0) {
            if (a < count) {
                args[a] = buf[start..i];
                a += 1;
            }
            start = i + 1;
        }
    }
    if (start < buf.len and a < count) {
        args[a] = buf[start..];
        a += 1;
    }
    return .{ .buf = buf, .args = args[0..a] };
}

/// Finds `--name value` and `--flag` in args (simple, no clap-style parsing).
pub fn argValue(args: []const []const u8, name: []const u8) ?[]const u8 {
    var i: usize = 1;
    while (i + 1 < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], name)) return args[i + 1];
    }
    return null;
}

pub fn hasFlag(args: []const []const u8, name: []const u8) bool {
    for (args[1..]) |a| {
        if (std.mem.eql(u8, a, name)) return true;
    }
    return false;
}

test "arg helpers" {
    const testing = std.testing;
    const args = [_][]const u8{ "prog", "bench", "--api", "es3", "--linear" };
    try testing.expectEqualStrings("bench", args[1]);
    try testing.expectEqualStrings("es3", argValue(&args, "--api").?);
    try testing.expect(hasFlag(&args, "--linear"));
    try testing.expect(!hasFlag(&args, "--gles"));
    try testing.expect(argValue(&args, "--cols") == null);
}
