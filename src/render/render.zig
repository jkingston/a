//! Pure-Zig entry point for the renderer foundation.
//!
//! Import this module (or the individual files) when no system font libraries
//! or GPU libraries are available: everything here is C-free and `zig test`-able
//! everywhere. The native font backend lives in `font.zig`; the GLES3 renderer
//! lives in `gles_renderer.zig` (imports translated bindings as `c_gles`, Linux
//! only) and is intentionally NOT re-exported here so pure/macOS builds never
//! need EGL/GLES headers.
//!
//! ```zig
//! const render = @import("render/render.zig");
//! // render.color, render.frame, render.font_types, render.fallback_font,
//! // render.atlas, render.grid, render.render_list, render.image_list, render.cpu_layers
//! ```

pub const color = @import("color.zig");
pub const frame = @import("frame.zig");
pub const font_types = @import("font_types.zig");
pub const fallback_font = @import("fallback_font.zig");
pub const atlas = @import("atlas.zig");
pub const grid = @import("grid.zig");
pub const render_list = @import("render_list.zig");
pub const image_list = @import("image_list.zig");
pub const cpu_layers = @import("cpu_layers.zig");

test {
    _ = color;
    _ = frame;
    _ = font_types;
    _ = fallback_font;
    _ = atlas;
    _ = grid;
    _ = render_list;
    _ = image_list;
    _ = cpu_layers;
}
