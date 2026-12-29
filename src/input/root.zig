//! Input subsystem public surface for `a`.
//!
//! Files in this directory are self-contained; this root re-exports them so
//! the lead can create one module (e.g. `"input"`) instead of importing each
//! file. See NOTES.md for build integration (`c_deps` translate-c module,
//! libinput/libudev/libxkbcommon linkage) and usage recipes.
//!
//! - `pointer`: pure pointer/selection/wheel state machine (any host)
//! - `touchpad_config`: pure touchpad config + libinput application (Linux)
//! - `keyboard`: pure terminal key encoders + xkbcommon wrapper (Linux)
//! - `libinput`: libinput udev context, udev monitor, event mapping (Linux)

pub const pointer = @import("pointer.zig");
pub const touchpad_config = @import("touchpad_config.zig");
pub const keyboard = @import("keyboard.zig");
pub const libinput = @import("libinput.zig");

test {
    _ = pointer;
    _ = touchpad_config;
    _ = keyboard;
    _ = libinput;
}
