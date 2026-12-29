//! Time helpers for `mode = "auto"` (portal backend deferred, see portal.zig).
//!
//! Auto schedule: light from 07:00 (inclusive) to 19:00 (exclusive) local
//! time, dark otherwise. Local time comes from TZif data: `$TZ` (an absolute
//! path or a zone name under /usr/share/zoneinfo) or `/etc/localtime`. POSIX
//! TZ rule strings such as "EST5EDT" are not interpreted; unknown zones fall
//! back to UTC.

const std = @import("std");
const Io = std.Io;
const theme = @import("theme.zig");
const fsutil = @import("fsutil.zig");

pub const LIGHT_START_HOUR: u8 = 7;
pub const LIGHT_END_HOUR: u8 = 19;

pub fn autoAppearance(local_hour: u8) theme.Appearance {
    const h = local_hour % 24;
    return if (h >= LIGHT_START_HOUR and h < LIGHT_END_HOUR) .light else .dark;
}

pub fn nowSeconds(io: Io) i64 {
    return Io.Clock.real.now(io).toSeconds();
}

/// Local hour 0-23 for `unix_secs`, using TZif data. Never fails: falls back
/// to UTC when TZ cannot be resolved or parsed.
pub fn localHour(io: Io, allocator: std.mem.Allocator, unix_secs: i64, tz_env: ?[]const u8) u8 {
    const offset = localOffset(io, allocator, unix_secs, tz_env) orelse 0;
    const local = unix_secs + offset;
    return @intCast(@mod(@divFloor(local, 3600), 24));
}

fn zoneInfoPath(io: Io, buf: []u8, zone: []const u8) ?[]const u8 {
    if (zone.len == 0 or zone.len > 200) return null;
    if (std.mem.indexOf(u8, zone, "..") != null) return null;
    const bases = [_][]const u8{ "/usr/share/zoneinfo/", "/usr/lib/zoneinfo/", "/usr/share/lib/zoneinfo/" };
    const cwd = Io.Dir.cwd();
    for (bases) |base| {
        const candidate = std.fmt.bufPrint(buf, "{s}{s}", .{ base, zone }) catch return null;
        _ = cwd.statFile(io, candidate, .{}) catch continue;
        return candidate;
    }
    return null;
}

fn localOffset(io: Io, allocator: std.mem.Allocator, unix_secs: i64, tz_env: ?[]const u8) ?i64 {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var chosen_path: ?[]const u8 = null;

    if (tz_env) |raw| {
        const tz = if (raw.len > 0 and raw[0] == ':') raw[1..] else raw;
        if (tz.len > 0) {
            if (tz[0] == '/') {
                chosen_path = tz;
            } else if (std.mem.eql(u8, tz, "UTC") or std.mem.eql(u8, tz, "GMT") or std.mem.eql(u8, tz, "Z")) {
                return 0;
            } else if (zoneInfoPath(io, &path_buf, tz)) |p| {
                chosen_path = p;
            } else {
                return null; // unknown zone name -> UTC fallback
            }
        }
    }
    const tz_path = chosen_path orelse "/etc/localtime";

    const data = fsutil.readFile(io, allocator, tz_path, 1 << 20) catch return null;
    defer allocator.free(data);
    var reader = Io.Reader.fixed(data);
    var tz = std.tz.Tz.parse(allocator, &reader) catch return null;
    defer tz.deinit();
    if (tz.timetypes.len == 0) return null;

    var chosen: ?*const std.tz.Timetype = null;
    for (tz.transitions) |*transition| {
        if (transition.ts <= unix_secs) {
            chosen = transition.timetype;
        } else break;
    }
    if (chosen == null) {
        // Before the first transition (or a TZif file with no transitions):
        // prefer the first standard-time type.
        for (tz.timetypes) |*tt| {
            if (!tt.isDst()) {
                chosen = tt;
                break;
            }
        }
        if (chosen == null) chosen = &tz.timetypes[0];
    }
    return chosen.?.offset;
}

/// Exposed for tests and future portal integration.
pub fn localOffsetForTest(io: Io, allocator: std.mem.Allocator, unix_secs: i64, tz_env: ?[]const u8) ?i64 {
    return localOffset(io, allocator, unix_secs, tz_env);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "auto schedule boundaries" {
    try std.testing.expectEqual(theme.Appearance.dark, autoAppearance(0));
    try std.testing.expectEqual(theme.Appearance.dark, autoAppearance(6));
    try std.testing.expectEqual(theme.Appearance.light, autoAppearance(7));
    try std.testing.expectEqual(theme.Appearance.light, autoAppearance(12));
    try std.testing.expectEqual(theme.Appearance.light, autoAppearance(18));
    try std.testing.expectEqual(theme.Appearance.dark, autoAppearance(19));
    try std.testing.expectEqual(theme.Appearance.dark, autoAppearance(23));
    // Hour values are taken modulo 24 defensively.
    try std.testing.expectEqual(theme.Appearance.light, autoAppearance(31));
}

test "localHour uses UTC, zoneinfo names, and falls back to UTC for unknown zones" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    // 2026-01-01T00:30:00Z
    const ts: i64 = 1767225600 + 30 * 60;
    try std.testing.expectEqual(@as(u8, 0), localHour(io, a, ts, "UTC"));
    try std.testing.expectEqual(@as(u8, 0), localHour(io, a, ts, "GMT"));
    try std.testing.expectEqual(@as(u8, 0), localHour(io, a, ts, "Nowhere/Nope"));
    try std.testing.expectEqual(@as(u8, 0), localHour(io, a, ts, null));

    // Zoneinfo lookup (present on Linux and macOS developer machines).
    if (fsutil.exists(io, "/usr/share/zoneinfo/Asia/Tokyo")) {
        try std.testing.expectEqual(@as(i64, 9 * 3600), localOffsetForTest(io, a, ts, "Asia/Tokyo").?);
        try std.testing.expectEqual(@as(u8, 9), localHour(io, a, ts, "Asia/Tokyo"));
        // 2026-01-01T16:30:00Z -> 01:30 in Tokyo (next day).
        try std.testing.expectEqual(@as(u8, 1), localHour(io, a, ts + 16 * 3600, "Asia/Tokyo"));
        try std.testing.expectEqual(@as(u8, 9), localHour(io, a, ts, "/usr/share/zoneinfo/Asia/Tokyo"));
        try std.testing.expectEqual(@as(u8, 9), localHour(io, a, ts, ":Asia/Tokyo"));
    }
    // Smoke: whatever /etc/localtime says, the hour is in range.
    try std.testing.expect(localHour(io, a, ts, null) < 24);
}
