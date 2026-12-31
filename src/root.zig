//! Public module surface for `a`.

pub const version = "0.1.0-dev";

pub const config = @import("core/config.zig");
pub const theme = @import("core/theme.zig");
pub const pty = @import("core/pty.zig");
pub const control = @import("core/control.zig");
pub const terminfo = @import("core/terminfo.zig");
pub const vt = @import("vt/root.zig");

pub const render = @import("render/render.zig");
pub const font = @import("render/font.zig");
pub const app = @import("app.zig");
