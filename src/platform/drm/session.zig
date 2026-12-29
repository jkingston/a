//! Seat / VT session handling for the DRM backend.
//!
//! Two clearly separated implementations behind one event-loop-friendly API:
//!
//!  * `.libseat` (preferred, used by default via `.auto`): opens a seat through
//!    libseat (seatd or logind backend). libseat owns device fds; VT switch
//!    enable/disable callbacks arrive from `libseat_dispatch()` and are
//!    forwarded to the application's `Callbacks`.
//!  * `.direct` (fallback when no seat manager is reachable): assumes the
//!    process already runs on the foreground VT. It opens DRM device nodes
//!    directly, calls `drmSetMaster`, and toggles `/dev/tty0` between
//!    KD_GRAPHICS / KD_TEXT when that is permitted. There is no automatic VT
//!    switch notification in direct mode (no signal/ioctl VT_GETMODE watcher);
//!    callers that need VT switching on a seat-manager-less system must add
//!    one or use `.libseat`.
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

    /// Initialise the session. `backend = .auto` tries libseat first and
    /// silently falls back to the direct tty backend if no seat manager is
    /// reachable. `on_enable` is called before this function returns whenever
    /// the seat is already active.
    pub fn init(self: *Session, backend: Backend, callbacks: Callbacks) !void {
        self.* = .{ .callbacks = callbacks };
        switch (backend) {
            .libseat => try self.initLibseat(),
            .direct => self.initDirect(),
            .auto => {
                self.initLibseat() catch {
                    // Reset any partial libseat state before falling back.
                    if (self.seat) |s| {
                        _ = c.libseat_close_seat(s);
                        self.seat = null;
                    }
                    self.* = .{ .callbacks = callbacks };
                    self.initDirect();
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

    /// Direct tty fallback: no seat manager. Assumes this process owns the
    /// foreground VT. Opens /dev/tty0 best-effort for KD_GRAPHICS.
    fn initDirect(self: *Session) void {
        self.kind = .direct;
        self.active = true;
        const tty = c.open("/dev/tty0", c.O_RDWR | c.O_CLOEXEC);
        if (tty >= 0) {
            self.direct_tty_fd = tty;
            var mode: c_int = 0;
            if (c.ioctl(tty, @intCast(c.KDGETMODE), &mode) == 0) {
                self.saved_kd_mode = mode;
                if (mode != c.KD_GRAPHICS) {
                    if (c.ioctl(tty, @intCast(c.KDSETMODE), @as(c_int, c.KD_GRAPHICS)) == 0) {
                        self.set_graphics = true;
                    }
                }
            }
        }
        // No polling fd in direct mode; the seat is immediately usable.
        self.callbacks.on_enable(self.callbacks.ctx);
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
                    if (self.set_graphics) {
                        _ = c.ioctl(self.direct_tty_fd, @intCast(c.KDSETMODE), @as(c_int, c.KD_TEXT));
                        self.set_graphics = false;
                    }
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
                if (self.set_graphics and self.direct_tty_fd >= 0) {
                    _ = c.ioctl(self.direct_tty_fd, @intCast(c.KDSETMODE), @as(c_int, c.KD_TEXT));
                    self.set_graphics = false;
                }
                if (self.active) {
                    self.active = false;
                    self.callbacks.on_disable(self.callbacks.ctx);
                }
            },
        }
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
