//! POSIX pseudo-terminal management for `a` (Linux and macOS).
//!
//! `Pty.spawn` allocates a PTY pair, forks, starts a new session with the
//! slave as controlling terminal, wires stdin/stdout/stderr to the slave and
//! execs the requested program. The master side is owned by the returned
//! `Pty`; reads return 0 on EOF (Linux reports EIO when the slave closes).
//!
//! This module talks to the OS directly (`std.os.linux` syscalls on Linux,
//! libSystem via `std.c` on macOS) so it has no C sources, no libc link
//! requirement on Linux, and does not depend on `std.Io`.
//!
//! Child environment (see `buildEnv`): a small allow-list of the parent's
//! environment is passed through (HOME, USER, LOGNAME, SHELL, PATH, LANG,
//! LC_*, TZ, TMPDIR, PWD and every `XDG_*` variable), then `TERM` (default
//! `xterm-ghostty`), `COLORTERM` (default `truecolor`) and any `extra_env` entries
//! are set/overridden.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const Allocator = std.mem.Allocator;

const is_linux = builtin.os.tag == .linux;
const is_macos = builtin.os.tag == .macos;

comptime {
    if (!is_linux and !is_macos) {
        @compileError("src/core/pty.zig supports Linux and macOS only");
    }
}

const linux = std.os.linux;
const sysErrno = if (is_linux) linux.errno else posix.errno;
const c = std.c;

// ioctl requests (identical numeric values on all Linux archs / macOS).
const TIOCSWINSZ: u32 = if (is_linux) 0x5414 else 0x80087467;
const TIOCGWINSZ: u32 = if (is_linux) 0x5413 else 0x40087468;
const TIOCSCTTY: u32 = if (is_linux) 0x540e else 0x20007461;
const TIOCSPTLCK: u32 = 0x40045431;
const TIOCGPTN: u32 = 0x80045430;

const FD_CLOEXEC: usize = 1;

// libSystem exports used on macOS (declared here because std.c does not
// expose them).
extern "c" fn posix_openpt(flags: c_int) c_int;
extern "c" fn grantpt(fd: c_int) c_int;
extern "c" fn unlockpt(fd: c_int) c_int;
extern "c" fn ptsname(fd: c_int) ?[*:0]const u8;
extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;
// macOS declares ioctl's request as unsigned long.
extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;

fn oBits(flags: posix.O) c_int {
    // `posix.O` is a packed u32 on both Linux and macOS.
    return @intCast(@as(u32, @bitCast(flags)));
}

fn nonblockBit() usize {
    return @intCast(@as(u32, @bitCast(posix.O{ .NONBLOCK = true })));
}

/// Thin syscall layer. On Linux these are raw syscalls; on macOS they call
/// libSystem. None of them allocate.
const sys = struct {
    fn open(path: [*:0]const u8, flags: posix.O) !posix.fd_t {
        if (is_linux) {
            const rc = linux.open(path, flags, 0);
            switch (sysErrno(rc)) {
                .SUCCESS => return @intCast(rc),
                .INTR => return error.Interrupted,
                .NOENT => return error.FileNotFound,
                .ACCES, .PERM => return error.AccessDenied,
                .NODEV, .NXIO => return error.NoDevice,
                .MFILE, .NFILE, .NOMEM => return error.SystemResources,
                else => return error.Unexpected,
            }
        } else {
            const rc = c.open(path, flags, @as(c_uint, 0));
            switch (sysErrno(rc)) {
                .SUCCESS => return @intCast(rc),
                .INTR => return error.Interrupted,
                .NOENT => return error.FileNotFound,
                .ACCES, .PERM => return error.AccessDenied,
                .NODEV, .NXIO => return error.NoDevice,
                .MFILE, .NFILE, .NOMEM => return error.SystemResources,
                else => return error.Unexpected,
            }
        }
    }

    fn close(fd: posix.fd_t) void {
        if (fd < 0) return;
        if (is_linux) {
            _ = linux.close(fd);
        } else {
            _ = c.close(fd);
        }
    }

    fn ioctlReq(fd: posix.fd_t, request: u32, arg: usize) !void {
        if (is_linux) {
            const rc = linux.ioctl(fd, request, arg);
            switch (sysErrno(rc)) {
                .SUCCESS => return,
                .INTR => return error.Interrupted,
                .NOTTY => return error.NotATerminal,
                .FAULT, .INVAL => return error.Unexpected,
                else => return error.Unexpected,
            }
        } else {
            const rc = ioctl(fd, request, arg);
            switch (sysErrno(rc)) {
                .SUCCESS => return,
                .INTR => return error.Interrupted,
                .NOTTY => return error.NotATerminal,
                else => return error.Unexpected,
            }
        }
    }

    fn fcntl(fd: posix.fd_t, cmd: i32, arg: usize) !usize {
        if (is_linux) {
            const rc = linux.fcntl(fd, cmd, arg);
            switch (sysErrno(rc)) {
                .SUCCESS => return rc,
                .INTR => return error.Interrupted,
                .BADF => return error.Unexpected,
                else => return error.Unexpected,
            }
        } else {
            const rc = c.fcntl(fd, cmd, arg);
            switch (sysErrno(rc)) {
                .SUCCESS => return @intCast(rc),
                .INTR => return error.Interrupted,
                .BADF => return error.Unexpected,
                else => return error.Unexpected,
            }
        }
    }

    fn pipeCloexec() ![2]posix.fd_t {
        var fds: [2]posix.fd_t = undefined;
        if (is_linux) {
            const rc = linux.pipe2(&fds, .{ .CLOEXEC = true });
            switch (sysErrno(rc)) {
                .SUCCESS => return fds,
                .NFILE, .MFILE, .NOMEM => return error.SystemResources,
                else => return error.Unexpected,
            }
        } else {
            if (c.pipe(&fds) != 0) return error.Unexpected;
            errdefer {
                close(fds[0]);
                close(fds[1]);
            }
            _ = try fcntl(fds[0], posix.F.SETFD, FD_CLOEXEC);
            _ = try fcntl(fds[1], posix.F.SETFD, FD_CLOEXEC);
            return fds;
        }
    }

    fn fork() !posix.pid_t {
        if (is_linux) {
            const rc = linux.fork();
            switch (sysErrno(rc)) {
                .SUCCESS => return @intCast(rc),
                .AGAIN, .NOMEM => return error.SystemResources,
                else => return error.Unexpected,
            }
        } else {
            const rc = c.fork();
            if (rc < 0) {
                return switch (sysErrno(rc)) {
                    .AGAIN, .NOMEM => error.SystemResources,
                    else => error.Unexpected,
                };
            }
            return @intCast(rc);
        }
    }

    fn setsid() !void {
        const rc = if (is_linux) linux.setsid() else @as(usize, @bitCast(@as(isize, c.setsid())));
        switch (sysErrno(rc)) {
            .SUCCESS => return,
            else => return error.Unexpected,
        }
    }

    fn dup2(old: posix.fd_t, new: posix.fd_t) !void {
        if (is_linux) {
            const rc = linux.dup2(old, new);
            switch (sysErrno(rc)) {
                .SUCCESS => return,
                else => return error.Unexpected,
            }
        } else {
            if (c.dup2(old, new) < 0) return error.Unexpected;
        }
    }

    fn chdir(path: [*:0]const u8) !void {
        if (is_linux) {
            const rc = linux.chdir(path);
            switch (sysErrno(rc)) {
                .SUCCESS => return,
                else => return error.Unexpected,
            }
        } else {
            if (c.chdir(path) < 0) return error.Unexpected;
        }
    }

    /// Executes `path`; returns the errno on failure (never returns on success).
    fn execve(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) posix.E {
        if (is_linux) {
            return sysErrno(linux.execve(path, argv, envp));
        } else {
            if (c.execve(path, argv, envp) < 0) {
                return sysErrno(@as(c_int, -1));
            }
            unreachable;
        }
    }

    fn writeRaw(fd: posix.fd_t, buf: [*]const u8, len: usize) void {
        if (is_linux) {
            _ = linux.write(fd, buf, len);
        } else {
            _ = c.write(fd, buf, len);
        }
    }

    fn exitNow(code: u8) noreturn {
        if (is_linux) {
            linux.exit_group(code);
        } else {
            c._exit(code);
        }
    }

    fn waitpid(pid: posix.pid_t, status: *u32, options: u32) !posix.pid_t {
        while (true) {
            if (is_linux) {
                const rc = linux.wait4(pid, @ptrCast(status), options, null);
                switch (sysErrno(rc)) {
                    .SUCCESS => return @intCast(rc),
                    .INTR => continue,
                    .CHILD => return error.NoChild,
                    else => return error.Unexpected,
                }
            } else {
                const rc = c.waitpid(pid, @ptrCast(status), @intCast(options));
                if (rc < 0) {
                    switch (sysErrno(rc)) {
                        .INTR => continue,
                        .CHILD => return error.NoChild,
                        else => return error.Unexpected,
                    }
                }
                return @intCast(rc);
            }
        }
    }

    fn readRetry(fd: posix.fd_t, buf: []u8) !usize {
        while (true) {
            const rc: isize = if (is_linux)
                @bitCast(linux.read(fd, buf.ptr, buf.len))
            else
                c.read(fd, buf.ptr, buf.len);
            switch (sysErrno(rc)) {
                .SUCCESS => return @intCast(rc),
                .INTR => continue,
                .AGAIN => return error.WouldBlock,
                .IO => return 0,
                else => return error.Unexpected,
            }
        }
    }
};

pub const Size = struct {
    cols: u16,
    rows: u16,
};

pub const ExitStatus = struct {
    raw: u32,

    /// True if the process exited normally (not signaled / stopped).
    pub fn exited(self: ExitStatus) bool {
        return (self.raw & 0x7f) == 0;
    }

    pub fn exitCode(self: ExitStatus) ?u8 {
        if (!self.exited()) return null;
        return @intCast((self.raw >> 8) & 0xff);
    }

    pub fn signaled(self: ExitStatus) bool {
        const sig = self.raw & 0x7f;
        return sig != 0 and sig != 0x7f;
    }

    pub fn signal(self: ExitStatus) ?u8 {
        if (!self.signaled()) return null;
        return @intCast(self.raw & 0x7f);
    }
};

// ===========================================================================
// Environment construction
// ===========================================================================

/// Null-terminated `envp` block for execve. Owns an arena.
pub const EnvBlock = struct {
    arena: std.heap.ArenaAllocator,
    ptrs: [:null]const ?[*:0]const u8,

    pub fn deinit(self: *EnvBlock) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Look up a variable in the block (used by tests and callers).
    pub fn get(self: *const EnvBlock, key: []const u8) ?[]const u8 {
        for (self.ptrs) |maybe_ptr| {
            const ptr = maybe_ptr orelse continue;
            const entry = std.mem.span(ptr);
            if (entry.len > key.len and entry[key.len] == '=' and
                std.mem.eql(u8, entry[0..key.len], key))
            {
                return entry[key.len + 1 ..];
            }
        }
        return null;
    }
};

fn passThrough(key: []const u8) bool {
    if (std.mem.startsWith(u8, key, "XDG_")) return true;
    if (std.mem.startsWith(u8, key, "XKB_DEFAULT_")) return true;
    const names = [_][]const u8{
        "HOME",        "USER",          "LOGNAME",  "SHELL",
        "PATH",        "LANG",          "LC_ALL",   "LC_CTYPE",
        "LC_MESSAGES", "LC_NUMERIC",    "LC_TIME",  "LC_COLLATE",
        "LC_MONETARY", "TZ",            "TMPDIR",   "PWD",
        "COLORFGBG",   "SSH_AUTH_SOCK", "TERMINFO", "TERMINFO_DIRS",
    };
    for (names) |name| {
        if (std.mem.eql(u8, key, name)) return true;
    }
    return false;
}

/// Build the child environment: pass-through allow-list, then TERM and
/// COLORTERM (overriding anything inherited), then `extra_env` ("K=V")
/// entries, which override earlier values.
pub fn buildEnv(
    gpa: Allocator,
    environ: std.process.Environ,
    term: []const u8,
    colorterm: []const u8,
    extra_env: []const []const u8,
) !EnvBlock {
    return buildEnvFiltered(gpa, environ, term, colorterm, extra_env, &.{});
}

/// Like `buildEnv`, but drops inherited variables whose names are listed in
/// `clear_env` (used by the login getty so a stale session environment never
/// leaks into `/bin/login`).
pub fn buildEnvFiltered(
    gpa: Allocator,
    environ: std.process.Environ,
    term: []const u8,
    colorterm: []const u8,
    extra_env: []const []const u8,
    clear_env: []const []const u8,
) !EnvBlock {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    var vars: std.StringArrayHashMapUnmanaged([:0]const u8) = .empty;

    for (environ.block.view().slice) |maybe_entry| {
        const entry = std.mem.span(maybe_entry);
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        const key = entry[0..eq];
        if (std.mem.eql(u8, key, "TERM") or std.mem.eql(u8, key, "COLORTERM")) continue;
        if (!passThrough(key)) continue;
        var cleared = false;
        for (clear_env) |drop| {
            if (std.mem.eql(u8, key, drop)) {
                cleared = true;
                break;
            }
        }
        if (cleared) continue;
        try vars.put(a, key, try a.dupeSentinel(u8, entry, 0));
    }

    try putVar(&vars, a, try std.fmt.allocPrintSentinel(a, "TERM={s}", .{term}, 0));
    try putVar(&vars, a, try std.fmt.allocPrintSentinel(a, "COLORTERM={s}", .{colorterm}, 0));

    for (extra_env) |extra| {
        const eq = std.mem.indexOfScalar(u8, extra, '=') orelse return error.InvalidEnvironmentEntry;
        if (eq == 0) return error.InvalidEnvironmentEntry;
        if (std.mem.indexOfScalar(u8, extra, 0) != null) return error.InvalidEnvironmentEntry;
        try putVar(&vars, a, try a.dupeSentinel(u8, extra, 0));
    }

    var list: std.ArrayList(?[*:0]const u8) = .empty;
    try list.ensureTotalCapacity(a, vars.count());
    var it = vars.iterator();
    while (it.next()) |entry| {
        list.appendAssumeCapacity(entry.value_ptr.*.ptr);
    }
    const ptrs = try list.toOwnedSliceSentinel(a, null);
    return .{ .arena = arena, .ptrs = ptrs };
}

fn putVar(vars: *std.StringArrayHashMapUnmanaged([:0]const u8), a: Allocator, entry: [:0]const u8) !void {
    const eq = std.mem.indexOfScalar(u8, entry, '=').?;
    // Key slices live in the same arena as the entries, so they stay valid.
    try vars.put(a, entry[0..eq], entry);
}

/// Convenience wrapper around `buildEnv` with `a`'s defaults.
pub fn buildDefaultEnv(gpa: Allocator, environ: std.process.Environ) !EnvBlock {
    return buildEnv(gpa, environ, "xterm-ghostty", "truecolor", &.{});
}

// ===========================================================================
// PTY
// ===========================================================================

pub const SpawnOptions = struct {
    argv: []const []const u8,
    /// Executable path when argv[0] is a login-shell name like "-bash".
    /// Defaults to argv[0].
    executable: ?[]const u8 = null,
    cols: u16 = 80,
    rows: u16 = 24,
    cwd: ?[]const u8 = null,
    /// Put the master fd into O_NONBLOCK mode (reads may return
    /// `error.WouldBlock`).
    nonblocking: bool = false,
    term: []const u8 = "xterm-ghostty",
    colorterm: []const u8 = "truecolor",
    /// Extra `KEY=VALUE` environment entries (override inherited values).
    extra_env: []const []const u8 = &.{},
    /// Inherited variable names to omit from the child environment entirely.
    clear_env: []const []const u8 = &.{},
};

pub const Pty = struct {
    master: posix.fd_t,
    child: posix.pid_t,
    closed: bool = false,
    /// Slave PTY number on Linux (`/dev/pts/<n>`), or -1 when unavailable.
    pts_number: i32 = -1,

    /// Close the master fd. Does not reap the child. Closing the master
    /// typically delivers SIGHUP to the child's foreground process group.
    pub fn close(self: *Pty) void {
        if (!self.closed) {
            sys.close(self.master);
            self.closed = true;
        }
    }

    pub fn deinit(self: *Pty) void {
        self.close();
    }

    /// Read from the master. Returns 0 at EOF (slave closed). With a
    /// nonblocking master returns `error.WouldBlock` when no data is ready.
    pub fn read(self: *const Pty, buf: []u8) !usize {
        if (buf.len == 0) return 0;
        return sys.readRetry(self.master, buf);
    }

    /// Write to the master (may write fewer bytes). `error.WouldBlock` on a
    /// nonblocking master with a full input queue.
    pub fn write(self: *const Pty, data: []const u8) !usize {
        if (data.len == 0) return 0;
        while (true) {
            const rc: isize = if (is_linux)
                @bitCast(linux.write(self.master, data.ptr, data.len))
            else
                c.write(self.master, data.ptr, data.len);
            switch (sysErrno(rc)) {
                .SUCCESS => return @intCast(rc),
                .INTR => continue,
                .AGAIN => return error.WouldBlock,
                .IO => return error.InputOutput,
                else => return error.Unexpected,
            }
        }
    }

    /// Write all bytes. On a nonblocking master, waits for POLLOUT and resumes
    /// at the exact offset after partial writes, so large pastes are never
    /// truncated or dropped.
    pub fn writeAll(self: *const Pty, data: []const u8) !void {
        var off: usize = 0;
        while (off < data.len) {
            const n = self.write(data[off..]) catch |err| switch (err) {
                error.WouldBlock => {
                    try waitWritable(self.master);
                    continue;
                },
                else => return err,
            };
            if (n == 0) return error.InputOutput;
            off += n;
        }
    }

    fn waitWritable(fd: posix.fd_t) !void {
        var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT, .revents = 0 }};
        while (true) {
            const rc = posix.poll(&fds, -1) catch |err| switch (err) {
                error.SystemResources, error.NetworkDown => return error.SystemResources,
                error.Unexpected => return error.Unexpected,
            };
            if (rc == 0) continue;
            if ((fds[0].revents & (posix.POLL.ERR | posix.POLL.HUP | posix.POLL.NVAL)) != 0) {
                return error.InputOutput;
            }
            if ((fds[0].revents & posix.POLL.OUT) != 0) return;
        }
    }

    /// Set the terminal window size (TIOCSWINSZ on the master). The kernel
    /// delivers SIGWINCH to the slave's foreground process group.
    pub fn resize(self: *const Pty, cols: u16, rows: u16) !void {
        const ws: posix.winsize = .{ .row = rows, .col = cols, .xpixel = 0, .ypixel = 0 };
        try sys.ioctlReq(self.master, TIOCSWINSZ, @intFromPtr(&ws));
    }

    /// Query the current window size (TIOCGWINSZ on the master).
    pub fn getSize(self: *const Pty) !Size {
        var ws: posix.winsize = undefined;
        try sys.ioctlReq(self.master, TIOCGWINSZ, @intFromPtr(&ws));
        return .{ .cols = ws.col, .rows = ws.row };
    }

    /// Enable or disable O_NONBLOCK on the master fd.
    pub fn setNonBlocking(self: *const Pty, enabled: bool) !void {
        const flags = try sys.fcntl(self.master, posix.F.GETFL, 0);
        const nb = nonblockBit();
        const new_flags = if (enabled) flags | nb else flags & ~nb;
        _ = try sys.fcntl(self.master, posix.F.SETFL, new_flags);
    }

    /// Send a signal to the child process (not the whole foreground group).
    pub fn signal(self: *const Pty, sig: posix.SIG) void {
        posix.kill(self.child, sig) catch {};
    }

    /// Block until the child exits and reap it.
    pub fn wait(self: *const Pty) !ExitStatus {
        var status: u32 = 0;
        while (true) {
            const pid = try sys.waitpid(self.child, &status, 0);
            if (pid == self.child) return .{ .raw = status };
        }
    }

    /// Reap without blocking: null if the child is still running.
    pub fn tryWait(self: *const Pty) !?ExitStatus {
        var status: u32 = 0;
        const pid = try sys.waitpid(self.child, &status, 1); // WNOHANG
        if (pid == 0) return null;
        return .{ .raw = status };
    }
};

fn openPtyPair(master: *posix.fd_t, slave: *posix.fd_t, pts_number: *i32) !void {
    const flags: posix.O = .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true };
    pts_number.* = -1;
    if (is_linux) {
        const m = try sys.open("/dev/ptmx", flags);
        errdefer sys.close(m);
        var unlock: i32 = 0;
        try sys.ioctlReq(m, TIOCSPTLCK, @intFromPtr(&unlock));
        var ptn: u32 = 0;
        try sys.ioctlReq(m, TIOCGPTN, @intFromPtr(&ptn));
        var buf: [64]u8 = undefined;
        const path = std.mem.printSentinel(&buf, "/dev/pts/{d}", .{ptn}, 0) catch return error.Unexpected;
        const s = try sys.open(path.ptr, flags);
        master.* = m;
        slave.* = s;
        pts_number.* = @intCast(ptn);
    } else {
        const open_flags: posix.O = .{ .ACCMODE = .RDWR, .NOCTTY = true };
        const fd = posix_openpt(oBits(open_flags));
        if (fd < 0) return error.Unexpected;
        const m: posix.fd_t = fd;
        errdefer sys.close(m);
        _ = try sys.fcntl(m, posix.F.SETFD, FD_CLOEXEC);
        if (grantpt(m) != 0) return error.Unexpected;
        if (unlockpt(m) != 0) return error.Unexpected;
        const name = ptsname(m) orelse return error.Unexpected;
        const s = try sys.open(name, flags);
        master.* = m;
        slave.* = s;
    }
}

fn resetSignals() void {
    const empty = posix.sigemptyset();
    const setmask: u32 = if (is_linux) @intCast(posix.SIG.SETMASK) else 3;
    posix.sigprocmask(setmask, &empty, null);
    const sigs = [_]posix.SIG{ .INT, .QUIT, .TSTP, .TTIN, .TTOU, .PIPE, .CHLD, .TERM, .HUP };
    for (sigs) |sig| {
        const act: posix.Sigaction = .{
            .handler = .{ .handler = posix.SIG.DFL },
            .mask = empty,
            .flags = 0,
        };
        posix.sigaction(sig, &act, null);
    }
}

fn childFail(err_fd: posix.fd_t, code: u8) noreturn {
    var buf: [1]u8 = .{code};
    sys.writeRaw(err_fd, &buf, 1);
    sys.exitNow(127);
}

fn childExec(
    master: posix.fd_t,
    slave: posix.fd_t,
    err_fd: posix.fd_t,
    exe: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    cwd: ?[*:0]const u8,
) noreturn {
    resetSignals();
    sys.close(master);

    sys.setsid() catch childFail(err_fd, 1);
    sys.ioctlReq(slave, TIOCSCTTY, 0) catch childFail(err_fd, 2);

    // `spawn` guarantees slave and err_fd are >= 3 before forking.
    for (0..3) |i| {
        sys.dup2(slave, @intCast(i)) catch childFail(err_fd, 3);
    }
    sys.close(slave);

    if (cwd) |dir| {
        sys.chdir(dir) catch childFail(err_fd, 4);
    }

    const err = sys.execve(exe, argv, envp);
    var buf: [1]u8 = .{5};
    buf[0] = switch (err) {
        .NOENT => 6,
        .ACCES, .PERM => 7,
        else => 5,
    };
    sys.writeRaw(err_fd, &buf, 1);
    sys.exitNow(127);
}

fn resolveExecutable(arena: Allocator, file: []const u8, environ: std.process.Environ) ![:0]const u8 {
    if (file.len == 0) return error.EmptyArgv;
    if (std.mem.indexOfScalar(u8, file, '/') != null) {
        return arena.dupeSentinel(u8, file, 0);
    }
    const path_env = std.process.Environ.getPosix(environ, "PATH") orelse "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin";
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const candidate = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ dir, file }, 0);
        const ok = if (is_linux)
            sysErrno(linux.access(candidate.ptr, posix.X_OK)) == .SUCCESS
        else
            access(candidate.ptr, 1) == 0;
        if (ok) return candidate;
    }
    return error.FileNotFound;
}

/// Spawn `options.argv` on a fresh PTY. Wait for exec to complete before
/// returning, so a missing/unexecutable binary is reported as an error here.
pub fn spawn(gpa: Allocator, environ: std.process.Environ, options: SpawnOptions) !Pty {
    if (options.argv.len == 0) return error.EmptyArgv;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const exe_z = try resolveExecutable(arena, options.executable orelse options.argv[0], environ);

    var argv_list: std.ArrayList(?[*:0]const u8) = .empty;
    for (options.argv) |arg| {
        try argv_list.append(arena, try arena.dupeSentinel(u8, arg, 0));
    }
    const argv_z = try argv_list.toOwnedSliceSentinel(arena, null);

    var env_block = try buildEnvFiltered(gpa, environ, options.term, options.colorterm, options.extra_env, options.clear_env);
    defer env_block.deinit();

    const cwd_z: ?[:0]const u8 = if (options.cwd) |d| try arena.dupeSentinel(u8, d, 0) else null;

    var master: posix.fd_t = undefined;
    var slave: posix.fd_t = undefined;
    var pts_number: i32 = -1;
    try openPtyPair(&master, &slave, &pts_number);
    var master_open = true;
    var slave_open = true;
    defer if (master_open) sys.close(master);
    defer if (slave_open) sys.close(slave);

    const ws: posix.winsize = .{ .row = options.rows, .col = options.cols, .xpixel = 0, .ypixel = 0 };
    try sys.ioctlReq(slave, TIOCSWINSZ, @intFromPtr(&ws));

    var err_pipe = try sys.pipeCloexec();
    var err_read_open = true;
    var err_write_open = true;
    defer if (err_read_open) sys.close(err_pipe[0]);
    defer if (err_write_open) sys.close(err_pipe[1]);

    // Keep the slave and the error pipe out of the 0..2 fd slots so the
    // child's dup2 loop cannot clobber the error pipe.
    // F_DUPFD clears FD_CLOEXEC: re-set it on every relocated descriptor so
    // the child cannot inherit the error pipe or unused slave/master fds.
    if (err_pipe[0] < 3) {
        const moved = try sys.fcntl(err_pipe[0], @intCast(posix.F.DUPFD), 3);
        _ = try sys.fcntl(@intCast(moved), @intCast(posix.F.SETFD), 1);
        sys.close(err_pipe[0]);
        err_pipe[0] = @intCast(moved);
    }
    if (err_pipe[1] < 3) {
        const moved = try sys.fcntl(err_pipe[1], @intCast(posix.F.DUPFD), 3);
        _ = try sys.fcntl(@intCast(moved), @intCast(posix.F.SETFD), 1);
        sys.close(err_pipe[1]);
        err_pipe[1] = @intCast(moved);
    }
    if (slave < 3) {
        const moved = try sys.fcntl(slave, @intCast(posix.F.DUPFD), 3);
        _ = try sys.fcntl(@intCast(moved), @intCast(posix.F.SETFD), 1);
        sys.close(slave);
        slave = @intCast(moved);
    }

    const argv_ptr: [*:null]const ?[*:0]const u8 = @ptrCast(argv_z.ptr);
    const envp_ptr: [*:null]const ?[*:0]const u8 = @ptrCast(env_block.ptrs.ptr);

    const pid = try sys.fork();
    if (pid == 0) {
        childExec(
            master,
            slave,
            err_pipe[1],
            exe_z.ptr,
            argv_ptr,
            envp_ptr,
            if (cwd_z) |d| d.ptr else null,
        );
    }

    // Parent.
    sys.close(slave);
    slave_open = false;
    sys.close(err_pipe[1]);
    err_write_open = false;

    var code: [1]u8 = .{0};
    const n = try sys.readRetry(err_pipe[0], &code);
    sys.close(err_pipe[0]);
    err_read_open = false;

    if (n != 0) {
        var status: u32 = 0;
        _ = sys.waitpid(pid, &status, 0) catch {};
        return switch (code[0]) {
            6 => error.FileNotFound,
            7 => error.AccessDenied,
            1 => error.SetSessionFailed,
            2 => error.ControllingTerminalFailed,
            3 => error.StdioSetupFailed,
            4 => error.ChdirFailed,
            else => error.ExecFailed,
        };
    }

    var pty: Pty = .{ .master = master, .child = pid, .pts_number = pts_number };
    master_open = false;
    if (options.nonblocking) {
        pty.setNonBlocking(true) catch |err| {
            pty.close();
            return err;
        };
    }
    return pty;
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

const TestEnv = struct {
    map: std.process.Environ.Map,
    block: std.process.Environ.PosixBlock,

    fn init(pairs: []const [2][]const u8) !TestEnv {
        var map: std.process.Environ.Map = .init(testing.allocator);
        errdefer map.deinit();
        for (pairs) |kv| try map.put(kv[0], kv[1]);
        const block = try map.createPosixBlock(testing.allocator, .{});
        return .{ .map = map, .block = block };
    }

    fn environ(self: *const TestEnv) std.process.Environ {
        return .{ .block = self.block };
    }

    fn deinit(self: *TestEnv) void {
        self.block.deinit(testing.allocator);
        self.map.deinit();
    }
};

test "buildEnv filters, injects TERM/COLORTERM and honors extra_env" {
    var env = try TestEnv.init(&.{
        .{ "HOME", "/home/tester" },
        .{ "PATH", "/usr/bin:/bin" },
        .{ "LANG", "en_US.UTF-8" },
        .{ "LC_ALL", "en_US.UTF-8" },
        .{ "XDG_RUNTIME_DIR", "/run/user/1000" },
        .{ "XDG_CONFIG_HOME", "/home/tester/.config" },
        .{ "TERM", "xterm-256color" },
        .{ "COLORTERM", "false" },
        .{ "SECRET_TOKEN", "do-not-leak" },
        .{ "LD_PRELOAD", "/tmp/evil.so" },
    });
    defer env.deinit();

    var block = try buildEnv(testing.allocator, env.environ(), "xterm-ghostty", "truecolor", &.{
        "A_EXTRA=1",
        "LANG=C.UTF-8",
    });
    defer block.deinit();

    try testing.expectEqualStrings("xterm-ghostty", block.get("TERM").?);
    try testing.expectEqualStrings("truecolor", block.get("COLORTERM").?);
    try testing.expectEqualStrings("/home/tester", block.get("HOME").?);
    try testing.expectEqualStrings("/usr/bin:/bin", block.get("PATH").?);
    try testing.expectEqualStrings("/run/user/1000", block.get("XDG_RUNTIME_DIR").?);
    try testing.expectEqualStrings("/home/tester/.config", block.get("XDG_CONFIG_HOME").?);
    try testing.expectEqualStrings("C.UTF-8", block.get("LANG").?); // extra_env wins
    try testing.expectEqualStrings("en_US.UTF-8", block.get("LC_ALL").?);
    try testing.expectEqualStrings("1", block.get("A_EXTRA").?);
    try testing.expect(block.get("SECRET_TOKEN") == null);
    try testing.expect(block.get("LD_PRELOAD") == null);

    // Exactly one TERM / LANG entry (no duplicate keys from override).
    var term_count: usize = 0;
    var lang_count: usize = 0;
    for (block.ptrs) |maybe_ptr| {
        const entry = std.mem.span(maybe_ptr.?);
        if (std.mem.startsWith(u8, entry, "TERM=")) term_count += 1;
        if (std.mem.startsWith(u8, entry, "LANG=")) lang_count += 1;
    }
    try testing.expectEqual(@as(usize, 1), term_count);
    try testing.expectEqual(@as(usize, 1), lang_count);

    try testing.expectError(error.InvalidEnvironmentEntry, buildEnv(testing.allocator, env.environ(), "xterm-ghostty", "truecolor", &.{"NO_EQUALS"}));

    // clear_env drops stale session variables before extra_env is applied.
    var filtered = try buildEnvFiltered(testing.allocator, env.environ(), "xterm-ghostty", "truecolor", &.{"XDG_VTNR=2"}, &.{ "XDG_RUNTIME_DIR", "XDG_CONFIG_HOME" });
    defer filtered.deinit();
    try testing.expect(filtered.get("XDG_RUNTIME_DIR") == null);
    try testing.expect(filtered.get("XDG_CONFIG_HOME") == null);
    try testing.expectEqualStrings("2", filtered.get("XDG_VTNR").?);
}

/// Poll `pty` and append output until `needle` appears, EOF, or timeout.
fn readUntil(pty: *const Pty, out: *std.ArrayList(u8), needle: []const u8, timeout_ms: i32) !void {
    var waited: i32 = 0;
    var buf: [1024]u8 = undefined;
    while (true) {
        if (needle.len == 0 or std.mem.indexOf(u8, out.items, needle) != null) return;
        if (waited >= timeout_ms) return error.TestTimeout;
        var fds = [_]posix.pollfd{.{ .fd = pty.master, .events = posix.POLL.IN, .revents = 0 }};
        const step: i32 = 100;
        const n = try posix.poll(&fds, step);
        waited += step;
        if (n == 0) continue;
        const got = pty.read(&buf) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => return err,
        };
        if (got == 0) return;
        try out.appendSlice(testing.allocator, buf[0..got]);
    }
}

fn readAll(pty: *const Pty, out: *std.ArrayList(u8), timeout_ms: i32) !void {
    var waited: i32 = 0;
    var buf: [1024]u8 = undefined;
    while (waited < timeout_ms) {
        var fds = [_]posix.pollfd{.{ .fd = pty.master, .events = posix.POLL.IN, .revents = 0 }};
        const step: i32 = 100;
        const n = try posix.poll(&fds, step);
        waited += step;
        if (n == 0) continue;
        const got = pty.read(&buf) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => return err,
        };
        if (got == 0) return;
        try out.appendSlice(testing.allocator, buf[0..got]);
    }
    return error.TestTimeout;
}

test "spawn /bin/sh -c 'printf hi', read output and reap child" {
    var env = try TestEnv.init(&.{
        .{ "PATH", "/usr/bin:/bin" },
        .{ "LANG", "C.UTF-8" },
    });
    defer env.deinit();

    var pty = try spawn(testing.allocator, env.environ(), .{
        .argv = &.{ "/bin/sh", "-c", "printf hi" },
    });
    defer pty.deinit();

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);

    // Read until the child closes the slave (EOF) or we have the expected text.
    try readAll(&pty, &out, 5000);
    try testing.expectEqualStrings("hi", out.items);

    const status = try pty.wait();
    try testing.expectEqual(@as(?u8, 0), status.exitCode());
    try testing.expect(status.exited());
    try testing.expect(!status.signaled());
    try testing.expectEqual(@as(usize, 0), out.items.len - 2);
}

test "environment and TERM/COLORTERM reach the child" {
    var env = try TestEnv.init(&.{
        .{ "PATH", "/usr/bin:/bin" },
        .{ "LANG", "C.UTF-8" },
        .{ "XDG_RUNTIME_DIR", "/run/user/1234" },
        .{ "SHOULD_NOT_LEAK", "1" },
    });
    defer env.deinit();

    var pty = try spawn(testing.allocator, env.environ(), .{
        .argv = &.{ "/bin/sh", "-c", "printf '%s|%s|%s|%s|%s' \"$TERM\" \"$COLORTERM\" \"$LANG\" \"$XDG_RUNTIME_DIR\" \"${SHOULD_NOT_LEAK-unset}\"" },
    });
    defer pty.deinit();

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try readAll(&pty, &out, 5000);
    try testing.expectEqualStrings("xterm-ghostty|truecolor|C.UTF-8|/run/user/1234|unset", out.items);
    const status = try pty.wait();
    try testing.expectEqual(@as(?u8, 0), status.exitCode());
}

test "resize: initial winsize, ioctl query and SIGWINCH-visible size in child" {
    var env = try TestEnv.init(&.{
        .{ "PATH", "/usr/bin:/bin" },
    });
    defer env.deinit();

    // The child blocks in `read` until we send a newline; meanwhile we resize.
    var pty = try spawn(testing.allocator, env.environ(), .{
        .argv = &.{ "/bin/sh", "-c", "read line; stty size" },
        .cols = 100,
        .rows = 30,
    });
    defer pty.deinit();

    const initial = try pty.getSize();
    try testing.expectEqual(@as(u16, 100), initial.cols);
    try testing.expectEqual(@as(u16, 30), initial.rows);

    try pty.resize(132, 43);
    const after = try pty.getSize();
    try testing.expectEqual(@as(u16, 132), after.cols);
    try testing.expectEqual(@as(u16, 43), after.rows);

    try pty.writeAll("\n");

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try readUntil(&pty, &out, "43 132", 5000);
    try testing.expect(std.mem.indexOf(u8, out.items, "43 132") != null);

    const status = try pty.wait();
    try testing.expectEqual(@as(?u8, 0), status.exitCode());
}

test "nonblocking master returns WouldBlock and tryWait reports running child" {
    var env = try TestEnv.init(&.{
        .{ "PATH", "/usr/bin:/bin" },
    });
    defer env.deinit();

    var pty = try spawn(testing.allocator, env.environ(), .{
        .argv = &.{ "/bin/sh", "-c", "read line; printf done" },
        .nonblocking = true,
    });
    defer pty.deinit();

    var buf: [64]u8 = undefined;
    // No data yet; may briefly return WouldBlock or (rarely) echo nothing.
    const first = pty.read(&buf) catch |err| switch (err) {
        error.WouldBlock => @as(usize, 0),
        else => return err,
    };
    try testing.expectEqual(@as(usize, 0), first);

    // Child is blocked on read: tryWait must not reap it yet.
    try testing.expect((try pty.tryWait()) == null);

    try pty.writeAll("x\n");
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try readUntil(&pty, &out, "done", 5000);

    // Reap with polling tryWait.
    var waited: usize = 0;
    var status: ?ExitStatus = null;
    while (waited < 50) : (waited += 1) {
        if (try pty.tryWait()) |s| {
            status = s;
            break;
        }
        var fds = [_]posix.pollfd{.{ .fd = pty.master, .events = posix.POLL.IN, .revents = 0 }};
        _ = posix.poll(&fds, 50) catch {};
        // Drain any remaining output so the child never blocks on write.
        while (true) {
            const got = pty.read(&buf) catch |err| switch (err) {
                error.WouldBlock => break,
                else => return err,
            };
            if (got == 0) break;
        }
    }
    try testing.expect(status != null);
    try testing.expectEqual(@as(?u8, 0), status.?.exitCode());
}

test "missing executable reports FileNotFound and signals are reported" {
    var env = try TestEnv.init(&.{
        .{ "PATH", "/usr/bin:/bin" },
    });
    defer env.deinit();

    try testing.expectError(error.FileNotFound, spawn(testing.allocator, env.environ(), .{
        .argv = &.{"/nonexistent/binary/for/a"},
    }));
    try testing.expectError(error.FileNotFound, spawn(testing.allocator, env.environ(), .{
        .argv = &.{"definitely-not-a-real-binary-a"},
    }));
    try testing.expectError(error.EmptyArgv, spawn(testing.allocator, env.environ(), .{
        .argv = &.{},
    }));

    var pty = try spawn(testing.allocator, env.environ(), .{
        .argv = &.{ "/bin/sh", "-c", "kill -TERM $$" },
    });
    defer pty.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try readAll(&pty, &out, 5000);
    const status = try pty.wait();
    try testing.expect(status.signaled());
    try testing.expectEqual(@as(?u8, 15), status.signal());
    try testing.expect(status.exitCode() == null);
}

test "spawn resolves PATH, honors cwd and extra_env" {
    var env = try TestEnv.init(&.{
        .{ "PATH", "/usr/bin:/bin" },
    });
    defer env.deinit();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(testing.io, &buf);
    const cwd = buf[0..n];

    var pty = try spawn(testing.allocator, env.environ(), .{
        .argv = &.{ "sh", "-c", "printf '%s|%s' \"$(pwd)\" \"$A_TEST_VAR\"" },
        .cwd = cwd,
        .extra_env = &.{"A_TEST_VAR=hello"},
    });
    defer pty.deinit();

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try readAll(&pty, &out, 5000);
    const expected = try std.fmt.allocPrint(testing.allocator, "{s}|hello", .{cwd});
    defer testing.allocator.free(expected);
    try testing.expectEqualStrings(expected, out.items);
    const status = try pty.wait();
    try testing.expectEqual(@as(?u8, 0), status.exitCode());
}
