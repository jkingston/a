//! Re-exports the read-only `src/render` sources bundled by the build (see
//! build.zig): `render` is the pure reference renderer, `native_font` is the
//! existing FreeType/HarfBuzz/fontconfig backend (`src/render/font.zig`).

const bundle = @import("render_bundle");

pub const render = bundle.render;
pub const native_font = bundle.font;
