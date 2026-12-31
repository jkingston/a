//! Test root for the `a` core module.
//!
//! Run every core unit test with:
//!   mise exec -- zig test src/core/test_root.zig
//!
//! No C libraries, link flags, or network access are required. The same
//! root can be cross-compiled and executed on Linux, e.g.:
//!   mise exec -- zig test src/core/test_root.zig \
//!       -target x86_64-linux-musl -femit-bin=zig-out/core-tests-linux

test {
    _ = @import("toml.zig");
    _ = @import("theme.zig");
    _ = @import("config.zig");
    _ = @import("pty.zig");
    _ = @import("control.zig");
    _ = @import("terminfo.zig");
    _ = @import("issue.zig");
    _ = @import("system_keys.zig");
}
