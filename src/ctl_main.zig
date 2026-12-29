//! `actl` — client for the `a` control socket.

const std = @import("std");
const a = @import("a");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    var it = init.minimal.args.iterate();
    _ = it.next(); // argv[0]

    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(gpa);
    while (it.next()) |arg| try args.append(gpa, arg);

    if (args.items.len == 1 and (std.mem.eql(u8, args.items[0], "--help") or std.mem.eql(u8, args.items[0], "-h"))) {
        try std.Io.File.stdout().writeStreamingAll(init.io, a.control.usage_text ++ "\n");
        return;
    }
    if (args.items.len == 1 and std.mem.eql(u8, args.items[0], "--version")) {
        try std.Io.File.stdout().writeStreamingAll(init.io, "actl " ++ a.version ++ "\n");
        return;
    }
    if (args.items.len == 0) {
        try std.Io.File.stderr().writeStreamingAll(init.io, a.control.usage_text ++ "\n");
        std.process.exit(2);
    }

    const req = a.control.parseCli(args.items) catch |err| {
        const msg = switch (err) {
            error.UnknownCommand => "unknown command",
            error.InvalidArguments => "invalid arguments",
            else => "invalid request",
        };
        var buf: [256]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "actl: {s}\n{s}\n", .{ msg, a.control.usage_text }) catch "actl: invalid arguments\n";
        try std.Io.File.stderr().writeStreamingAll(init.io, text);
        std.process.exit(2);
    };

    var result = a.control.callDefault(gpa, init.minimal.environ, req, a.control.default_timeout_ms) catch |err| {
        var buf: [256]u8 = undefined;
        const text = switch (err) {
            error.ServerUnavailable => "actl: a is not running (control socket unavailable)\n",
            error.Timeout => "actl: timed out waiting for a\n",
            error.AccessDenied => "actl: permission denied on control socket\n",
            else => std.fmt.bufPrint(&buf, "actl: control request failed: {s}\n", .{@errorName(err)}) catch "actl: control request failed\n",
        };
        try std.Io.File.stderr().writeStreamingAll(init.io, text);
        std.process.exit(1);
    };
    defer result.deinit();

    if (!result.response.ok) {
        var buf: [512]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "actl: {s}\n", .{result.response.err orelse "request failed"}) catch "actl: request failed\n";
        try std.Io.File.stderr().writeStreamingAll(init.io, text);
        std.process.exit(1);
    }

    var tmp: std.Io.Writer.Allocating = .init(gpa);
    defer tmp.deinit();
    try std.json.Stringify.value(result.response.result, .{ .whitespace = .indent_2 }, &tmp.writer);
    try tmp.writer.writeByte('\n');
    try std.Io.File.stdout().writeStreamingAll(init.io, tmp.written());
}
