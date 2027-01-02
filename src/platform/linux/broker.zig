//! Root console broker: owns no DRM/VT/PTY terminal state and never parses
//! terminal output. It starts unprivileged systemd transient services:
//!   * greeter renderer (`a-greeter` user) which draws the password gate and
//!     sends attempts over /run/a/greeter.sock;
//!   * user session renderer (`a --session`) with PAMName=login, which owns
//!     DRM/VT/input and the user shell PTY as the logged-in user.
//! PAM authentication and single-password boot handoff run here as root.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const posix = std.posix;
const c = @import("c_system");
const proto = @import("broker_proto.zig");
const login_match_mod = @import("login_match.zig");
const keyring_mod = @import("keyring.zig");
const boot_guard = @import("boot_guard.zig");
const notify_mod = @import("notify.zig");
const pam_auth = @import("../../pam_auth.zig");
const Cli = @import("../../cli.zig").Cli;

var g_stop = std.atomic.Value(bool).init(false);

fn onSignal(_: posix.SIG) callconv(.c) void {
    g_stop.store(true, .seq_cst);
}

fn installSignals() void {
    const act: posix.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(posix.SIG.TERM, &act, null);
    posix.sigaction(posix.SIG.INT, &act, null);
    posix.sigaction(posix.SIG.HUP, &act, null);
    _ = c.signal(c.SIGPIPE, c.SIG_IGN);
}

fn log(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "a-broker: " ++ fmt ++ "\n", args) catch return;
    std.Io.File.stderr().writeStreamingAll(std.Options.debug_io, line) catch {};
}

fn secureZero(buf: []u8) void {
    const volatile_buf: [*]volatile u8 = @ptrCast(buf.ptr);
    for (0..buf.len) |i| volatile_buf[i] = 0;
}

const UserInfo = struct {
    uid: u32 = 0,
    gid: u32 = 0,
    home_buf: [256]u8 = undefined,
    home_len: usize = 0,
    shell_buf: [256]u8 = undefined,
    shell_len: usize = 0,

    fn home(self: *const UserInfo) []const u8 {
        return self.home_buf[0..self.home_len];
    }
    fn shell(self: *const UserInfo) []const u8 {
        return self.shell_buf[0..self.shell_len];
    }
};

fn lookupUser(name: []const u8) ?UserInfo {
    if (name.len == 0 or name.len >= 64) return null;
    var name_z: [64]u8 = @splat(0);
    @memcpy(name_z[0..name.len], name);
    const pw_ptr = c.getpwnam(@ptrCast(&name_z));
    if (pw_ptr == null) return null;
    const pw = pw_ptr[0];
    var info: UserInfo = .{ .uid = pw.pw_uid, .gid = pw.pw_gid };
    if (pw.pw_dir) |p| {
        const s = std.mem.span(@as([*:0]const u8, @ptrCast(p)));
        const n = @min(s.len, info.home_buf.len);
        @memcpy(info.home_buf[0..n], s[0..n]);
        info.home_len = n;
    }
    if (pw.pw_shell) |p| {
        const s = std.mem.span(@as([*:0]const u8, @ptrCast(p)));
        const n = @min(s.len, info.shell_buf.len);
        @memcpy(info.shell_buf[0..n], s[0..n]);
        info.shell_len = n;
    }
    return info;
}

fn bootAutologin(io: Io, gpa: Allocator, out: *[proto.max_user + 1]u8) ?[]const u8 {
    var pass = keyring_mod.readBootPassphrase() catch return null;
    defer pass.deinit();
    if (boot_guard.denyReason(io, gpa)) |reason| {
        log("boot handoff skipped: {s}", .{reason});
        return null;
    }
    const matched = login_match_mod.matchPassword(pass.slice()) orelse {
        log("cached boot passphrase did not match any login account", .{});
        return null;
    };
    const name = matched.slice();
    if (!pam_auth.authenticateLogin(name, pass.slice())) {
        log("cached boot passphrase rejected for {s}; showing login prompt", .{name});
        return null;
    }
    @memcpy(out[0..name.len], name);
    log("single-password boot login for {s}", .{name});
    return out[0..name.len];
}

fn runCommand(io: Io, gpa: Allocator, argv: []const []const u8, verbose: bool) bool {
    const result = std.process.run(gpa, io, .{
        .argv = argv,
        .stdout_limit = .limited(8192),
        .stderr_limit = .limited(8192),
    }) catch |err| {
        log("failed to run {s}: {s}", .{ argv[0], @errorName(err) });
        return false;
    };
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    if (!result.term.success()) {
        if (verbose) {
            const detail = std.mem.trim(u8, result.stderr, " \t\r\n");
            if (detail.len > 0) log("{s} failed: {s}", .{ argv[0], detail[0..@min(detail.len, 300)] });
        }
        return false;
    }
    return true;
}

fn stopUnit(io: Io, gpa: Allocator, unit: []const u8) void {
    const argv = [_][]const u8{ "/usr/bin/systemctl", "stop", unit };
    _ = runCommand(io, gpa, &argv, false);
    const reset = [_][]const u8{ "/usr/bin/systemctl", "reset-failed", unit };
    _ = runCommand(io, gpa, &reset, false);
}

fn unitActive(io: Io, gpa: Allocator, unit: []const u8) bool {
    const argv = [_][]const u8{ "/usr/bin/systemctl", "is-active", "--quiet", unit };
    return runCommand(io, gpa, &argv, false);
}

fn vtNumber(vt: []const u8) u16 {
    if (!std.mem.startsWith(u8, vt, "tty")) return 1;
    return std.fmt.parseInt(u16, vt[3..], 10) catch 1;
}

fn ensureGreeterHome(uid: u32, gid: u32) void {
    _ = c.mkdir("/run/a-greeter", 0o700);
    _ = c.chmod("/run/a-greeter", 0o700);
    _ = c.chown("/run/a-greeter", @intCast(uid), @intCast(gid));
}

fn startGreeter(io: Io, gpa: Allocator, vt: []const u8) bool {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const unit = std.fmt.allocPrint(a, "a-greeter-{s}.service", .{vt}) catch return false;
    const part_of = std.fmt.allocPrint(a, "--property=PartOf=a@{s}.service", .{vt}) catch return false;
    const tty_path = std.fmt.allocPrint(a, "--property=TTYPath=/dev/{s}", .{vt}) catch return false;
    const vtnr = std.fmt.allocPrint(a, "--setenv=XDG_VTNR={d}", .{vtNumber(vt)}) catch return false;
    const unit_arg = std.fmt.allocPrint(a, "--unit={s}", .{unit}) catch return false;
    const vt_arg = std.fmt.allocPrint(a, "--vt={s}", .{vt}) catch return false;

    const argv = [_][]const u8{
        "/usr/bin/systemd-run",
        "--quiet",
        "--collect",
        unit_arg,
        "--property=Type=simple",
        "--property=User=a-greeter",
        "--property=PAMName=login",
        tty_path,
        "--property=TTYReset=yes",
        "--property=TTYVHangup=yes",
        "--property=TTYVTDisallocate=no",
        "--property=StandardInput=tty",
        "--property=StandardOutput=journal",
        "--property=StandardError=journal",
        part_of,
        "--setenv=HOME=/run/a-greeter",
        "--setenv=XDG_RUNTIME_DIR=/run/a-greeter",
        "--setenv=USER=a-greeter",
        "--setenv=LOGNAME=a-greeter",
        "--setenv=XDG_SEAT=seat0",
        vtnr,
        "--",
        "/usr/bin/a",
        "--greeter",
        vt_arg,
    };
    if (!runCommand(io, gpa, &argv, true)) {
        log("could not start greeter unit {s}", .{unit});
        return false;
    }
    return true;
}

fn waitSession(
    child: *std.process.Child,
    ready_fd_in: c_int,
    ready_path: []const u8,
    environ: std.process.Environ,
    ready_sent: *bool,
) bool {
    var ready_fd = ready_fd_in;
    defer {
        if (ready_fd >= 0) _ = c.close(ready_fd);
    }
    var exited = false;
    var status: c_int = 0;
    while (!g_stop.load(.seq_cst)) {
        if (ready_fd >= 0) {
            var pfd: c.struct_pollfd = .{ .fd = ready_fd, .events = c.POLLIN, .revents = 0 };
            const rc = c.poll(@ptrCast(&pfd), 1, 200);
            if (rc > 0) {
                if ((pfd.revents & c.POLLIN) != 0) {
                    const cfd = c.accept(ready_fd, null, null);
                    if (cfd >= 0) _ = c.close(cfd);
                    _ = c.close(ready_fd);
                    ready_fd = -1;
                    proto.unlinkPath(ready_path);
                    if (!ready_sent.*) {
                        ready_sent.* = true;
                        notify_mod.ready(environ);
                        log("session first frame ready", .{});
                    }
                } else if ((pfd.revents & (c.POLLHUP | c.POLLERR)) != 0) {
                    _ = c.close(ready_fd);
                    ready_fd = -1;
                    proto.unlinkPath(ready_path);
                }
            } else if (rc < 0 and std.c._errno().* != @backingInt(posix.E.INTR)) {
                _ = c.close(ready_fd);
                ready_fd = -1;
                proto.unlinkPath(ready_path);
            }
        } else {
            _ = c.usleep(200_000);
        }
        const pid = child.id orelse {
            exited = true;
            break;
        };
        const waited = c.waitpid(@intCast(pid), &status, c.WNOHANG);
        if (waited == @as(c_int, @intCast(pid))) {
            child.id = null;
            exited = true;
            break;
        }
        if (waited < 0 and std.c._errno().* != @backingInt(posix.E.INTR)) {
            child.id = null;
            exited = true;
            break;
        }
    }
    if (ready_fd >= 0) {
        _ = c.close(ready_fd);
        ready_fd = -1;
        proto.unlinkPath(ready_path);
    }
    if (exited) {
        const code: u32 = @intCast(@as(u32, @bitCast(status)) >> 8);
        const sig: u32 = @intCast(@as(u32, @bitCast(status)) & 0x7f);
        return sig == 0 and code == 0;
    }
    return false;
}

fn startSession(
    io: Io,
    gpa: Allocator,
    environ: std.process.Environ,
    vt: []const u8,
    user: []const u8,
    wait_ready: bool,
    ready_sent: *bool,
) bool {
    const info = lookupUser(user) orelse {
        log("unknown user {s}", .{user});
        return false;
    };
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const unit = std.fmt.allocPrint(a, "a-session-{s}.service", .{vt}) catch return false;
    const unit_arg = std.fmt.allocPrint(a, "--unit={s}", .{unit}) catch return false;
    const part_of = std.fmt.allocPrint(a, "--property=PartOf=a@{s}.service", .{vt}) catch return false;
    const tty_path = std.fmt.allocPrint(a, "--property=TTYPath=/dev/{s}", .{vt}) catch return false;
    const vt_arg = std.fmt.allocPrint(a, "--vt={s}", .{vt}) catch return false;
    const user_prop = std.fmt.allocPrint(a, "--property=User={s}", .{user}) catch return false;
    const home_env = std.fmt.allocPrint(a, "--setenv=HOME={s}", .{info.home()}) catch return false;
    const user_env = std.fmt.allocPrint(a, "--setenv=USER={s}", .{user}) catch return false;
    const logname_env = std.fmt.allocPrint(a, "--setenv=LOGNAME={s}", .{user}) catch return false;
    const shell_env = std.fmt.allocPrint(a, "--setenv=SHELL={s}", .{info.shell()}) catch return false;
    const runtime_env = std.fmt.allocPrint(a, "--setenv=XDG_RUNTIME_DIR=/run/user/{d}", .{info.uid}) catch return false;
    const vtnr = std.fmt.allocPrint(a, "--setenv=XDG_VTNR={d}", .{vtNumber(vt)}) catch return false;

    var args: std.ArrayListUnmanaged([]const u8) = .empty;
    defer args.deinit(a);
    args.appendSlice(a, &.{
        "/usr/bin/systemd-run",
        "--quiet",
        "--wait",
        "--collect",
        unit_arg,
        "--property=Type=simple",
        user_prop,
        "--property=PAMName=login",
        tty_path,
        "--property=TTYReset=yes",
        "--property=TTYVHangup=yes",
        "--property=TTYVTDisallocate=no",
        "--property=StandardInput=tty",
        "--property=StandardOutput=journal",
        "--property=StandardError=journal",
        part_of,
        home_env,
        user_env,
        logname_env,
        shell_env,
        "--setenv=PATH=/usr/local/sbin:/usr/local/bin:/usr/bin:/bin",
        runtime_env,
        "--setenv=XDG_SEAT=seat0",
        vtnr,
    }) catch return false;
    // When the session is the first renderer (encrypted-boot single-password
    // handoff), wait for its first presented frame before sending READY=1 to
    // a@ so Plymouth keeps the splash up until the session owns the screen.
    var ready_path: ?[]const u8 = null;
    var ready_fd: c_int = -1;
    if (wait_ready) {
        const path = std.fmt.allocPrint(a, "/run/a/session-ready-{s}.sock", .{vt}) catch return false;
        ready_path = path;
        ready_fd = proto.listenPath(path, info.uid, info.gid) orelse blk: {
            log("session ready socket {s} unavailable; notifying immediately", .{path});
            break :blk -1;
        };
        if (ready_fd >= 0) {
            const ready_env = std.fmt.allocPrint(a, "--setenv=A_SESSION_READY_SOCKET={s}", .{path}) catch {
                _ = c.close(ready_fd);
                proto.unlinkPath(path);
                return false;
            };
            args.append(a, ready_env) catch {
                _ = c.close(ready_fd);
                proto.unlinkPath(path);
                return false;
            };
        }
    }
    args.appendSlice(a, &.{
        "--",
        "/usr/bin/a",
        "--session",
        vt_arg,
    }) catch {
        if (ready_fd >= 0) _ = c.close(ready_fd);
        if (ready_path) |p| proto.unlinkPath(p);
        return false;
    };
    log("starting session for {s} on {s}", .{ user, vt });
    var child = std.process.spawn(io, .{
        .argv = args.items,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .inherit,
    }) catch |err| {
        if (ready_fd >= 0) _ = c.close(ready_fd);
        if (ready_path) |p| proto.unlinkPath(p);
        log("failed to start session for {s}: {s}", .{ user, @errorName(err) });
        return false;
    };
    if (wait_ready and ready_fd < 0) {
        if (!ready_sent.*) {
            ready_sent.* = true;
            notify_mod.ready(environ);
        }
    }
    const ok = waitSession(&child, ready_fd, ready_path orelse "", environ, ready_sent);
    if (!ok) log("session for {s} ended with failure", .{user});
    return ok;
}

fn waitGreeterConnection(io: Io, gpa: Allocator, listen_fd: c_int, unit: []const u8) ?c_int {
    var idle_ticks: usize = 0;
    while (!g_stop.load(.seq_cst)) {
        var pfd: c.struct_pollfd = .{ .fd = listen_fd, .events = c.POLLIN, .revents = 0 };
        const rc = c.poll(@ptrCast(&pfd), 1, 1000);
        if (rc > 0) {
            if ((pfd.revents & c.POLLIN) != 0) {
                const fd = c.accept(listen_fd, null, null);
                if (fd >= 0) return fd;
            }
            if ((pfd.revents & (c.POLLHUP | c.POLLERR)) != 0) return null;
        } else if (rc == 0) {
            idle_ticks += 1;
            if (idle_ticks % 2 == 0 and !unitActive(io, gpa, unit)) return null;
        } else {
            if (std.c._errno().* == @backingInt(posix.E.INTR)) continue;
            return null;
        }
    }
    return null;
}

fn handleGreeter(
    io: Io,
    gpa: Allocator,
    fd: c_int,
    environ: std.process.Environ,
    out_user: *[proto.max_user + 1]u8,
    ready_sent: *bool,
) ?[]const u8 {
    var pass_buf: [proto.max_password]u8 = undefined;
    defer secureZero(&pass_buf);
    while (!g_stop.load(.seq_cst)) {
        const frame = proto.readClientFrame(fd, &pass_buf) orelse return null;
        switch (frame) {
            .ready => {
                if (!ready_sent.*) {
                    ready_sent.* = true;
                    notify_mod.ready(environ);
                    log("greeter first frame ready", .{});
                }
            },
            .password => |pass| {
                if (pass.len == 0) {
                    _ = proto.sendAuthFail(fd);
                    continue;
                }
                const matched = login_match_mod.matchPassword(pass) orelse {
                    _ = proto.sendAuthFail(fd);
                    log("login gate authentication failed", .{});
                    continue;
                };
                const name = matched.slice();
                if (!pam_auth.authenticateLogin(name, pass)) {
                    _ = proto.sendAuthFail(fd);
                    log("login gate authentication failed for {s}", .{name});
                    continue;
                }
                if (!proto.sendAuthOk(fd, name)) return null;
                @memcpy(out_user[0..name.len], name);
                log("login gate accepted {s}", .{name});
                return out_user[0..name.len];
            },
        }
    }
    _ = io;
    _ = gpa;
    return null;
}

pub fn run(init: std.process.Init, cli: *const Cli) !void {
    const gpa = init.gpa;
    const io = init.io;
    const environ = init.minimal.environ;
    if (std.c.geteuid() != 0) {
        log("--broker requires root", .{});
        return error.PermissionDenied;
    }
    const vt = cli.vt orelse {
        log("--broker requires --vt ttyN", .{});
        return error.InvalidArguments;
    };
    const greeter = lookupUser("a-greeter") orelse {
        log("system user a-greeter is missing (install a-base)", .{});
        return error.GreeterUserMissing;
    };
    ensureGreeterHome(greeter.uid, greeter.gid);
    installSignals();
    const listen_fd = proto.listenBroker(greeter.uid, greeter.gid) orelse {
        log("could not listen on {s}", .{proto.socket_path});
        return error.SocketListenFailed;
    };
    defer _ = c.close(listen_fd);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const greeter_unit = try std.fmt.allocPrint(arena_state.allocator(), "a-greeter-{s}.service", .{vt});

    var autologin_buf: [proto.max_user + 1]u8 = undefined;
    var pending_user: ?[]const u8 = bootAutologin(io, gpa, &autologin_buf);
    var ready_sent = false;

    while (!g_stop.load(.seq_cst)) {
        var user_buf: [proto.max_user + 1]u8 = undefined;
        var matched_user: ?[]const u8 = null;
        if (pending_user) |u| {
            matched_user = u;
            pending_user = null;
        } else {
            if (!startGreeter(io, gpa, vt)) {
                _ = c.sleep(1);
                continue;
            }
            const cfd = waitGreeterConnection(io, gpa, listen_fd, greeter_unit) orelse {
                stopUnit(io, gpa, greeter_unit);
                if (!g_stop.load(.seq_cst)) _ = c.sleep(1);
                continue;
            };
            matched_user = handleGreeter(io, gpa, cfd, environ, &user_buf, &ready_sent);
            _ = c.close(cfd);
            stopUnit(io, gpa, greeter_unit);
            if (matched_user == null and !g_stop.load(.seq_cst)) {
                _ = c.sleep(1);
                continue;
            }
        }
        if (matched_user) |user| {
            if (!g_stop.load(.seq_cst)) {
                _ = startSession(io, gpa, environ, vt, user, !ready_sent, &ready_sent);
                log("session ended for {s}", .{user});
            }
        }
    }
    stopUnit(io, gpa, greeter_unit);
}
