//! Linux `/etc/issue` collection (agetty-compatible locations and escapes).
//!
//! Gathers uname/os-release/time/utmp/network data and expands issue files
//! (`/etc/issue` + `/etc/issue.d`, then `/run/...`, then `/usr/lib/...`).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const c = @import("c_system");
const issue = @import("../../core/issue.zig");

fn cstr(ptr: anytype) []const u8 {
    const p: [*]const u8 = @ptrCast(ptr);
    return std.mem.sliceTo(p, 0);
}

fn naturalLess(_: void, a: []const u8, b: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        const da = std.ascii.isDigit(a[i]);
        const db = std.ascii.isDigit(b[j]);
        if (da and db) {
            var ia = i;
            while (ia < a.len and std.ascii.isDigit(a[ia])) ia += 1;
            var jb = j;
            while (jb < b.len and std.ascii.isDigit(b[jb])) jb += 1;
            const na = std.fmt.parseInt(u64, a[i..ia], 10) catch 0;
            const nb = std.fmt.parseInt(u64, b[j..jb], 10) catch 0;
            if (na != nb) return na < nb;
            i = ia;
            j = jb;
        } else {
            if (a[i] != b[j]) return a[i] < b[j];
            i += 1;
            j += 1;
        }
    }
    return (a.len - i) < (b.len - j);
}

fn appendFile(io: Io, path: []const u8, out: *std.ArrayList(u8), gpa: Allocator) void {
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 * 1024)) catch return;
    out.appendSlice(gpa, data) catch {};
}

fn appendDir(io: Io, dir_path: []const u8, out: *std.ArrayList(u8), arena: Allocator) void {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        if (!std.mem.endsWith(u8, entry.name, ".issue")) continue;
        names.append(arena, arena.dupe(u8, entry.name) catch continue) catch continue;
    }
    std.mem.sort([]const u8, names.items, {}, naturalLess);
    for (names.items) |name| {
        const p = std.fs.path.join(arena, &.{ dir_path, name }) catch continue;
        appendFile(io, p, out, arena);
    }
}

fn collectIssueText(io: Io, gpa: Allocator, arena: Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    const locations = [_]struct { file: []const u8, dir: []const u8 }{
        .{ .file = "/etc/issue", .dir = "/etc/issue.d" },
        .{ .file = "/run/issue", .dir = "/run/issue.d" },
        .{ .file = "/usr/lib/issue", .dir = "/usr/lib/issue.d" },
    };
    for (locations) |loc| {
        appendFile(io, loc.file, &out, arena);
        appendDir(io, loc.dir, &out, arena);
    }
    _ = gpa;
    return out.toOwnedSlice(arena);
}

fn collectUname(arena: Allocator, info: *issue.Info) void {
    var uts: c.struct_utsname = undefined;
    if (c.uname(&uts) != 0) return;
    info.sysname = arena.dupe(u8, cstr(&uts.sysname)) catch "";
    info.nodename = arena.dupe(u8, cstr(&uts.nodename)) catch "";
    info.release = arena.dupe(u8, cstr(&uts.release)) catch "";
    info.version = arena.dupe(u8, cstr(&uts.version)) catch "";
    info.machine = arena.dupe(u8, cstr(&uts.machine)) catch "";
}

fn collectOsRelease(io: Io, arena: Allocator, info: *issue.Info) void {
    const paths = [_][]const u8{ "/etc/os-release", "/usr/lib/os-release" };
    for (paths) |path| {
        const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 * 1024)) catch continue;
        info.os_release = issue.parseOsRelease(arena, text) catch &.{};
        return;
    }
}

fn collectTime(arena: Allocator, info: *issue.Info) void {
    var raw: c.time_t = c.time(null);
    var tm: c.struct_tm = undefined;
    if (c.localtime_r(&raw, &tm) == null) return;
    var date_buf: [64]u8 = undefined;
    var time_buf: [32]u8 = undefined;
    if (c.strftime(&date_buf, date_buf.len, "%a %b %e %Y", &tm) > 0) {
        info.date = arena.dupe(u8, std.mem.sliceTo(&date_buf, 0)) catch "";
    }
    if (c.strftime(&time_buf, time_buf.len, "%H:%M:%S", &tm) > 0) {
        info.time = arena.dupe(u8, std.mem.sliceTo(&time_buf, 0)) catch "";
    }
}

fn collectDomain(arena: Allocator, info: *issue.Info) void {
    var buf: [256]u8 = undefined;
    if (c.getdomainname(&buf, buf.len) == 0) {
        info.domain = arena.dupe(u8, std.mem.sliceTo(&buf, 0)) catch "";
    }
}

fn collectUsers(info: *issue.Info) void {
    var count: usize = 0;
    c.setutxent();
    while (c.getutxent()) |entry| {
        if (entry.*.ut_type == c.USER_PROCESS) count += 1;
    }
    c.endutxent();
    info.users = count;
}

fn isLinkLocalV6(bytes: *const [16]u8) bool {
    return bytes[0] == 0xfe and (bytes[1] & 0xc0) == 0x80;
}

fn collectIps(arena: Allocator, info: *issue.Info) void {
    var ifap: ?*c.struct_ifaddrs = null;
    if (c.getifaddrs(&ifap) != 0 or ifap == null) return;
    defer c.freeifaddrs(ifap);
    var list: std.ArrayList(issue.IpEntry) = .empty;
    var it = ifap;
    while (it) |ifa| : (it = ifa.*.ifa_next) {
        const addr = ifa.*.ifa_addr orelse continue;
        if ((ifa.*.ifa_flags & c.IFF_UP) == 0) continue;
        if ((ifa.*.ifa_flags & c.IFF_LOOPBACK) != 0) continue;
        const name = if (ifa.*.ifa_name != null) std.mem.span(ifa.*.ifa_name) else continue;
        const fam = addr.*.sa_family;
        if (fam != c.AF_INET and fam != c.AF_INET6) continue;
        var buf: [c.INET6_ADDRSTRLEN]u8 = undefined;
        var family: @TypeOf(@as(issue.IpEntry, undefined).family) = .v4;
        var scope: issue.Scope = .global;
        var src: ?*const anyopaque = null;
        if (fam == c.AF_INET) {
            const sin: *const c.struct_sockaddr_in = @ptrCast(@alignCast(addr));
            src = &sin.sin_addr;
            family = .v4;
            const bytes: *const [4]u8 = @ptrCast(&sin.sin_addr);
            if (bytes[0] == 169 and bytes[1] == 254) scope = .link;
        } else {
            const sin6: *const c.struct_sockaddr_in6 = @ptrCast(@alignCast(addr));
            src = &sin6.sin6_addr;
            family = .v6;
            const bytes: *const [16]u8 = @ptrCast(&sin6.sin6_addr);
            if (isLinkLocalV6(bytes)) scope = .link;
        }
        const text_z = c.inet_ntop(fam, src, &buf, buf.len) orelse continue;
        const text = std.mem.span(text_z);
        list.append(arena, .{
            .iface = arena.dupe(u8, name) catch continue,
            .addr = arena.dupe(u8, text) catch continue,
            .family = family,
            .scope = scope,
        }) catch continue;
    }
    info.ips = list.toOwnedSlice(arena) catch &.{};
}

/// Read the issue files and expand them for `vt_name` (e.g. `tty1`).
/// The returned text is allocated with `gpa` and owned by the caller.
pub fn build(io: Io, gpa: Allocator, vt_name: []const u8) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const raw = try collectIssueText(io, gpa, arena);
    var info: issue.Info = .{ .tty = vt_name };
    collectUname(arena, &info);
    collectOsRelease(io, arena, &info);
    collectTime(arena, &info);
    collectDomain(arena, &info);
    collectUsers(&info);
    collectIps(arena, &info);
    const expanded = try issue.expand(gpa, raw, &info);
    defer gpa.free(expanded);
    return issue.toConsoleText(gpa, expanded);
}
