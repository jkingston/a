//! Production GLES 3.0 instanced quad renderer for the terminal.
//!
//! Consumes a `render_list.RenderList` (one ordered list of 40-byte quads:
//! opaque fills, R8 coverage glyphs and straight-alpha RGBA colour glyphs),
//! the glyph `atlas.Atlas` (multi-page, mixed alpha/RGBA pages) and an optional
//! ordered `image_list.ImageList` (Kitty graphics placements), and draws them
//! into whatever framebuffer/surface is current.
//!
//! Cell pipeline:
//!   * one shader program (GLSL ES 3.00): the vertex shader expands a
//!     4-vertex corner template by `a_rect`, `a_uv` and `a_color`, passing the
//!     per-instance `a_meta` (`kind`, `layer`) flat to the fragment shader;
//!   * fragment paths: solid -> `v_color`; alpha glyph -> `vec4(rgb, a *
//!     texture(u_atlas_alpha, vec3(uv, layer)).r)`; RGBA colour glyph ->
//!     `vec4(t.rgb, t.a * v_color.a)` from `u_atlas_color` (own colours, not
//!     tinted by the cell foreground);
//!   * two `GL_TEXTURE_2D_ARRAY` atlases: `GL_R8` layers for `.alpha` pages
//!     and `GL_RGBA8` layers for `.rgba` pages. Atlas pages keep a stable
//!     `layer` within their format, so a page evicted/reused in place only
//!     changes its contents (generation bump -> full-layer re-upload);
//!   * per-page synchronisation via `atlas.takePageDirty(i)`: a generation
//!     mismatch (fresh page, eviction/clear) re-uploads that layer whole with
//!     `glTexSubImage3D`; otherwise the dirty rectangle is uploaded as a
//!     sub-rectangle (`GL_UNPACK_ROW_LENGTH`). Pinned-page eviction guarantees
//!     no layer referenced by the current list was overwritten after lookup;
//!   * one VAO, a static 4-vertex corner VBO (`divisor 0`) and a streaming
//!     instance VBO (`a_rect`, `a_uv`, `a_color`, `a_meta`; `divisor 1`);
//!     the whole list draws in one `glDrawArraysInstanced` call unless image
//!     layers require splitting the list at the painter's boundaries.
//!
//! Images (`renderFrame` with an `image_list.ImageList`):
//!   * the renderer owns RGBA8 2D textures created/updated/freed through
//!     `createImageTexture`, `updateImageTexture` and `destroyImageTexture`
//!     (handles are opaque `u32`s; source pixels are copied to the GPU);
//!   * `renderFrame` splits the cell list at `RenderList.clear_end` /
//!     `backgrounds_end` and draws image placements in layer order:
//!     `.below_background` after the grid background fill, `.below_text`
//!     after cell backgrounds, `.above_text` after all cell output;
//!   * a small dedicated image program draws one textured quad per placement
//!     (integer pixel destination rect + integer source crop, GL_NEAREST
//!     sampling for exact texel crops, straight-alpha blend, constant
//!     opacity). Placements with unknown handles or degenerate crops are
//!     skipped.
//!
//! Ownership boundary: this file owns only GL objects. It does not create an
//! EGL context/surface, swap buffers, talk to DRM, rasterize glyphs, own a
//! `Font`/`Atlas`/`RenderList`/`ImageList`, or depend on libghostty. The
//! caller makes a GLES3 context current and a framebuffer bound, builds the
//! list with `render_list.build` and images with `image_list`, calls
//! `renderFrame` (or `render` for text only), then presents. On context loss /
//! VT switch, destroy the renderer before the context and `init` a new one
//! after the new context is current; the CPU atlas stays valid and every page
//! is uploaded whole on the first render.
//!
//! The module imports the translated GLES/EGL bindings as `c_gles` (see
//! `build.zig` in this directory for the translate-c wiring; no C sources).

const std = @import("std");
const c = @import("c_gles");
const color = @import("color.zig");
const atlas_mod = @import("atlas.zig");
const render_list = @import("render_list.zig");
const image_list = @import("image_list.zig");

const Rgb = color.Rgb;
const Atlas = atlas_mod.Atlas;
const Quad = render_list.Quad;
const QuadKind = render_list.QuadKind;
const ImageList = image_list.ImageList;
const ImageLayer = image_list.ImageLayer;

const vertex_shader_src: [*:0]const u8 =
    \\#version 300 es
    \\precision highp float;
    \\layout(location = 0) in vec2 a_corner;
    \\layout(location = 1) in vec4 a_rect;
    \\layout(location = 2) in vec4 a_uv;
    \\layout(location = 3) in vec4 a_color;
    \\layout(location = 4) in vec4 a_bg;
    \\layout(location = 5) in vec4 a_meta;
    \\uniform vec2 u_viewport;
    \\uniform highp int u_blending;
    \\out vec2 v_uv;
    \\out vec4 v_color;
    \\out vec4 v_bg;
    \\flat out float v_kind;
    \\flat out float v_layer;
    \\vec3 srgb_to_linear(vec3 c) {
    \\    return mix(pow((c + 0.055) / 1.055, vec3(2.4)), c / 12.92, lessThanEqual(c, vec3(0.04045)));
    \\}
    \\void main() {
    \\    vec2 p = a_rect.xy + a_corner * a_rect.zw;
    \\    vec2 ndc = vec2(p.x / u_viewport.x * 2.0 - 1.0,
    \\                    1.0 - p.y / u_viewport.y * 2.0);
    \\    gl_Position = vec4(ndc, 0.0, 1.0);
    \\    v_uv = mix(a_uv.xy, a_uv.zw, a_corner);
    \\    vec3 fg = a_color.rgb;
    \\    vec3 bg = a_bg.rgb;
    \\    if (u_blending != 0) {
    \\        fg = srgb_to_linear(fg);
    \\        bg = srgb_to_linear(bg);
    \\    }
    \\    v_color = vec4(fg, a_color.a);
    \\    v_bg = vec4(bg, 1.0);
    \\    v_kind = a_meta.x;
    \\    v_layer = a_meta.y;
    \\}
;

const fragment_shader_src: [*:0]const u8 =
    \\#version 300 es
    \\precision highp float;
    \\precision highp sampler2DArray;
    \\in vec2 v_uv;
    \\in vec4 v_color;
    \\in vec4 v_bg;
    \\flat in float v_kind;
    \\flat in float v_layer;
    \\uniform sampler2DArray u_atlas_alpha;
    \\uniform sampler2DArray u_atlas_color;
    \\uniform highp int u_blending;
    \\out vec4 out_color;
    \\vec3 srgb_to_linear(vec3 c) {
    \\    return mix(pow((c + 0.055) / 1.055, vec3(2.4)), c / 12.92, lessThanEqual(c, vec3(0.04045)));
    \\}
    \\float srgb_to_linear_s(float c) {
    \\    return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4);
    \\}
    \\float linear_to_srgb_s(float c) {
    \\    return c <= 0.0031308 ? c * 12.92 : 1.055 * pow(c, 1.0 / 2.4) - 0.055;
    \\}
    \\float luminance(vec3 c) {
    \\    return dot(c, vec3(0.2126, 0.7152, 0.0722));
    \\}
    \\void main() {
    \\    bool linear_mode = u_blending != 0;
    \\    bool corrected = u_blending == 2;
    \\    if (v_kind < 0.5) {
    \\        if (linear_mode) out_color = vec4(v_color.rgb * v_color.a, v_color.a);
    \\        else out_color = v_color;
    \\    } else if (v_kind < 1.5) {
    \\        float cov = texture(u_atlas_alpha, vec3(v_uv, v_layer)).r;
    \\        if (!linear_mode) {
    \\            out_color = vec4(v_color.rgb, v_color.a * cov);
    \\        } else {
    \\            float a = v_color.a * cov;
    \\            vec3 fg = v_color.rgb;
    \\            if (corrected) {
    \\                float fg_l = luminance(fg);
    \\                float bg_l = luminance(v_bg.rgb);
    \\                if (abs(fg_l - bg_l) > 0.0001) {
    \\                    float blend_l = srgb_to_linear_s(linear_to_srgb_s(fg_l) * a +
    \\                                                    linear_to_srgb_s(bg_l) * (1.0 - a));
    \\                    a = clamp((blend_l - bg_l) / (fg_l - bg_l), 0.0, 1.0);
    \\                }
    \\            }
    \\            out_color = vec4(fg * a, a);
    \\        }
    \\    } else {
    \\        vec4 t = texture(u_atlas_color, vec3(v_uv, v_layer));
    \\        if (!linear_mode) {
    \\            out_color = vec4(t.rgb, t.a * v_color.a);
    \\        } else {
    \\            vec3 rgb = srgb_to_linear(t.rgb);
    \\            float a = t.a * v_color.a;
    \\            out_color = vec4(rgb * a, a);
    \\        }
    \\    }
    \\}
;

const image_vertex_shader_src: [*:0]const u8 =
    \\#version 300 es
    \\precision highp float;
    \\layout(location = 0) in vec2 a_corner;
    \\uniform vec2 u_viewport;
    \\uniform vec4 u_rect;
    \\uniform vec4 u_uv;
    \\out vec2 v_uv;
    \\void main() {
    \\    vec2 p = u_rect.xy + a_corner * u_rect.zw;
    \\    vec2 ndc = vec2(p.x / u_viewport.x * 2.0 - 1.0,
    \\                    1.0 - p.y / u_viewport.y * 2.0);
    \\    gl_Position = vec4(ndc, 0.0, 1.0);
    \\    v_uv = mix(u_uv.xy, u_uv.zw, a_corner);
    \\}
;

const image_fragment_shader_src: [*:0]const u8 =
    \\#version 300 es
    \\precision highp float;
    \\in vec2 v_uv;
    \\uniform sampler2D u_image;
    \\uniform float u_opacity;
    \\uniform highp int u_blending;
    \\out vec4 out_color;
    \\vec3 srgb_to_linear(vec3 c) {
    \\    return mix(pow((c + 0.055) / 1.055, vec3(2.4)), c / 12.92, lessThanEqual(c, vec3(0.04045)));
    \\}
    \\void main() {
    \\    vec4 t = texture(u_image, v_uv);
    \\    if (u_blending != 0) {
    \\        vec3 rgb = srgb_to_linear(t.rgb);
    \\        float a = t.a * u_opacity;
    \\        out_color = vec4(rgb * a, a);
    \\    } else {
    \\        out_color = vec4(t.rgb, t.a * u_opacity);
    \\    }
    \\}
;

const blit_vertex_shader_src: [*:0]const u8 =
    \\#version 300 es
    \\precision highp float;
    \\layout(location = 0) in vec2 a_corner;
    \\out vec2 v_uv;
    \\void main() {
    \\    gl_Position = vec4(a_corner.x * 2.0 - 1.0, 1.0 - a_corner.y * 2.0, 0.0, 1.0);
    \\    v_uv = vec2(a_corner.x, 1.0 - a_corner.y);
    \\}
;

const blit_fragment_shader_src: [*:0]const u8 =
    \\#version 300 es
    \\precision highp float;
    \\in vec2 v_uv;
    \\uniform sampler2D u_texture;
    \\out vec4 out_color;
    \\vec3 linear_to_srgb(vec3 c) {
    \\    vec3 lo = c * 12.92;
    \\    vec3 hi = 1.055 * pow(c, vec3(1.0 / 2.4)) - 0.055;
    \\    return mix(hi, lo, lessThanEqual(c, vec3(0.0031308)));
    \\}
    \\void main() {
    \\    vec4 t = texture(u_texture, v_uv);
    \\    out_color = vec4(linear_to_srgb(t.rgb), 1.0);
    \\}
;

/// Four-vertex triangle-strip template covering one quad: top-left,
/// top-right, bottom-left, bottom-right. Non-instanced (`divisor 0`).
const corners = [_]f32{
    0.0, 0.0,
    1.0, 0.0,
    0.0, 1.0,
    1.0, 1.0,
};

fn logErr(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("gles: " ++ fmt ++ "\n", args);
}

fn compileShader(kind: c.GLenum, src: [*:0]const u8) !c.GLuint {
    const sh = c.glCreateShader(kind);
    if (sh == 0) return error.CreateShaderFailed;
    errdefer _ = c.glDeleteShader(sh);
    const src_ptr: [*c]const c.GLchar = src;
    c.glShaderSource(sh, 1, &src_ptr, null);
    c.glCompileShader(sh);
    var ok: c.GLint = 0;
    c.glGetShaderiv(sh, @intCast(c.GL_COMPILE_STATUS), &ok);
    if (ok == 0) {
        var log_buf: [1024]u8 = undefined;
        var len: c.GLsizei = 0;
        c.glGetShaderInfoLog(sh, log_buf.len, &len, @ptrCast(&log_buf));
        const n: usize = @intCast(@min(len, @as(c.GLsizei, log_buf.len)));
        logErr("shader compile failed:\n{s}", .{log_buf[0..n]});
        return error.ShaderCompileFailed;
    }
    return sh;
}

fn linkProgram(vs_src: [*:0]const u8, fs_src: [*:0]const u8) !c.GLuint {
    const vs = try compileShader(c.GL_VERTEX_SHADER, vs_src);
    defer _ = c.glDeleteShader(vs);
    const fs = try compileShader(c.GL_FRAGMENT_SHADER, fs_src);
    defer _ = c.glDeleteShader(fs);
    const prog = c.glCreateProgram();
    if (prog == 0) return error.CreateProgramFailed;
    errdefer c.glDeleteProgram(prog);
    c.glAttachShader(prog, vs);
    c.glAttachShader(prog, fs);
    c.glLinkProgram(prog);
    var ok: c.GLint = 0;
    c.glGetProgramiv(prog, @intCast(c.GL_LINK_STATUS), &ok);
    if (ok == 0) {
        var log_buf: [1024]u8 = undefined;
        var len: c.GLsizei = 0;
        c.glGetProgramInfoLog(prog, log_buf.len, &len, @ptrCast(&log_buf));
        const n: usize = @intCast(@min(len, @as(c.GLsizei, log_buf.len)));
        logErr("program link failed:\n{s}", .{log_buf[0..n]});
        return error.ProgramLinkFailed;
    }
    return prog;
}

fn ptrAt(offset: usize) ?*const anyopaque {
    return @ptrFromInt(offset);
}

/// Drain GL errors from `op`, logging each and returning `error.GlError`.
fn checkGl(op: []const u8) !void {
    var err = c.glGetError();
    if (err == @as(c.GLenum, @intCast(c.GL_NO_ERROR))) return;
    var guard: usize = 0;
    while (err != @as(c.GLenum, @intCast(c.GL_NO_ERROR)) and guard < 8) : (guard += 1) {
        logErr("{s}: GL error 0x{x}", .{ op, err });
        err = c.glGetError();
    }
    return error.GlError;
}

/// Per-frame counters for diagnostics, tests and `actl stats`.
pub const FrameStats = struct {
    quad_count: usize = 0,
    solid_quads: usize = 0,
    glyph_quads: usize = 0,
    color_glyph_quads: usize = 0,
    draw_calls: usize = 0,
    /// Bytes uploaded to the instance VBO this frame (40 B/quad).
    geometry_bytes: usize = 0,
    /// Bytes uploaded to atlas layers this frame (dirty rects, whole layers
    /// for new/evicted pages, or all layers when the atlas was resized).
    atlas_bytes: usize = 0,
    /// True when at least one atlas layer was uploaded whole this frame.
    atlas_full_upload: bool = false,
    /// Number of atlas layers that received a whole-layer upload this frame.
    atlas_full_pages: usize = 0,
    /// Number of image placements drawn this frame (after skipping invalid).
    image_count: usize = 0,
    /// Draw calls issued for images (one per placement).
    image_draws: usize = 0,
};

const PageSync = struct {
    uploaded: bool = false,
    generation: u32 = 0,
};

const ImageTextureInfo = struct {
    width: u32,
    height: u32,
};

pub const GlesRenderer = struct {
    allocator: std.mem.Allocator,
    program: c.GLuint = 0,
    vao: c.GLuint = 0,
    corner_vbo: c.GLuint = 0,
    instance_vbo: c.GLuint = 0,
    u_viewport: c.GLint = -1,
    u_atlas_alpha: c.GLint = -1,
    u_atlas_color: c.GLint = -1,
    u_blending: c.GLint = -1,

    image_program: c.GLuint = 0,
    image_vao: c.GLuint = 0,
    u_image_viewport: c.GLint = -1,
    u_image_rect: c.GLint = -1,
    u_image_uv: c.GLint = -1,
    u_image_sampler: c.GLint = -1,
    u_image_opacity: c.GLint = -1,
    u_image_blending: c.GLint = -1,

    blit_program: c.GLuint = 0,
    u_blit_texture: c.GLint = -1,
    srgb_fbo: c.GLuint = 0,
    srgb_tex: c.GLuint = 0,
    srgb_w: u32 = 0,
    srgb_h: u32 = 0,

    /// `GL_TEXTURE_2D_ARRAY` of `GL_R8` layers (alpha glyph pages).
    /// `alpha_layers` is the allocated layer capacity, which is >= the live
    /// page count and grows geometrically from the atlas soft limit to the
    /// hard limit so ordinary page rollover never recreates the texture.
    alpha_tex: c.GLuint = 0,
    alpha_layers: u32 = 0,
    /// `GL_TEXTURE_2D_ARRAY` of `GL_RGBA8` layers (colour glyph pages).
    color_tex: c.GLuint = 0,
    color_layers: u32 = 0,
    atlas_tex_w: u32 = 0,
    atlas_tex_h: u32 = 0,
    atlas_uploaded: bool = false,
    page_sync: std.ArrayListUnmanaged(PageSync) = .empty,

    /// Caller-visible RGBA8 image textures owned by this renderer.
    image_textures: std.AutoHashMapUnmanaged(u32, ImageTextureInfo) = .empty,

    /// Counters for the most recent `render`/`renderFrame` call.
    stats: FrameStats = .{},

    /// Create the shader programs, VAOs and buffers. A GLES 3.0 context must
    /// be current on the calling thread; the caller's framebuffer/texture
    /// bindings are restored (only the VAO binding is reset to 0 on return).
    pub fn init(allocator: std.mem.Allocator) !GlesRenderer {
        var self: GlesRenderer = .{ .allocator = allocator };
        errdefer self.deinit();

        self.program = try linkProgram(vertex_shader_src, fragment_shader_src);
        self.u_viewport = c.glGetUniformLocation(self.program, "u_viewport");
        self.u_atlas_alpha = c.glGetUniformLocation(self.program, "u_atlas_alpha");
        self.u_atlas_color = c.glGetUniformLocation(self.program, "u_atlas_color");
        self.u_blending = c.glGetUniformLocation(self.program, "u_blending");
        if (self.u_viewport < 0 or self.u_atlas_alpha < 0 or self.u_atlas_color < 0 or self.u_blending < 0) return error.MissingUniform;

        self.image_program = try linkProgram(image_vertex_shader_src, image_fragment_shader_src);
        self.u_image_viewport = c.glGetUniformLocation(self.image_program, "u_viewport");
        self.u_image_rect = c.glGetUniformLocation(self.image_program, "u_rect");
        self.u_image_uv = c.glGetUniformLocation(self.image_program, "u_uv");
        self.u_image_sampler = c.glGetUniformLocation(self.image_program, "u_image");
        self.u_image_opacity = c.glGetUniformLocation(self.image_program, "u_opacity");
        self.u_image_blending = c.glGetUniformLocation(self.image_program, "u_blending");
        if (self.u_image_viewport < 0 or self.u_image_rect < 0 or self.u_image_uv < 0 or
            self.u_image_sampler < 0 or self.u_image_opacity < 0 or self.u_image_blending < 0) return error.MissingUniform;

        self.blit_program = try linkProgram(blit_vertex_shader_src, blit_fragment_shader_src);
        self.u_blit_texture = c.glGetUniformLocation(self.blit_program, "u_texture");
        if (self.u_blit_texture < 0) return error.MissingUniform;

        c.glGenVertexArrays(1, &self.vao);
        if (self.vao == 0) return error.GenVertexArrayFailed;
        c.glBindVertexArray(self.vao);

        c.glGenBuffers(1, &self.corner_vbo);
        if (self.corner_vbo == 0) return error.GenBufferFailed;
        c.glBindBuffer(@intCast(c.GL_ARRAY_BUFFER), self.corner_vbo);
        c.glBufferData(
            @intCast(c.GL_ARRAY_BUFFER),
            @intCast(@sizeOf(@TypeOf(corners))),
            &corners,
            @intCast(c.GL_STATIC_DRAW),
        );
        c.glEnableVertexAttribArray(0);
        c.glVertexAttribPointer(0, 2, @intCast(c.GL_FLOAT), @intCast(c.GL_FALSE), 2 * @sizeOf(f32), null);
        c.glVertexAttribDivisor(0, 0);

        c.glGenBuffers(1, &self.instance_vbo);
        if (self.instance_vbo == 0) return error.GenBufferFailed;
        c.glBindBuffer(@intCast(c.GL_ARRAY_BUFFER), self.instance_vbo);
        c.glEnableVertexAttribArray(1);
        c.glVertexAttribPointer(1, 4, @intCast(c.GL_FLOAT), @intCast(c.GL_FALSE), @sizeOf(Quad), ptrAt(0));
        c.glVertexAttribDivisor(1, 1);
        c.glEnableVertexAttribArray(2);
        c.glVertexAttribPointer(2, 4, @intCast(c.GL_FLOAT), @intCast(c.GL_FALSE), @sizeOf(Quad), ptrAt(16));
        c.glVertexAttribDivisor(2, 1);
        c.glEnableVertexAttribArray(3);
        c.glVertexAttribPointer(3, 4, @intCast(c.GL_UNSIGNED_BYTE), @intCast(c.GL_TRUE), @sizeOf(Quad), ptrAt(32));
        c.glVertexAttribDivisor(3, 1);
        c.glEnableVertexAttribArray(4);
        c.glVertexAttribPointer(4, 4, @intCast(c.GL_UNSIGNED_BYTE), @intCast(c.GL_TRUE), @sizeOf(Quad), ptrAt(36));
        c.glVertexAttribDivisor(4, 1);
        c.glEnableVertexAttribArray(5);
        c.glVertexAttribPointer(5, 4, @intCast(c.GL_UNSIGNED_BYTE), @intCast(c.GL_FALSE), @sizeOf(Quad), ptrAt(40));
        c.glVertexAttribDivisor(5, 1);
        c.glBindVertexArray(0);

        // Second VAO: same static corner buffer, no instance attributes, for
        // the standalone textured-image program.
        c.glGenVertexArrays(1, &self.image_vao);
        if (self.image_vao == 0) return error.GenVertexArrayFailed;
        c.glBindVertexArray(self.image_vao);
        c.glBindBuffer(@intCast(c.GL_ARRAY_BUFFER), self.corner_vbo);
        c.glEnableVertexAttribArray(0);
        c.glVertexAttribPointer(0, 2, @intCast(c.GL_FLOAT), @intCast(c.GL_FALSE), 2 * @sizeOf(f32), null);
        c.glVertexAttribDivisor(0, 0);
        c.glBindVertexArray(0);

        c.glPixelStorei(@intCast(c.GL_UNPACK_ALIGNMENT), 1);
        c.glUseProgram(self.program);
        c.glUniform1i(self.u_atlas_alpha, 0);
        c.glUniform1i(self.u_atlas_color, 1);
        c.glUseProgram(self.image_program);
        c.glUniform1i(self.u_image_sampler, 0);
        c.glUseProgram(self.blit_program);
        c.glUniform1i(self.u_blit_texture, 0);
        c.glBindVertexArray(self.image_vao);
        c.glUseProgram(0);
        try checkGl("init");
        return self;
    }

    /// Delete GL objects, atlas texture arrays and owned image textures. The
    /// owning GLES context must be current; call this before destroying the
    /// EGL context. Idempotent.
    pub fn deinit(self: *GlesRenderer) void {
        if (self.program != 0) c.glDeleteProgram(self.program);
        if (self.image_program != 0) c.glDeleteProgram(self.image_program);
        if (self.blit_program != 0) c.glDeleteProgram(self.blit_program);
        if (self.srgb_fbo != 0) c.glDeleteFramebuffers(1, &self.srgb_fbo);
        if (self.srgb_tex != 0) c.glDeleteTextures(1, &self.srgb_tex);
        if (self.vao != 0) c.glDeleteVertexArrays(1, &self.vao);
        if (self.image_vao != 0) c.glDeleteVertexArrays(1, &self.image_vao);
        if (self.corner_vbo != 0) c.glDeleteBuffers(1, &self.corner_vbo);
        if (self.instance_vbo != 0) c.glDeleteBuffers(1, &self.instance_vbo);
        if (self.alpha_tex != 0) c.glDeleteTextures(1, &self.alpha_tex);
        if (self.color_tex != 0) c.glDeleteTextures(1, &self.color_tex);
        var key_it = self.image_textures.keyIterator();
        while (key_it.next()) |tex| {
            var t: c.GLuint = tex.*;
            c.glDeleteTextures(1, &t);
        }
        self.image_textures.deinit(self.allocator);
        self.page_sync.deinit(self.allocator);
        self.program = 0;
        self.image_program = 0;
        self.blit_program = 0;
        self.srgb_fbo = 0;
        self.srgb_tex = 0;
        self.srgb_w = 0;
        self.srgb_h = 0;
        self.vao = 0;
        self.image_vao = 0;
        self.corner_vbo = 0;
        self.instance_vbo = 0;
        self.alpha_tex = 0;
        self.alpha_layers = 0;
        self.color_tex = 0;
        self.color_layers = 0;
        self.atlas_tex_w = 0;
        self.atlas_tex_h = 0;
        self.atlas_uploaded = false;
        self.page_sync = .empty;
        self.image_textures = .empty;
        self.stats = .{};
    }

    /// Forget the uploaded atlas state so the next render re-uploads every
    /// page whole. Call after replacing the `Atlas` with a different instance
    /// (swapping atlases with the same dimensions needs this; per-page
    /// generations detect clears/evictions automatically).
    pub fn invalidateAtlas(self: *GlesRenderer) void {
        self.atlas_uploaded = false;
        self.page_sync.clearRetainingCapacity();
    }

    // -- RGBA image textures (Kitty graphics) -------------------------------

    pub const ImageError = error{
        InvalidImageSize,
        InvalidImageData,
        UnknownImageTexture,
        OutOfMemory,
        GlError,
    };

    /// Upload a new `width x height` straight-alpha RGBA8888 image (`pixels`
    /// is tightly packed row-major, row 0 = top, `width * height * 4` bytes;
    /// the bytes are copied into a GPU `RGBA8` texture owned by this
    /// renderer). Returns a handle for `ImageQuad.texture`; free it with
    /// `destroyImageTexture` when the VT image generation is replaced/removed.
    pub fn createImageTexture(
        self: *GlesRenderer,
        width: u32,
        height: u32,
        pixels: []const u8,
    ) ImageError!u32 {
        if (width == 0 or height == 0) return error.InvalidImageSize;
        const need = std.math.mul(usize, @as(usize, width) * @as(usize, height), 4) catch return error.InvalidImageSize;
        if (pixels.len < need) return error.InvalidImageData;
        try checkGl("createImageTexture.pre");
        var tex: c.GLuint = 0;
        c.glGenTextures(1, &tex);
        if (tex == 0) return error.GlError;
        errdefer c.glDeleteTextures(1, &tex);
        c.glActiveTexture(@intCast(c.GL_TEXTURE0));
        c.glBindTexture(@intCast(c.GL_TEXTURE_2D), tex);
        c.glPixelStorei(@intCast(c.GL_UNPACK_ALIGNMENT), 1);
        c.glPixelStorei(@intCast(c.GL_UNPACK_ROW_LENGTH), 0);
        c.glTexImage2D(
            @intCast(c.GL_TEXTURE_2D),
            0,
            @intCast(c.GL_RGBA8),
            @intCast(width),
            @intCast(height),
            0,
            @intCast(c.GL_RGBA),
            @intCast(c.GL_UNSIGNED_BYTE),
            pixels.ptr,
        );
        // Nearest sampling keeps integer crops exact and avoids bleeding
        // neighbouring texels into a scaled crop.
        c.glTexParameteri(@intCast(c.GL_TEXTURE_2D), @intCast(c.GL_TEXTURE_MIN_FILTER), @intCast(c.GL_NEAREST));
        c.glTexParameteri(@intCast(c.GL_TEXTURE_2D), @intCast(c.GL_TEXTURE_MAG_FILTER), @intCast(c.GL_NEAREST));
        c.glTexParameteri(@intCast(c.GL_TEXTURE_2D), @intCast(c.GL_TEXTURE_WRAP_S), @intCast(c.GL_CLAMP_TO_EDGE));
        c.glTexParameteri(@intCast(c.GL_TEXTURE_2D), @intCast(c.GL_TEXTURE_WRAP_T), @intCast(c.GL_CLAMP_TO_EDGE));
        c.glBindTexture(@intCast(c.GL_TEXTURE_2D), 0);
        self.image_textures.put(self.allocator, tex, .{ .width = width, .height = height }) catch {
            c.glDeleteTextures(1, &tex);
            return error.OutOfMemory;
        };
        try checkGl("createImageTexture");
        return tex;
    }

    /// Replace the whole texture contents with new tightly-packed RGBA8888
    /// pixels of the same dimensions (convenience wrapper over
    /// `updateImageTextureRect(id, 0, 0, width, height, pixels)`).
    pub fn updateImageTexture(
        self: *GlesRenderer,
        handle: u32,
        pixels: []const u8,
    ) ImageError!void {
        const info = self.image_textures.get(handle) orelse return error.UnknownImageTexture;
        return self.updateImageTextureRect(handle, 0, 0, info.width, info.height, pixels);
    }

    /// Update the `w x h` sub-rectangle at (`x`, `y`) of an image texture.
    /// `pixels` is tightly packed (row stride = `w * 4` bytes), straight-alpha
    /// RGBA8888, row-major from the top. Requires `x + w <= width`,
    /// `y + h <= height`.
    pub fn updateImageTextureRect(
        self: *GlesRenderer,
        handle: u32,
        x: u32,
        y: u32,
        w: u32,
        h: u32,
        pixels: []const u8,
    ) ImageError!void {
        const info = self.image_textures.get(handle) orelse return error.UnknownImageTexture;
        if (w == 0 or h == 0) return error.InvalidImageSize;
        if (@as(u64, x) + w > info.width or @as(u64, y) + h > info.height) return error.InvalidImageSize;
        const need = @as(usize, w) * @as(usize, h) * 4;
        if (pixels.len < need) return error.InvalidImageData;
        try checkGl("updateImageTextureRect.pre");
        c.glActiveTexture(@intCast(c.GL_TEXTURE0));
        c.glBindTexture(@intCast(c.GL_TEXTURE_2D), @intCast(handle));
        c.glPixelStorei(@intCast(c.GL_UNPACK_ALIGNMENT), 1);
        c.glPixelStorei(@intCast(c.GL_UNPACK_ROW_LENGTH), 0);
        c.glTexSubImage2D(
            @intCast(c.GL_TEXTURE_2D),
            0,
            @intCast(x),
            @intCast(y),
            @intCast(w),
            @intCast(h),
            @intCast(c.GL_RGBA),
            @intCast(c.GL_UNSIGNED_BYTE),
            pixels.ptr,
        );
        c.glBindTexture(@intCast(c.GL_TEXTURE_2D), 0);
        try checkGl("updateImageTextureRect");
    }

    /// Delete an image texture and forget its handle. Placements still
    /// referencing the handle are skipped by the renderer.
    pub fn destroyImageTexture(self: *GlesRenderer, handle: u32) void {
        if (self.image_textures.fetchRemove(handle) == null) return;
        var tex: c.GLuint = @intCast(handle);
        c.glDeleteTextures(1, &tex);
    }

    /// Pixel dimensions of a live image texture handle, or null.
    pub fn imageTextureSize(self: *const GlesRenderer, handle: u32) ?ImageTextureInfo {
        return self.image_textures.get(handle);
    }

    // -- frame description --------------------------------------------------

    /// Everything one `renderFrame` call needs. `images` may be null for a
    /// text-only frame; `list` may be empty while images still draw (e.g. a
    /// full-screen image over cleared background).
    pub const Frame = struct {
        list: *const render_list.RenderList,
        atlas: *Atlas,
        clear_rgb: Rgb,
        viewport_w: u32,
        viewport_h: u32,
        images: ?*const ImageList = null,
        blending: color.AlphaBlending = .native,
    };

    /// Text-only convenience wrapper: draw `list` with no image layers.
    pub fn render(
        self: *GlesRenderer,
        list: *const render_list.RenderList,
        atlas: *Atlas,
        clear_rgb: Rgb,
        viewport_w: u32,
        viewport_h: u32,
    ) !void {
        return self.renderFrame(.{
            .list = list,
            .atlas = atlas,
            .clear_rgb = clear_rgb,
            .viewport_w = viewport_w,
            .viewport_h = viewport_h,
        });
    }

    /// Upload atlas changes and draw one frame into the currently bound
    /// framebuffer with viewport `viewport_w x viewport_h` (pixels, top-left
    /// origin). Clears the framebuffer to `clear_rgb` first. Does not bind a
    /// framebuffer, swap buffers or call `glFinish`.
    ///
    /// `list.atlas` must be the same `Atlas` passed to `render_list.build`
    /// for this frame; its pending per-page dirty rects/generations are
    /// consumed here. Image placements in `frame.images` are drawn at their
    /// layer boundaries (`.below_background` after the grid background fill,
    /// `.below_text` after cell backgrounds, `.above_text` after all quads)
    /// using textures created via `createImageTexture`.
    pub fn renderFrame(self: *GlesRenderer, frame: Frame) !void {
        self.stats = .{};
        const list = frame.list;
        const atlas = frame.atlas;
        const viewport_w = frame.viewport_w;
        const viewport_h = frame.viewport_h;
        if (viewport_w == 0 or viewport_h == 0) return error.InvalidViewport;
        if (list.oom) return error.OutOfMemory;
        if (frame.images) |imgs| {
            if (imgs.oom) return error.OutOfMemory;
        }

        c.glViewport(0, 0, @intCast(viewport_w), @intCast(viewport_h));
        // Set the state this pipeline depends on explicitly: the host app may
        // share the context with other GL code.
        c.glDisable(@intCast(c.GL_DEPTH_TEST));
        c.glDisable(@intCast(c.GL_CULL_FACE));
        c.glDisable(@intCast(c.GL_SCISSOR_TEST));
        c.glEnable(@intCast(c.GL_BLEND));
        c.glBlendEquation(@intCast(c.GL_FUNC_ADD));
        c.glColorMask(@intCast(c.GL_TRUE), @intCast(c.GL_TRUE), @intCast(c.GL_TRUE), @intCast(c.GL_TRUE));

        const use_linear = frame.blending != .native;
        var saved_fbo: c.GLint = 0;
        if (use_linear) {
            // Render into an sRGB framebuffer so hardware blends in linear
            // light and encodes to sRGB on write. The caller's framebuffer is
            // restored (and the result blitted) after the frame.
            c.glGetIntegerv(@intCast(c.GL_FRAMEBUFFER_BINDING), &saved_fbo);
            try self.ensureSrgbTarget(viewport_w, viewport_h);
            c.glBindFramebuffer(@intCast(c.GL_FRAMEBUFFER), self.srgb_fbo);
            c.glBlendFunc(@intCast(c.GL_ONE), @intCast(c.GL_ONE_MINUS_SRC_ALPHA));
            // ES 3.0 converts writes/clears to an sRGB attachment from linear
            // light automatically; supply linear clear components.
            c.glClearColor(
                color.srgbToLinearByte(frame.clear_rgb.r),
                color.srgbToLinearByte(frame.clear_rgb.g),
                color.srgbToLinearByte(frame.clear_rgb.b),
                1.0,
            );
        } else {
            c.glBlendFunc(@intCast(c.GL_SRC_ALPHA), @intCast(c.GL_ONE_MINUS_SRC_ALPHA));
            c.glClearColor(
                @as(f32, @floatFromInt(frame.clear_rgb.r)) / 255.0,
                @as(f32, @floatFromInt(frame.clear_rgb.g)) / 255.0,
                @as(f32, @floatFromInt(frame.clear_rgb.b)) / 255.0,
                1.0,
            );
        }
        c.glClear(@intCast(c.GL_COLOR_BUFFER_BIT));

        try self.syncAtlas(atlas);

        const quads = list.quads.items;
        self.stats.quad_count = quads.len;
        self.stats.solid_quads = list.solid_count;
        self.stats.glyph_quads = list.glyph_count;
        self.stats.color_glyph_quads = list.color_glyph_count;

        // Upload the instance buffer once; ranges are selected by re-pointing
        // the instance attributes at `range_start * sizeof(Quad)`.
        if (quads.len > 0) {
            c.glBindBuffer(@intCast(c.GL_ARRAY_BUFFER), self.instance_vbo);
            const bytes = quads.len * @sizeOf(Quad);
            c.glBufferData(
                @intCast(c.GL_ARRAY_BUFFER),
                @intCast(bytes),
                @ptrCast(quads.ptr),
                @intCast(c.GL_STREAM_DRAW),
            );
            c.glBindBuffer(@intCast(c.GL_ARRAY_BUFFER), 0);
            self.stats.geometry_bytes = bytes;
        }

        const has_images = if (frame.images) |imgs| imgs.count() > 0 else false;
        if (!has_images) {
            try self.drawQuadRange(0, quads.len, viewport_w, viewport_h, frame.blending);
        } else {
            const n = quads.len;
            const clear_end: usize = @min(list.clear_end orelse 0, n);
            const bg_end: usize = @min(@max(list.backgrounds_end orelse 0, clear_end), n);
            const imgs = frame.images.?;
            try self.drawQuadRange(0, clear_end, viewport_w, viewport_h, frame.blending);
            try self.drawImages(imgs, .below_background, viewport_w, viewport_h, frame.blending);
            try self.drawQuadRange(clear_end, bg_end, viewport_w, viewport_h, frame.blending);
            try self.drawImages(imgs, .below_text, viewport_w, viewport_h, frame.blending);
            try self.drawQuadRange(bg_end, n, viewport_w, viewport_h, frame.blending);
            try self.drawImages(imgs, .above_text, viewport_w, viewport_h, frame.blending);
        }

        if (use_linear) {
            c.glBindFramebuffer(@intCast(c.GL_FRAMEBUFFER), @intCast(saved_fbo));
            c.glViewport(0, 0, @intCast(viewport_w), @intCast(viewport_h));
            c.glDisable(@intCast(c.GL_BLEND));
            c.glDisable(@intCast(c.GL_DEPTH_TEST));
            c.glDisable(@intCast(c.GL_CULL_FACE));
            c.glDisable(@intCast(c.GL_SCISSOR_TEST));
            c.glUseProgram(self.blit_program);
            c.glActiveTexture(@intCast(c.GL_TEXTURE0));
            c.glBindTexture(@intCast(c.GL_TEXTURE_2D), self.srgb_tex);
            c.glUniform1i(self.u_blit_texture, 0);
            c.glBindVertexArray(self.image_vao);
            c.glDrawArrays(@intCast(c.GL_TRIANGLE_STRIP), 0, 4);
            self.stats.draw_calls += 1;
            c.glEnable(@intCast(c.GL_BLEND));
        }

        // Leave shared-context bindings tidy for the presenter/other GL code.
        c.glActiveTexture(@intCast(c.GL_TEXTURE0));
        c.glBindTexture(@intCast(c.GL_TEXTURE_2D), 0);
        c.glActiveTexture(@intCast(c.GL_TEXTURE1));
        c.glBindTexture(@intCast(c.GL_TEXTURE_2D_ARRAY), 0);
        c.glActiveTexture(@intCast(c.GL_TEXTURE0));
        c.glBindTexture(@intCast(c.GL_TEXTURE_2D_ARRAY), 0);
        c.glBindVertexArray(0);
        c.glBindBuffer(@intCast(c.GL_ARRAY_BUFFER), 0);
        c.glUseProgram(0);
        try checkGl("render");
    }

    /// Draw instances `[start, end)` of the uploaded quad list using the cell
    /// program. Re-points the instance attributes at the range start (GLES 3.0
    /// has no base-instance draw) and re-binds cell state each call, so it can
    /// be interleaved with `drawImages`.
    fn drawQuadRange(
        self: *GlesRenderer,
        start: usize,
        end: usize,
        viewport_w: u32,
        viewport_h: u32,
        blending: color.AlphaBlending,
    ) !void {
        if (end <= start) return;
        const count = end - start;
        const base: usize = start * @sizeOf(Quad);
        c.glUseProgram(self.program);
        c.glUniform2f(self.u_viewport, @floatFromInt(viewport_w), @floatFromInt(viewport_h));
        c.glUniform1i(self.u_atlas_alpha, 0);
        c.glUniform1i(self.u_atlas_color, 1);
        c.glUniform1i(self.u_blending, @backingInt(blending));

        c.glActiveTexture(@intCast(c.GL_TEXTURE0));
        c.glBindTexture(@intCast(c.GL_TEXTURE_2D_ARRAY), self.alpha_tex);
        c.glActiveTexture(@intCast(c.GL_TEXTURE1));
        c.glBindTexture(@intCast(c.GL_TEXTURE_2D_ARRAY), self.color_tex);

        c.glBindVertexArray(self.vao);
        c.glBindBuffer(@intCast(c.GL_ARRAY_BUFFER), self.instance_vbo);
        c.glVertexAttribPointer(1, 4, @intCast(c.GL_FLOAT), @intCast(c.GL_FALSE), @sizeOf(Quad), ptrAt(base));
        c.glVertexAttribPointer(2, 4, @intCast(c.GL_FLOAT), @intCast(c.GL_FALSE), @sizeOf(Quad), ptrAt(base + 16));
        c.glVertexAttribPointer(3, 4, @intCast(c.GL_UNSIGNED_BYTE), @intCast(c.GL_TRUE), @sizeOf(Quad), ptrAt(base + 32));
        c.glVertexAttribPointer(4, 4, @intCast(c.GL_UNSIGNED_BYTE), @intCast(c.GL_TRUE), @sizeOf(Quad), ptrAt(base + 36));
        c.glVertexAttribPointer(5, 4, @intCast(c.GL_UNSIGNED_BYTE), @intCast(c.GL_FALSE), @sizeOf(Quad), ptrAt(base + 40));
        c.glDrawArraysInstanced(@intCast(c.GL_TRIANGLE_STRIP), 0, 4, @intCast(count));
        self.stats.draw_calls += 1;
    }

    fn drawImages(
        self: *GlesRenderer,
        images: *const ImageList,
        layer: ImageLayer,
        viewport_w: u32,
        viewport_h: u32,
        blending: color.AlphaBlending,
    ) !void {
        const items = images.layerItems(layer);
        if (items.len == 0) return;
        for (items) |raw| {
            const info = self.image_textures.get(raw.texture) orelse continue;
            const resolved = image_list.resolve(raw, info.width, info.height) orelse continue;
            try self.drawImage(resolved, info.width, info.height, viewport_w, viewport_h, blending);
        }
    }

    fn drawImage(
        self: *GlesRenderer,
        quad: image_list.ResolvedQuad,
        tex_w: u32,
        tex_h: u32,
        viewport_w: u32,
        viewport_h: u32,
        blending: color.AlphaBlending,
    ) !void {
        const fw: f32 = @floatFromInt(tex_w);
        const fh: f32 = @floatFromInt(tex_h);
        // Integer texel crop mapped linearly across the destination quad.
        // Image textures use GL_NEAREST (see createImageTexture), so a 1:1
        // placement is texel-exact and scaled crops never bleed neighbouring
        // texels into the crop.
        const uv_left = @as(f32, @floatFromInt(quad.src_x)) / fw;
        const uv_top = @as(f32, @floatFromInt(quad.src_y)) / fh;
        const uv_right = @as(f32, @floatFromInt(quad.src_x + quad.src_w)) / fw;
        const uv_bottom = @as(f32, @floatFromInt(quad.src_y + quad.src_h)) / fh;

        c.glUseProgram(self.image_program);
        c.glUniform2f(self.u_image_viewport, @floatFromInt(viewport_w), @floatFromInt(viewport_h));
        c.glUniform4f(
            self.u_image_rect,
            @floatFromInt(quad.dst_x),
            @floatFromInt(quad.dst_y),
            @floatFromInt(quad.dst_w),
            @floatFromInt(quad.dst_h),
        );
        c.glUniform4f(self.u_image_uv, uv_left, uv_top, uv_right, uv_bottom);
        c.glUniform1f(self.u_image_opacity, @as(f32, @floatFromInt(quad.opacity)) / 255.0);
        c.glUniform1i(self.u_image_sampler, 0);
        c.glUniform1i(self.u_image_blending, @backingInt(blending));
        c.glActiveTexture(@intCast(c.GL_TEXTURE0));
        c.glBindTexture(@intCast(c.GL_TEXTURE_2D), @intCast(quad.texture));
        c.glBindVertexArray(self.image_vao);
        c.glDrawArrays(@intCast(c.GL_TRIANGLE_STRIP), 0, 4);

        self.stats.draw_calls += 1;
        self.stats.image_draws += 1;
        self.stats.image_count += 1;
    }

    // -- sRGB render target --------------------------------------------------

    fn deleteSrgbTarget(self: *GlesRenderer) void {
        if (self.srgb_fbo != 0) c.glDeleteFramebuffers(1, &self.srgb_fbo);
        if (self.srgb_tex != 0) c.glDeleteTextures(1, &self.srgb_tex);
        self.srgb_fbo = 0;
        self.srgb_tex = 0;
        self.srgb_w = 0;
        self.srgb_h = 0;
    }

    /// Lazily create/reuse an offscreen `GL_SRGB8_ALPHA8` colour attachment
    /// used by linear/linear-corrected blending. `renderFrame` blits it to the
    /// caller's framebuffer in sRGB encoding when done.
    fn ensureSrgbTarget(self: *GlesRenderer, w: u32, h: u32) !void {
        if (self.srgb_fbo != 0 and self.srgb_w == w and self.srgb_h == h) return;
        self.deleteSrgbTarget();
        var tex: c.GLuint = 0;
        c.glGenTextures(1, &tex);
        if (tex == 0) return error.GenTextureFailed;
        errdefer c.glDeleteTextures(1, &tex);
        c.glActiveTexture(@intCast(c.GL_TEXTURE0));
        c.glBindTexture(@intCast(c.GL_TEXTURE_2D), tex);
        c.glPixelStorei(@intCast(c.GL_UNPACK_ALIGNMENT), 1);
        c.glPixelStorei(@intCast(c.GL_UNPACK_ROW_LENGTH), 0);
        c.glTexImage2D(
            @intCast(c.GL_TEXTURE_2D),
            0,
            @intCast(c.GL_SRGB8_ALPHA8),
            @intCast(w),
            @intCast(h),
            0,
            @intCast(c.GL_RGBA),
            @intCast(c.GL_UNSIGNED_BYTE),
            null,
        );
        c.glTexParameteri(@intCast(c.GL_TEXTURE_2D), @intCast(c.GL_TEXTURE_MIN_FILTER), @intCast(c.GL_NEAREST));
        c.glTexParameteri(@intCast(c.GL_TEXTURE_2D), @intCast(c.GL_TEXTURE_MAG_FILTER), @intCast(c.GL_NEAREST));
        c.glTexParameteri(@intCast(c.GL_TEXTURE_2D), @intCast(c.GL_TEXTURE_WRAP_S), @intCast(c.GL_CLAMP_TO_EDGE));
        c.glTexParameteri(@intCast(c.GL_TEXTURE_2D), @intCast(c.GL_TEXTURE_WRAP_T), @intCast(c.GL_CLAMP_TO_EDGE));
        c.glBindTexture(@intCast(c.GL_TEXTURE_2D), 0);

        var fbo: c.GLuint = 0;
        c.glGenFramebuffers(1, &fbo);
        if (fbo == 0) return error.GenFramebufferFailed;
        errdefer c.glDeleteFramebuffers(1, &fbo);
        c.glBindFramebuffer(@intCast(c.GL_FRAMEBUFFER), fbo);
        c.glFramebufferTexture2D(
            @intCast(c.GL_FRAMEBUFFER),
            @intCast(c.GL_COLOR_ATTACHMENT0),
            @intCast(c.GL_TEXTURE_2D),
            tex,
            0,
        );
        if (c.glCheckFramebufferStatus(@intCast(c.GL_FRAMEBUFFER)) != @as(c.GLenum, @intCast(c.GL_FRAMEBUFFER_COMPLETE))) {
            c.glBindFramebuffer(@intCast(c.GL_FRAMEBUFFER), 0);
            return error.SrgbTargetIncomplete;
        }
        c.glBindFramebuffer(@intCast(c.GL_FRAMEBUFFER), 0);
        self.srgb_tex = tex;
        self.srgb_fbo = fbo;
        self.srgb_w = w;
        self.srgb_h = h;
    }

    // -- atlas synchronisation ----------------------------------------------

    fn deleteAtlasTextures(self: *GlesRenderer) void {
        if (self.alpha_tex != 0) c.glDeleteTextures(1, &self.alpha_tex);
        if (self.color_tex != 0) c.glDeleteTextures(1, &self.color_tex);
        self.alpha_tex = 0;
        self.color_tex = 0;
        self.alpha_layers = 0;
        self.color_layers = 0;
    }

    fn createArrayTexture(
        tex: *c.GLuint,
        internal: c.GLint,
        format: c.GLenum,
        w: u32,
        h: u32,
        layers: u32,
    ) !void {
        tex.* = 0;
        c.glGenTextures(1, tex);
        if (tex.* == 0) return error.GenTextureFailed;
        errdefer {
            c.glDeleteTextures(1, tex);
            tex.* = 0;
        }
        c.glBindTexture(@intCast(c.GL_TEXTURE_2D_ARRAY), tex.*);
        c.glTexImage3D(
            @intCast(c.GL_TEXTURE_2D_ARRAY),
            0,
            internal,
            @intCast(w),
            @intCast(h),
            @intCast(layers),
            0,
            format,
            @intCast(c.GL_UNSIGNED_BYTE),
            null,
        );
        c.glTexParameteri(@intCast(c.GL_TEXTURE_2D_ARRAY), @intCast(c.GL_TEXTURE_MIN_FILTER), @intCast(c.GL_NEAREST));
        c.glTexParameteri(@intCast(c.GL_TEXTURE_2D_ARRAY), @intCast(c.GL_TEXTURE_MAG_FILTER), @intCast(c.GL_NEAREST));
        c.glTexParameteri(@intCast(c.GL_TEXTURE_2D_ARRAY), @intCast(c.GL_TEXTURE_WRAP_S), @intCast(c.GL_CLAMP_TO_EDGE));
        c.glTexParameteri(@intCast(c.GL_TEXTURE_2D_ARRAY), @intCast(c.GL_TEXTURE_WRAP_T), @intCast(c.GL_CLAMP_TO_EDGE));
    }

    fn uploadPageFull(self: *GlesRenderer, atlas: *Atlas, page_index: u16) void {
        const page = atlas.pageAt(page_index);
        const w: u32 = atlas.width;
        const h: u32 = atlas.height;
        c.glPixelStorei(@intCast(c.GL_UNPACK_ALIGNMENT), 1);
        c.glPixelStorei(@intCast(c.GL_UNPACK_ROW_LENGTH), 0);
        switch (page.format) {
            .alpha => {
                c.glActiveTexture(@intCast(c.GL_TEXTURE0));
                c.glBindTexture(@intCast(c.GL_TEXTURE_2D_ARRAY), self.alpha_tex);
                c.glTexSubImage3D(
                    @intCast(c.GL_TEXTURE_2D_ARRAY),
                    0,
                    0,
                    0,
                    @intCast(page.layer),
                    @intCast(w),
                    @intCast(h),
                    1,
                    @intCast(c.GL_RED),
                    @intCast(c.GL_UNSIGNED_BYTE),
                    page.pixels.ptr,
                );
            },
            .rgba => {
                c.glActiveTexture(@intCast(c.GL_TEXTURE1));
                c.glBindTexture(@intCast(c.GL_TEXTURE_2D_ARRAY), self.color_tex);
                c.glTexSubImage3D(
                    @intCast(c.GL_TEXTURE_2D_ARRAY),
                    0,
                    0,
                    0,
                    @intCast(page.layer),
                    @intCast(w),
                    @intCast(h),
                    1,
                    @intCast(c.GL_RGBA),
                    @intCast(c.GL_UNSIGNED_BYTE),
                    page.pixels.ptr,
                );
            },
        }
        self.stats.atlas_bytes += page.pixels.len;
        self.stats.atlas_full_upload = true;
        self.stats.atlas_full_pages += 1;
    }

    fn uploadPageRect(self: *GlesRenderer, atlas: *Atlas, page_index: u16, rect: atlas_mod.Rect) void {
        const page = atlas.pageAt(page_index);
        const aw: u32 = atlas.width;
        const ah: u32 = atlas.height;
        const x0: u32 = @min(rect.x0, aw);
        const y0: u32 = @min(rect.y0, ah);
        const x1: u32 = @min(rect.x1, aw);
        const y1: u32 = @min(rect.y1, ah);
        if (x1 <= x0 or y1 <= y0) return;
        const w = x1 - x0;
        const h = y1 - y0;
        c.glPixelStorei(@intCast(c.GL_UNPACK_ALIGNMENT), 1);
        c.glPixelStorei(@intCast(c.GL_UNPACK_ROW_LENGTH), @intCast(aw));
        switch (page.format) {
            .alpha => {
                c.glActiveTexture(@intCast(c.GL_TEXTURE0));
                c.glBindTexture(@intCast(c.GL_TEXTURE_2D_ARRAY), self.alpha_tex);
                c.glTexSubImage3D(
                    @intCast(c.GL_TEXTURE_2D_ARRAY),
                    0,
                    @intCast(x0),
                    @intCast(y0),
                    @intCast(page.layer),
                    @intCast(w),
                    @intCast(h),
                    1,
                    @intCast(c.GL_RED),
                    @intCast(c.GL_UNSIGNED_BYTE),
                    @ptrCast(&page.pixels[@as(usize, y0) * aw + x0]),
                );
            },
            .rgba => {
                c.glActiveTexture(@intCast(c.GL_TEXTURE1));
                c.glBindTexture(@intCast(c.GL_TEXTURE_2D_ARRAY), self.color_tex);
                c.glTexSubImage3D(
                    @intCast(c.GL_TEXTURE_2D_ARRAY),
                    0,
                    @intCast(x0),
                    @intCast(y0),
                    @intCast(page.layer),
                    @intCast(w),
                    @intCast(h),
                    1,
                    @intCast(c.GL_RGBA),
                    @intCast(c.GL_UNSIGNED_BYTE),
                    @ptrCast(&page.pixels[(@as(usize, y0) * aw + x0) * 4]),
                );
            },
        }
        c.glPixelStorei(@intCast(c.GL_UNPACK_ROW_LENGTH), 0);
        self.stats.atlas_bytes += @as(usize, w) * @as(usize, h) * page.format.bytesPerPixel();
    }

    /// Layer capacity for a format: start at the live page count and grow
    /// geometrically up to the hard cap only when another page is needed.
    /// This keeps the common one-page alpha atlas at 1 MiB instead of eagerly
    /// reserving the soft cap (4 layers). Zero live pages means no texture.
    fn arrayCapacity(hard: u16, live: u32) u32 {
        if (live == 0) return 0;
        const max_cap: u32 = @max(@as(u32, hard), live);
        var cap: u32 = 1;
        while (cap < live and cap < max_cap) {
            cap = @min(max_cap, cap * 2);
        }
        // Defensive: if the hard cap was set below the live page count,
        // allocate at least the live count so no page points past the texture.
        return @max(cap, live);
    }

    fn recreateFormatTexture(
        self: *GlesRenderer,
        atlas: *Atlas,
        format: atlas_mod.GlyphFormat,
        capacity: u32,
    ) !void {
        const aw: u32 = atlas.width;
        const ah: u32 = atlas.height;
        switch (format) {
            .alpha => {
                if (self.alpha_tex != 0) c.glDeleteTextures(1, &self.alpha_tex);
                self.alpha_tex = 0;
                self.alpha_layers = 0;
                c.glActiveTexture(@intCast(c.GL_TEXTURE0));
                try createArrayTexture(&self.alpha_tex, @intCast(c.GL_R8), @intCast(c.GL_RED), aw, ah, capacity);
                self.alpha_layers = capacity;
            },
            .rgba => {
                if (self.color_tex != 0) c.glDeleteTextures(1, &self.color_tex);
                self.color_tex = 0;
                self.color_layers = 0;
                c.glActiveTexture(@intCast(c.GL_TEXTURE1));
                try createArrayTexture(&self.color_tex, @intCast(c.GL_RGBA8), @intCast(c.GL_RGBA), aw, ah, capacity);
                self.color_layers = capacity;
            },
        }
        c.glBindTexture(@intCast(c.GL_TEXTURE_2D_ARRAY), 0);
        // Pages of this format must be uploaded into the new texture. The
        // other format's texture and GPU contents are left untouched.
        for (0..atlas.pageCount()) |i| {
            if (atlas.pageAt(@intCast(i)).format == format and i < self.page_sync.items.len) {
                self.page_sync.items[i].uploaded = false;
            }
        }
    }

    fn syncAtlas(self: *GlesRenderer, atlas: *Atlas) !void {
        const aw: u32 = atlas.width;
        const ah: u32 = atlas.height;
        const n_alpha: u32 = atlas.pageCountOf(.alpha);
        const n_color: u32 = atlas.pageCountOf(.rgba);
        const n_pages = atlas.pageCount();
        const dims_changed = self.atlas_tex_w != aw or self.atlas_tex_h != ah;

        if (!self.atlas_uploaded or dims_changed) {
            self.deleteAtlasTextures();
            c.glBindTexture(@intCast(c.GL_TEXTURE_2D_ARRAY), 0);
            self.atlas_tex_w = aw;
            self.atlas_tex_h = ah;
            self.atlas_uploaded = true;
            self.page_sync.clearRetainingCapacity();
        }

        if (self.page_sync.items.len != n_pages) {
            try self.page_sync.ensureTotalCapacity(self.allocator, n_pages);
            while (self.page_sync.items.len < n_pages) {
                self.page_sync.appendAssumeCapacity(.{});
            }
            self.page_sync.items.len = n_pages;
        }

        // Grow each format independently (and only when its live page count
        // exceeds the allocated capacity). Texture arrays cannot be resized,
        // so a growth recreates just that format and re-uploads its pages;
        // the soft->hard headroom keeps this rare.
        const want_alpha = arrayCapacity(atlas.limits.alpha_pages_hard, n_alpha);
        if (want_alpha > self.alpha_layers or (want_alpha == 0 and self.alpha_tex != 0)) {
            if (want_alpha == 0) {
                if (self.alpha_tex != 0) c.glDeleteTextures(1, &self.alpha_tex);
                self.alpha_tex = 0;
                self.alpha_layers = 0;
            } else {
                try self.recreateFormatTexture(atlas, .alpha, want_alpha);
            }
        }
        const want_color = arrayCapacity(atlas.limits.rgba_pages_hard, n_color);
        if (want_color > self.color_layers or (want_color == 0 and self.color_tex != 0)) {
            if (want_color == 0) {
                if (self.color_tex != 0) c.glDeleteTextures(1, &self.color_tex);
                self.color_tex = 0;
                self.color_layers = 0;
            } else {
                try self.recreateFormatTexture(atlas, .rgba, want_color);
            }
        }

        for (0..n_pages) |i| {
            const idx: u16 = @intCast(i);
            const d = atlas.takePageDirty(idx);
            const st = &self.page_sync.items[i];
            if (!st.uploaded or st.generation != d.generation) {
                self.uploadPageFull(atlas, idx);
                st.uploaded = true;
                st.generation = d.generation;
            } else if (d.rect) |r| {
                self.uploadPageRect(atlas, idx, r);
            }
        }
    }
};
