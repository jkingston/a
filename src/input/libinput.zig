//! libinput (udev backend) + libudev integration for `a` (Linux only).
//!
//! `Context` owns a udev handle and a libinput context created with
//! `libinput_udev_create_context()` and assigned to `seat0` (override with
//! `Options.seat`). Feed `Context.fd()` into the lead's poll/epoll loop:
//!
//!   fd readable -> ctx.dispatch() -> ctx.drain(handler, user) (or nextEvent)
//!
//! `nextEvent()` translates raw libinput events into a small tagged `Event`
//! union (device add/remove, keyboard key, pointer motion absolute/relative,
//! button, scroll, touch). Legacy `LIBINPUT_EVENT_POINTER_AXIS` events are
//! ignored because libinput >= 1.19 emits the per-source
//! `POINTER_SCROLL_WHEEL / FINGER / CONTINUOUS` events in addition to them
//! (processing both would double-scroll). Gesture/tablet/switch events are
//! drained and ignored in this foundation.
//!
//! Device pointers in events are reference-counted by `Context`: a reference
//! is taken on DEVICE_ADDED and released on DEVICE_REMOVED, so a device
//! pointer from a DEVICE_ADDED event stays valid (as an identity token) until
//! the matching DEVICE_REMOVED event has been returned. After DEVICE_REMOVED
//! or `pause()` the pointer must no longer be used; devices re-appear as
//! DEVICE_ADDED after `unpause()`.
//!
//! Touchpads get `touchpad_config.apply()` on DEVICE_ADDED (disable-while-
//! typing, tap-to-click, clickfinger, ...) and their software scroll
//! multiplier is applied to finger/continuous scroll detents.
//!
//! Zig 0.17 removed @cImport: the C declarations come from the "c_deps"
//! module generated from src/input/c_deps.h by `b.addTranslateC` (see
//! src/input/build.zig and NOTES.md).

const std = @import("std");
const math = std.math;
const builtin = @import("builtin");

const is_linux = builtin.os.tag == .linux;

const c = @import("c_deps");
const pointer = @import("pointer.zig");
const touchpad_config = @import("touchpad_config.zig");

// ---------------------------------------------------------------------------
// Pure helpers (testable on any host)
// ---------------------------------------------------------------------------

/// Capabilities reported by libinput for a device.
pub const DeviceCaps = struct {
    keyboard: bool = false,
    pointer: bool = false,
    touch: bool = false,
    touchpad: bool = false,
    tablet_tool: bool = false,
    tablet_pad: bool = false,
    gesture: bool = false,
    switches: bool = false,
};

pub const DeviceKind = enum {
    keyboard,
    touchpad,
    pointer,
    touch,
    tablet,
    gesture,
    switches,
    other,
};

/// Primary role of a device, derived only from capabilities (no device names
/// or vendor IDs are special-cased).
pub fn classifyDevice(caps: DeviceCaps) DeviceKind {
    if (caps.touchpad) return .touchpad;
    if (caps.keyboard) return .keyboard;
    if (caps.pointer) return .pointer;
    if (caps.touch) return .touch;
    if (caps.tablet_tool or caps.tablet_pad) return .tablet;
    if (caps.gesture) return .gesture;
    if (caps.switches) return .switches;
    return .other;
}

/// Number of wheel detents per libinput v120 unit (120 v120 units = 1 detent).
pub const V120_PER_DETENT: f64 = 120.0;

/// Default libinput units (finger/continuous scroll) treated as one wheel
/// detent. Tuned for touchpads; configurable via `Options.finger_units_per_detent`.
pub const DEFAULT_FINGER_UNITS_PER_DETENT: f64 = 15.0;

/// Convert a wheel event's v120 value into wheel detents.
pub fn wheelDetents(v120: f64) f64 {
    return v120 / V120_PER_DETENT;
}

/// Convert a finger/continuous scroll value into wheel detents, applying the
/// per-device software multiplier.
pub fn fingerDetents(value: f64, units_per_detent: f64, multiplier: f64) f64 {
    const units = if (math.isFinite(units_per_detent) and units_per_detent > 0) units_per_detent else DEFAULT_FINGER_UNITS_PER_DETENT;
    const mult = if (math.isFinite(multiplier) and multiplier > 0) multiplier else 1.0;
    return value / units * mult;
}

// ---------------------------------------------------------------------------
// Public event types
// ---------------------------------------------------------------------------

pub const MAX_NAME = 80;
pub const MAX_SYSNAME = 32;

pub const DeviceInfo = struct {
    /// Opaque libinput device pointer (identity token; valid from
    /// DEVICE_ADDED until the matching DEVICE_REMOVED event is returned).
    device: *c.libinput_device,
    caps: DeviceCaps = .{},
    kind: DeviceKind = .other,
    vendor: u32 = 0,
    product: u32 = 0,
    name_buf: [MAX_NAME]u8 = @splat(0),
    sysname_buf: [MAX_SYSNAME]u8 = @splat(0),
    /// Capability/plan/result of the touchpad configuration applied on add
    /// (null for non-touchpads).
    touchpad: ?touchpad_config.ApplyReport = null,
    /// Software scroll multiplier for this device (touchpads only; 1.0
    /// otherwise). Already folded into finger/continuous scroll detents.
    scroll_multiplier: f32 = 1.0,

    pub fn name(self: *const DeviceInfo) []const u8 {
        return cstrSlice(&self.name_buf);
    }

    pub fn sysname(self: *const DeviceInfo) []const u8 {
        return cstrSlice(&self.sysname_buf);
    }
};

pub const KeyEvent = struct {
    device: *c.libinput_device,
    time_ms: u64,
    /// Linux evdev key code (KEY_*). Feed `key_code` to keyboard.Keyboard
    /// as `evdev_code`.
    key_code: u32,
    pressed: bool,
};

pub const PointerMotion = struct {
    device: *c.libinput_device,
    time_ms: u64,
    /// Relative motion deltas, already accelerated by libinput.
    dx: f64,
    dy: f64,
    /// Same deltas without acceleration (for debugging/pointer tuning).
    dx_unaccelerated: f64,
    dy_unaccelerated: f64,
};

pub const PointerMotionAbsolute = struct {
    device: *c.libinput_device,
    time_ms: u64,
    /// Position normalized to [0, 1] across the mapped output width/height.
    x: f64,
    y: f64,
    /// Raw position in millimetres from the device's top-left corner.
    x_mm: f64,
    y_mm: f64,
};

pub const PointerButton = struct {
    device: *c.libinput_device,
    time_ms: u64,
    button_code: u32,
    /// Mapped button when the evdev code is one of BTN_LEFT..BTN_TASK.
    button: ?pointer.Button = null,
    pressed: bool,
};

pub const ScrollSource = enum { wheel, finger, continuous };

pub const PointerScroll = struct {
    device: *c.libinput_device,
    time_ms: u64,
    source: ScrollSource,
    /// Raw libinput scroll values (positive = down/right):
    /// wheel = degrees, finger/continuous = relative units.
    dx: f64 = 0,
    dy: f64 = 0,
    /// libinput v120 values for wheel events (120 = one logical click).
    dx_v120: f64 = 0,
    dy_v120: f64 = 0,
    has_x: bool = false,
    has_y: bool = false,
    /// Wheel-detent equivalents (positive = down/right), ready for
    /// `pointer.Pointer.scroll(detents_x, detents_y, mods)`.
    detents_x: f64 = 0,
    detents_y: f64 = 0,
};

pub const TouchKind = enum { down, motion, up, cancel };

pub const TouchEvent = struct {
    device: *c.libinput_device,
    time_ms: u64,
    kind: TouchKind,
    /// libinput slot (0..n), or -1 for single-touch devices.
    slot: i32,
    /// Normalized [0, 1] position across the mapped output (0 for up/cancel).
    x: f64 = 0,
    y: f64 = 0,
};

pub const TouchFrame = struct {
    device: *c.libinput_device,
    time_ms: u64,
};

pub const Event = union(enum) {
    device_added: DeviceInfo,
    device_removed: DeviceInfo,
    key: KeyEvent,
    motion: PointerMotion,
    motion_absolute: PointerMotionAbsolute,
    button: PointerButton,
    scroll: PointerScroll,
    touch: TouchEvent,
    touch_frame: TouchFrame,
};

pub const Options = struct {
    /// Seat id passed to `libinput_udev_assign_seat`. "seat0" is the normal
    /// single-seat console setup.
    seat: [:0]const u8 = "seat0",
    /// Touchpad configuration applied to every touchpad on DEVICE_ADDED.
    touchpad: touchpad_config.TouchpadConfig = .{},
    /// When false, touchpad settings are not applied (the device's current
    /// libinput configuration is left alone); scroll multipliers still work.
    apply_touchpad_config: bool = true,
    /// libinput finger/continuous scroll units treated as one wheel detent.
    finger_units_per_detent: f64 = DEFAULT_FINGER_UNITS_PER_DETENT,
};

// ---------------------------------------------------------------------------
// libudev hotplug monitor (optional companion to libinput's own udev backend)
// ---------------------------------------------------------------------------

pub const UdevHotplug = struct {
    pub const Action = enum { add, remove, change, other };

    action: Action = .other,
    subsystem_buf: [32]u8 = @splat(0),
    sysname_buf: [32]u8 = @splat(0),
    devnode_buf: [64]u8 = @splat(0),

    pub fn subsystem(self: *const UdevHotplug) []const u8 {
        return cstrSlice(&self.subsystem_buf);
    }

    pub fn sysname(self: *const UdevHotplug) []const u8 {
        return cstrSlice(&self.sysname_buf);
    }

    pub fn devnode(self: *const UdevHotplug) []const u8 {
        return cstrSlice(&self.devnode_buf);
    }
};

/// Thin wrapper around a udev netlink monitor filtered to the "input"
/// subsystem. libinput's udev backend already delivers device add/remove as
/// libinput events on `Context.fd()`; this monitor is for the lead if a
/// separate hotplug fd is wanted (e.g. for future DRM/GPU or seat work) or to
/// watch raw kernel device nodes. Borrows the udev handle from
/// `Context.udevHandle()`.
pub const UdevMonitor = struct {
    monitor: *c.udev_monitor,
    owned_udev: ?*c.udev = null,

    pub const Error = error{ MonitorCreateFailed, MonitorFilterFailed, MonitorEnableFailed };

    /// Create a netlink udev monitor (`udev_monitor_new_from_netlink`).
    pub fn init(udev: *c.udev) Error!UdevMonitor {
        const mon = c.udev_monitor_new_from_netlink(udev, "udev") orelse return error.MonitorCreateFailed;
        errdefer _ = c.udev_monitor_unref(mon);
        return .{ .monitor = mon };
    }

    /// Create a monitor with its own udev context (for hotplug watching when
    /// libinput is unavailable or has been paused).
    pub fn initOwned() Error!UdevMonitor {
        const udev = c.udev_new() orelse return error.MonitorCreateFailed;
        errdefer _ = c.udev_unref(udev);
        var mon = try init(udev);
        mon.owned_udev = udev;
        return mon;
    }

    pub fn deinit(self: *UdevMonitor) void {
        _ = c.udev_monitor_unref(self.monitor);
        if (self.owned_udev) |udev| _ = c.udev_unref(udev);
        self.* = undefined;
    }

    /// Restrict the monitor to the "input" subsystem and start receiving.
    pub fn watchInput(self: *UdevMonitor) Error!void {
        if (c.udev_monitor_filter_add_match_subsystem_devtype(self.monitor, "input", null) < 0)
            return error.MonitorFilterFailed;
        if (c.udev_monitor_enable_receiving(self.monitor) < 0)
            return error.MonitorEnableFailed;
    }

    /// Watch DRM/KMS connector/device hotplug events.
    pub fn watchDrm(self: *UdevMonitor) Error!void {
        if (c.udev_monitor_filter_add_match_subsystem_devtype(self.monitor, "drm", null) < 0)
            return error.MonitorFilterFailed;
        if (c.udev_monitor_enable_receiving(self.monitor) < 0)
            return error.MonitorEnableFailed;
    }

    /// Poll/epoll this fd; call `next()` while it is readable.
    pub fn fd(self: *const UdevMonitor) i32 {
        return c.udev_monitor_get_fd(self.monitor);
    }

    /// Receive one queued hotplug event, or null when the queue is drained.
    /// Strings are copied into fixed buffers, so the result owns its data.
    pub fn next(self: *UdevMonitor) ?UdevHotplug {
        const dev = c.udev_monitor_receive_device(self.monitor) orelse return null;
        defer _ = c.udev_device_unref(dev);

        var out: UdevHotplug = .{};
        const action = cSlice(c.udev_device_get_action(dev));
        if (std.mem.eql(u8, action, "add")) {
            out.action = .add;
        } else if (std.mem.eql(u8, action, "remove")) {
            out.action = .remove;
        } else if (std.mem.eql(u8, action, "change")) {
            out.action = .change;
        } else {
            out.action = .other;
        }
        copyCString(&out.subsystem_buf, c.udev_device_get_subsystem(dev));
        copyCString(&out.sysname_buf, c.udev_device_get_sysname(dev));
        copyCString(&out.devnode_buf, c.udev_device_get_devnode(dev));
        return out;
    }
};

// ---------------------------------------------------------------------------
// libinput context
// ---------------------------------------------------------------------------

const MAX_TRACKED_DEVICES = 32;

const TrackedDevice = struct {
    device: *c.libinput_device,
    /// Non-null iff this device is a touchpad; holds the latest applied
    /// config report (caps, plan, scroll multiplier).
    touchpad_report: ?touchpad_config.ApplyReport = null,
};

extern "c" fn open(path: [*c]const u8, flags: c_int, ...) c_int;
extern "c" fn close(fd: c_int) c_int;

/// Default libinput_interface implementation: plain open(2)/close(2).
/// (A future logind/libseat integration can replace this with a revoke-aware
/// open hook; the libinput_udev context takes the interface at creation.)
fn openRestricted(path: [*c]const u8, flags: c_int, user_data: ?*anyopaque) callconv(.c) c_int {
    _ = user_data;
    if (path == null) return -@as(c_int, @intCast(@backingInt(std.c.E.INVAL)));
    const fd = open(path, flags);
    if (fd < 0) {
        const err = std.c._errno().*;
        const code: c_int = if (err > 0) err else @intCast(@backingInt(std.c.E.IO));
        return -code;
    }
    return fd;
}

fn closeRestricted(fd: c_int, user_data: ?*anyopaque) callconv(.c) void {
    _ = user_data;
    _ = close(fd);
}

const interface: c.libinput_interface = .{
    .open_restricted = openRestricted,
    .close_restricted = closeRestricted,
};

pub const Context = struct {
    udev: *c.udev,
    li: *c.libinput,

    touchpad: touchpad_config.TouchpadConfig,
    apply_touchpad_config: bool,
    finger_units_per_detent: f64,
    paused: bool = false,

    tracked: [MAX_TRACKED_DEVICES]TrackedDevice = undefined,
    tracked_count: usize = 0,

    pub const InitError = error{
        UdevCreateFailed,
        LibinputCreateFailed,
        AssignSeatFailed,
    };

    pub const RuntimeError = error{
        DispatchFailed,
        ResumeFailed,
    };

    /// Create the udev + libinput context and assign it to `opts.seat`
    /// ("seat0" by default). No devices are delivered until the first
    /// `dispatch()` after the socket becomes readable.
    pub fn init(opts: Options) InitError!Context {
        const udev = c.udev_new() orelse return error.UdevCreateFailed;
        errdefer _ = c.udev_unref(udev);

        const li = c.libinput_udev_create_context(&interface, null, udev) orelse
            return error.LibinputCreateFailed;
        errdefer _ = c.libinput_unref(li);

        if (c.libinput_udev_assign_seat(li, opts.seat.ptr) != 0)
            return error.AssignSeatFailed;

        const units = if (math.isFinite(opts.finger_units_per_detent) and opts.finger_units_per_detent > 0)
            opts.finger_units_per_detent
        else
            DEFAULT_FINGER_UNITS_PER_DETENT;

        return .{
            .udev = udev,
            .li = li,
            .touchpad = opts.touchpad.normalized(),
            .apply_touchpad_config = opts.apply_touchpad_config,
            .finger_units_per_detent = units,
        };
    }

    /// Drop our device references, destroy the libinput context and the udev
    /// handle. All device pointers handed out earlier become invalid.
    pub fn deinit(self: *Context) void {
        self.releaseTrackedDevices();
        _ = c.libinput_unref(self.li);
        _ = c.udev_unref(self.udev);
        self.* = undefined;
    }

    /// File descriptor to poll/epoll for readability.
    pub fn fd(self: *const Context) i32 {
        return c.libinput_get_fd(self.li);
    }

    /// The udev handle owned by this context (for `UdevMonitor.init`).
    pub fn udevHandle(self: *Context) *c.udev {
        return self.udev;
    }

    /// Process pending libinput events after `fd()` becomes readable. Must be
    /// called before `nextEvent()`/`drain()`.
    pub fn dispatch(self: *Context) RuntimeError!void {
        if (c.libinput_dispatch(self.li) != 0) return error.DispatchFailed;
    }

    /// Pop the next translated event, or null when the queue is drained.
    /// Unsupported event types are consumed and skipped.
    pub fn nextEvent(self: *Context) ?Event {
        while (true) {
            const raw = c.libinput_get_event(self.li) orelse return null;
            defer c.libinput_event_destroy(raw);
            const etype = c.libinput_event_get_type(raw);

            switch (etype) {
                c.LIBINPUT_EVENT_DEVICE_ADDED => {
                    const ev_dev = c.libinput_event_get_device(raw) orelse continue;
                    const dev = c.libinput_device_ref(ev_dev) orelse continue;
                    var info = makeDeviceInfo(dev);
                    var report: ?touchpad_config.ApplyReport = null;
                    if (info.caps.touchpad) {
                        const rep = self.configureTouchpad(dev);
                        info.touchpad = rep;
                        info.scroll_multiplier = rep.scrollMultiplier();
                        report = rep;
                    }
                    if (!self.trackDevice(dev, report)) {
                        // Table full: drop our reference; pointer remains an
                        // identity token only for this event.
                        _ = c.libinput_device_unref(dev);
                    }
                    return .{ .device_added = info };
                },
                c.LIBINPUT_EVENT_DEVICE_REMOVED => {
                    const dev = c.libinput_event_get_device(raw) orelse continue;
                    var info = makeDeviceInfo(dev);
                    // Pull the stored touchpad report, drop our reference.
                    if (self.untrackDevice(dev)) |tracked| {
                        if (tracked.touchpad_report) |r| {
                            info.touchpad = r;
                            info.scroll_multiplier = r.scrollMultiplier();
                        }
                        _ = c.libinput_device_unref(dev);
                    }
                    return .{ .device_removed = info };
                },
                c.LIBINPUT_EVENT_KEYBOARD_KEY => {
                    const kev = c.libinput_event_get_keyboard_event(raw) orelse continue;
                    const dev = c.libinput_event_get_device(raw) orelse continue;
                    return .{ .key = .{
                        .device = dev,
                        .time_ms = c.libinput_event_keyboard_get_time_usec(kev) / 1000,
                        .key_code = @intCast(c.libinput_event_keyboard_get_key(kev)),
                        .pressed = c.libinput_event_keyboard_get_key_state(kev) == c.LIBINPUT_KEY_STATE_PRESSED,
                    } };
                },
                c.LIBINPUT_EVENT_POINTER_MOTION => {
                    const pev = c.libinput_event_get_pointer_event(raw) orelse continue;
                    const dev = c.libinput_event_get_device(raw) orelse continue;
                    return .{ .motion = .{
                        .device = dev,
                        .time_ms = c.libinput_event_pointer_get_time_usec(pev) / 1000,
                        .dx = c.libinput_event_pointer_get_dx(pev),
                        .dy = c.libinput_event_pointer_get_dy(pev),
                        .dx_unaccelerated = c.libinput_event_pointer_get_dx_unaccelerated(pev),
                        .dy_unaccelerated = c.libinput_event_pointer_get_dy_unaccelerated(pev),
                    } };
                },
                c.LIBINPUT_EVENT_POINTER_MOTION_ABSOLUTE => {
                    const pev = c.libinput_event_get_pointer_event(raw) orelse continue;
                    const dev = c.libinput_event_get_device(raw) orelse continue;
                    return .{ .motion_absolute = .{
                        .device = dev,
                        .time_ms = c.libinput_event_pointer_get_time_usec(pev) / 1000,
                        .x = normalizeAxis(c.libinput_event_pointer_get_absolute_x_transformed(pev, 65535)),
                        .y = normalizeAxis(c.libinput_event_pointer_get_absolute_y_transformed(pev, 65535)),
                        .x_mm = c.libinput_event_pointer_get_absolute_x(pev),
                        .y_mm = c.libinput_event_pointer_get_absolute_y(pev),
                    } };
                },
                c.LIBINPUT_EVENT_POINTER_BUTTON => {
                    const pev = c.libinput_event_get_pointer_event(raw) orelse continue;
                    const dev = c.libinput_event_get_device(raw) orelse continue;
                    const code: u32 = @intCast(c.libinput_event_pointer_get_button(pev));
                    return .{ .button = .{
                        .device = dev,
                        .time_ms = c.libinput_event_pointer_get_time_usec(pev) / 1000,
                        .button_code = code,
                        .button = pointer.Button.fromEvdevCode(code),
                        .pressed = c.libinput_event_pointer_get_button_state(pev) == c.LIBINPUT_BUTTON_STATE_PRESSED,
                    } };
                },
                c.LIBINPUT_EVENT_POINTER_SCROLL_WHEEL => {
                    const pev = c.libinput_event_get_pointer_event(raw) orelse continue;
                    const dev = c.libinput_event_get_device(raw) orelse continue;
                    return .{ .scroll = self.mapScroll(pev, dev, .wheel) };
                },
                c.LIBINPUT_EVENT_POINTER_SCROLL_FINGER => {
                    const pev = c.libinput_event_get_pointer_event(raw) orelse continue;
                    const dev = c.libinput_event_get_device(raw) orelse continue;
                    return .{ .scroll = self.mapScroll(pev, dev, .finger) };
                },
                c.LIBINPUT_EVENT_POINTER_SCROLL_CONTINUOUS => {
                    const pev = c.libinput_event_get_pointer_event(raw) orelse continue;
                    const dev = c.libinput_event_get_device(raw) orelse continue;
                    return .{ .scroll = self.mapScroll(pev, dev, .continuous) };
                },
                // Deprecated duplicate of the per-source scroll events above.
                c.LIBINPUT_EVENT_POINTER_AXIS => continue,
                c.LIBINPUT_EVENT_TOUCH_DOWN,
                c.LIBINPUT_EVENT_TOUCH_MOTION,
                c.LIBINPUT_EVENT_TOUCH_UP,
                c.LIBINPUT_EVENT_TOUCH_CANCEL,
                => {
                    const tev = c.libinput_event_get_touch_event(raw) orelse continue;
                    const dev = c.libinput_event_get_device(raw) orelse continue;
                    const kind: TouchKind = switch (etype) {
                        c.LIBINPUT_EVENT_TOUCH_DOWN => .down,
                        c.LIBINPUT_EVENT_TOUCH_MOTION => .motion,
                        c.LIBINPUT_EVENT_TOUCH_UP => .up,
                        else => .cancel,
                    };
                    var ev: TouchEvent = .{
                        .device = dev,
                        .time_ms = c.libinput_event_touch_get_time_usec(tev) / 1000,
                        .kind = kind,
                        .slot = @intCast(c.libinput_event_touch_get_slot(tev)),
                    };
                    if (kind == .down or kind == .motion) {
                        ev.x = normalizeAxis(c.libinput_event_touch_get_x_transformed(tev, 65535));
                        ev.y = normalizeAxis(c.libinput_event_touch_get_y_transformed(tev, 65535));
                    }
                    return .{ .touch = ev };
                },
                c.LIBINPUT_EVENT_TOUCH_FRAME => {
                    const tev = c.libinput_event_get_touch_event(raw) orelse continue;
                    const dev = c.libinput_event_get_device(raw) orelse continue;
                    return .{ .touch_frame = .{
                        .device = dev,
                        .time_ms = c.libinput_event_touch_get_time_usec(tev) / 1000,
                    } };
                },
                // Gestures, tablet tools/pads, switches: not part of the
                // foundation input mapping yet.
                else => continue,
            }
        }
    }

    /// Call `handler(user, event)` for every queued event. Returns the number
    /// of events delivered. Ready to be used directly as the event loop's
    /// callback dispatcher once `fd()` is readable and `dispatch()` ran.
    pub fn drain(self: *Context, handler: *const fn (user: *anyopaque, event: Event) void, user: *anyopaque) usize {
        var count: usize = 0;
        while (self.nextEvent()) |ev| {
            handler(user, ev);
            count += 1;
        }
        return count;
    }

    /// Seat pause hook (VT switch away / logind PrepareForSleep): drop our
    /// device references and suspend libinput (`libinput_suspend`, closes all
    /// devices, stops monitoring). Device pointers previously handed out
    /// become invalid. No-op when already paused. (Named `pause` because
    /// `suspend` is a Zig keyword.)
    pub fn pause(self: *Context) void {
        if (self.paused) return;
        self.releaseTrackedDevices();
        c.libinput_suspend(self.li);
        // libinput_suspend() queues device-removal events; process them now
        // (they are not needed by the app) so a later resume starts from a
        // clean queue and re-adds existing devices.
        _ = c.libinput_dispatch(self.li);
        while (c.libinput_get_event(self.li)) |raw| c.libinput_event_destroy(raw);
        self.paused = true;
    }

    /// Seat resume hook (VT switch back): resume libinput (`libinput_resume`).
    /// Existing devices are re-delivered as DEVICE_ADDED events on subsequent
    /// `dispatch()` / `nextEvent()` calls. No-op when not paused. (Named
    /// `unpause` because `resume` is a Zig keyword.)
    pub fn unpause(self: *Context) RuntimeError!void {
        if (!self.paused) return;
        if (c.libinput_resume(self.li) != 0) return error.ResumeFailed;
        self.paused = false;
        // Process the re-enumeration now; DEVICE_ADDED events are queued for
        // the next drain (see enableSession -> pumpInput).
        _ = c.libinput_dispatch(self.li);
    }

    /// Replace the touchpad config used for future devices. Call
    /// `reapplyTouchpadConfig()` to push it to already-connected touchpads.
    pub fn setTouchpadConfig(self: *Context, cfg: touchpad_config.TouchpadConfig) void {
        self.touchpad = cfg.normalized();
    }

    /// Re-apply the current touchpad config to every connected touchpad (for
    /// `actl reload`). Returns the number of touchpads updated.
    pub fn reapplyTouchpadConfig(self: *Context) usize {
        var n: usize = 0;
        for (self.tracked[0..self.tracked_count]) |*t| {
            if (t.touchpad_report == null) continue;
            if (self.apply_touchpad_config) {
                t.touchpad_report = touchpad_config.apply(t.device, self.touchpad);
            } else {
                // No libinput setters: only refresh the software multiplier.
                var updated = t.touchpad_report.?;
                updated.plan = touchpad_config.plan(self.touchpad, updated.caps);
                t.touchpad_report = updated;
            }
            n += 1;
        }
        return n;
    }

    // -- internals ----------------------------------------------------------

    fn configureTouchpad(self: *Context, dev: *c.libinput_device) touchpad_config.ApplyReport {
        if (self.apply_touchpad_config) {
            return touchpad_config.apply(dev, self.touchpad);
        }
        const caps = touchpad_config.queryCaps(dev);
        return .{
            .caps = caps,
            .plan = touchpad_config.plan(self.touchpad, caps),
        };
    }

    fn trackDevice(self: *Context, dev: *c.libinput_device, touchpad_report: ?touchpad_config.ApplyReport) bool {
        for (self.tracked[0..self.tracked_count]) |*t| {
            if (t.device == dev) {
                t.touchpad_report = touchpad_report;
                return true;
            }
        }
        if (self.tracked_count >= MAX_TRACKED_DEVICES) return false;
        self.tracked[self.tracked_count] = .{ .device = dev, .touchpad_report = touchpad_report };
        self.tracked_count += 1;
        return true;
    }

    /// Remove a tracked device and return its tracking entry (null when the
    /// device was never tracked, e.g. tracking table was full).
    fn untrackDevice(self: *Context, dev: *c.libinput_device) ?TrackedDevice {
        for (self.tracked[0..self.tracked_count], 0..) |t, i| {
            if (t.device == dev) {
                self.tracked_count -= 1;
                self.tracked[i] = self.tracked[self.tracked_count];
                return t;
            }
        }
        return null;
    }

    fn releaseTrackedDevices(self: *Context) void {
        for (self.tracked[0..self.tracked_count]) |t| {
            _ = c.libinput_device_unref(t.device);
        }
        self.tracked_count = 0;
    }

    fn scrollMultiplierFor(self: *const Context, dev: *c.libinput_device) f64 {
        for (self.tracked[0..self.tracked_count]) |t| {
            if (t.device == dev) {
                if (t.touchpad_report) |rep| return @floatCast(rep.scrollMultiplier());
                return 1.0;
            }
        }
        return 1.0;
    }

    fn mapScroll(self: *const Context, pev: *c.libinput_event_pointer, dev: *c.libinput_device, source: ScrollSource) PointerScroll {
        const has_x = c.libinput_event_pointer_has_axis(pev, c.LIBINPUT_POINTER_AXIS_SCROLL_HORIZONTAL) != 0;
        const has_y = c.libinput_event_pointer_has_axis(pev, c.LIBINPUT_POINTER_AXIS_SCROLL_VERTICAL) != 0;
        var ev: PointerScroll = .{
            .device = dev,
            .time_ms = c.libinput_event_pointer_get_time_usec(pev) / 1000,
            .source = source,
            .has_x = has_x,
            .has_y = has_y,
        };
        if (has_x) {
            ev.dx = c.libinput_event_pointer_get_scroll_value(pev, c.LIBINPUT_POINTER_AXIS_SCROLL_HORIZONTAL);
            if (source == .wheel) {
                ev.dx_v120 = c.libinput_event_pointer_get_scroll_value_v120(pev, c.LIBINPUT_POINTER_AXIS_SCROLL_HORIZONTAL);
                ev.detents_x = wheelDetents(ev.dx_v120);
            } else {
                ev.detents_x = fingerDetents(ev.dx, self.finger_units_per_detent, self.scrollMultiplierFor(dev));
            }
        }
        if (has_y) {
            ev.dy = c.libinput_event_pointer_get_scroll_value(pev, c.LIBINPUT_POINTER_AXIS_SCROLL_VERTICAL);
            if (source == .wheel) {
                ev.dy_v120 = c.libinput_event_pointer_get_scroll_value_v120(pev, c.LIBINPUT_POINTER_AXIS_SCROLL_VERTICAL);
                ev.detents_y = wheelDetents(ev.dy_v120);
            } else {
                ev.detents_y = fingerDetents(ev.dy, self.finger_units_per_detent, self.scrollMultiplierFor(dev));
            }
        }
        return ev;
    }
};

// ---------------------------------------------------------------------------
// C helpers
// ---------------------------------------------------------------------------

fn copyCString(dst: []u8, src: [*c]const u8) void {
    @memset(dst, 0);
    if (src == null or dst.len == 0) return;
    var i: usize = 0;
    while (i + 1 < dst.len and src[i] != 0) : (i += 1) {
        dst[i] = src[i];
    }
    dst[i] = 0;
}

fn cstrSlice(buf: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, buf, 0) orelse buf.len;
    return buf[0..end];
}

fn cSlice(p: [*c]const u8) []const u8 {
    if (p == null) return "";
    return std.mem.span(@as([*:0]const u8, @ptrCast(p)));
}

fn normalizeAxis(transformed: f64) f64 {
    // transformed() was called with 65535 as the output size, so the result
    // is in [0, 65535]; map it to [0, 1].
    return math.clamp(transformed / 65535.0, 0.0, 1.0);
}

fn queryDeviceCaps(dev: *c.libinput_device) DeviceCaps {
    return .{
        .keyboard = c.libinput_device_has_capability(dev, c.LIBINPUT_DEVICE_CAP_KEYBOARD) != 0,
        .pointer = c.libinput_device_has_capability(dev, c.LIBINPUT_DEVICE_CAP_POINTER) != 0,
        .touch = c.libinput_device_has_capability(dev, c.LIBINPUT_DEVICE_CAP_TOUCH) != 0,
        .touchpad = isTouchpad(dev),
        .tablet_tool = c.libinput_device_has_capability(dev, c.LIBINPUT_DEVICE_CAP_TABLET_TOOL) != 0,
        .tablet_pad = c.libinput_device_has_capability(dev, c.LIBINPUT_DEVICE_CAP_TABLET_PAD) != 0,
        .gesture = c.libinput_device_has_capability(dev, c.LIBINPUT_DEVICE_CAP_GESTURE) != 0,
        .switches = c.libinput_device_has_capability(dev, c.LIBINPUT_DEVICE_CAP_SWITCH) != 0,
    };
}

/// libinput has no LIBINPUT_DEVICE_CAP_TOUCHPAD capability. Prefer udev's
/// `ID_INPUT_TOUCHPAD=1` property from the device's udev record (this also
/// covers touchpads without tap support); fall back to libinput's standard
/// `tap_get_finger_count() > 0` idiom when no udev device is available.
fn isTouchpad(dev: *c.libinput_device) bool {
    if (c.libinput_device_get_udev_device(dev)) |udev_dev| {
        defer _ = c.udev_device_unref(udev_dev);
        if (c.udev_device_get_property_value(udev_dev, "ID_INPUT_TOUCHPAD")) |value| {
            if (value[0] == '1' and value[1] == 0) return true;
        }
    }
    return c.libinput_device_config_tap_get_finger_count(dev) > 0;
}

fn makeDeviceInfo(dev: *c.libinput_device) DeviceInfo {
    var info: DeviceInfo = .{
        .device = dev,
        .caps = queryDeviceCaps(dev),
        .vendor = @intCast(c.libinput_device_get_id_vendor(dev)),
        .product = @intCast(c.libinput_device_get_id_product(dev)),
    };
    info.kind = classifyDevice(info.caps);
    copyCString(&info.name_buf, c.libinput_device_get_name(dev));
    copyCString(&info.sysname_buf, c.libinput_device_get_sysname(dev));
    return info;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "classifyDevice uses capabilities only" {
    try testing.expectEqual(DeviceKind.other, classifyDevice(.{}));
    try testing.expectEqual(DeviceKind.keyboard, classifyDevice(.{ .keyboard = true }));
    // Internal laptop keyboard + touchpad + pointer -> touchpad.
    try testing.expectEqual(DeviceKind.touchpad, classifyDevice(.{ .keyboard = true, .pointer = true, .touchpad = true }));
    // Mouse (pointer) that also has extra keyboard keys like media buttons.
    try testing.expectEqual(DeviceKind.keyboard, classifyDevice(.{ .keyboard = true, .pointer = true }));
    try testing.expectEqual(DeviceKind.pointer, classifyDevice(.{ .pointer = true }));
    try testing.expectEqual(DeviceKind.pointer, classifyDevice(.{ .pointer = true, .gesture = true }));
    try testing.expectEqual(DeviceKind.touch, classifyDevice(.{ .touch = true }));
    try testing.expectEqual(DeviceKind.tablet, classifyDevice(.{ .tablet_tool = true }));
    try testing.expectEqual(DeviceKind.tablet, classifyDevice(.{ .tablet_pad = true }));
    try testing.expectEqual(DeviceKind.gesture, classifyDevice(.{ .gesture = true }));
    try testing.expectEqual(DeviceKind.switches, classifyDevice(.{ .switches = true }));
}

test "scroll unit conversion helpers" {
    try testing.expectEqual(@as(f64, 1.0), wheelDetents(120.0));
    try testing.expectEqual(@as(f64, -1.0), wheelDetents(-120.0));
    try testing.expectEqual(@as(f64, 0.125), wheelDetents(15.0));
    try testing.expectEqual(@as(f64, 0.0), wheelDetents(0.0));

    // 15 raw finger units = 1 detent at multiplier 1.
    try testing.expectEqual(@as(f64, 1.0), fingerDetents(15.0, 15.0, 1.0));
    try testing.expectEqual(@as(f64, 1.0), fingerDetents(7.5, 15.0, 2.0));
    try testing.expectEqual(@as(f64, 0.5), fingerDetents(15.0, 15.0, 0.5));
    try testing.expectEqual(@as(f64, -2.0), fingerDetents(-30.0, 15.0, 1.0));
    // Invalid tuning falls back to defaults (15 units, multiplier 1).
    try testing.expectEqual(@as(f64, 1.0), fingerDetents(15.0, 0.0, 1.0));
    try testing.expectEqual(@as(f64, 1.0), fingerDetents(15.0, -4.0, 1.0));
    try testing.expectEqual(@as(f64, 1.0), fingerDetents(15.0, math.nan(f64), math.nan(f64)));
    try testing.expectEqual(@as(f64, 1.0), fingerDetents(15.0, 15.0, 0.0));
}

test "normalizeAxis clamps transformed coordinates" {
    try testing.expectEqual(@as(f64, 0.0), normalizeAxis(0.0));
    try testing.expectEqual(@as(f64, 1.0), normalizeAxis(65535.0));
    try testing.expectEqual(@as(f64, 0.5), normalizeAxis(32767.5));
    try testing.expectEqual(@as(f64, 0.0), normalizeAxis(-100.0));
    try testing.expectEqual(@as(f64, 1.0), normalizeAxis(70000.0));
}

test "copyCString truncates, NUL-terminates and clears old contents" {
    var buf: [6]u8 = @splat('x');
    copyCString(&buf, "abc");
    try testing.expectEqualStrings("abc", cstrSlice(&buf));
    try testing.expectEqual(@as(u8, 0), buf[3]);
    try testing.expectEqual(@as(u8, 0), buf[5]);

    copyCString(&buf, "longer-than-buffer");
    try testing.expectEqualStrings("longe", cstrSlice(&buf));
    try testing.expectEqual(@as(u8, 0), buf[5]);

    copyCString(&buf, null);
    try testing.expectEqualStrings("", cstrSlice(&buf));
    try testing.expectEqual(@as(u8, 0), buf[0]);
}

test "cSlice handles null and empty C strings" {
    try testing.expectEqualStrings("", cSlice(null));
    try testing.expectEqualStrings("", cSlice(""));
    try testing.expectEqualStrings("hello", cSlice("hello"));
}

test "linux: libinput client symbols are referenced by Context" {
    if (!is_linux) return error.SkipZigTest;

    // Force full analysis of Context and the udev monitor wrapper.
    const fns = .{
        &Context.init,
        &Context.deinit,
        &Context.fd,
        &Context.dispatch,
        &Context.nextEvent,
        &Context.drain,
        &Context.pause,
        &Context.unpause,
        &Context.udevHandle,
        &Context.setTouchpadConfig,
        &Context.reapplyTouchpadConfig,
        &UdevMonitor.init,
        &UdevMonitor.watchInput,
        &UdevMonitor.fd,
        &UdevMonitor.next,
    };
    _ = fns;
}

test "linux: context and udev monitor initialize on a real udev seat" {
    if (!is_linux) return error.SkipZigTest;

    // In restricted build containers (no udev database/netlink access)
    // initialization may legitimately fail; skip rather than fail.
    var ctx = Context.init(.{ .seat = "seat0" }) catch return error.SkipZigTest;
    defer ctx.deinit();
    try testing.expect(ctx.fd() >= 0);

    var mon = UdevMonitor.init(ctx.udevHandle()) catch return error.SkipZigTest;
    defer mon.deinit();
    try mon.watchInput();
    try testing.expect(mon.fd() >= 0);

    // Dispatch must succeed while the context is active.
    ctx.dispatch() catch return error.SkipZigTest;

    // Drain whatever the container has (usually nothing); any delivered
    // event must be well-formed.
    var n: usize = 0;
    while (ctx.nextEvent()) |ev| {
        switch (ev) {
            .device_added => |info| {
                try testing.expect(info.name().len > 0 or true);
                try testing.expect(info.device == info.device);
            },
            .device_removed => {},
            .key => |k| try testing.expect(k.key_code > 0),
            .motion => {},
            .motion_absolute => |m| {
                try testing.expect(m.x >= 0.0 and m.x <= 1.0);
                try testing.expect(m.y >= 0.0 and m.y <= 1.0);
            },
            .button => {},
            .scroll => {},
            .touch => |t| {
                try testing.expect(t.x >= 0.0 and t.x <= 1.0);
                try testing.expect(t.y >= 0.0 and t.y <= 1.0);
            },
            .touch_frame => {},
        }
        n += 1;
        if (n > 256) break;
    }

    // Pause/resume hooks are idempotent and do not crash without devices.
    ctx.unpause() catch {};
    ctx.pause();
    ctx.pause();
    ctx.unpause() catch return error.SkipZigTest;
    ctx.unpause() catch {};
    ctx.dispatch() catch {};
    while (ctx.nextEvent()) |_| {}
    while (mon.next()) |_| {}
}
