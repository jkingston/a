//! Compile-time API check: reference every public declaration of every backend
//! module so Zig's lazy analysis type-checks the C-interop code paths even if
//! the probe tool does not call them. Run with `zig build check` on Linux with
//! the development packages installed; no DRM device is touched at runtime.

const std = @import("std");
const device = @import("device.zig");
const session = @import("session.zig");
const output = @import("output.zig");
const egl = @import("egl.zig");
const gamma = @import("gamma.zig");
const pattern = @import("pattern.zig");

test "all public backend declarations compile" {
    std.testing.refAllDecls(device);
    std.testing.refAllDecls(session);
    std.testing.refAllDecls(output);
    std.testing.refAllDecls(egl);
    std.testing.refAllDecls(gamma);
    std.testing.refAllDecls(pattern);
}
