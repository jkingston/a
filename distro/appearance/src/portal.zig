//! Deferred: XDG desktop portal backend for `mode = "auto"` and live
//! system-theme changes.
//!
//! This pass intentionally ships **no** D-Bus code and no D-Bus linkage. What
//! exists today:
//!   - `mode = "light" | "dark"` are explicit and applied immediately.
//!   - `mode = "auto"` resolves from the local clock schedule in clock.zig
//!     (light 07:00-19:00, dark otherwise), re-evaluated on every `apply`.
//!   - `appearance` never talks to a session bus, so it also works on a bare
//!     console (tty1) with no desktop session.
//!
//! Planned portal integration (next pass, when a desktop session is present):
//!
//!   1. Read the system colour preference from the XDG desktop portal:
//!        bus name:    org.freedesktop.portal.Desktop
//!        object path: /org/freedesktop/portal/desktop
//!        interface:   org.freedesktop.portal.Settings
//!        method:      ReadOne("org.freedesktop.appearance", "color-scheme")
//!        result:      variant u32: 0 = no preference, 1 = prefer dark,
//!                     2 = prefer light. Other values are treated as "no
//!                     preference" and fall back to the clock schedule.
//!      Wire call shape (for the future implementation):
//!        busctl --user call org.freedesktop.portal.Desktop \
//!          /org/freedesktop/portal/desktop org.freedesktop.portal.Settings \
//!          ReadOne ss org.freedesktop.appearance color-scheme
//!   2. Subscribe to `SettingChanged` on the same interface:
//!        SettingChanged("org.freedesktop.appearance", "color-scheme", variant)
//!      A signal handler asks the broker to re-resolve the effective theme and
//!      run the same compile/apply path as `appearance apply`.
//!   3. Portal value takes precedence only while `mode == "auto"`; explicit
//!      light/dark always wins. If the portal is unreachable, times out
//!      (~250 ms budget) or answers "no preference", keep the clock fallback.
//!   4. `appearance status` would gain a `portal:` line (available / value /
//!      fallback reason) once the backend exists.
//!
//! The preferred implementation is a small Zig D-Bus client using the session
//! bus socket at `$DBUS_SESSION_BUS_ADDRESS` (or sd-bus via a distro package if
//! the lead prefers a maintained library); either way it stays out of the
//! compile path so `apply` continues to work without a session bus.

pub const interface = "org.freedesktop.portal.Settings";
pub const namespace = "org.freedesktop.appearance";
pub const key = "color-scheme";

pub const PortalColorScheme = enum(u32) {
    no_preference = 0,
    prefer_dark = 1,
    prefer_light = 2,
};

/// Whether the portal backend is compiled in. Always false in this pass.
pub fn available() bool {
    return false;
}

test "portal stub documents the deferred interface" {
    try @import("std").testing.expect(!available());
    try @import("std").testing.expectEqualStrings("org.freedesktop.portal.Settings", interface);
    try @import("std").testing.expectEqual(@as(u32, 1), @backingInt(PortalColorScheme.prefer_dark));
}
