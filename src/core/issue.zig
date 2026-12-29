//! `/etc/issue` escape expansion compatible with agetty(8).
//!
//! Pure formatting lives here so it can be unit-tested on every host; the
//! Linux gatherer (`src/platform/linux/issue.zig`) collects uname, os-release,
//! time, utmp and network addresses and passes them in `Info`.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Scope = enum { global, link };

pub const IpEntry = struct {
    iface: []const u8,
    addr: []const u8,
    family: enum { v4, v6 },
    scope: Scope = .global,
};

pub const Entry = struct {
    key: []const u8,
    value: []const u8,
};

pub const Info = struct {
    sysname: []const u8 = "",
    release: []const u8 = "",
    version: []const u8 = "",
    machine: []const u8 = "",
    nodename: []const u8 = "",
    domain: []const u8 = "",
    tty: []const u8 = "",
    baud: []const u8 = "0",
    date: []const u8 = "",
    time: []const u8 = "",
    users: usize = 0,
    os_release: []const Entry = &.{},
    ips: []const IpEntry = &.{},

    pub fn osValue(self: *const Info, key: []const u8) ?[]const u8 {
        for (self.os_release) |e| {
            if (std.mem.eql(u8, e.key, key)) return e.value;
        }
        return null;
    }

    fn prettyName(self: *const Info) []const u8 {
        if (self.osValue("PRETTY_NAME")) |v| {
            if (v.len > 0) return v;
        }
        return self.sysname;
    }
};

/// Parse os-release-style `KEY=VALUE` text. Caller owns returned entries and
/// their strings via `allocator` (an arena is expected).
pub fn parseOsRelease(allocator: Allocator, text: []const u8) ![]Entry {
    var list: std.ArrayList(Entry) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        if (key.len == 0) continue;
        var val = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (val.len >= 2 and ((val[0] == '"' and val[val.len - 1] == '"') or
            (val[0] == '\'' and val[val.len - 1] == '\'')))
        {
            const quote = val[0];
            val = val[1 .. val.len - 1];
            if (quote == '"') {
                var unescaped: std.ArrayList(u8) = .empty;
                try unescaped.ensureTotalCapacity(allocator, val.len);
                var i: usize = 0;
                while (i < val.len) : (i += 1) {
                    if (val[i] == '\\' and i + 1 < val.len) {
                        i += 1;
                        unescaped.appendAssumeCapacity(val[i]);
                    } else {
                        unescaped.appendAssumeCapacity(val[i]);
                    }
                }
                const owned = try unescaped.toOwnedSlice(allocator);
                try list.append(allocator, .{ .key = try allocator.dupe(u8, key), .value = owned });
                continue;
            }
        }
        try list.append(allocator, .{
            .key = try allocator.dupe(u8, key),
            .value = try allocator.dupe(u8, val),
        });
    }
    return list.toOwnedSlice(allocator);
}

fn ansiForName(name: []const u8) ?[]const u8 {
    const map = .{
        .{ "black", "30" },        .{ "red", "31" },         .{ "green", "32" },
        .{ "brown", "33" },        .{ "yellow", "1;33" },    .{ "blue", "34" },
        .{ "magenta", "35" },      .{ "cyan", "36" },        .{ "white", "1;37" },
        .{ "lightgray", "37" },    .{ "darkgray", "1;30" },  .{ "lightred", "1;31" },
        .{ "lightgreen", "1;32" }, .{ "lightblue", "1;34" }, .{ "lightmagenta", "1;35" },
        .{ "lightcyan", "1;36" },  .{ "bold", "1" },         .{ "halfbright", "2" },
        .{ "blink", "5" },         .{ "reverse", "7" },      .{ "reset", "0" },
    };
    inline for (map) |kv| {
        if (std.mem.eql(u8, name, kv[0])) return kv[1];
    }
    return null;
}

fn isSgrParam(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| {
        if ((ch < '0' or ch > '9') and ch != ';') return false;
    }
    return true;
}

fn appendAnsi(out: *std.ArrayList(u8), gpa: Allocator, value: []const u8) !void {
    if (value.len == 0) return;
    if (isSgrParam(value)) {
        try out.appendSlice(gpa, "\x1b[");
        try out.appendSlice(gpa, value);
        try out.append(gpa, 'm');
    } else if (ansiForName(value)) |code| {
        try out.appendSlice(gpa, "\x1b[");
        try out.appendSlice(gpa, code);
        try out.append(gpa, 'm');
    }
}

fn braced(text: []const u8, start: usize) ?struct { arg: []const u8, next: usize } {
    if (start >= text.len or text[start] != '{') return null;
    const close = std.mem.indexOfScalarPos(u8, text, start + 1, '}') orelse return null;
    return .{ .arg = text[start + 1 .. close], .next = close + 1 };
}

fn selectIp(info: *const Info, family: @TypeOf(@as(IpEntry, undefined).family), iface: ?[]const u8) ?IpEntry {
    var link_fallback: ?IpEntry = null;
    for (info.ips) |ip| {
        if (ip.family != family) continue;
        if (iface) |want| {
            if (!std.mem.eql(u8, ip.iface, want)) continue;
        }
        if (ip.scope == .link) {
            if (iface == null and link_fallback == null) link_fallback = ip;
            if (iface != null) return ip;
            continue;
        }
        return ip;
    }
    return link_fallback;
}

fn appendIps(out: *std.ArrayList(u8), gpa: Allocator, info: *const Info, all: bool, good_only: bool) !void {
    var has_good = false;
    for (info.ips) |ip| {
        if (ip.scope == .global) has_good = true;
    }
    var first = true;
    for (info.ips) |ip| {
        if (good_only and has_good and ip.scope != .global) continue;
        if (!first) try out.append(gpa, ' ');
        first = false;
        try out.appendSlice(gpa, ip.addr);
        if (ip.family == .v6 and ip.scope == .link) {
            try out.append(gpa, '%');
            try out.appendSlice(gpa, ip.iface);
        }
    }
    _ = all;
}

/// Convert LF line endings to CRLF for direct terminal feeding. Issue files
/// use Unix newlines, but the terminal emulator treats a bare LF as a pure
/// line feed (no carriage return) when fed outside PTY output processing.
pub fn toConsoleText(gpa: Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, text.len + text.len / 8 + 8);
    for (text, 0..) |ch, i| {
        if (ch == '\n' and (i == 0 or text[i - 1] != '\r')) {
            try out.append(gpa, '\r');
        }
        try out.append(gpa, ch);
    }
    return out.toOwnedSlice(gpa);
}

/// Expand issue escapes in `text` using `info`.
pub fn expand(gpa: Allocator, text: []const u8, info: *const Info) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < text.len) {
        const ch = text[i];
        if (ch != '\\' or i + 1 >= text.len) {
            try out.append(gpa, ch);
            i += 1;
            continue;
        }
        const esc = text[i + 1];
        i += 2;
        switch (esc) {
            '4', '6' => {
                var arg: ?[]const u8 = null;
                if (braced(text, i)) |b| {
                    arg = b.arg;
                    i = b.next;
                }
                const fam: @TypeOf(@as(IpEntry, undefined).family) = if (esc == '4') .v4 else .v6;
                if (selectIp(info, fam, arg)) |ip| {
                    try out.appendSlice(gpa, ip.addr);
                    if (ip.family == .v6 and ip.scope == .link) {
                        try out.append(gpa, '%');
                        try out.appendSlice(gpa, ip.iface);
                    }
                }
            },
            'a', 'A' => {
                try appendIps(&out, gpa, info, esc == 'A', esc == 'a');
            },
            'b' => try out.appendSlice(gpa, info.baud),
            'd' => try out.appendSlice(gpa, info.date),
            't' => try out.appendSlice(gpa, info.time),
            'e' => {
                if (braced(text, i)) |b| {
                    i = b.next;
                    try appendAnsi(&out, gpa, b.arg);
                } else {
                    try out.append(gpa, 0x1b);
                }
            },
            's' => try out.appendSlice(gpa, info.sysname),
            'S' => {
                var arg: ?[]const u8 = null;
                if (braced(text, i)) |b| {
                    arg = b.arg;
                    i = b.next;
                }
                if (arg) |key| {
                    if (info.osValue(key)) |val| {
                        if (std.mem.eql(u8, key, "ANSI_COLOR")) {
                            try appendAnsi(&out, gpa, val);
                        } else {
                            try out.appendSlice(gpa, val);
                        }
                    }
                } else {
                    try out.appendSlice(gpa, info.prettyName());
                }
            },
            'l' => try out.appendSlice(gpa, info.tty),
            'm' => try out.appendSlice(gpa, info.machine),
            'n' => try out.appendSlice(gpa, info.nodename),
            'o', 'O' => try out.appendSlice(gpa, info.domain),
            'r' => try out.appendSlice(gpa, info.release),
            'v' => try out.appendSlice(gpa, info.version),
            'u' => {
                var buf: [32]u8 = undefined;
                try out.appendSlice(gpa, std.fmt.bufPrint(&buf, "{d}", .{info.users}) catch "");
            },
            'U' => {
                var buf: [48]u8 = undefined;
                const text_u = if (info.users == 1)
                    "1 user"
                else
                    std.fmt.bufPrint(&buf, "{d} users", .{info.users}) catch "0 users";
                try out.appendSlice(gpa, text_u);
            },
            '\\' => try out.append(gpa, '\\'),
            else => {
                try out.append(gpa, '\\');
                try out.append(gpa, esc);
            },
        }
    }
    return out.toOwnedSlice(gpa);
}

const testing = std.testing;

test "issue escapes match agetty conventions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const os_rel = try parseOsRelease(a,
        \\PRETTY_NAME="Arch Linux"
        \\ANSI_COLOR="38;2;23;147;209"
        \\NAME='Arch'
    );
    var info: Info = .{
        .sysname = "Linux",
        .release = "6.18.0-arch",
        .machine = "x86_64",
        .nodename = "archlinux",
        .tty = "tty1",
        .date = "Tue Dec 29 2026",
        .time = "12:34:56",
        .users = 2,
        .os_release = os_rel,
        .ips = &.{
            .{ .iface = "eth0", .addr = "203.0.113.5", .family = .v4, .scope = .global },
            .{ .iface = "eth0", .addr = "fe80::1", .family = .v6, .scope = .link },
        },
    };
    const out = try expand(a, "\\S{PRETTY_NAME} \\r (\\l) \\s \\m \\n \\d \\t \\u \\U \\4 \\6 \\4{eth0} \\6{eth0} \\a \\e{red}hi\\e{reset} \\\\", &info);
    try testing.expectEqualStrings(
        "Arch Linux 6.18.0-arch (tty1) Linux x86_64 archlinux Tue Dec 29 2026 12:34:56 2 2 users 203.0.113.5 fe80::1%eth0 203.0.113.5 fe80::1%eth0 203.0.113.5 \x1b[31mhi\x1b[0m \\",
        out,
    );
    // \S without a name defaults to PRETTY_NAME; \S{ANSI_COLOR} emits SGR.
    const out2 = try expand(a, "\\S|\\S{ANSI_COLOR}x", &info);
    try testing.expectEqualStrings("Arch Linux|\x1b[38;2;23;147;209mx", out2);
}

test "issue expansion preserves unknown escapes and trailing backslash" {
    const empty: Info = .{};
    const out = try expand(testing.allocator, "a\\q\\", &empty);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("a\\q\\", out);
}

test "parseOsRelease handles comments, quotes and escapes" {
    const entries = try parseOsRelease(testing.allocator, "# c\nA=1\nB=\"x\\\"y\"\nC='z'\nD=plain\nbad\n");
    defer {
        for (entries) |e| {
            testing.allocator.free(e.key);
            testing.allocator.free(e.value);
        }
        testing.allocator.free(entries);
    }
    try testing.expectEqual(@as(usize, 4), entries.len);
    try testing.expectEqualStrings("1", entries[0].value);
    try testing.expectEqualStrings("x\"y", entries[1].value);
    try testing.expectEqualStrings("z", entries[2].value);
    try testing.expectEqualStrings("plain", entries[3].value);
}

test "issue console text converts LF to CRLF without doubling CRLF" {
    const out = try toConsoleText(testing.allocator, "Arch\n\nuser\r\nnext\n");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("Arch\r\n\r\nuser\r\nnext\r\n", out);
}
