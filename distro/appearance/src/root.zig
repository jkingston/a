//! appearance — theme catalog, template compiler and appearance broker helper
//! for the `a` distro layer. See distro/themes/NOTES.md for the operator
//! guide and distro/themes/schema.md for the theme/template contract.

pub const version = @import("version.zig").string;

pub const diag = @import("diag.zig");
pub const toml = @import("toml.zig");
pub const color = @import("color.zig");
pub const theme = @import("theme.zig");
pub const env = @import("env.zig");
pub const fsutil = @import("fsutil.zig");
pub const catalog = @import("catalog.zig");
pub const template = @import("template.zig");
pub const manifest = @import("manifest.zig");
pub const state = @import("state.zig");
pub const btop_conf = @import("btop_conf.zig");
pub const clock = @import("clock.zig");
pub const portal = @import("portal.zig");
pub const control = @import("control.zig");
pub const shell_theme = @import("shell_theme.zig");
pub const compile = @import("compile.zig");
pub const cli = @import("cli.zig");

test {
    _ = diag;
    _ = toml;
    _ = color;
    _ = theme;
    _ = env;
    _ = fsutil;
    _ = catalog;
    _ = template;
    _ = manifest;
    _ = state;
    _ = btop_conf;
    _ = clock;
    _ = portal;
    _ = control;
    _ = shell_theme;
    _ = compile;
    _ = cli;
    _ = @import("integration_test.zig");
}
