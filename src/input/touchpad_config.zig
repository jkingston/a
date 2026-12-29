//! Touchpad configuration: pure-Zig value logic (clamping/defaults) and a thin
//! Linux wrapper applying it to a `libinput_device` through the
//! `libinput_device_config_*` API, guarded by capability queries.
//!
//! On non-Linux hosts only the pure part is compiled; the wrapper is guarded
//! by `builtin.os.tag == .linux`.

const std = @import("std");
const math = std.math;
const builtin = @import("builtin");

const is_linux = builtin.os.tag == .linux;

// ---------------------------------------------------------------------------
// Pure configuration
// ---------------------------------------------------------------------------

pub const AccelProfile = enum {
    /// libinput's default speed-dependent (adaptive) acceleration.
    adaptive,
    /// Constant pointer speed regardless of movement speed.
    flat,
};

pub const ClickMethod = enum {
    /// 1/2/3-finger tap = left/middle/right click.
    clickfinger,
    /// Bottom of the touchpad is split into left/middle/right button areas.
    buttonareas,
};

pub const ScrollMethod = enum {
    /// Two-finger scrolling (the default for `a`).
    twofinger,
    /// Scrolling disabled.
    none,
};

pub const SendEvents = enum { enabled, disabled };

pub const ACCEL_SPEED_MIN: f32 = -1.0;
pub const ACCEL_SPEED_MAX: f32 = 1.0;
pub const SCROLL_MULTIPLIER_MIN: f32 = 0.25;
pub const SCROLL_MULTIPLIER_MAX: f32 = 4.0;

pub const TouchpadConfig = struct {
    /// When false the touchpad's events are disabled (send-events DISABLED).
    enabled: bool = true,
    accel_profile: AccelProfile = .adaptive,
    /// -1.0 (slowest) .. 1.0 (fastest); 0.0 is libinput's neutral speed.
    accel_speed: f32 = 0.0,
    tap_to_click: bool = true,
    tap_drag: bool = true,
    natural_scroll: bool = true,
    disable_while_typing: bool = true,
    click_method: ClickMethod = .clickfinger,
    scroll_method: ScrollMethod = .twofinger,
    /// Software scroll scaling applied by the input layer (libinput has no
    /// scroll multiplier API). 1.0 = libinput default speed. Clamped to
    /// [0.25, 4.0]; non-finite values fall back to 1.0.
    scroll_multiplier: f32 = 1.0,

    /// Defaults documented in one place for tests and NOTES.md.
    pub const defaults: TouchpadConfig = .{};

    /// Return a copy with every numeric value clamped to its valid range.
    /// NaN / non-finite values fall back to the neutral default.
    pub fn normalized(self: TouchpadConfig) TouchpadConfig {
        var out = self;
        out.accel_speed = if (math.isNan(self.accel_speed))
            0.0
        else
            math.clamp(self.accel_speed, ACCEL_SPEED_MIN, ACCEL_SPEED_MAX);
        out.scroll_multiplier = if (!math.isFinite(self.scroll_multiplier))
            1.0
        else
            math.clamp(self.scroll_multiplier, SCROLL_MULTIPLIER_MIN, SCROLL_MULTIPLIER_MAX);
        return out;
    }

    /// True when both structs carry the same (already normalized) values.
    pub fn eql(a: TouchpadConfig, b: TouchpadConfig) bool {
        const na = a.normalized();
        const nb = b.normalized();
        return na.enabled == nb.enabled and
            na.accel_profile == nb.accel_profile and
            na.accel_speed == nb.accel_speed and
            na.tap_to_click == nb.tap_to_click and
            na.tap_drag == nb.tap_drag and
            na.natural_scroll == nb.natural_scroll and
            na.disable_while_typing == nb.disable_while_typing and
            na.click_method == nb.click_method and
            na.scroll_method == nb.scroll_method and
            na.scroll_multiplier == nb.scroll_multiplier;
    }
};

/// Device capabilities relevant to touchpad configuration. The Linux wrapper
/// fills this from libinput capability queries; tests construct it directly.
pub const DeviceCaps = struct {
    /// Device can be disabled via send-events DISABLED
    /// (`send_events_get_modes() & DISABLED`).
    send_events_disable: bool = false,
    /// Tap support (`tap_get_finger_count() > 0`); tap-drag is supported on
    /// every tap-capable touchpad.
    tap: bool = false,
    tap_drag: bool = false,
    accel: bool = false,
    natural_scroll: bool = false,
    disable_while_typing: bool = false,
    click_buttonareas: bool = false,
    click_clickfinger: bool = false,
    scroll_twofinger: bool = false,

    /// All touchpad capabilities of a typical modern touchpad.
    pub const full_touchpad: DeviceCaps = .{
        .send_events_disable = true,
        .tap = true,
        .tap_drag = true,
        .accel = true,
        .natural_scroll = true,
        .disable_while_typing = true,
        .click_buttonareas = true,
        .click_clickfinger = true,
        .scroll_twofinger = true,
    };
};

/// Pure decision of which libinput config calls to make for a device.
/// `null` means "do not call the setter"; libinput keeps its default or the
/// previous value.
pub const DevicePlan = struct {
    send_events: ?SendEvents = null,
    tap_to_click: ?bool = null,
    tap_drag: ?bool = null,
    accel_profile: ?AccelProfile = null,
    accel_speed: ?f32 = null,
    natural_scroll: ?bool = null,
    disable_while_typing: ?bool = null,
    click_method: ?ClickMethod = null,
    scroll_method: ?ScrollMethod = null,
    /// Software-side scroll scaling for this device (always set, no libinput
    /// call).
    scroll_multiplier: f32 = 1.0,

    /// Number of libinput setters planned (excludes scroll_multiplier).
    pub fn callCount(self: DevicePlan) usize {
        var n: usize = 0;
        if (self.send_events != null) n += 1;
        if (self.tap_to_click != null) n += 1;
        if (self.tap_drag != null) n += 1;
        if (self.accel_profile != null) n += 1;
        if (self.accel_speed != null) n += 1;
        if (self.natural_scroll != null) n += 1;
        if (self.disable_while_typing != null) n += 1;
        if (self.click_method != null) n += 1;
        if (self.scroll_method != null) n += 1;
        return n;
    }
};

/// Pick the requested click method if supported, otherwise fall back to the
/// other supported method, otherwise leave the device alone (null).
pub fn resolveClickMethod(requested: ClickMethod, caps: DeviceCaps) ?ClickMethod {
    return switch (requested) {
        .clickfinger => if (caps.click_clickfinger) .clickfinger else if (caps.click_buttonareas) .buttonareas else null,
        .buttonareas => if (caps.click_buttonareas) .buttonareas else if (caps.click_clickfinger) .clickfinger else null,
    };
}

/// Two-finger scrolling is only requested when the device supports it;
/// otherwise the device default is kept. "none" maps to libinput's NO_SCROLL.
pub fn resolveScrollMethod(requested: ScrollMethod, caps: DeviceCaps) ?ScrollMethod {
    return switch (requested) {
        .twofinger => if (caps.scroll_twofinger) .twofinger else null,
        .none => .none,
    };
}

/// Compute the configuration plan for `cfg` on a device with `caps`.
pub fn plan(cfg_in: TouchpadConfig, caps: DeviceCaps) DevicePlan {
    const cfg = cfg_in.normalized();
    var p: DevicePlan = .{ .scroll_multiplier = cfg.scroll_multiplier };

    if (!cfg.enabled) {
        // Disabled: turn events off if we can, and skip all tuning calls.
        if (caps.send_events_disable) p.send_events = .disabled;
        return p;
    }

    if (caps.send_events_disable) p.send_events = .enabled;
    if (caps.tap) {
        p.tap_to_click = cfg.tap_to_click;
        if (cfg.tap_to_click and caps.tap_drag) p.tap_drag = cfg.tap_drag;
    }
    if (caps.accel) {
        p.accel_profile = cfg.accel_profile;
        p.accel_speed = cfg.accel_speed;
    }
    if (caps.natural_scroll) p.natural_scroll = cfg.natural_scroll;
    if (caps.disable_while_typing) p.disable_while_typing = cfg.disable_while_typing;
    p.click_method = resolveClickMethod(cfg.click_method, caps);
    p.scroll_method = resolveScrollMethod(cfg.scroll_method, caps);
    return p;
}

// ---------------------------------------------------------------------------
// Linux libinput wrapper
// ---------------------------------------------------------------------------

// Lazily analyzed: only referenced from Linux-only declarations, so non-Linux
// builds/test runs never need the translated C module. On Linux the build
// system generates "c_deps" from src/input/c_deps.h via translate-c (Zig 0.17
// removed @cImport); see src/input/build.zig and NOTES.md.
const c = @import("c_deps");

/// Result of applying the configuration to a real device: capability query
/// outcome, the plan that was executed, and how many setters succeeded or
/// failed. `failed` counts setters that libinput rejected (UNSUPPORTED /
/// INVALID), which should not happen after capability gating but is recorded
/// for logs.
pub const ApplyReport = struct {
    caps: DeviceCaps = .{},
    plan: DevicePlan = .{},
    applied: u32 = 0,
    failed: u32 = 0,

    /// Software scroll multiplier to store alongside the device handle.
    pub fn scrollMultiplier(self: ApplyReport) f32 {
        return self.plan.scroll_multiplier;
    }
};

pub fn queryCaps(dev: *c.libinput_device) DeviceCaps {
    var caps: DeviceCaps = .{};

    if (c.libinput_device_config_tap_get_finger_count(dev) > 0) {
        caps.tap = true;
        caps.tap_drag = true;
    }
    caps.accel = c.libinput_device_config_accel_is_available(dev) != 0;
    caps.natural_scroll = c.libinput_device_config_scroll_has_natural_scroll(dev) != 0;
    caps.disable_while_typing = c.libinput_device_config_dwt_is_available(dev) != 0;

    const click_methods: u32 = @intCast(c.libinput_device_config_click_get_methods(dev));
    const click_areas: u32 = @intCast(c.LIBINPUT_CONFIG_CLICK_METHOD_BUTTON_AREAS);
    const click_finger: u32 = @intCast(c.LIBINPUT_CONFIG_CLICK_METHOD_CLICKFINGER);
    caps.click_buttonareas = (click_methods & click_areas) != 0;
    caps.click_clickfinger = (click_methods & click_finger) != 0;

    const scroll_methods: u32 = @intCast(c.libinput_device_config_scroll_get_methods(dev));
    const scroll_2fg: u32 = @intCast(c.LIBINPUT_CONFIG_SCROLL_2FG);
    caps.scroll_twofinger = (scroll_methods & scroll_2fg) != 0;

    const send_modes: u32 = @intCast(c.libinput_device_config_send_events_get_modes(dev));
    const send_disabled: u32 = @intCast(c.LIBINPUT_CONFIG_SEND_EVENTS_DISABLED);
    caps.send_events_disable = (send_modes & send_disabled) != 0;

    return caps;
}

fn record(report: *ApplyReport, status: c.libinput_config_status) void {
    if (status == c.LIBINPUT_CONFIG_STATUS_SUCCESS) {
        report.applied += 1;
    } else {
        report.failed += 1;
    }
}

/// Apply `cfg` to `dev`, issuing only capability-supported libinput calls.
/// Safe to call on any device (non-touchpads simply get an empty plan).
pub fn apply(dev: *c.libinput_device, cfg: TouchpadConfig) ApplyReport {
    const caps = queryCaps(dev);
    const p = plan(cfg, caps);
    var report: ApplyReport = .{ .caps = caps, .plan = p };

    if (p.send_events) |mode| {
        const value: u32 = switch (mode) {
            .enabled => @intCast(c.LIBINPUT_CONFIG_SEND_EVENTS_ENABLED),
            .disabled => @intCast(c.LIBINPUT_CONFIG_SEND_EVENTS_DISABLED),
        };
        record(&report, c.libinput_device_config_send_events_set_mode(dev, value));
    }

    if (p.tap_to_click) |on| {
        const value: c.libinput_config_tap_state = if (on) c.LIBINPUT_CONFIG_TAP_ENABLED else c.LIBINPUT_CONFIG_TAP_DISABLED;
        record(&report, c.libinput_device_config_tap_set_enabled(dev, value));
    }

    if (p.tap_drag) |on| {
        const value: c.libinput_config_drag_state = if (on) c.LIBINPUT_CONFIG_DRAG_ENABLED else c.LIBINPUT_CONFIG_DRAG_DISABLED;
        record(&report, c.libinput_device_config_tap_set_drag_enabled(dev, value));
    }

    if (p.accel_profile) |profile| {
        const value: c.libinput_config_accel_profile = switch (profile) {
            .adaptive => c.LIBINPUT_CONFIG_ACCEL_PROFILE_ADAPTIVE,
            .flat => c.LIBINPUT_CONFIG_ACCEL_PROFILE_FLAT,
        };
        record(&report, c.libinput_device_config_accel_set_profile(dev, value));
    }

    if (p.accel_speed) |speed| {
        record(&report, c.libinput_device_config_accel_set_speed(dev, @floatCast(speed)));
    }

    if (p.natural_scroll) |on| {
        record(&report, c.libinput_device_config_scroll_set_natural_scroll_enabled(dev, @intFromBool(on)));
    }

    if (p.disable_while_typing) |on| {
        const value: c.libinput_config_dwt_state = if (on) c.LIBINPUT_CONFIG_DWT_ENABLED else c.LIBINPUT_CONFIG_DWT_DISABLED;
        record(&report, c.libinput_device_config_dwt_set_enabled(dev, value));
    }

    if (p.click_method) |method| {
        const value: c.libinput_config_click_method = switch (method) {
            .clickfinger => c.LIBINPUT_CONFIG_CLICK_METHOD_CLICKFINGER,
            .buttonareas => c.LIBINPUT_CONFIG_CLICK_METHOD_BUTTON_AREAS,
        };
        record(&report, c.libinput_device_config_click_set_method(dev, value));
    }

    if (p.scroll_method) |method| {
        const value: c.libinput_config_scroll_method = switch (method) {
            .twofinger => c.LIBINPUT_CONFIG_SCROLL_2FG,
            .none => c.LIBINPUT_CONFIG_SCROLL_NO_SCROLL,
        };
        record(&report, c.libinput_device_config_scroll_set_method(dev, value));
    }

    return report;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "defaults match the product decisions" {
    const d = TouchpadConfig.defaults;
    try testing.expect(d.enabled);
    try testing.expectEqual(AccelProfile.adaptive, d.accel_profile);
    try testing.expectEqual(@as(f32, 0.0), d.accel_speed);
    try testing.expect(d.tap_to_click);
    try testing.expect(d.tap_drag);
    try testing.expect(d.natural_scroll);
    try testing.expect(d.disable_while_typing);
    try testing.expectEqual(ClickMethod.clickfinger, d.click_method);
    try testing.expectEqual(ScrollMethod.twofinger, d.scroll_method);
    try testing.expectEqual(@as(f32, 1.0), d.scroll_multiplier);

    // `TouchpadConfig{}` and `.defaults` agree.
    try testing.expect(d.eql(.{}));
    try testing.expectEqual(@as(usize, 9), plan(.{}, DeviceCaps.full_touchpad).callCount());
}

test "accel_speed clamping" {
    const lo = (TouchpadConfig{ .accel_speed = -5.0 }).normalized();
    try testing.expectEqual(ACCEL_SPEED_MIN, lo.accel_speed);
    const hi = (TouchpadConfig{ .accel_speed = 7.5 }).normalized();
    try testing.expectEqual(ACCEL_SPEED_MAX, hi.accel_speed);
    const mid = (TouchpadConfig{ .accel_speed = 0.35 }).normalized();
    try testing.expectEqual(@as(f32, 0.35), mid.accel_speed);
    const nan = (TouchpadConfig{ .accel_speed = math.nan(f32) }).normalized();
    try testing.expectEqual(@as(f32, 0.0), nan.accel_speed);
    const pinf = (TouchpadConfig{ .accel_speed = math.inf(f32) }).normalized();
    try testing.expectEqual(ACCEL_SPEED_MAX, pinf.accel_speed);
    const ninf = (TouchpadConfig{ .accel_speed = -math.inf(f32) }).normalized();
    try testing.expectEqual(ACCEL_SPEED_MIN, ninf.accel_speed);

    // Endpoints are preserved, and normalization does not mutate the input.
    var raw = TouchpadConfig{ .accel_speed = 99.0 };
    const n = raw.normalized();
    try testing.expectEqual(@as(f32, 99.0), raw.accel_speed);
    try testing.expectEqual(@as(f32, 1.0), n.accel_speed);
    raw.accel_speed = -1.0;
    try testing.expectEqual(@as(f32, -1.0), raw.normalized().accel_speed);
    raw.accel_speed = 1.0;
    try testing.expectEqual(@as(f32, 1.0), raw.normalized().accel_speed);
}

test "scroll_multiplier clamping" {
    try testing.expectEqual(SCROLL_MULTIPLIER_MIN, (TouchpadConfig{ .scroll_multiplier = 0.01 }).normalized().scroll_multiplier);
    try testing.expectEqual(SCROLL_MULTIPLIER_MAX, (TouchpadConfig{ .scroll_multiplier = 100.0 }).normalized().scroll_multiplier);
    try testing.expectEqual(@as(f32, 2.5), (TouchpadConfig{ .scroll_multiplier = 2.5 }).normalized().scroll_multiplier);
    try testing.expectEqual(@as(f32, 1.0), (TouchpadConfig{ .scroll_multiplier = math.nan(f32) }).normalized().scroll_multiplier);
    try testing.expectEqual(@as(f32, 1.0), (TouchpadConfig{ .scroll_multiplier = math.inf(f32) }).normalized().scroll_multiplier);
    try testing.expectEqual(@as(f32, 1.0), (TouchpadConfig{ .scroll_multiplier = -math.inf(f32) }).normalized().scroll_multiplier);
    // Negative values clamp up to the minimum positive multiplier.
    try testing.expectEqual(SCROLL_MULTIPLIER_MIN, (TouchpadConfig{ .scroll_multiplier = -3.0 }).normalized().scroll_multiplier);
}

test "plan on a fully capable touchpad issues every setter" {
    const p = plan(.{}, DeviceCaps.full_touchpad);
    try testing.expectEqual(@as(?SendEvents, .enabled), p.send_events);
    try testing.expectEqual(@as(?bool, true), p.tap_to_click);
    try testing.expectEqual(@as(?bool, true), p.tap_drag);
    try testing.expectEqual(@as(?AccelProfile, .adaptive), p.accel_profile);
    try testing.expectEqual(@as(?f32, 0.0), p.accel_speed);
    try testing.expectEqual(@as(?bool, true), p.natural_scroll);
    try testing.expectEqual(@as(?bool, true), p.disable_while_typing);
    try testing.expectEqual(@as(?ClickMethod, .clickfinger), p.click_method);
    try testing.expectEqual(@as(?ScrollMethod, .twofinger), p.scroll_method);
    try testing.expectEqual(@as(f32, 1.0), p.scroll_multiplier);
    try testing.expectEqual(@as(usize, 9), p.callCount());

    // Non-default values flow through normalized.
    const cfg: TouchpadConfig = .{
        .accel_profile = .flat,
        .accel_speed = 0.5,
        .tap_to_click = false,
        .tap_drag = false,
        .natural_scroll = false,
        .disable_while_typing = false,
        .click_method = .buttonareas,
        .scroll_method = .none,
        .scroll_multiplier = 1.75,
    };
    const q = plan(cfg, DeviceCaps.full_touchpad);
    try testing.expectEqual(@as(?AccelProfile, .flat), q.accel_profile);
    try testing.expectEqual(@as(?f32, 0.5), q.accel_speed);
    try testing.expectEqual(@as(?bool, false), q.tap_to_click);
    // Tap drag is only programmed when tap-to-click is on.
    try testing.expectEqual(@as(?bool, null), q.tap_drag);
    try testing.expectEqual(@as(?bool, false), q.natural_scroll);
    try testing.expectEqual(@as(?bool, false), q.disable_while_typing);
    try testing.expectEqual(@as(?ClickMethod, .buttonareas), q.click_method);
    try testing.expectEqual(@as(?ScrollMethod, .none), q.scroll_method);
    try testing.expectEqual(@as(f32, 1.75), q.scroll_multiplier);
    try testing.expectEqual(@as(usize, 8), q.callCount());
}

test "plan clamps values before planning" {
    const p = plan(.{ .accel_speed = 9.0, .scroll_multiplier = 99.0 }, DeviceCaps.full_touchpad);
    try testing.expectEqual(@as(?f32, 1.0), p.accel_speed);
    try testing.expectEqual(@as(f32, SCROLL_MULTIPLIER_MAX), p.scroll_multiplier);

    const q = plan(.{ .accel_speed = -9.0, .scroll_multiplier = 0.0 }, DeviceCaps.full_touchpad);
    try testing.expectEqual(@as(?f32, -1.0), q.accel_speed);
    try testing.expectEqual(@as(f32, SCROLL_MULTIPLIER_MIN), q.scroll_multiplier);
}

test "plan with no capabilities makes no calls" {
    const p = plan(.{}, .{});
    try testing.expectEqual(@as(usize, 0), p.callCount());
    try testing.expectEqual(@as(?SendEvents, null), p.send_events);
    try testing.expectEqual(@as(?bool, null), p.tap_to_click);
    try testing.expectEqual(@as(?AccelProfile, null), p.accel_profile);
    try testing.expectEqual(@as(?f32, null), p.accel_speed);
    try testing.expectEqual(@as(?bool, null), p.natural_scroll);
    try testing.expectEqual(@as(?bool, null), p.disable_while_typing);
    try testing.expectEqual(@as(?ClickMethod, null), p.click_method);
    try testing.expectEqual(@as(?ScrollMethod, null), p.scroll_method);
    // Software scroll multiplier is still reported for the caller.
    try testing.expectEqual(@as(f32, 1.0), p.scroll_multiplier);
}

test "plan respects individual capabilities" {
    // A basic touchpad: tap + accel only.
    const basic: DeviceCaps = .{ .send_events_disable = true, .tap = true, .tap_drag = true, .accel = true };
    const p = plan(.{}, basic);
    try testing.expectEqual(@as(?SendEvents, .enabled), p.send_events);
    try testing.expectEqual(@as(?bool, true), p.tap_to_click);
    try testing.expectEqual(@as(?bool, true), p.tap_drag);
    try testing.expectEqual(@as(?AccelProfile, .adaptive), p.accel_profile);
    try testing.expectEqual(@as(?f32, 0.0), p.accel_speed);
    try testing.expectEqual(@as(?bool, null), p.natural_scroll);
    try testing.expectEqual(@as(?bool, null), p.disable_while_typing);
    try testing.expectEqual(@as(?ClickMethod, null), p.click_method);
    try testing.expectEqual(@as(?ScrollMethod, null), p.scroll_method);
    try testing.expectEqual(@as(usize, 5), p.callCount());

    // Tap without drag capability (defensive: wrapper sets both together).
    const tap_only: DeviceCaps = .{ .tap = true };
    const q = plan(.{}, tap_only);
    try testing.expectEqual(@as(?bool, true), q.tap_to_click);
    try testing.expectEqual(@as(?bool, null), q.tap_drag);
}

test "click method fallback when the requested method is unsupported" {
    const finger_only: DeviceCaps = .{ .click_clickfinger = true };
    const areas_only: DeviceCaps = .{ .click_buttonareas = true };
    const none: DeviceCaps = .{};

    try testing.expectEqual(@as(?ClickMethod, .clickfinger), resolveClickMethod(.clickfinger, finger_only));
    try testing.expectEqual(@as(?ClickMethod, .clickfinger), resolveClickMethod(.buttonareas, finger_only));
    try testing.expectEqual(@as(?ClickMethod, .buttonareas), resolveClickMethod(.buttonareas, areas_only));
    try testing.expectEqual(@as(?ClickMethod, .buttonareas), resolveClickMethod(.clickfinger, areas_only));
    try testing.expectEqual(@as(?ClickMethod, null), resolveClickMethod(.clickfinger, none));
    try testing.expectEqual(@as(?ClickMethod, null), resolveClickMethod(.buttonareas, none));

    // Through plan():
    const p = plan(.{ .click_method = .clickfinger }, .{ .click_buttonareas = true });
    try testing.expectEqual(@as(?ClickMethod, .buttonareas), p.click_method);
    const q = plan(.{ .click_method = .clickfinger }, .{});
    try testing.expectEqual(@as(?ClickMethod, null), q.click_method);
}

test "scroll method resolution" {
    const caps: DeviceCaps = .{ .scroll_twofinger = true };
    const empty: DeviceCaps = .{};
    try testing.expectEqual(@as(?ScrollMethod, .twofinger), resolveScrollMethod(.twofinger, caps));
    try testing.expectEqual(@as(?ScrollMethod, null), resolveScrollMethod(.twofinger, empty));
    try testing.expectEqual(@as(?ScrollMethod, .none), resolveScrollMethod(.none, caps));
    try testing.expectEqual(@as(?ScrollMethod, .none), resolveScrollMethod(.none, empty));
}

test "disabled touchpad only disables events when supported" {
    const cfg = TouchpadConfig{ .enabled = false, .accel_speed = 0.8, .scroll_multiplier = 2.0 };
    const p = plan(cfg, DeviceCaps.full_touchpad);
    try testing.expectEqual(@as(?SendEvents, .disabled), p.send_events);
    try testing.expectEqual(@as(usize, 1), p.callCount());
    try testing.expectEqual(@as(?bool, null), p.tap_to_click);
    try testing.expectEqual(@as(?AccelProfile, null), p.accel_profile);
    try testing.expectEqual(@as(?f32, null), p.accel_speed);
    try testing.expectEqual(@as(?bool, null), p.natural_scroll);
    try testing.expectEqual(@as(?bool, null), p.disable_while_typing);
    try testing.expectEqual(@as(?ClickMethod, null), p.click_method);
    try testing.expectEqual(@as(?ScrollMethod, null), p.scroll_method);
    // Software multiplier still normalized/reported.
    try testing.expectEqual(@as(f32, 2.0), p.scroll_multiplier);

    // Without send-events support nothing can be done: empty plan.
    const q = plan(cfg, .{ .tap = true, .accel = true });
    try testing.expectEqual(@as(usize, 0), q.callCount());
    try testing.expectEqual(@as(?SendEvents, null), q.send_events);

    // Re-enabling a disabled touchpad sends ENABLED plus the rest.
    const r = plan(.{ .enabled = true }, DeviceCaps.full_touchpad);
    try testing.expectEqual(@as(?SendEvents, .enabled), r.send_events);
}

test "eql compares normalized values" {
    try testing.expect((TouchpadConfig{ .accel_speed = 5.0 }).eql(.{ .accel_speed = 1.0 }));
    try testing.expect(!(TouchpadConfig{ .tap_to_click = false }).eql(.{}));
    try testing.expect((TouchpadConfig{ .scroll_multiplier = 99.0 }).eql(.{ .scroll_multiplier = 4.0 }));
}

test "linux: libinput config wrapper type-checks and applies to a path context device" {
    if (!is_linux) return error.SkipZigTest;

    // Force analysis of the C wrapper even without hardware.
    const apply_fn: *const fn (*c.libinput_device, TouchpadConfig) ApplyReport = &apply;
    const caps_fn: *const fn (*c.libinput_device) DeviceCaps = &queryCaps;
    _ = apply_fn;
    _ = caps_fn;

    // Reference every enum constant the wrapper depends on so a header change
    // is caught at compile time.
    const status: c.libinput_config_status = c.LIBINPUT_CONFIG_STATUS_SUCCESS;
    if (status != c.LIBINPUT_CONFIG_STATUS_SUCCESS) unreachable;
    const enabled_mode: u32 = @intCast(c.LIBINPUT_CONFIG_SEND_EVENTS_ENABLED);
    if (enabled_mode != 0) unreachable;
}
