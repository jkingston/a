//! Seat / VT session handling for the DRM backend.
//!
//! Two clearly separated implementations behind one event-loop-friendly API:
//!
//!  * `.libseat` (preferred, used by default via `.auto`): opens a seat through
//!    libseat (seatd or logind backend). libseat owns device fds; VT switch
//!    enable/disable callbacks arrive from `libseat_dispatch()` and are
//!    forwarded to the application's `Callbacks`.
//!  * `.direct` (fallback when no seat manager is reachable, and the normal
//!    mode for the root getty service): opens DRM device nodes directly, calls
//!    `drmSetMaster`, and owns the VT through `VT_PROCESS` on `/dev/ttyN`
//!    (SIGUSR1 = release request, SIGUSR2 = re-acquire). The application must
//!    forward those two signals with `vtRelease()` / `vtAcquire()`; switching
//!    to another VT goes through `switchSession()` -> `VT_ACTIVATE`.
//!
//! Lifecycle contract for the application:
//!   * `Session.init` may invoke `on_enable` synchronously (both backends do
//!     when the seat is already active), so the callback context must be ready
//!     before calling `init`.
//!   * In `on_enable`: acquire the DRM device (`session.openDevice`), probe,
//!     modeset, paint and re-apply gamma.
//!   * In `on_disable`: stop rendering immediately, tear down DRM state and
//!     release the device (`session.closeDevice`) so the next `on_enable`
//!     re-opens a fresh, valid fd. The DRM fd from libseat must not be used
//!     while the session is disabled (it is revoked by the seat provider).
//!   * `Session` must not be moved after `init` (libseat stores `self` as
//!     userdata).
//!
//! `Session` never allocates.

const std = @import("std");
const c = @import("c");

pub const Backend = enum { auto, libseat, direct };

pub const Callbacks = struct {
    ctx: ?*anyopaque = null,
    /// Seat became usable: open/devices, modeset, repaint.
    on_enable: *const fn (ctx: ?*anyopaque) void,
    /// Seat is going away (VT switch): stop rendering, restore, close devices.
    on_disable: *const fn (ctx: ?*anyopaque) void,
};

pub const DeviceHandle = struct {
    fd: c_int = -1,
    device_id: c_int = -1,
    path_buf: [128]u8 = undefined,
    path_len: usize = 0,

    pub fn path(self: *const DeviceHandle) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    pub fn valid(self: *const DeviceHandle) bool {
        return self.fd >= 0;
    }
};

fn fillPath(handle: *DeviceHandle, dev_path: []const u8) void {
    @memcpy(handle.path_buf[0..dev_path.len], dev_path);
    handle.path_len = dev_path.len;
}

pub const Session = struct {
    kind: enum { libseat, direct } = .direct,
    callbacks: Callbacks,
    active: bool = false,

    // --- libseat state ---
    seat: ?*c.struct_libseat = null,
    listener: c.struct_libseat_seat_listener = .{},

    // --- direct tty state ---
    direct_tty_fd: c_int = -1,
    saved_kd_mode: c_int = -1,
    set_graphics: bool = false,
    /// `/dev/ttyN` fd used for VT_PROCESS / VT_ACTIVATE (direct mode).
    vt_fd: c_int = -1,
    /// Saved VT mode restored on deinit.
    vt_mode_saved: c.struct_vt_mode = std.mem.zeroes(c.struct_vt_mode),
    have_vt_mode: bool = false,
    /// Saved keyboard mode restored when leaving KD_GRAPHICS. While `a` owns
    /// the console the VT keyboard handler is set to K_OFF so keystrokes read
    /// via libinput are never also buffered/echoed into the kernel VT (which
    /// would otherwise leak passwords in `/dev/vcsN` if fbcon is exposed).
    saved_kbd_mode: c_int = -1,

    pub const InitOptions = struct {
        /// VT device name (`tty1` .. `tty63`) for the direct backend. When
        /// null, `/dev/tty0`/stdin's tty is used best-effort.
        vt_device: ?[]const u8 = null,
    };

    /// Initialise the session. `backend = .auto` tries libseat first and
    /// silently falls back to the direct tty backend if no seat manager is
    /// reachable. `on_enable` is called before this function returns whenever
    /// the seat is already active.
    pub fn init(self: *Session, backend: Backend, callbacks: Callbacks) !void {
        try self.initWithOptions(backend, callbacks, .{});
    }

    pub fn initWithOptions(self: *Session, backend: Backend, callbacks: Callbacks, options: InitOptions) !void {
        self.* = .{ .callbacks = callbacks };
        switch (backend) {
            .libseat => try self.initLibseat(),
            .direct => self.initDirect(options),
            .auto => {
                self.initLibseat() catch {
                    // Reset any partial libseat state before falling back.
                    if (self.seat) |s| {
                        _ = c.libseat_close_seat(s);
                        self.seat = null;
                    }
                    self.* = .{ .callbacks = callbacks };
                    self.initDirect(options);
                };
            },
        }
    }

    fn initLibseat(self: *Session) !void {
        self.kind = .libseat;
        self.listener = .{
            .enable_seat = seatEnableCb,
            .disable_seat = seatDisableCb,
        };
        const raw = c.libseat_open_seat(&self.listener, self);
        if (raw == null) return error.SeatOpenFailed;
        self.seat = @ptrCast(raw);
        // If libseat invoked enable_seat synchronously, self.active is already
        // true and the application callback has already run. Otherwise the
        // first dispatch() delivers it.
    }

    /// Direct tty fallback / root getty mode: no seat manager. Opens the VT
    /// named by `options.vt_device` (or stdin's tty) and takes VT_PROCESS
    /// ownership so kernel-initiated switches can be acknowledged.
    fn initDirect(self: *Session, options: InitOptions) void {
        self.kind = .direct;
        self.active = true;

        var path_buf: [64]u8 = undefined;
        var vt_path: ?[:0]const u8 = null;
        if (options.vt_device) |dev| {
            vt_path = std.fmt.bufPrintSentinel(&path_buf, "/dev/{s}", .{dev}, 0) catch null;
        } else if (stdinTty(&path_buf)) |p| {
            vt_path = p;
        }

        var tty: c_int = -1;
        if (vt_path) |p| {
            tty = c.open(p.ptr, c.O_RDWR | c.O_NOCTTY | c.O_CLOEXEC);
        }
        var foreground = true;
        if (tty >= 0) {
            self.direct_tty_fd = tty;
            self.vt_fd = tty;
            if (vt_path) |p| {
                const dev_name = p[0..p.len];
                if (std.mem.startsWith(u8, dev_name, "/dev/")) {
                    foreground = vtIsForeground(dev_name["/dev/".len..]);
                }
            }
            var original: c.struct_vt_mode = std.mem.zeroes(c.struct_vt_mode);
            if (c.ioctl(tty, @intCast(c.VT_GETMODE), &original) == 0) {
                var process_mode = original;
                process_mode.mode = c.VT_PROCESS;
                process_mode.waitv = 0;
                process_mode.relsig = @intCast(@backingInt(std.posix.SIG.USR1));
                process_mode.acqsig = @intCast(@backingInt(std.posix.SIG.USR2));
                process_mode.frsig = 0;
                if (c.ioctl(tty, @intCast(c.VT_SETMODE), &process_mode) == 0) {
                    self.vt_mode_saved = original;
                    self.have_vt_mode = true;
                }
            }
            if (foreground) self.setGraphicsMode(tty);
        } else {
            // No usable VT device (e.g. launched from a pipe in a test):
            // fall back to /dev/tty0 for KD_GRAPHICS best-effort.
            const tty0 = c.open("/dev/tty0", c.O_RDWR | c.O_CLOEXEC);
            if (tty0 >= 0) {
                self.direct_tty_fd = tty0;
                self.setGraphicsMode(tty0);
            }
        }
        // A background VT (e.g. a@tty2 started while tty1 is active) must wait
        // for the kernel's acquire signal before opening DRM or drawing.
        self.active = foreground;
        if (foreground) self.callbacks.on_enable(self.callbacks.ctx);
    }

    /// Compare `name` (ttyN) with the currently active VT from sysfs. If the
    /// file is unreadable (unusual kernel/container), assume foreground.
    fn vtIsForeground(name: []const u8) bool {
        const fd = c.open("/sys/class/tty/tty0/active", c.O_RDONLY | c.O_CLOEXEC);
        if (fd < 0) return true;
        defer _ = c.close(fd);
        var buf: [32]u8 = undefined;
        const n = c.read(fd, &buf, buf.len);
        if (n <= 0) return true;
        const active = std.mem.trim(u8, buf[0..@intCast(n)], " \t\r\n");
        return std.mem.eql(u8, active, name);
    }

    fn setGraphicsMode(self: *Session, fd: c_int) void {
        var mode: c_int = 0;
        if (c.ioctl(fd, @intCast(c.KDGETMODE), &mode) != 0) return;
        self.saved_kd_mode = mode;
        if (mode != c.KD_GRAPHICS) {
            // Clear any stale kernel-console contents before hiding fbcon, then
            // switch to graphics mode and mute the VT keyboard handler. K_OFF
            // is essential: without it the kernel maps/echoes every physical
            // key into the underlying tty1 buffer, so passwords typed into
            // a's PTY prompts accumulate in /dev/vcs1 and become visible if
            // fbcon is ever restored.
            const clear = "\x1b[2J\x1b[H";
            _ = c.write(fd, clear, clear.len);
            if (c.ioctl(fd, @intCast(c.KDSETMODE), @as(c_int, c.KD_GRAPHICS)) == 0) {
                self.set_graphics = true;
                var kbmode: c_int = 0;
                if (c.ioctl(fd, @intCast(c.KDGKBMODE), &kbmode) == 0) {
                    self.saved_kbd_mode = kbmode;
                }
                _ = c.ioctl(fd, @intCast(c.KDSKBMODE), @as(c_int, c.K_OFF));
                _ = c.tcflush(fd, @intCast(c.TCIOFLUSH));
            }
        }
    }

    fn clearGraphicsMode(self: *Session, fd: c_int) void {
        if (!self.set_graphics or fd < 0) return;
        _ = c.ioctl(fd, @intCast(c.KDSETMODE), @as(c_int, c.KD_TEXT));
        if (self.saved_kbd_mode >= 0) {
            _ = c.ioctl(fd, @intCast(c.KDSKBMODE), @as(c_int, self.saved_kbd_mode));
            self.saved_kbd_mode = -1;
        }
        _ = c.tcflush(fd, @intCast(c.TCIOFLUSH));
        self.set_graphics = false;
    }

    fn linuxReadlink(path: []const u8, buf: []u8) ?[]const u8 {
        var path_buf: [128]u8 = undefined;
        if (path.len >= path_buf.len) return null;
        @memcpy(path_buf[0..path.len], path);
        path_buf[path.len] = 0;
        const rc = std.os.linux.readlink(@ptrCast(&path_buf), buf.ptr, buf.len);
        if (std.os.linux.errno(rc) != .SUCCESS) return null;
        const n: usize = @intCast(rc);
        return buf[0..@min(n, buf.len)];
    }

    /// Resolve stdin's device when it is a Linux virtual console (`ttyN`).
    fn stdinTty(buf: *[64]u8) ?[:0]const u8 {
        var link_buf: [128]u8 = undefined;
        const target = linuxReadlink("/proc/self/fd/0", &link_buf) orelse return null;
        if (!std.mem.startsWith(u8, target, "/dev/tty")) return null;
        const name = target["/dev/".len..];
        if (!isConsoleName(name)) return null;
        return std.fmt.bufPrintSentinel(buf, "/dev/{s}", .{name}, 0) catch null;
    }

    fn isConsoleName(name: []const u8) bool {
        if (!std.mem.startsWith(u8, name, "tty") or name.len <= 3 or name.len > 5) return false;
        const digits = name[3..];
        for (digits) |ch| if (ch < '0' or ch > '9') return false;
        const n = std.fmt.parseInt(u16, digits, 10) catch return false;
        return n >= 1 and n <= 63;
    }

    /// Close the seat. Does not call `on_disable`; the application is expected
    /// to have stopped using devices (call `closeDevice` before `deinit`, or
    /// let the DRM fd be closed with the process).
    pub fn deinit(self: *Session) void {
        switch (self.kind) {
            .libseat => {
                if (self.seat) |s| {
                    _ = c.libseat_close_seat(s);
                    self.seat = null;
                }
            },
            .direct => {
                if (self.direct_tty_fd >= 0) {
                    self.clearGraphicsMode(self.direct_tty_fd);
                }
                if (self.vt_fd >= 0) {
                    if (self.have_vt_mode) {
                        _ = c.ioctl(self.vt_fd, @intCast(c.VT_SETMODE), &self.vt_mode_saved);
                        self.have_vt_mode = false;
                    }
                    if (self.vt_fd != self.direct_tty_fd) _ = c.close(self.vt_fd);
                    self.vt_fd = -1;
                }
                if (self.direct_tty_fd >= 0) {
                    _ = c.close(self.direct_tty_fd);
                    self.direct_tty_fd = -1;
                }
            },
        }
        self.active = false;
    }

    /// File descriptor to poll in the event loop (libseat's event fd), or -1
    /// for the direct backend. When readable, call `dispatch(0)`.
    pub fn pollFd(self: *Session) c_int {
        if (self.kind == .libseat) {
            if (self.seat) |s| return c.libseat_get_fd(s);
        }
        return -1;
    }

    /// Pump seat events; may synchronously invoke `on_enable` / `on_disable`.
    /// `timeout_ms` is passed to libseat_dispatch (0 = non-blocking).
    /// Returns error.DispatchFailed if libseat reports an error.
    pub fn dispatch(self: *Session, timeout_ms: i32) !void {
        switch (self.kind) {
            .direct => {},
            .libseat => {
                const s = self.seat orelse return error.SeatClosed;
                if (c.libseat_dispatch(s, timeout_ms) < 0) return error.DispatchFailed;
            },
        }
    }

    /// Open a DRM device through the seat.
    ///  * libseat: `libseat_open_device` (fd is valid only while enabled;
    ///    `device_id` is remembered for `libseat_close_device`).
    ///  * direct: `open(O_RDWR|O_CLOEXEC)` + `drmSetMaster`.
    pub fn openDevice(self: *Session, dev_path: []const u8, out: *DeviceHandle) !void {
        if (dev_path.len == 0 or dev_path.len >= out.path_buf.len) return error.PathTooLong;
        var zbuf: [128]u8 = undefined;
        @memcpy(zbuf[0..dev_path.len], dev_path);
        zbuf[dev_path.len] = 0;

        out.fd = -1;
        out.device_id = -1;
        out.path_len = 0;

        switch (self.kind) {
            .libseat => {
                if (!self.active) return error.SeatInactive;
                const s = self.seat orelse return error.SeatClosed;
                var fd: c_int = -1;
                const id = c.libseat_open_device(s, @ptrCast(&zbuf), &fd);
                if (id < 0 or fd < 0) return error.OpenDeviceFailed;
                out.fd = fd;
                out.device_id = id;
                fillPath(out, dev_path);
            },
            .direct => {
                const fd = c.open(@ptrCast(&zbuf), c.O_RDWR | c.O_CLOEXEC);
                if (fd < 0) return error.OpenFailed;
                if (c.drmSetMaster(fd) != 0) {
                    _ = c.close(fd);
                    return error.SetMasterFailed;
                }
                out.fd = fd;
                out.device_id = -1;
                fillPath(out, dev_path);
            },
        }
    }

    /// Release a device opened with `openDevice`. The fd is closed by libseat
    /// (libseat backend) or by us after dropping master (direct backend).
    pub fn closeDevice(self: *Session, handle: *DeviceHandle) void {
        if (handle.fd < 0) return;
        switch (self.kind) {
            .libseat => {
                if (self.seat) |s| {
                    if (handle.device_id >= 0) {
                        _ = c.libseat_close_device(s, handle.device_id);
                    } else {
                        _ = c.close(handle.fd);
                    }
                } else {
                    _ = c.close(handle.fd);
                }
            },
            .direct => {
                _ = c.drmDropMaster(handle.fd);
                _ = c.close(handle.fd);
            },
        }
        handle.fd = -1;
        handle.device_id = -1;
    }

    /// Synchronously give up the seat (used for explicit suspend/exit paths).
    ///  * libseat: calls `libseat_disable_seat` (also the required
    ///    acknowledgement when called from inside `on_disable`; do not call it
    ///    again from `on_disable` on that path).
    ///  * direct: restores KD_TEXT, marks inactive, invokes `on_disable`.
    pub fn disableSeat(self: *Session) !void {
        switch (self.kind) {
            .libseat => {
                const s = self.seat orelse return error.SeatClosed;
                if (c.libseat_disable_seat(s) != 0) return error.DisableSeatFailed;
                self.active = false;
            },
            .direct => {
                self.clearGraphicsMode(self.direct_tty_fd);
                if (self.active) {
                    self.active = false;
                    self.callbacks.on_disable(self.callbacks.ctx);
                }
            },
        }
    }

    /// Request a VT switch. libseat forwards to the seat manager; direct mode
    /// asks the kernel with VT_ACTIVATE (the kernel then sends SIGUSR1 to us
    /// if this VT is currently displayed).
    pub fn switchSession(self: *Session, session: i32) !void {
        switch (self.kind) {
            .libseat => {
                const s = self.seat orelse return error.SeatClosed;
                if (c.libseat_switch_session(s, session) != 0) return error.SwitchFailed;
            },
            .direct => {
                if (self.vt_fd < 0) return error.NotSupported;
                if (session < 1 or session > 63) return error.InvalidSession;
                if (c.ioctl(self.vt_fd, @intCast(c.VT_ACTIVATE), @as(c_int, session)) != 0) return error.SwitchFailed;
            },
        }
    }

    /// Direct-mode SIGUSR1 handler: the kernel asks us to leave the VT.
    /// Tears down the display, returns the VT to text mode and allows the
    /// switch. Idempotent when already inactive.
    pub fn vtRelease(self: *Session) void {
        if (self.kind != .direct or self.vt_fd < 0) return;
        if (self.active) {
            self.active = false;
            self.callbacks.on_disable(self.callbacks.ctx);
        }
        self.clearGraphicsMode(self.vt_fd);
        _ = c.ioctl(self.vt_fd, @intCast(c.VT_RELDISP), @as(c_int, 1));
    }

    /// Direct-mode SIGUSR2 handler: our VT became foreground again.
    /// Re-enters graphics mode, acknowledges the switch and re-enables DRM.
    pub fn vtAcquire(self: *Session) void {
        if (self.kind != .direct or self.vt_fd < 0) return;
        if (!self.active) self.setGraphicsMode(self.vt_fd);
        // Always acknowledge: the kernel sends acqsig when a background VT
        // becomes foreground, even if it was never released by us first.
        _ = c.ioctl(self.vt_fd, @intCast(c.VT_RELDISP), @as(c_int, c.VT_ACKACQ));
        if (self.active) return;
        self.active = true;
        self.callbacks.on_enable(self.callbacks.ctx);
    }

    /// True when the direct backend controls a VT via VT_PROCESS.
    pub fn hasVtControl(self: *const Session) bool {
        return self.kind == .direct and self.vt_fd >= 0 and self.have_vt_mode;
    }

    /// True when the seat is currently usable (DRM can be enabled).
    pub fn isActive(self: *const Session) bool {
        return self.active;
    }

    /// Human-readable seat name ("seat0", "direct", ...).
    pub fn seatName(self: *Session) []const u8 {
        if (self.kind == .libseat) {
            if (self.seat) |s| {
                const n = c.libseat_seat_name(s);
                if (n != null) return std.mem.span(n);
            }
        }
        return "direct";
    }

    // --- libseat listener trampolines --------------------------------------

    fn seatEnableCb(seat: ?*c.struct_libseat, userdata: ?*anyopaque) callconv(.c) void {
        const self: *Session = @ptrCast(@alignCast(userdata.?));
        self.kind = .libseat;
        self.seat = seat;
        self.active = true;
        self.callbacks.on_enable(self.callbacks.ctx);
    }

    fn seatDisableCb(seat: ?*c.struct_libseat, userdata: ?*anyopaque) callconv(.c) void {
        const self: *Session = @ptrCast(@alignCast(userdata.?));
        self.active = false;
        // Acknowledge first so libseat/logind never has to revoke us for a
        // slow reply; then let the application stop and close its devices.
        _ = c.libseat_disable_seat(seat);
        self.callbacks.on_disable(self.callbacks.ctx);
    }
};
