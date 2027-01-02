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

fn restorableKbdMode(mode: c_int) bool {
    return mode == c.K_XLATE or mode == c.K_UNICODE;
}

/// Kernel VT text-layer ownership.
///
/// `a` reads keyboards through evdev/libinput, but the kernel VT keyboard
/// handler receives the same physical events independently. `KD_GRAPHICS`
/// only stops fbcon from drawing; it does *not* stop the VT handler from
/// translating/echoing keys into the tty input queue and console buffer. Those
/// keystrokes (including passwords) then show up in `/dev/vcsN` or fbcon
/// whenever the VT becomes text-visible again.
///
/// The kernel's intended hand-off for evdev-based consoles is
/// `KDSKBMODE = K_OFF`, which discards console input while evdev still sees
/// events (the same scheme used by kmscon, systemd-logind, seatd, Xorg, SDL
/// and Qt EGLFS). Keep keyboard muting and `KD_GRAPHICS` paired in one guard
/// so every activation path enforces both and every hand-back restores both.
const Console = struct {
    fd: c_int = -1,
    saved_kbd_mode: c_int = -1,
    entered: bool = false,

    fn attach(self: *Console, fd: c_int) void {
        self.fd = fd;
        self.entered = false;
        self.saved_kbd_mode = -1;
        var mode: c_int = 0;
        if (c.ioctl(fd, @intCast(c.KDGKBMODE), &mode) == 0 and restorableKbdMode(mode)) {
            self.saved_kbd_mode = mode;
        }
    }

    /// Match systemd's `vt_restore()`: fall back to the kernel's configured
    /// default instead of restoring a leftover K_OFF/raw mode (for example
    /// after a previous compositor was killed or crashed).
    fn defaultKbdMode() c_int {
        const fd = c.open("/sys/module/vt/parameters/default_utf8", c.O_RDONLY | c.O_CLOEXEC);
        if (fd < 0) return c.K_UNICODE;
        defer _ = c.close(fd);
        var buf: [8]u8 = undefined;
        const n = c.read(fd, &buf, buf.len);
        if (n <= 0) return c.K_UNICODE;
        const value = std.mem.trim(u8, buf[0..@intCast(@min(n, buf.len))], " \t\r\n");
        return if (std.mem.eql(u8, value, "0")) c.K_XLATE else c.K_UNICODE;
    }

    fn restoreKeyboard(self: *Console) void {
        if (self.fd < 0) return;
        const mode: c_int = if (restorableKbdMode(self.saved_kbd_mode))
            self.saved_kbd_mode
        else
            defaultKbdMode();
        _ = c.ioctl(self.fd, @intCast(c.KDSKBMODE), @as(c_int, mode));
    }

    fn enter(self: *Console) void {
        if (self.fd < 0) return;
        // Mute first: no keystrokes may enter the VT tty queue or echo once we
        // take over the console.
        _ = c.ioctl(self.fd, @intCast(c.KDSKBMODE), @as(c_int, c.K_OFF));
        _ = c.tcflush(self.fd, @intCast(c.TCIFLUSH));
        if (!self.entered) {
            // Clear screen and scrollback before hiding fbcon so earlier
            // prompts or a pre-fix leaked password do not remain in the VT
            // buffer. This is systemd's `vt_disallocate()` reset sequence.
            const clear = "\x1b[r\x1b[H\x1b[3J\x1bc";
            _ = c.write(self.fd, clear, clear.len);
            // RIS should not change KDSKBMODE, but re-asserting keeps this
            // invariant local and independent of console reset internals.
            _ = c.ioctl(self.fd, @intCast(c.KDSKBMODE), @as(c_int, c.K_OFF));
            _ = c.tcflush(self.fd, @intCast(c.TCIFLUSH));
        }
        if (c.ioctl(self.fd, @intCast(c.KDSETMODE), @as(c_int, c.KD_GRAPHICS)) == 0) {
            self.entered = true;
        } else if (!self.entered) {
            // Could not hide fbcon; do not leave the console keyboard dead.
            self.restoreKeyboard();
        }
    }

    fn leave(self: *Console) void {
        if (self.fd < 0 or !self.entered) return;
        // Show the cleared text console before re-enabling the keyboard so
        // keys typed during the hand-over cannot be echoed into a hidden
        // buffer. Drop type-ahead before restoring normal keyboard input.
        _ = c.ioctl(self.fd, @intCast(c.KDSETMODE), @as(c_int, c.KD_TEXT));
        _ = c.tcflush(self.fd, @intCast(c.TCIFLUSH));
        self.restoreKeyboard();
        self.entered = false;
    }

    fn close(self: *Console) void {
        if (self.fd < 0) return;
        self.leave();
        _ = c.close(self.fd);
        self.fd = -1;
        self.saved_kbd_mode = -1;
    }
};

pub const Session = struct {
    kind: enum { libseat, direct } = .direct,
    callbacks: Callbacks,
    active: bool = false,

    // --- libseat state ---
    seat: ?*c.struct_libseat = null,
    listener: c.struct_libseat_seat_listener = .{},

    // --- VT text-layer guard (used by both backends when a tty is known) ---
    console: Console = .{},
    console_path_buf: [64]u8 = undefined,
    console_path_len: usize = 0,

    // --- direct tty state ---
    /// `/dev/ttyN` fd used for VT_PROCESS / VT_ACTIVATE (direct mode).
    vt_fd: c_int = -1,
    /// Saved VT mode restored on deinit.
    vt_mode_saved: c.struct_vt_mode = std.mem.zeroes(c.struct_vt_mode),
    have_vt_mode: bool = false,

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
            .libseat => try self.initLibseat(options),
            .direct => self.initDirect(options),
            .auto => {
                self.initLibseat(options) catch {
                    // Reset any partial libseat state before falling back.
                    if (self.seat) |s| {
                        _ = c.libseat_close_seat(s);
                        self.seat = null;
                    }
                    self.console.close();
                    self.* = .{ .callbacks = callbacks };
                    self.initDirect(options);
                };
            },
        }
    }

    fn resolveConsolePath(self: *Session, options: InitOptions) void {
        self.console_path_len = 0;
        var path: ?[:0]const u8 = null;
        if (options.vt_device) |dev| {
            path = std.fmt.bufPrintSentinel(&self.console_path_buf, "/dev/{s}", .{dev}, 0) catch null;
        } else if (stdinTty(&self.console_path_buf)) |p| {
            path = p;
        }
        if (path) |p| {
            self.console_path_len = p.len;
        }
    }

    /// Open the configured `/dev/ttyN` lazily. Under libseat/logind the tty
    /// may only become accessible (chowned to the session user) after
    /// TakeControl, so opening at seat-enable time is the reliable point.
    fn ensureConsole(self: *Session) bool {
        if (self.console.fd >= 0) return true;
        if (self.console_path_len == 0 or self.console_path_len >= self.console_path_buf.len) return false;
        var zbuf: [65]u8 = undefined;
        @memcpy(zbuf[0..self.console_path_len], self.console_path_buf[0..self.console_path_len]);
        zbuf[self.console_path_len] = 0;
        const fd = c.open(@ptrCast(&zbuf), c.O_RDWR | c.O_NOCTTY | c.O_CLOEXEC);
        if (fd < 0) return false;
        self.console.attach(fd);
        return true;
    }

    fn initLibseat(self: *Session, options: InitOptions) !void {
        self.kind = .libseat;
        self.resolveConsolePath(options);
        self.listener = .{
            .enable_seat = seatEnableCb,
            .disable_seat = seatDisableCb,
        };
        // libseat may briefly fail with EBUSY/EBADF while a previous client
        // is still being disabled (VT switch / restart). Retry like kmscon
        // before falling back to the direct tty backend.
        var attempts: usize = 0;
        var raw: ?*c.struct_libseat = null;
        while (attempts < 50) : (attempts += 1) {
            raw = c.libseat_open_seat(&self.listener, self);
            if (raw != null) break;
            const err = std.c._errno().*;
            if (err != @backingInt(std.posix.E.BUSY) and err != @backingInt(std.posix.E.BADF))
                return error.SeatOpenFailed;
            _ = c.usleep(100_000);
        }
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
        self.resolveConsolePath(options);

        var foreground = true;
        if (self.console_path_len > 0 and self.ensureConsole()) {
            self.vt_fd = self.console.fd;
            const dev_name = self.console_path_buf[0..self.console_path_len];
            if (std.mem.startsWith(u8, dev_name, "/dev/")) {
                foreground = vtIsForeground(dev_name["/dev/".len..]);
            }
            var original: c.struct_vt_mode = std.mem.zeroes(c.struct_vt_mode);
            if (c.ioctl(self.console.fd, @intCast(c.VT_GETMODE), &original) == 0) {
                var process_mode = original;
                process_mode.mode = c.VT_PROCESS;
                process_mode.waitv = 0;
                process_mode.relsig = @intCast(@backingInt(std.posix.SIG.USR1));
                process_mode.acqsig = @intCast(@backingInt(std.posix.SIG.USR2));
                process_mode.frsig = 0;
                if (c.ioctl(self.console.fd, @intCast(c.VT_SETMODE), &process_mode) == 0) {
                    self.vt_mode_saved = original;
                    self.have_vt_mode = true;
                }
            }
            if (foreground) self.console.enter();
        } else {
            // No usable VT device (e.g. launched from a pipe in a test):
            // fall back to /dev/tty0 for KD_GRAPHICS/keyboard-mute best-effort.
            const tty0 = c.open("/dev/tty0", c.O_RDWR | c.O_CLOEXEC);
            if (tty0 >= 0) {
                self.console.attach(tty0);
                self.console.enter();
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
    /// let the DRM fd be closed with the process). Restores the VT text layer
    /// and keyboard before releasing the seat/fd.
    pub fn deinit(self: *Session) void {
        self.console.leave();
        switch (self.kind) {
            .libseat => {
                if (self.seat) |s| {
                    _ = c.libseat_close_seat(s);
                    self.seat = null;
                }
            },
            .direct => {
                if (self.vt_fd >= 0) {
                    if (self.have_vt_mode) {
                        _ = c.ioctl(self.vt_fd, @intCast(c.VT_SETMODE), &self.vt_mode_saved);
                        self.have_vt_mode = false;
                    }
                    if (self.vt_fd != self.console.fd) _ = c.close(self.vt_fd);
                    self.vt_fd = -1;
                }
            },
        }
        self.console.close();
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
                var id: c_int = -1;
                var attempts: usize = 0;
                while (attempts < 20) : (attempts += 1) {
                    fd = -1;
                    id = c.libseat_open_device(s, @ptrCast(&zbuf), &fd);
                    if (id >= 0 and fd >= 0) break;
                    const err = std.c._errno().*;
                    if (err != @backingInt(std.posix.E.NODEV) and
                        err != @backingInt(std.posix.E.ACCES) and
                        err != @backingInt(std.posix.E.BUSY))
                    {
                        return error.OpenDeviceFailed;
                    }
                    _ = c.usleep(100_000);
                }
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
    ///  * direct: stops rendering, invokes `on_disable`, then restores the VT
    ///    text layer and keyboard.
    pub fn disableSeat(self: *Session) !void {
        switch (self.kind) {
            .libseat => {
                const s = self.seat orelse return error.SeatClosed;
                if (c.libseat_disable_seat(s) != 0) return error.DisableSeatFailed;
                self.active = false;
                self.console.leave();
            },
            .direct => {
                if (self.active) {
                    self.active = false;
                    self.callbacks.on_disable(self.callbacks.ctx);
                }
                self.console.leave();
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
        self.console.leave();
        _ = c.ioctl(self.vt_fd, @intCast(c.VT_RELDISP), @as(c_int, 1));
    }

    /// Direct-mode SIGUSR2 handler: our VT became foreground again.
    /// Re-enters graphics mode, acknowledges the switch and re-enables DRM.
    pub fn vtAcquire(self: *Session) void {
        if (self.kind != .direct or self.vt_fd < 0) return;
        // Hide fbcon, mute the VT keyboard and clear any buffer contents
        // *before* acknowledging the acquire, so there is no window in which
        // the text console or its keyboard is live while a is foreground.
        self.console.enter();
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
        // Re-assert the console guard even with libseat: older/alternate
        // backends do not all mute the VT keyboard (kmscon does the same).
        _ = self.ensureConsole();
        self.console.enter();
        self.active = true;
        self.callbacks.on_enable(self.callbacks.ctx);
    }

    fn seatDisableCb(seat: ?*c.struct_libseat, userdata: ?*anyopaque) callconv(.c) void {
        const self: *Session = @ptrCast(@alignCast(userdata.?));
        self.active = false;
        // Stop using the display, restore the VT/keyboard, and only then
        // acknowledge so libseat/logind cannot hand the seat to another client
        // before we have released it (same order as kmscon's vt_libseat).
        self.callbacks.on_disable(self.callbacks.ctx);
        self.console.leave();
        _ = c.libseat_disable_seat(seat);
    }
};
