//! Small filesystem helpers around the Zig 0.17 `std.Io` API.

const std = @import("std");
const Io = std.Io;

pub const max_theme_bytes: usize = 1 << 20; // 1 MiB
pub const max_template_bytes: usize = 1 << 20;
pub const max_config_bytes: usize = 4 << 20;

pub fn readFile(io: Io, allocator: std.mem.Allocator, abs_path: []const u8, limit: usize) ![]u8 {
    return Io.Dir.cwd().readFileAlloc(io, abs_path, allocator, .limited(limit));
}

/// Returns file contents, or null when the file (or a parent directory) does
/// not exist. Other errors propagate.
pub fn readFileIfExists(io: Io, allocator: std.mem.Allocator, abs_path: []const u8, limit: usize) !?[]u8 {
    return readFile(io, allocator, abs_path, limit) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => null,
        else => return err,
    };
}

/// Atomic replace: temp file in the destination directory, then rename.
/// Parent directories are created as needed.
pub fn writeFileAtomic(io: Io, abs_path: []const u8, data: []const u8) !void {
    var atomic_file = try Io.Dir.cwd().createFileAtomic(io, abs_path, .{
        .replace = true,
        .make_path = true,
    });
    defer atomic_file.deinit(io);
    try atomic_file.file.writeStreamingAll(io, data);
    try atomic_file.replace(io);
}

pub fn exists(io: Io, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

pub fn kind(io: Io, path: []const u8) ?Io.File.Kind {
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    return stat.kind;
}

test "atomic write creates parents, replaces content and reads back" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const a = std.testing.allocator;
    var rbuf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &rbuf);
    const target = try std.fs.path.join(a, &.{ rbuf[0..len], "deep/nested/dir/file.txt" });
    defer a.free(target);

    try std.testing.expect(!exists(io, target));
    try writeFileAtomic(io, target, "first\n");
    const first = (try readFileIfExists(io, a, target, 1024)).?;
    defer a.free(first);
    try std.testing.expectEqualStrings("first\n", first);
    try writeFileAtomic(io, target, "second\n");
    const second = (try readFileIfExists(io, a, target, 1024)).?;
    defer a.free(second);
    try std.testing.expectEqualStrings("second\n", second);
    try std.testing.expect((try readFileIfExists(io, a, "/nonexistent-dir-xyz/file", 16)) == null);
}
