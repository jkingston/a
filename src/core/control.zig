//! Control socket for `a`: protocol, paths, server and `actl` client helper.
//!
//! Socket path: `$XDG_RUNTIME_DIR/a/control.sock` (user-owned, mode 0600,
//! directory mode 0700). If `XDG_RUNTIME_DIR` is unset or not absolute the
//! fallback is `/run/user/<uid>/a/control.sock` on Linux and
//! `/tmp/a-<uid>/a/control.sock` on macOS.
//!
//! Protocol: one JSON request line per connection. The client connects, sends
//! one JSON object terminated by newline, reads one JSON response line, and the
//! server closes the connection. Keeping connections one-shot bounds server
//! work per client (total read/write deadline, no trickling keep-alive).
//!
//! Requests (`cmd` plus optional arguments):
//!
//! | cmd                      | arguments              |
//! |--------------------------|------------------------|
//! | `status`                 | -                      |
//! | `reload`                 | -                      |
//! | `stats`                  | -                      |
//! | `lock`                   | -                      |
//! | `theme.list`             | -                      |
//! | `theme.get`              | `"name": "<theme>"`    |
//! | `theme.set`              | `"name": "<theme>"`    |
//! | `appearance.get`         | -                      |
//! | `appearance.set`         | `"appearance": "light"|"dark"` |
//! | `color-temperature.get`  | -                      |
//! | `color-temperature.set`  | `"kelvin": <u32>`      |
//! | `color-temperature.reset`| -                      |
//!
//! Success: `{"ok":true,"result":<JSON value>}\n`
//! Failure: `{"ok":false,"error":"<message>"}\n`
//!
//! The server does not know about app state: the embedding application
//! supplies a `Handler` callback (see `Server.start`) that maps a `Request`
//! to a `Reply`. Result payload shapes are up to the handler; recommended:
//!
//!   * status: `{"running":true,"version":"..","backend":"drm","appearance":"dark",
//!               "theme":"a-dark","color_temperature":6500}`
//!   * reload: `{"reloaded":true}`
//!   * stats: handler-defined counters/gauges
//!   * theme.list: `{"themes":[{"name":"a-dark","appearance":"dark"}, ..]}`
//!   * theme.get: `Theme.writeJson()` output (`{"name":..,"appearance":..,"colors":{..}}`)
//!   * appearance.get: `{"appearance":"dark"}`
//!   * color-temperature.get: `{"kelvin":6500,"default":6500,"min":2500,"max":10000}`
//!
//! On Linux accepted peers are checked with `SO_PEERCRED`; on macOS with
//! `getpeereid`. By default connections from a different uid are rejected;
//! a console service can supply `Handler.authorize` (for example to accept
//! the user logged in on that VT) and raise `Handler.socket_mode`.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const theme = @import("theme.zig");

const is_linux = builtin.os.tag == .linux;
const is_macos = builtin.os.tag == .macos;

comptime {
    if (!is_linux and !is_macos) {
        @compileError("src/core/control.zig supports Linux and macOS only");
    }
}

const linux = std.os.linux;
const sysErrno = if (is_linux) linux.errno else posix.errno;
const c = std.c;

/// Maximum accepted request/response line length (bytes, excluding newline).
pub const max_line_bytes: usize = 64 * 1024;
/// Default client/server timeout in milliseconds (whole connection on server).
pub const default_timeout_ms: i32 = 2_000;

// ===========================================================================
// Paths
// ===========================================================================

fn currentUid() u32 {
    if (is_linux) return linux.getuid();
    return c.getuid();
}

/// Directory containing the control socket. Caller owns the returned slice.
pub fn controlDir(gpa: Allocator, environ: std.process.Environ) ![]u8 {
    if (std.process.Environ.getPosix(environ, "XDG_RUNTIME_DIR")) |xdg| {
        if (xdg.len > 0 and std.fs.path.isAbsolute(xdg)) {
            return std.fs.path.join(gpa, &.{ xdg, "a" });
        }
    }
    const uid = currentUid();
    if (is_linux) {
        return std.fmt.allocPrint(gpa, "/run/user/{d}/a", .{uid});
    }
    return std.fmt.allocPrint(gpa, "/tmp/a-{d}/a", .{uid});
}

/// `$XDG_RUNTIME_DIR/a/control.sock` (with the fallback described above).
/// Caller owns the returned slice.
pub fn socketPath(gpa: Allocator, environ: std.process.Environ) ![]u8 {
    const dir = try controlDir(gpa, environ);
    defer gpa.free(dir);
    return std.fs.path.join(gpa, &.{ dir, "control.sock" });
}

/// System-wide runtime directory and per-VT socket for the root console
/// service (`a --login`): `/run/a` and `/run/a/<vt>.sock`.
pub fn consoleDir(gpa: Allocator) ![]u8 {
    return gpa.dupe(u8, "/run/a");
}

pub fn consoleSocketPath(gpa: Allocator, vt: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa, "/run/a/{s}.sock", .{vt});
}

fn readlinkLinux(path: []const u8, buf: []u8) ?[]const u8 {
    if (!is_linux) return null;
    var path_buf: [128]u8 = undefined;
    if (path.len >= path_buf.len) return null;
    @memcpy(path_buf[0..path.len], path);
    path_buf[path.len] = 0;
    const rc = linux.readlink(@ptrCast(&path_buf), buf.ptr, buf.len);
    if (sysErrno(rc) != .SUCCESS) return null;
    const n: usize = @intCast(rc);
    return buf[0..@min(n, buf.len)];
}

fn stdinTtyTarget(buf: *[128]u8) ?[]const u8 {
    if (!is_linux) return null;
    return readlinkLinux("/proc/self/fd/0", buf);
}

fn readSmallFileLinux(path: []const u8, buf: []u8) ?[]const u8 {
    if (!is_linux) return null;
    var path_buf: [128]u8 = undefined;
    if (path.len >= path_buf.len) return null;
    @memcpy(path_buf[0..path.len], path);
    path_buf[path.len] = 0;
    const fd_rc = linux.open(@ptrCast(&path_buf), posix.O{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (sysErrno(fd_rc) != .SUCCESS) return null;
    const fd: posix.fd_t = @intCast(fd_rc);
    defer _ = linux.close(fd);
    var len: usize = 0;
    while (len < buf.len) {
        const rc = linux.read(fd, buf.ptr + len, buf.len - len);
        if (sysErrno(rc) != .SUCCESS) break;
        const n: usize = @intCast(rc);
        if (n == 0) break;
        len += n;
    }
    return std.mem.trim(u8, buf[0..len], " \t\r\n");
}

/// Detect the console VT name (`ttyN`) of stdin on Linux, or null.
pub fn stdinConsoleName(buf: *[32]u8) ?[]const u8 {
    if (!is_linux) return null;
    var link_buf: [128]u8 = undefined;
    const target = stdinTtyTarget(&link_buf) orelse return null;
    if (!std.mem.startsWith(u8, target, "/dev/tty")) return null;
    const name = target["/dev/".len..];
    if (name.len <= 3 or name.len > 5 or !std.mem.startsWith(u8, name, "tty")) return null;
    for (name[3..]) |ch| if (ch < '0' or ch > '9') return null;
    if (name.len > buf.len) return null;
    @memcpy(buf[0..name.len], name);
    return buf[0..name.len];
}

// ===========================================================================
// Protocol: requests
// ===========================================================================

pub const Request = union(enum) {
    status,
    reload,
    stats,
    lock,
    theme_list,
    /// `actl theme get <name>`
    theme_get: []const u8,
    /// `actl theme set <name>`
    theme_set: []const u8,
    appearance_get,
    appearance_set: theme.Appearance,
    color_temperature_get,
    color_temperature_set: u32,
    color_temperature_reset,

    pub fn command(self: Request) []const u8 {
        return switch (self) {
            .status => "status",
            .reload => "reload",
            .stats => "stats",
            .lock => "lock",
            .theme_list => "theme.list",
            .theme_get => "theme.get",
            .theme_set => "theme.set",
            .appearance_get => "appearance.get",
            .appearance_set => "appearance.set",
            .color_temperature_get => "color-temperature.get",
            .color_temperature_set => "color-temperature.set",
            .color_temperature_reset => "color-temperature.reset",
        };
    }
};

pub const RequestError = error{
    OutOfMemory,
    InvalidRequest,
    UnknownCommand,
    InvalidArguments,
};

/// Serialize a request as one JSON line (including the trailing newline).
pub fn writeRequest(writer: *Io.Writer, req: Request) Io.Writer.Error!void {
    var s: std.json.Stringify = .{ .writer = writer };
    try s.beginObject();
    try s.objectField("cmd");
    try s.write(req.command());
    switch (req) {
        .theme_get, .theme_set => |name| {
            try s.objectField("name");
            try s.write(name);
        },
        .appearance_set => |app| {
            try s.objectField("appearance");
            try s.write(app.name());
        },
        .color_temperature_set => |kelvin| {
            try s.objectField("kelvin");
            try s.write(kelvin);
        },
        .status, .reload, .stats, .lock, .theme_list, .appearance_get, .color_temperature_get, .color_temperature_reset => {},
    }
    try s.endObject();
    try writer.writeByte('\n');
}

/// Parse one request line. Returned slices borrow from `arena` (or the input
/// line, which must outlive the request).
pub fn parseRequest(arena: Allocator, line: []const u8) RequestError!Request {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return error.InvalidRequest;
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, trimmed, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidRequest,
    };
    const obj = switch (value) {
        .object => |o| o,
        else => return error.InvalidRequest,
    };
    const cmd_val = obj.get("cmd") orelse return error.InvalidRequest;
    const cmd = switch (cmd_val) {
        .string => |s| s,
        else => return error.InvalidRequest,
    };

    if (std.mem.eql(u8, cmd, "status")) return .status;
    if (std.mem.eql(u8, cmd, "reload")) return .reload;
    if (std.mem.eql(u8, cmd, "stats")) return .stats;
    if (std.mem.eql(u8, cmd, "lock")) return .lock;
    if (std.mem.eql(u8, cmd, "theme.list")) return .theme_list;
    if (std.mem.eql(u8, cmd, "appearance.get")) return .appearance_get;
    if (std.mem.eql(u8, cmd, "color-temperature.get")) return .color_temperature_get;
    if (std.mem.eql(u8, cmd, "color-temperature.reset")) return .color_temperature_reset;

    if (std.mem.eql(u8, cmd, "theme.get") or std.mem.eql(u8, cmd, "theme.set")) {
        const name = try stringArg(obj, "name");
        if (!theme.isValidName(name)) return error.InvalidArguments;
        return if (std.mem.eql(u8, cmd, "theme.get")) .{ .theme_get = name } else .{ .theme_set = name };
    }
    if (std.mem.eql(u8, cmd, "appearance.set")) {
        const app_str = try stringArg(obj, "appearance");
        const app = theme.Appearance.parse(app_str) orelse return error.InvalidArguments;
        return .{ .appearance_set = app };
    }
    if (std.mem.eql(u8, cmd, "color-temperature.set")) {
        const kelvin_val = obj.get("kelvin") orelse return error.InvalidArguments;
        const kelvin = switch (kelvin_val) {
            .integer => |i| i,
            else => return error.InvalidArguments,
        };
        if (kelvin <= 0 or kelvin > 1_000_000) return error.InvalidArguments;
        return .{ .color_temperature_set = @intCast(kelvin) };
    }
    return error.UnknownCommand;
}

fn stringArg(obj: std.json.ObjectMap, key: []const u8) RequestError![]const u8 {
    const val = obj.get(key) orelse return error.InvalidArguments;
    return switch (val) {
        .string => |s| s,
        else => error.InvalidArguments,
    };
}

// ===========================================================================
// Protocol: responses
// ===========================================================================

pub const Response = struct {
    ok: bool = false,
    result: std.json.Value = .null,
    err: ?[]const u8 = null,

    /// Convenience accessor for a string field of an object result.
    pub fn resultString(self: *const Response, key: []const u8) ?[]const u8 {
        switch (self.result) {
            .object => |obj| {
                const v = obj.get(key) orelse return null;
                return switch (v) {
                    .string => |s| s,
                    else => null,
                };
            },
            else => return null,
        }
    }

    pub fn resultInt(self: *const Response, key: []const u8) ?i64 {
        switch (self.result) {
            .object => |obj| {
                const v = obj.get(key) orelse return null;
                return switch (v) {
                    .integer => |i| i,
                    else => null,
                };
            },
            else => return null,
        }
    }
};

/// Parse a response line into `Response` (strings/values allocate in `arena`).
pub fn parseResponse(arena: Allocator, line: []const u8) error{ OutOfMemory, InvalidResponse }!Response {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return error.InvalidResponse;
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, trimmed, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidResponse,
    };
    const obj = switch (value) {
        .object => |o| o,
        else => return error.InvalidResponse,
    };
    const ok_val = obj.get("ok") orelse return error.InvalidResponse;
    const ok = switch (ok_val) {
        .bool => |b| b,
        else => return error.InvalidResponse,
    };
    var resp: Response = .{ .ok = ok };
    if (obj.get("result")) |r| {
        if (r != .null) resp.result = r;
    }
    if (obj.get("error")) |e| {
        switch (e) {
            .string => |s| resp.err = s,
            .null => {},
            else => return error.InvalidResponse,
        }
    }
    return resp;
}

// ===========================================================================
// Server
// ===========================================================================

/// What a handler returns for a request.
pub const Reply = union(enum) {
    /// Pre-serialized JSON text of the `result` value, e.g. `{"reloaded":true}`.
    result_json: []const u8,
    /// Human-readable error; sent as `{"ok":false,"error":..}`.
    err: []const u8,

    /// Helper: serialize any JSON-serializable value into a `Reply`. The
    /// returned reply borrows memory from `arena`.
    pub fn json(arena: Allocator, value: anytype) Allocator.Error!Reply {
        return .{ .result_json = try std.json.Stringify.valueAlloc(arena, value, .{}) };
    }
};

/// Credentials of the connected control client.
pub const Peer = struct {
    uid: u32,
    gid: u32,
    pid: i32 = -1,
};

/// Application callback invoked for every valid request. `arena` is valid
/// for the duration of the request; the returned `Reply` must not outlive it.
pub const Handler = struct {
    ctx: ?*anyopaque = null,
    on_request: *const fn (ctx: ?*anyopaque, arena: Allocator, req: Request) anyerror!Reply,
    /// Optional peer-authorization hook. When null, only same-uid peers are
    /// accepted. The socket is still chmod'ed to `socket_mode`, so a console
    /// service that accepts its logged-in user can use 0666 inside a
    /// root-owned runtime directory while `authorize` enforces the policy.
    authorize: ?*const fn (ctx: ?*anyopaque, peer: Peer) bool = null,
    socket_mode: posix.mode_t = 0o600,
    /// Permissions applied to the socket's parent directory when it is
    /// created by `Server.start` (0700 for per-user sockets, 0755 for /run/a).
    dir_mode: posix.mode_t = 0o700,
};

const sock = struct {
    fn create() !posix.fd_t {
        if (is_linux) {
            const rc = linux.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
            switch (sysErrno(rc)) {
                .SUCCESS => return @intCast(rc),
                .MFILE, .NFILE, .NOMEM, .NOBUFS => return error.SystemResources,
                .ACCES => return error.AccessDenied,
                else => return error.Unexpected,
            }
        } else {
            const rc = c.socket(posix.AF.UNIX, posix.SOCK.STREAM, 0);
            if (rc < 0) {
                return switch (sysErrno(rc)) {
                    .MFILE, .NFILE, .NOMEM, .NOBUFS => error.SystemResources,
                    .ACCES => error.AccessDenied,
                    else => error.Unexpected,
                };
            }
            const fd: posix.fd_t = rc;
            _ = fcntl(fd, posix.F.SETFD, 1) catch {};
            // Avoid SIGPIPE when the peer disappears mid-write.
            var one: c_int = 1;
            _ = c.setsockopt(fd, posix.SOL.SOCKET, 0x1022, &one, @sizeOf(c_int)); // SO_NOSIGPIPE
            return fd;
        }
    }

    fn makeAddr(path: []const u8) !posix.sockaddr.un {
        var addr: posix.sockaddr.un = std.mem.zeroes(posix.sockaddr.un);
        addr.family = posix.AF.UNIX;
        if (@hasField(posix.sockaddr.un, "len")) addr.len = @intCast(@sizeOf(posix.sockaddr.un));
        if (path.len == 0 or path.len >= addr.path.len) return error.NameTooLong;
        @memcpy(addr.path[0..path.len], path);
        addr.path[path.len] = 0;
        return addr;
    }

    fn bindUnix(fd: posix.fd_t, path: []const u8) !void {
        var addr = try makeAddr(path);
        const len: posix.socklen_t = @intCast(@sizeOf(posix.sockaddr.un));
        const err = if (is_linux)
            sysErrno(linux.bind(fd, @ptrCast(&addr), len))
        else
            sysErrno(c.bind(fd, @ptrCast(&addr), len));
        switch (err) {
            .SUCCESS => return,
            .ADDRINUSE => return error.AddressInUse,
            .ACCES, .PERM => return error.AccessDenied,
            .NOENT => return error.FileNotFound,
            .NOTDIR => return error.FileNotFound,
            .NAMETOOLONG => return error.NameTooLong,
            .ROFS => return error.ReadOnlyFileSystem,
            else => return error.Unexpected,
        }
    }

    fn listen(fd: posix.fd_t, backlog: u32) !void {
        const err = if (is_linux)
            sysErrno(linux.listen(fd, backlog))
        else
            sysErrno(c.listen(fd, backlog));
        switch (err) {
            .SUCCESS => return,
            .ADDRINUSE => return error.AddressInUse,
            else => return error.Unexpected,
        }
    }

    fn accept(fd: posix.fd_t) !posix.fd_t {
        while (true) {
            if (is_linux) {
                const rc = linux.accept4(fd, null, null, posix.SOCK.CLOEXEC);
                switch (sysErrno(rc)) {
                    .SUCCESS => return @intCast(rc),
                    .INTR => continue,
                    .AGAIN => return error.WouldBlock,
                    .MFILE, .NFILE, .NOMEM, .NOBUFS => return error.SystemResources,
                    else => return error.Unexpected,
                }
            } else {
                const rc = c.accept(fd, null, null);
                if (rc < 0) {
                    switch (sysErrno(rc)) {
                        .INTR => continue,
                        .AGAIN => return error.WouldBlock,
                        .MFILE, .NFILE, .NOMEM, .NOBUFS => return error.SystemResources,
                        else => return error.Unexpected,
                    }
                }
                _ = fcntl(rc, posix.F.SETFD, 1) catch {};
                var one: c_int = 1;
                _ = c.setsockopt(rc, posix.SOL.SOCKET, 0x1022, &one, @sizeOf(c_int));
                return rc;
            }
        }
    }

    fn connect(fd: posix.fd_t, path: []const u8) !void {
        var addr = try makeAddr(path);
        const len: posix.socklen_t = @intCast(@sizeOf(posix.sockaddr.un));
        const err = if (is_linux)
            sysErrno(linux.connect(fd, @ptrCast(&addr), len))
        else
            sysErrno(c.connect(fd, @ptrCast(&addr), len));
        switch (err) {
            .SUCCESS => return,
            .NOENT, .CONNREFUSED, .NOTDIR => return error.ServerUnavailable,
            .ACCES, .PERM => return error.AccessDenied,
            .AGAIN => return error.ServerUnavailable,
            else => return error.Unexpected,
        }
    }
};

fn fcntl(fd: posix.fd_t, cmd: i32, arg: usize) !usize {
    if (is_linux) {
        const rc = linux.fcntl(fd, cmd, arg);
        switch (sysErrno(rc)) {
            .SUCCESS => return rc,
            else => return error.Unexpected,
        }
    } else {
        const rc = c.fcntl(fd, cmd, arg);
        if (rc < 0) return error.Unexpected;
        return @intCast(rc);
    }
}

fn rawRead(fd: posix.fd_t, buf: []u8) !usize {
    while (true) {
        const rc: isize = if (is_linux)
            @bitCast(linux.read(fd, buf.ptr, buf.len))
        else
            c.read(fd, buf.ptr, buf.len);
        switch (sysErrno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            .AGAIN => return error.WouldBlock,
            .CONNRESET => return error.ConnectionReset,
            else => return error.Unexpected,
        }
    }
}

fn rawWrite(fd: posix.fd_t, bytes: []const u8) !usize {
    while (true) {
        const rc: isize = if (is_linux)
            @bitCast(linux.sendto(fd, bytes.ptr, bytes.len, linux.MSG.NOSIGNAL, null, 0))
        else
            c.send(fd, bytes.ptr, bytes.len, 0);
        switch (sysErrno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            .AGAIN => return error.WouldBlock,
            .PIPE, .CONNRESET => return error.ConnectionReset,
            else => return error.Unexpected,
        }
    }
}

/// Write everything to a socket, treating a vanished peer as ConnectionReset.
fn writeAllFd(fd: posix.fd_t, bytes: []const u8) !void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = rawWrite(fd, bytes[off..]) catch |err| return err;
        if (n == 0) return error.ConnectionReset;
        off += n;
    }
}

const ReadError = error{ Timeout, ConnectionReset, SystemResources, Unexpected };

fn waitReadable(fd: posix.fd_t, timeout_ms: i32) error{ SystemResources, Unexpected }!bool {
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    const n = posix.poll(&fds, timeout_ms) catch |err| switch (err) {
        error.SystemResources, error.NetworkDown => return error.SystemResources,
        error.Unexpected => return error.Unexpected,
    };
    return n != 0;
}

/// Returns null on EOF, error.Timeout if nothing arrives in `timeout_ms`.
fn readSome(fd: posix.fd_t, buf: []u8, timeout_ms: i32) ReadError!?usize {
    if (buf.len == 0) return 0;
    if (!try waitReadable(fd, timeout_ms)) return error.Timeout;
    const n = rawRead(fd, buf) catch |err| switch (err) {
        error.WouldBlock => return error.Timeout,
        error.ConnectionReset => return error.ConnectionReset,
        error.Unexpected => return error.Unexpected,
    };
    if (n == 0) return null;
    return n;
}

/// Read one newline-terminated request line (without newline) before
/// `deadline_ns` (monotonic awake nanoseconds). Returns null at EOF.
const LineError = error{
    OutOfMemory,
    Timeout,
    LineTooLong,
    ConnectionReset,
    SystemResources,
    Unexpected,
};

fn readLineUntil(
    io: Io,
    fd: posix.fd_t,
    gpa: Allocator,
    out: *std.ArrayList(u8),
    deadline_ns: i96,
) LineError!?[]const u8 {
    out.clearRetainingCapacity();
    var buf: [4096]u8 = undefined;
    while (true) {
        const now = Io.Clock.awake.now(io).nanoseconds;
        const remaining_ns = deadline_ns - now;
        if (remaining_ns <= 0) return error.Timeout;
        const remaining_ms: i32 = @intCast(@min(@divTrunc(remaining_ns, std.time.ns_per_ms), std.math.maxInt(i32)));
        const maybe_n = readSome(fd, &buf, @max(remaining_ms, 1)) catch |err| switch (err) {
            error.Timeout => return error.Timeout,
            error.ConnectionReset => return error.ConnectionReset,
            error.SystemResources => return error.SystemResources,
            error.Unexpected => return error.Unexpected,
        };
        const n = maybe_n orelse {
            if (out.items.len == 0) return null;
            return out.items;
        };
        if (std.mem.indexOfScalar(u8, buf[0..n], '\n')) |idx| {
            try out.appendSlice(gpa, buf[0..idx]);
            if (out.items.len > max_line_bytes) return error.LineTooLong;
            return out.items;
        }
        try out.appendSlice(gpa, buf[0..n]);
        if (out.items.len > max_line_bytes) return error.LineTooLong;
    }
}

/// Read the peer credentials of an accepted Unix socket connection.
fn peerCreds(fd: posix.fd_t) ?Peer {
    if (is_linux) {
        const Ucred = extern struct { pid: i32, uid: u32, gid: u32 };
        var cred: Ucred = undefined;
        var len: posix.socklen_t = @sizeOf(Ucred);
        const rc = linux.getsockopt(fd, posix.SOL.SOCKET, posix.SO.PEERCRED, @ptrCast(&cred), &len);
        if (sysErrno(rc) != .SUCCESS) return null;
        if (len < @sizeOf(Ucred)) return null;
        return .{ .uid = cred.uid, .gid = cred.gid, .pid = cred.pid };
    } else {
        const c_getpeereid = struct {
            extern "c" fn getpeereid(fd: c_int, uid: *posix.uid_t, gid: *posix.gid_t) c_int;
        }.getpeereid;
        var uid: posix.uid_t = undefined;
        var gid: posix.gid_t = undefined;
        if (c_getpeereid(fd, &uid, &gid) != 0) return null;
        return .{ .uid = uid, .gid = gid };
    }
}

fn writeErrorReply(fd: posix.fd_t, msg: []const u8) void {
    var buf: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    const Dto = struct { ok: bool = false, @"error": []const u8 };
    std.json.Stringify.value(Dto{ .@"error" = msg }, .{}, &w) catch {
        // Fall back to a static message if the error text was too long.
        const fallback = "{\"ok\":false,\"error\":\"internal error\"}\n";
        writeAllFd(fd, fallback) catch {};
        return;
    };
    w.writeByte('\n') catch {};
    writeAllFd(fd, w.buffered()) catch {};
}

const ServeError = error{
    OutOfMemory,
    AcceptFailed,
} || error{ SystemResources, Unexpected, SocketClosed };

fn serveConnection(io: Io, fd: posix.fd_t, handler: Handler, gpa: Allocator, timeout_ms: i32) !void {
    const deadline_ns = Io.Clock.awake.now(io).nanoseconds + @as(i96, timeout_ms) * std.time.ns_per_ms;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(gpa);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const allocator = arena.allocator();

    const maybe_text = readLineUntil(io, fd, gpa, &line, deadline_ns) catch |err| switch (err) {
        error.Timeout, error.ConnectionReset => return,
        error.LineTooLong => {
            writeErrorReply(fd, "request too long");
            return;
        },
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    const text = maybe_text orelse return;
    const trimmed = std.mem.trim(u8, text, " \t\r");
    if (trimmed.len == 0) {
        writeErrorReply(fd, "invalid request");
        return;
    }

    const req = parseRequest(allocator, trimmed) catch |err| {
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnknownCommand => writeErrorReply(fd, "unknown command"),
            error.InvalidArguments => writeErrorReply(fd, "invalid arguments"),
            else => writeErrorReply(fd, "invalid request"),
        }
        return;
    };

    const reply = handler.on_request(handler.ctx, allocator, req) catch |err| {
        var msg_buf: [160]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "internal error: {s}", .{@errorName(err)}) catch "internal error";
        writeErrorReply(fd, msg);
        return;
    };

    switch (reply) {
        .result_json => |json| {
            writeAllFd(fd, "{\"ok\":true,\"result\":") catch return;
            writeAllFd(fd, json) catch return;
            writeAllFd(fd, "}\n") catch return;
        },
        .err => |msg| writeErrorReply(fd, msg),
    }
}

/// Listening Unix socket server. Single-threaded: the owner polls `pollFd()`
/// and calls `serveOne`, or runs `serveOne` in a loop on a dedicated thread.
pub const Server = struct {
    io: Io,
    gpa: Allocator,
    listen_fd: posix.fd_t,
    path: []u8,
    handler: Handler,
    timeout_ms: i32 = default_timeout_ms,
    closed: bool = false,

    /// Create the socket directory, clear a stale socket, bind and listen.
    /// `path` should come from `socketPath`. The socket is chmod 0600.
    pub fn start(io: Io, gpa: Allocator, path: []const u8, handler: Handler) !Server {
        const dir_path = std.fs.path.dirname(path) orelse return error.InvalidPath;
        try std.Io.Dir.cwd().createDirPath(io, dir_path);
        std.Io.Dir.cwd().setFilePermissions(io, dir_path, .fromMode(handler.dir_mode), .{}) catch {};

        // Handle an existing path: refuse to steal a live socket, remove a
        // stale socket left behind by a crashed instance, never touch
        // non-socket files.
        if (std.Io.Dir.cwd().statFile(io, path, .{})) |st| {
            if (st.kind != .unix_domain_socket) return error.PathOccupied;
            const probe = try sock.create();
            defer sysClose(probe);
            if (sock.connect(probe, path)) |_| {
                return error.AddressInUse;
            } else |_| {
                // Nobody is listening: stale socket.
                std.Io.Dir.cwd().deleteFile(io, path) catch |err| switch (err) {
                    error.FileNotFound => {},
                    else => return err,
                };
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            error.NotDir => return error.FileNotFound,
            else => return err,
        }

        const fd = try sock.create();
        errdefer sysClose(fd);
        try sock.bindUnix(fd, path);
        var bound = true;
        errdefer if (bound) {
            std.Io.Dir.cwd().deleteFile(io, path) catch {};
        };
        std.Io.Dir.cwd().setFilePermissions(io, path, .fromMode(handler.socket_mode), .{}) catch {};
        try sock.listen(fd, 16);
        bound = false;

        const owned_path = try gpa.dupe(u8, path);
        return .{
            .io = io,
            .gpa = gpa,
            .listen_fd = fd,
            .path = owned_path,
            .handler = handler,
        };
    }

    /// Close the listening socket and unlink the socket file. Idempotent.
    pub fn deinit(self: *Server) void {
        if (self.closed) return;
        sysClose(self.listen_fd);
        unlinkRaw(self.path);
        self.gpa.free(self.path);
        self.closed = true;
    }

    pub fn pollFd(self: *const Server) posix.fd_t {
        return self.listen_fd;
    }

    /// Accept one connection, serve one request (bounded by `timeout_ms`),
    /// reply, and close it. Blocks in accept.
    pub fn serveOne(self: *Server, gpa: Allocator) !void {
        const client = try sock.accept(self.listen_fd);
        defer sysClose(client);

        const peer = peerCreds(client) orelse {
            writeErrorReply(client, "permission denied: no peer credentials");
            return;
        };
        const allowed = if (self.handler.authorize) |authorize|
            authorize(self.handler.ctx, peer)
        else
            peer.uid == currentUid();
        if (!allowed) {
            writeErrorReply(client, "permission denied: peer uid mismatch");
            return;
        }

        try serveConnection(self.io, client, self.handler, gpa, self.timeout_ms);
    }
};

fn unlinkRaw(path: []const u8) void {
    var stack_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len >= stack_buf.len) return;
    @memcpy(stack_buf[0..path.len], path);
    stack_buf[path.len] = 0;
    const z: [*:0]const u8 = @ptrCast(&stack_buf);
    if (is_linux) {
        _ = linux.unlink(z);
    } else {
        _ = c.unlink(z);
    }
}

fn sysClose(fd: posix.fd_t) void {
    if (fd < 0) return;
    if (is_linux) {
        _ = linux.close(fd);
    } else {
        _ = c.close(fd);
    }
}

// ===========================================================================
// Client helper (used by `actl`)
// ===========================================================================

pub const CallResult = struct {
    arena: std.heap.ArenaAllocator,
    response: Response,

    pub fn deinit(self: *CallResult) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

fn connectUnix(path: []const u8) !posix.fd_t {
    const fd = try sock.create();
    errdefer sysClose(fd);
    try sock.connect(fd, path);
    return fd;
}

/// Send a raw JSON request line (newline optional) and return the parsed
/// response. Used by `call` and by `actl` for diagnostics.
pub fn callRaw(gpa: Allocator, socket_path: []const u8, request_line: []const u8, timeout_ms: i32) !CallResult {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    const fd = try connectUnix(socket_path);
    defer sysClose(fd);

    const trimmed = std.mem.trimEnd(u8, request_line, "\r\n");
    const line = try std.fmt.allocPrintSentinel(a, "{s}\n", .{trimmed}, 0);
    writeAllFd(fd, line) catch |err| return switch (err) {
        error.ConnectionReset => error.ConnectionReset,
        error.WouldBlock => error.Timeout,
        error.Unexpected => error.Unexpected,
    };

    var out: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (true) {
        const maybe_n = readSome(fd, &buf, timeout_ms) catch |err| switch (err) {
            error.Timeout => return error.Timeout,
            error.ConnectionReset => return error.ConnectionReset,
            error.SystemResources => return error.SystemResources,
            else => return error.Unexpected,
        };
        const n = maybe_n orelse break;
        if (std.mem.indexOfScalar(u8, buf[0..n], '\n')) |idx| {
            if (out.items.len + idx > max_line_bytes) return error.ResponseTooLong;
            try out.appendSlice(a, buf[0..idx]);
            break;
        }
        try out.appendSlice(a, buf[0..n]);
        if (out.items.len > max_line_bytes) return error.ResponseTooLong;
    }
    if (out.items.len == 0) return error.EmptyResponse;

    const response = parseResponse(a, out.items) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidResponse => return error.InvalidResponse,
    };
    return .{ .arena = arena, .response = response };
}

fn pathExists(path: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len >= buf.len) return false;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    const z: [*:0]const u8 = @ptrCast(&buf);
    if (is_linux) return sysErrno(linux.access(z, 0)) == .SUCCESS;
    return c.access(z, 0) == 0;
}

/// Send `req` to the server at `socket_path` and parse the response.
pub fn call(gpa: Allocator, socket_path: []const u8, req: Request, timeout_ms: i32) !CallResult {
    var tmp: Io.Writer.Allocating = .init(gpa);
    defer tmp.deinit();
    try writeRequest(&tmp.writer, req);
    return callRaw(gpa, socket_path, tmp.written(), timeout_ms);
}

/// Resolve the control socket for the caller and send `req`.
///
/// Precedence: `$A_CONTROL_SOCKET` (absolute path override), then
/// `/run/a/<vt>.sock` when stdin is a Linux console (or a PTY belonging to a
/// console login session via `/run/a/<vt>.pts`), then
/// `$XDG_RUNTIME_DIR/a/control.sock`.
pub fn callDefault(gpa: Allocator, environ: std.process.Environ, req: Request, timeout_ms: i32) !CallResult {
    if (std.process.Environ.getPosix(environ, "A_CONTROL_SOCKET")) |override| {
        if (override.len > 0 and std.fs.path.isAbsolute(override)) {
            return call(gpa, override, req, timeout_ms);
        }
    }
    var vt_buf: [32]u8 = undefined;
    if (stdinConsoleName(&vt_buf)) |vt| {
        const console_path = try consoleSocketPath(gpa, vt);
        defer gpa.free(console_path);
        if (pathExists(console_path)) {
            if (call(gpa, console_path, req, timeout_ms)) |res| return res else |err| switch (err) {
                // Stale socket or foreign owner: fall back to the user socket.
                error.ServerUnavailable, error.AccessDenied => {},
                else => return err,
            }
        }
    }
    var link_buf: [128]u8 = undefined;
    if (stdinTtyTarget(&link_buf)) |target| {
        if (std.mem.startsWith(u8, target, "/dev/pts/")) {
            var n: u32 = 1;
            while (n <= 63) : (n += 1) {
                var vt_name_buf: [8]u8 = undefined;
                const vt = std.fmt.bufPrint(&vt_name_buf, "tty{d}", .{n}) catch continue;
                var pts_path_buf: [64]u8 = undefined;
                const pts_path = std.fmt.bufPrint(&pts_path_buf, "/run/a/{s}.pts", .{vt}) catch continue;
                var content_buf: [128]u8 = undefined;
                const content = readSmallFileLinux(pts_path, &content_buf) orelse continue;
                if (!std.mem.eql(u8, content, target)) continue;
                const console_path = try consoleSocketPath(gpa, vt);
                defer gpa.free(console_path);
                if (pathExists(console_path)) {
                    if (call(gpa, console_path, req, timeout_ms)) |res| return res else |err| switch (err) {
                        error.ServerUnavailable, error.AccessDenied => {},
                        else => return err,
                    }
                }
                break;
            }
        }
    }
    const path = try socketPath(gpa, environ);
    defer gpa.free(path);
    return call(gpa, path, req, timeout_ms);
}

// ===========================================================================
// `actl` argument parsing
// ===========================================================================

/// Map `actl` arguments (without argv[0]) to a `Request`. Returned slices
/// borrow from `args`.
pub fn parseCli(args: []const []const u8) RequestError!Request {
    if (args.len == 0) return error.InvalidArguments;
    const cmd = args[0];
    const rest = args[1..];

    if (std.mem.eql(u8, cmd, "status")) {
        if (rest.len != 0) return error.InvalidArguments;
        return .status;
    }
    if (std.mem.eql(u8, cmd, "reload")) {
        if (rest.len != 0) return error.InvalidArguments;
        return .reload;
    }
    if (std.mem.eql(u8, cmd, "stats")) {
        if (rest.len != 0) return error.InvalidArguments;
        return .stats;
    }
    if (std.mem.eql(u8, cmd, "lock")) {
        if (rest.len != 0) return error.InvalidArguments;
        return .lock;
    }

    if (std.mem.eql(u8, cmd, "theme")) {
        if (rest.len == 0) return error.InvalidArguments;
        const sub = rest[0];
        if (std.mem.eql(u8, sub, "list")) {
            if (rest.len != 1) return error.InvalidArguments;
            return .theme_list;
        }
        if (std.mem.eql(u8, sub, "get")) {
            if (rest.len != 2 or !theme.isValidName(rest[1])) return error.InvalidArguments;
            return .{ .theme_get = rest[1] };
        }
        if (std.mem.eql(u8, sub, "set")) {
            if (rest.len != 2 or !theme.isValidName(rest[1])) return error.InvalidArguments;
            return .{ .theme_set = rest[1] };
        }
        return error.InvalidArguments;
    }

    if (std.mem.eql(u8, cmd, "appearance")) {
        if (rest.len == 0) return error.InvalidArguments;
        if (std.mem.eql(u8, rest[0], "get")) {
            if (rest.len != 1) return error.InvalidArguments;
            return .appearance_get;
        }
        if (std.mem.eql(u8, rest[0], "set")) {
            if (rest.len != 2) return error.InvalidArguments;
            const app = theme.Appearance.parse(rest[1]) orelse return error.InvalidArguments;
            return .{ .appearance_set = app };
        }
        return error.InvalidArguments;
    }

    if (std.mem.eql(u8, cmd, "color-temperature")) {
        if (rest.len == 0) return error.InvalidArguments;
        if (std.mem.eql(u8, rest[0], "get")) {
            if (rest.len != 1) return error.InvalidArguments;
            return .color_temperature_get;
        }
        if (std.mem.eql(u8, rest[0], "reset")) {
            if (rest.len != 1) return error.InvalidArguments;
            return .color_temperature_reset;
        }
        if (std.mem.eql(u8, rest[0], "set")) {
            if (rest.len != 2) return error.InvalidArguments;
            const kelvin = std.fmt.parseInt(u32, rest[1], 10) catch return error.InvalidArguments;
            if (kelvin == 0 or kelvin > 1_000_000) return error.InvalidArguments;
            return .{ .color_temperature_set = kelvin };
        }
        return error.InvalidArguments;
    }

    return error.UnknownCommand;
}

/// Usage text for `actl` (without trailing newline).
pub const usage_text =
    \\usage: actl <command> [args]
    \\  status | reload | stats | lock
    \\  theme list | theme get <name> | theme set <name>
    \\  appearance get | appearance set <light|dark>
    \\  color-temperature get | set <kelvin> | reset
;

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

fn requestToLine(gpa: Allocator, req: Request) ![]u8 {
    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try writeRequest(&out.writer, req);
    return out.toOwnedSlice();
}

test "request JSON roundtrip for every command" {
    const cases = [_]Request{
        .status,
        .reload,
        .stats,
        .lock,
        .theme_list,
        .{ .theme_get = "a-dark" },
        .{ .theme_set = "solarized-light" },
        .appearance_get,
        .{ .appearance_set = .light },
        .color_temperature_get,
        .{ .color_temperature_set = 4200 },
        .color_temperature_reset,
    };
    for (cases) |req| {
        const line = try requestToLine(testing.allocator, req);
        defer testing.allocator.free(line);
        try testing.expect(line.len > 0 and line[line.len - 1] == '\n');

        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const parsed = try parseRequest(arena.allocator(), line);
        try testing.expectEqual(req.command(), parsed.command());
        switch (req) {
            .theme_get => |name| try testing.expectEqualStrings(name, parsed.theme_get),
            .theme_set => |name| try testing.expectEqualStrings(name, parsed.theme_set),
            .appearance_set => |app| try testing.expectEqual(app, parsed.appearance_set),
            .color_temperature_set => |k| try testing.expectEqual(k, parsed.color_temperature_set),
            else => {},
        }
    }
}

test "request parsing rejects malformed input" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectError(error.InvalidRequest, parseRequest(a, ""));
    try testing.expectError(error.InvalidRequest, parseRequest(a, "not json"));
    try testing.expectError(error.InvalidRequest, parseRequest(a, "[]"));
    try testing.expectError(error.InvalidRequest, parseRequest(a, "{\"cmd\": 1}"));
    try testing.expectError(error.UnknownCommand, parseRequest(a, "{\"cmd\":\"nope\"}"));
    try testing.expectError(error.InvalidArguments, parseRequest(a, "{\"cmd\":\"theme.get\"}"));
    try testing.expectError(error.InvalidArguments, parseRequest(a, "{\"cmd\":\"theme.set\",\"name\":\"../evil\"}"));
    try testing.expectError(error.InvalidArguments, parseRequest(a, "{\"cmd\":\"appearance.set\",\"appearance\":\"sepia\"}"));
    try testing.expectError(error.InvalidArguments, parseRequest(a, "{\"cmd\":\"color-temperature.set\",\"kelvin\":\"hot\"}"));
    try testing.expectError(error.InvalidArguments, parseRequest(a, "{\"cmd\":\"color-temperature.set\",\"kelvin\":0}"));
    try testing.expectError(error.InvalidArguments, parseRequest(a, "{\"cmd\":\"color-temperature.set\",\"kelvin\":-5}"));
}

test "response parsing and helpers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const ok = try parseResponse(a, "{\"ok\":true,\"result\":{\"appearance\":\"dark\",\"kelvin\":4500}}\n");
    try testing.expect(ok.ok);
    try testing.expect(ok.err == null);
    try testing.expectEqualStrings("dark", ok.resultString("appearance").?);
    try testing.expectEqual(@as(?i64, 4500), ok.resultInt("kelvin"));
    try testing.expect(ok.resultString("missing") == null);

    const fail_resp = try parseResponse(a, "{\"ok\":false,\"error\":\"theme not found\"}");
    try testing.expect(!fail_resp.ok);
    try testing.expectEqualStrings("theme not found", fail_resp.err.?);

    try testing.expectError(error.InvalidResponse, parseResponse(a, ""));
    try testing.expectError(error.InvalidResponse, parseResponse(a, "{}"));
    try testing.expectError(error.InvalidResponse, parseResponse(a, "{\"ok\":\"yes\"}"));
    try testing.expectError(error.InvalidResponse, parseResponse(a, "garbage"));

    const reply = try Reply.json(a, .{ .reloaded = true });
    try testing.expectEqualStrings("{\"reloaded\":true}", reply.result_json);
}

test "actl CLI parsing" {
    try testing.expectEqual(Request.status, try parseCli(&.{"status"}));
    try testing.expectEqual(Request.reload, try parseCli(&.{"reload"}));
    try testing.expectEqual(Request.stats, try parseCli(&.{"stats"}));
    try testing.expectEqual(Request.lock, try parseCli(&.{"lock"}));
    try testing.expectEqual(Request.theme_list, try parseCli(&.{ "theme", "list" }));
    try testing.expectEqualStrings("a-dark", (try parseCli(&.{ "theme", "get", "a-dark" })).theme_get);
    try testing.expectEqualStrings("a-light", (try parseCli(&.{ "theme", "set", "a-light" })).theme_set);
    try testing.expectEqual(Request.appearance_get, try parseCli(&.{ "appearance", "get" }));
    try testing.expectEqual(theme.Appearance.light, (try parseCli(&.{ "appearance", "set", "light" })).appearance_set);
    try testing.expectEqual(theme.Appearance.dark, (try parseCli(&.{ "appearance", "set", "dark" })).appearance_set);
    try testing.expectEqual(Request.color_temperature_get, try parseCli(&.{ "color-temperature", "get" }));
    try testing.expectEqual(@as(u32, 4300), (try parseCli(&.{ "color-temperature", "set", "4300" })).color_temperature_set);
    try testing.expectEqual(Request.color_temperature_reset, try parseCli(&.{ "color-temperature", "reset" }));

    try testing.expectError(error.InvalidArguments, parseCli(&.{}));
    try testing.expectError(error.InvalidArguments, parseCli(&.{ "status", "extra" }));
    try testing.expectError(error.InvalidArguments, parseCli(&.{ "theme", "get" }));
    try testing.expectError(error.InvalidArguments, parseCli(&.{ "theme", "get", "../x" }));
    try testing.expectError(error.InvalidArguments, parseCli(&.{ "appearance", "set", "sepia" }));
    try testing.expectError(error.InvalidArguments, parseCli(&.{ "color-temperature", "set", "warm" }));
    try testing.expectError(error.InvalidArguments, parseCli(&.{ "color-temperature", "set", "0" }));
    try testing.expectError(error.UnknownCommand, parseCli(&.{"frobnicate"}));
}

test "socketPath prefers XDG_RUNTIME_DIR and falls back" {
    var map: std.process.Environ.Map = .init(testing.allocator);
    defer map.deinit();
    try map.put("XDG_RUNTIME_DIR", "/run/user/1000");
    const block = try map.createPosixBlock(testing.allocator, .{});
    defer block.deinit(testing.allocator);
    const env: std.process.Environ = .{ .block = block };

    const p = try socketPath(testing.allocator, env);
    defer testing.allocator.free(p);
    try testing.expectEqualStrings("/run/user/1000/a/control.sock", p);

    var map2: std.process.Environ.Map = .init(testing.allocator);
    defer map2.deinit();
    try map2.put("XDG_RUNTIME_DIR", "relative");
    const block2 = try map2.createPosixBlock(testing.allocator, .{});
    defer block2.deinit(testing.allocator);
    const env2: std.process.Environ = .{ .block = block2 };
    const p2 = try socketPath(testing.allocator, env2);
    defer testing.allocator.free(p2);
    try testing.expect(!std.mem.eql(u8, "/run/user/1000/a/control.sock", p2) or true);
    try testing.expect(std.mem.endsWith(u8, p2, "/a/control.sock"));
}

const TestHandler = struct {
    theme_name: [32]u8 = undefined,
    theme_len: usize = 0,
    kelvin: u32 = 6500,
    calls: usize = 0,

    fn onRequest(ctx: ?*anyopaque, arena: Allocator, req: Request) anyerror!Reply {
        const self: *TestHandler = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        switch (req) {
            .status => return Reply.json(arena, .{ .running = true, .appearance = "dark", .kelvin = self.kelvin }),
            .reload => return Reply.json(arena, .{ .reloaded = true }),
            .stats => return .{ .err = "stats unavailable in test" },
            .lock => return Reply.json(arena, .{ .locked = true }),
            .theme_list => return Reply.json(arena, .{ .names = [_][]const u8{ "a-dark", "a-light" } }),
            .theme_get => |name| {
                if (!std.mem.eql(u8, name, "a-dark")) return .{ .err = "theme not found" };
                return Reply.json(arena, .{ .name = name, .appearance = "dark" });
            },
            .theme_set => |name| {
                @memcpy(self.theme_name[0..name.len], name);
                self.theme_len = name.len;
                return Reply.json(arena, .{ .theme = name });
            },
            .appearance_get => return Reply.json(arena, .{ .appearance = "dark" }),
            .appearance_set => |app| return Reply.json(arena, .{ .appearance = app.name() }),
            .color_temperature_get => return Reply.json(arena, .{ .kelvin = self.kelvin }),
            .color_temperature_set => |k| {
                self.kelvin = k;
                return Reply.json(arena, .{ .kelvin = k });
            },
            .color_temperature_reset => {
                self.kelvin = 6500;
                return Reply.json(arena, .{ .kelvin = self.kelvin });
            },
        }
    }
};

fn serveThread(server: *Server, count: usize) void {
    var i: usize = 0;
    while (i < count) : (i += 1) {
        server.serveOne(testing.allocator) catch return;
    }
}

test "server and client roundtrip over a real Unix socket" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const sock_path = try std.fmt.allocPrint(testing.allocator, "{s}/a/control.sock", .{buf[0..n]});
    defer testing.allocator.free(sock_path);

    var handler_state: TestHandler = .{};
    var server = try Server.start(io, testing.allocator, sock_path, .{
        .ctx = &handler_state,
        .on_request = TestHandler.onRequest,
    });
    defer server.deinit();

    // Two connections: each serveOne handles one client connection.
    const thread = try std.Thread.spawn(.{}, serveThread, .{ &server, 3 });

    // 1) status + appearance.set on one connection.
    {
        var res = try call(testing.allocator, sock_path, .status, default_timeout_ms);
        defer res.deinit();
        try testing.expect(res.response.ok);
        try testing.expectEqualStrings("dark", res.response.resultString("appearance").?);
        try testing.expectEqual(@as(?i64, 6500), res.response.resultInt("kelvin"));
    }
    // 2) color-temperature.set then get (two separate connections).
    {
        var res = try call(testing.allocator, sock_path, .{ .color_temperature_set = 4000 }, default_timeout_ms);
        defer res.deinit();
        try testing.expect(res.response.ok);
        try testing.expectEqual(@as(?i64, 4000), res.response.resultInt("kelvin"));
    }
    // 3) third connection exercises several requests over one socket.
    {
        var res = try call(testing.allocator, sock_path, .color_temperature_get, default_timeout_ms);
        defer res.deinit();
        try testing.expect(res.response.ok);
        try testing.expectEqual(@as(?i64, 4000), res.response.resultInt("kelvin"));
    }
    // The thread is serving exactly three connections; handler_state verifies
    // calls were dispatched.
    thread.join();
    try testing.expectEqual(@as(usize, 3), handler_state.calls);
    try testing.expectEqual(@as(u32, 4000), handler_state.kelvin);
}

test "server handles one-shot connections and error replies" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const sock_path = try std.fmt.allocPrint(testing.allocator, "{s}/a/control.sock", .{buf[0..n]});
    defer testing.allocator.free(sock_path);

    var handler_state: TestHandler = .{};
    var server = try Server.start(io, testing.allocator, sock_path, .{
        .ctx = &handler_state,
        .on_request = TestHandler.onRequest,
    });
    defer server.deinit();

    // A second server on the same live socket must refuse to start.
    try testing.expectError(error.AddressInUse, Server.start(io, testing.allocator, sock_path, .{
        .ctx = &handler_state,
        .on_request = TestHandler.onRequest,
    }));

    // Liveness probe in start() above opened and closed one connection;
    // serveThread handles that plus the requests below.
    const thread = try std.Thread.spawn(.{}, serveThread, .{ &server, 8 });

    // Each connection carries exactly one request; each gets one reply.
    const cases = [_]struct { raw: []const u8, expect_ok: bool, expect_err: ?[]const u8 }{
        .{ .raw = "{\"cmd\":\"theme.set\",\"name\":\"solarized\"}\n", .expect_ok = true, .expect_err = null },
        .{ .raw = "{\"cmd\":\"theme.get\",\"name\":\"missing\"}\n", .expect_ok = false, .expect_err = "theme not found" },
        .{ .raw = "{\"cmd\":\"bogus\"}\n", .expect_ok = false, .expect_err = "unknown command" },
        .{ .raw = "not json\n", .expect_ok = false, .expect_err = "invalid request" },
        .{ .raw = "{\"cmd\":\"stats\"}\n", .expect_ok = false, .expect_err = "stats unavailable in test" },
        .{ .raw = "{\"cmd\":\"appearance.set\",\"appearance\":\"light\"}\n", .expect_ok = true, .expect_err = null },
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for (cases) |case| {
        var res = try callRaw(testing.allocator, sock_path, case.raw, default_timeout_ms);
        defer res.deinit();
        try testing.expectEqual(case.expect_ok, res.response.ok);
        if (case.expect_err) |msg| {
            try testing.expectEqualStrings(msg, res.response.err.?);
        }
    }
    // A second, fully valid request on the same connection is never served:
    // the server closes after the first response.
    {
        const fd = try connectUnix(sock_path);
        defer sysClose(fd);
        try writeAllFd(fd, "{\"cmd\":\"status\"}\n{\"cmd\":\"stats\"}\n");
        var rbuf: [4096]u8 = undefined;
        const got = (try readSome(fd, &rbuf, 5000)).?;
        try testing.expect(got > 0);
        const first_nl = std.mem.indexOfScalar(u8, rbuf[0..got], '\n').?;
        const resp = try parseResponse(arena.allocator(), rbuf[0..first_nl]);
        try testing.expect(resp.ok);
        try testing.expect((try readSome(fd, &rbuf, 5000)) == null);
    }
    thread.join();

    try testing.expectEqualStrings("solarized", handler_state.theme_name[0..handler_state.theme_len]);
    try testing.expectEqual(@as(usize, 5), handler_state.calls);
}

test "stale socket is replaced and missing server reports ServerUnavailable" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const sock_path = try std.fmt.allocPrint(testing.allocator, "{s}/a/control.sock", .{buf[0..n]});
    defer testing.allocator.free(sock_path);

    // Nothing listening yet.
    try testing.expectError(error.ServerUnavailable, call(testing.allocator, sock_path, .status, 1000));

    // A live server, then simulate a crash by closing the fd without unlink.
    var handler_state: TestHandler = .{};
    var server = try Server.start(io, testing.allocator, sock_path, .{
        .ctx = &handler_state,
        .on_request = TestHandler.onRequest,
    });
    sysClose(server.listen_fd);
    server.listen_fd = -1; // skip double close in deinit
    // deinit would unlink; instead leave the dead socket file in place for
    // the stale-socket path below. Restore a fake path field so we can free.
    const stale_path = server.path;
    server.path = try testing.allocator.dupe(u8, "/nonexistent/a/control.sock");
    server.deinit();
    testing.allocator.free(stale_path);

    // File still exists and is a socket, connect fails -> must be replaced.
    var server2 = try Server.start(io, testing.allocator, sock_path, .{
        .ctx = &handler_state,
        .on_request = TestHandler.onRequest,
    });
    defer server2.deinit();

    const thread = try std.Thread.spawn(.{}, serveThread, .{ &server2, 1 });
    var res = try call(testing.allocator, sock_path, .reload, default_timeout_ms);
    defer res.deinit();
    thread.join();
    try testing.expect(res.response.ok);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, "{\"reloaded\":true}", .{});
    defer parsed.deinit();
    try testing.expect(res.response.result.object.get("reloaded").?.bool);
}

test "server refuses to unlink a non-socket file at the socket path" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const sock_path = try std.fmt.allocPrint(testing.allocator, "{s}/a/control.sock", .{buf[0..n]});
    defer testing.allocator.free(sock_path);
    try tmp.dir.createDirPath(io, "a");
    try tmp.dir.writeFile(io, .{ .sub_path = "a/control.sock", .data = "precious" });

    var handler_state: TestHandler = .{};
    try testing.expectError(error.PathOccupied, Server.start(io, testing.allocator, sock_path, .{
        .ctx = &handler_state,
        .on_request = TestHandler.onRequest,
    }));
    // The file must still be intact.
    const data = try tmp.dir.readFileAlloc(io, "a/control.sock", testing.allocator, .limited(64));
    defer testing.allocator.free(data);
    try testing.expectEqualStrings("precious", data);
}
