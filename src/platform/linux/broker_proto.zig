//! Password/ready protocol between the unprivileged greeter renderer and the
//! root console broker over /run/a/greeter.sock.

const std = @import("std");
const c = @import("c_system");

pub const socket_path = "/run/a/greeter.sock";
pub const max_password = 511;
pub const max_user = 63;

fn errnoIsInterrupted() bool {
    return std.c._errno().* == @backingInt(std.posix.E.INTR);
}

pub fn writeAll(fd: c_int, data: []const u8) bool {
    var off: usize = 0;
    while (off < data.len) {
        const n = c.write(fd, data.ptr + off, data.len - off);
        if (n > 0) {
            off += @intCast(n);
        } else if (n < 0 and errnoIsInterrupted()) {
            continue;
        } else return false;
    }
    return true;
}

pub fn readExact(fd: c_int, buf: []u8) bool {
    var off: usize = 0;
    while (off < buf.len) {
        const n = c.read(fd, buf.ptr + off, buf.len - off);
        if (n > 0) {
            off += @intCast(n);
        } else if (n < 0 and errnoIsInterrupted()) {
            continue;
        } else return false;
    }
    return true;
}

pub fn sendReady(fd: c_int) bool {
    return writeAll(fd, "R");
}

pub fn sendPassword(fd: c_int, password: []const u8) bool {
    if (password.len > max_password) return false;
    var hdr: [3]u8 = .{ 'A', @intCast(password.len >> 8), @intCast(password.len & 0xff) };
    return writeAll(fd, &hdr) and writeAll(fd, password);
}

pub fn sendAuthOk(fd: c_int, user: []const u8) bool {
    if (user.len == 0 or user.len > max_user) return false;
    var hdr: [2]u8 = .{ 'K', @intCast(user.len) };
    return writeAll(fd, &hdr) and writeAll(fd, user);
}

pub fn sendAuthFail(fd: c_int) bool {
    return writeAll(fd, "F");
}

pub const ClientFrame = union(enum) {
    ready,
    password: []const u8,
};

pub fn readClientFrame(fd: c_int, pass_buf: *[max_password]u8) ?ClientFrame {
    var kind: [1]u8 = undefined;
    if (!readExact(fd, &kind)) return null;
    switch (kind[0]) {
        'R' => return .ready,
        'A' => {
            var len_buf: [2]u8 = undefined;
            if (!readExact(fd, &len_buf)) return null;
            const len: usize = (@as(usize, len_buf[0]) << 8) | len_buf[1];
            if (len == 0 or len > max_password) return null;
            if (!readExact(fd, pass_buf[0..len])) return null;
            return .{ .password = pass_buf[0..len] };
        },
        else => return null,
    }
}

/// Returns the matched username in `user_buf`, or null on auth failure or a
/// closed connection.
pub fn readAuthResult(fd: c_int, user_buf: *[max_user + 1]u8) ?[]const u8 {
    var kind: [1]u8 = undefined;
    if (!readExact(fd, &kind)) return null;
    if (kind[0] == 'F') return null;
    if (kind[0] != 'K') return null;
    var len_buf: [1]u8 = undefined;
    if (!readExact(fd, &len_buf)) return null;
    const len: usize = len_buf[0];
    if (len == 0 or len > max_user) return null;
    if (!readExact(fd, user_buf[0..len])) return null;
    return user_buf[0..len];
}

fn fillUnixAddr(addr: *c.struct_sockaddr_un, path: []const u8) ?usize {
    if (path.len == 0 or path.len >= addr.sun_path.len) return null;
    addr.* = std.mem.zeroes(c.struct_sockaddr_un);
    addr.sun_family = c.AF_UNIX;
    for (path, 0..) |byte, i| addr.sun_path[i] = @bitCast(byte);
    addr.sun_path[path.len] = 0;
    return @offsetOf(c.struct_sockaddr_un, "sun_path") + path.len + 1;
}

fn copyPathZ(path: []const u8, buf: *[108]u8) ?[*:0]const u8 {
    if (path.len == 0 or path.len >= buf.len) return null;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return @ptrCast(buf);
}

pub fn unlinkPath(path: []const u8) void {
    var buf: [108]u8 = undefined;
    const z = copyPathZ(path, &buf) orelse return;
    _ = c.unlink(z);
}

pub fn connectPath(path: []const u8) ?c_int {
    const fd = c.socket(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC, 0);
    if (fd < 0) return null;
    errdefer _ = c.close(fd);
    var addr: c.struct_sockaddr_un = undefined;
    const len = fillUnixAddr(&addr, path) orelse return null;
    if (c.connect(fd, @ptrCast(&addr), @intCast(len)) != 0) return null;
    return fd;
}

pub fn listenPath(path: []const u8, uid: u32, gid: u32) ?c_int {
    var pbuf: [108]u8 = undefined;
    const zp = copyPathZ(path, &pbuf) orelse return null;
    const fd = c.socket(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC, 0);
    if (fd < 0) return null;
    errdefer _ = c.close(fd);
    _ = c.unlink(zp);
    var addr: c.struct_sockaddr_un = undefined;
    const len = fillUnixAddr(&addr, path) orelse return null;
    if (c.bind(fd, @ptrCast(&addr), @intCast(len)) != 0) return null;
    if (c.chmod(zp, 0o600) != 0) return null;
    if (c.chown(zp, @intCast(uid), @intCast(gid)) != 0) return null;
    if (c.listen(fd, 4) != 0) return null;
    return fd;
}

pub fn sendReadyPath(path: []const u8) bool {
    const fd = connectPath(path) orelse return false;
    defer _ = c.close(fd);
    return writeAll(fd, "R");
}

pub fn connectBroker() ?c_int {
    return connectPath(socket_path);
}

pub fn listenBroker(uid: u32, gid: u32) ?c_int {
    _ = c.mkdir("/run/a", 0o755);
    _ = c.chmod("/run/a", 0o755);
    return listenPath(socket_path, uid, gid);
}
