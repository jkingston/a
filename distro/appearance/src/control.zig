//! Shell control integration.
//!
//! `appearance` never requires the `a` shell to be running. Like `actl`, it
//! talks to the shell through the `actl` CLI, which owns the wire protocol on
//! `$XDG_RUNTIME_DIR/a/control.sock` (see docs/PLAN.md and NOTES.md). If
//! `actl` is missing or fails, the request is reported and the compiled XDG
//! files still stand: the shell picks them up on its next start / next apply.
//!
//! This module also hosts the generic argv runner used by template reload
//! hooks (tmux source-file, pkill -USR2 -x btop).

const std = @import("std");
const Io = std.Io;
const env_mod = @import("env.zig");
const fsutil = @import("fsutil.zig");

pub const Status = enum {
    ok,
    failed,
    skipped,

    pub fn label(self: Status) []const u8 {
        return switch (self) {
            .ok => "ok",
            .failed => "failed",
            .skipped => "skipped",
        };
    }
};

pub const Result = struct {
    status: Status,
    /// Human-readable outcome; allocated with the caller's allocator.
    detail: []const u8,
};

const output_limit: usize = 4096;

/// Runs `argv` to completion and captures a bounded amount of stdout/stderr.
/// Never returns an error: a missing binary is `skipped` (common: no tmux
/// server, no btop, no actl), anything else non-zero is `failed` with detail.
pub fn runCapture(allocator: std.mem.Allocator, io: Io, argv: []const []const u8) Result {
    if (argv.len == 0) return .{ .status = .skipped, .detail = "empty command" };
    const res = std.process.run(allocator, io, .{
        .argv = argv,
        .stdout_limit = .limited(output_limit),
        .stderr_limit = .limited(output_limit),
    }) catch |err| switch (err) {
        error.FileNotFound => return .{
            .status = .skipped,
            .detail = std.fmt.allocPrint(allocator, "{s} not found", .{argv[0]}) catch "command not found",
        },
        else => return .{
            .status = .failed,
            .detail = std.fmt.allocPrint(allocator, "cannot run {s}: {s}", .{ argv[0], @errorName(err) }) catch "cannot run command",
        },
    };
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    const out = std.mem.trim(u8, res.stdout, " \t\r\n");
    const err_text = std.mem.trim(u8, res.stderr, " \t\r\n");

    if (res.term.success()) {
        return .{
            .status = .ok,
            .detail = allocator.dupe(u8, if (out.len > 0) out else "ok") catch "ok",
        };
    }
    const term_text = describeTerm(allocator, res.term);
    if (err_text.len > 0) {
        return .{
            .status = .failed,
            .detail = std.fmt.allocPrint(allocator, "{s}: {s}", .{ term_text, err_text }) catch "command failed",
        };
    }
    if (out.len > 0) {
        return .{
            .status = .failed,
            .detail = std.fmt.allocPrint(allocator, "{s}: {s}", .{ term_text, out }) catch "command failed",
        };
    }
    return .{ .status = .failed, .detail = term_text };
}

fn describeTerm(allocator: std.mem.Allocator, term: std.process.Child.Term) []const u8 {
    return switch (term) {
        .exited => |code| std.fmt.allocPrint(allocator, "exited with code {d}", .{code}) catch "exited",
        .signal => |sig| std.fmt.allocPrint(allocator, "terminated by signal {d}", .{@backingInt(sig)}) catch "terminated by signal",
        .stopped => |sig| std.fmt.allocPrint(allocator, "stopped by signal {d}", .{@backingInt(sig)}) catch "stopped by signal",
        .unknown => |code| std.fmt.allocPrint(allocator, "ended unexpectedly ({d})", .{code}) catch "ended unexpectedly",
    };
}

/// Locates the `actl` binary: `$A_ACTL` if set (with deprecated
/// `$DISTRO_ACTL` fallback), else the first `actl` regular file along
/// `$PATH`. Returns a path allocated with `allocator`.
pub fn locateActl(allocator: std.mem.Allocator, io: Io, env: env_mod.Env) ?[]const u8 {
    if (actlOverride(env, "A_ACTL", "DISTRO_ACTL")) |override| {
        return allocator.dupe(u8, override) catch null;
    }
    const path_env = env.get("PATH") orelse return null;
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const candidate = std.fs.path.join(allocator, &.{ dir, "actl" }) catch continue;
        if (fsutil.kind(io, candidate)) |k| {
            if (k == .file) return candidate;
        }
    }
    return null;
}

fn actlOverride(env: env_mod.Env, primary: []const u8, deprecated: []const u8) ?[]const u8 {
    for ([_][]const u8{ primary, deprecated }) |key| {
        if (env.get(key)) |value| {
            if (value.len > 0) return value;
        }
    }
    return null;
}

/// Sends one request to the shell via `actl` (args exclude the program name).
/// `Result.detail` comes from `actl`'s stdout when it succeeds.
pub fn send(allocator: std.mem.Allocator, io: Io, env: env_mod.Env, args: []const []const u8) Result {
    const actl = locateActl(allocator, io, env) orelse return .{
        .status = .skipped,
        .detail = "actl not found (shell control unavailable; files were still compiled)",
    };
    var argv: std.ArrayList([]const u8) = .empty;
    argv.append(allocator, actl) catch return .{ .status = .failed, .detail = "out of memory" };
    argv.appendSlice(allocator, args) catch return .{ .status = .failed, .detail = "out of memory" };
    return runCapture(allocator, io, argv.items);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "runCapture reports ok, failed and missing commands without erroring" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    const ok = runCapture(a, io, &.{ "/bin/echo", "hello", "world" });
    try std.testing.expectEqual(Status.ok, ok.status);
    try std.testing.expectEqualStrings("hello world", ok.detail);

    const bad = runCapture(a, io, &.{ "/bin/sh", "-c", "echo boom >&2; exit 3" });
    try std.testing.expectEqual(Status.failed, bad.status);
    try std.testing.expect(std.mem.indexOf(u8, bad.detail, "exited with code 3") != null);
    try std.testing.expect(std.mem.indexOf(u8, bad.detail, "boom") != null);

    const missing = runCapture(a, io, &.{"definitely-not-a-real-binary-xyz-123"});
    try std.testing.expectEqual(Status.skipped, missing.status);
    try std.testing.expect(std.mem.indexOf(u8, missing.detail, "not found") != null);

    const empty = runCapture(a, io, &.{});
    try std.testing.expectEqual(Status.skipped, empty.status);
}

test "send uses A_ACTL, captures output, and skips when actl is absent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    const echo_env = env_mod.Env.fromPairs(&[_]env_mod.Env.Entry{
        .{ .key = "A_ACTL", .value = "/bin/echo" },
    });
    const ok = send(a, io, echo_env, &.{ "theme", "set", "catppuccin-mocha" });
    try std.testing.expectEqual(Status.ok, ok.status);
    try std.testing.expectEqualStrings("theme set catppuccin-mocha", ok.detail);

    const false_env = env_mod.Env.fromPairs(&[_]env_mod.Env.Entry{
        .{ .key = "A_ACTL", .value = "/usr/bin/false" },
    });
    const failed = send(a, io, false_env, &.{ "appearance", "set", "dark" });
    try std.testing.expectEqual(Status.failed, failed.status);

    const no_path_env = env_mod.Env.fromPairs(&[_]env_mod.Env.Entry{
        .{ .key = "PATH", .value = "/nonexistent-bin-dir" },
    });
    const skipped = send(a, io, no_path_env, &.{ "appearance", "set", "dark" });
    try std.testing.expectEqual(Status.skipped, skipped.status);
    try std.testing.expect(std.mem.indexOf(u8, skipped.detail, "actl not found") != null);
    try std.testing.expect(locateActl(a, io, no_path_env) == null);

    const no_actl = env_mod.Env.fromPairs(&[_]env_mod.Env.Entry{});
    try std.testing.expect(locateActl(a, io, no_actl) == null);

    // Deprecated DISTRO_ACTL fallback is still honored when A_ACTL is absent,
    // and A_ACTL wins when both are set.
    const legacy_env = env_mod.Env.fromPairs(&[_]env_mod.Env.Entry{
        .{ .key = "DISTRO_ACTL", .value = "/bin/echo" },
    });
    try std.testing.expectEqualStrings("/bin/echo", locateActl(a, io, legacy_env).?);
    const both_env = env_mod.Env.fromPairs(&[_]env_mod.Env.Entry{
        .{ .key = "A_ACTL", .value = "/bin/echo" },
        .{ .key = "DISTRO_ACTL", .value = "/usr/bin/false" },
    });
    try std.testing.expectEqualStrings("/bin/echo", locateActl(a, io, both_env).?);
}

test "locateActl searches PATH entries in order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var rbuf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &rbuf);
    const base = rbuf[0..len];

    try tmp.dir.createDirPath(io, "bin1");
    try tmp.dir.createDirPath(io, "bin2");
    const script_rel = "bin2/actl";
    try tmp.dir.writeFile(io, .{ .sub_path = script_rel, .data = "#!/bin/sh\nexit 0\n" });
    const bin2 = try std.fs.path.join(a, &.{ base, "bin2" });
    const bin1 = try std.fs.path.join(a, &.{ base, "bin1" });
    const path_value = try std.fmt.allocPrint(a, "{s}:{s}", .{ bin1, bin2 });
    const env = env_mod.Env.fromPairs(&[_]env_mod.Env.Entry{
        .{ .key = "PATH", .value = path_value },
        .{ .key = "HOME", .value = base },
    });
    const found = locateActl(a, io, env).?;
    const expected = try std.fs.path.join(a, &.{ bin2, "actl" });
    try std.testing.expectEqualStrings(expected, found);
}
