//! Minimal sd_notify client for the DRM console service.
//!
//! The console broker relays READY=1 once the greeter/session has presented
//! systemd's ExecStartPost (`plymouth quit --retain-splash`) runs only after
//! the login screen is on screen. No-op when NOTIFY_SOCKET is unset.

const std = @import("std");
const linux = std.os.linux;
const sysErrno = linux.errno;

pub fn ready(environ: std.process.Environ) void {
    send(environ, "READY=1");
}

fn send(environ: std.process.Environ, message: []const u8) void {
    const path = std.process.Environ.getPosix(environ, "NOTIFY_SOCKET") orelse return;
    if (path.len == 0) return;
    if (path[0] != '/' and path[0] != '@') return;

    var addr: linux.sockaddr.un = std.mem.zeroes(linux.sockaddr.un);
    if (addr.path.len < path.len) return;
    addr.family = linux.AF.UNIX;
    var addr_len: usize = @offsetOf(linux.sockaddr.un, "path") + path.len;
    if (path[0] == '@') {
        @memcpy(addr.path[1..path.len], path[1..]);
    } else {
        @memcpy(addr.path[0..path.len], path);
        addr.path[path.len] = 0;
        addr_len += 1;
    }

    const rc = linux.socket(linux.AF.UNIX, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
    if (sysErrno(rc) != .SUCCESS) return;
    const fd: linux.socket_t = @intCast(rc);
    defer _ = linux.close(fd);

    const crc = linux.connect(fd, @ptrCast(&addr), @intCast(addr_len));
    if (sysErrno(crc) != .SUCCESS) return;
    _ = linux.write(fd, message.ptr, message.len);
}
