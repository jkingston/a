//! Production GLES 3.0 instanced quad renderer for the terminal.
//!
//! Consumes a `render_list.RenderList` (one ordered list of 36-byte quads:
//! opaque fills and R8 glyph-coverage masks) plus the glyph `atlas.Atlas`, and
//! draws it into whatever framebuffer/surface is current with a single
//! `glDrawArraysInstanced` call:
//!
//!   * one shader program (GLSL ES 3.00; vertex expands a 4-vertex corner
//!     template by the per-instance rect, UV rect and colour; fragment returns
//!     `vec4(color.rgb, color.a * coverage)` where coverage is 1.0 for solid
//!     quads and `texture(u_atlas, uv).r` for glyph quads);
//!   * one VAO, a static 4-vertex corner VBO (`divisor 0`) and a streaming
//!     instance VBO (`a_rect`, `a_uv`, `a_color`; `divisor 1`);
//!   * one `GL_R8`/`GL_RED` atlas texture uploaded incrementally: the dirty
//!     texel rectangle via `glTexSubImage2D` + `GL_UNPACK_ROW_LENGTH`, or the
//!     whole page when the atlas was cleared (`takeDirty().generation` differs
//!     from the uploaded generation);
//!   * straight-alpha blending in the same sRGB-encoded byte space as the CPU
//!     `grid.render` reference (`GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA`,
//!     `GL_FUNC_ADD`, no sRGB framebuffer), so solid fills are bit-exact and
//!     anti-aliased glyph edges differ by at most ~1 LSB (CPU blend rounding).
//!
//! Ownership boundary: this file owns only GL objects. It does not create an
//! EGL context/surface, swap buffers, talk to DRM, rasterize glyphs, or own a
//! `Font`/`Atlas`/`RenderList`. The caller (app, or the offscreen EGL test
//! harness) makes a GLES3 context current and a framebuffer bound, builds the
//! list with `render_list.build`, calls `render`, then presents via the
//! EGL/GBM presenter in `src/platform/drm/egl.zig` (or reads back pixels in
//! tests). On context loss / VT switch, destroy the renderer before the
//! context and `init` a new one after the new context is current; the CPU
//! atlas stays valid and is uploaded whole on the first render.
//!
//! The module imports the translated GLES/EGL bindings as `c_gles` (see
//! `build.zig` in this directory for the translate-c wiring; no C sources).

const std = @import("std");
const c = @import("c_gles");
const color = @import("color.zig");
const atlas_mod = @import("atlas.zig");
const render_list = @import("render_list.zig");

const Rgb = color.Rgb;
const Atlas = atlas_mod.Atlas;
const Quad = render_list.Quad;

const vertex_shader_src: [*:0]const u8 =
    \\#version 300 es
    \\precision highp float;
    \\layout(location = 0) in vec2 a_corner;
    \\layout(location = 1) in vec4 a_rect;
    \\layout(location = 2) in vec4 a_uv;
    \\layout(location = 3) in vec4 a_color;
    \\uniform vec2 u_viewport;
    \\out vec2 v_uv;
    \\out vec4 v_color;
    \\flat out float v_tex;
    \\void main() {
    \\    vec2 p = a_rect.xy + a_corner * a_rect.zw;
    \\    vec2 ndc = vec2(p.x / u_viewport.x * 2.0 - 1.0,
    \\                    1.0 - p.y / u_viewport.y * 2.0);
    \\    gl_Position = vec4(ndc, 0.0, 1.0);
    \\    v_uv = mix(a_uv.xy, a_uv.zw, a_corner);
    \\    v_color = a_color;
    \\    v_tex = step(0.0, a_uv.x);
    \\}
;

const fragment_shader_src: [*:0]const u8 =
    \\#version 300 es
    \\precision highp float;
    \\in vec2 v_uv;
    \\in vec4 v_color;
    \\flat in float v_tex;
    \\uniform sampler2D u_atlas;
    \\out vec4 out_color;
    \\void main() {
    \\    float cov = mix(1.0, texture(u_atlas, v_uv).r, v_tex);
    \\    out_color = vec4(v_color.rgb, v_color.a * cov);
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

fn linkProgram() !c.GLuint {
    const vs = try compileShader(c.GL_VERTEX_SHADER, vertex_shader_src);
    defer _ = c.glDeleteShader(vs);
    const fs = try compileShader(c.GL_FRAGMENT_SHADER, fragment_shader_src);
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
    draw_calls: usize = 0,
    /// Bytes uploaded to the instance VBO this frame (36 B/quad).
    geometry_bytes: usize = 0,
    /// Bytes uploaded to the atlas texture this frame (dirty rect or full page).
    atlas_bytes: usize = 0,
    /// True when this frame re-uploaded the whole atlas page (first use, clear,
    /// or atlas replacement after `invalidateAtlas`).
    atlas_full_upload: bool = false,
};

pub const GlesRenderer = struct {
    allocator: std.mem.Allocator,
    program: c.GLuint = 0,
    vao: c.GLuint = 0,
    corner_vbo: c.GLuint = 0,
    instance_vbo: c.GLuint = 0,
    u_viewport: c.GLint = -1,
    u_atlas: c.GLint = -1,

    atlas_tex: c.GLuint = 0,
    atlas_tex_w: u32 = 0,
    atlas_tex_h: u32 = 0,
    atlas_uploaded: bool = false,
    uploaded_generation: u32 = 0,

    /// Counters for the most recent `render` call.
    stats: FrameStats = .{},

    /// Create the shader program, VAO and buffers. A GLES 3.0 context must be
    /// current on the calling thread; the caller's framebuffer/texture
    /// bindings are restored (only the VAO binding is reset to 0 on return).
    pub fn init(allocator: std.mem.Allocator) !GlesRenderer {
        var self: GlesRenderer = .{ .allocator = allocator };
        errdefer self.deinit();

        self.program = try linkProgram();
        self.u_viewport = c.glGetUniformLocation(self.program, "u_viewport");
        self.u_atlas = c.glGetUniformLocation(self.program, "u_atlas");
        if (self.u_viewport < 0 or self.u_atlas < 0) return error.MissingUniform;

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
        c.glBindVertexArray(0);

        c.glPixelStorei(@intCast(c.GL_UNPACK_ALIGNMENT), 1);
        c.glUseProgram(self.program);
        c.glUniform1i(self.u_atlas, 0);
        c.glUseProgram(0);
        try checkGl("init");
        return self;
    }

    /// Delete GL objects. The owning GLES context must be current; call this
    /// before destroying the EGL context (and before `output.deinit()` when the
    /// GBM surface is still being scanned out). Idempotent.
    pub fn deinit(self: *GlesRenderer) void {
        if (self.program != 0) c.glDeleteProgram(self.program);
        if (self.vao != 0) c.glDeleteVertexArrays(1, &self.vao);
        if (self.corner_vbo != 0) c.glDeleteBuffers(1, &self.corner_vbo);
        if (self.instance_vbo != 0) c.glDeleteBuffers(1, &self.instance_vbo);
        if (self.atlas_tex != 0) c.glDeleteTextures(1, &self.atlas_tex);
        self.program = 0;
        self.vao = 0;
        self.corner_vbo = 0;
        self.instance_vbo = 0;
        self.atlas_tex = 0;
        self.atlas_tex_w = 0;
        self.atlas_tex_h = 0;
        self.atlas_uploaded = false;
        self.uploaded_generation = 0;
        self.stats = .{};
    }

    /// Forget the uploaded atlas state so the next `render` re-uploads the
    /// whole page. Call after replacing the `Atlas` with a different instance
    /// (or after `Atlas.clear()` if you need an explicit resync; clears that
    /// happen through the painter are already detected via `generation`).
    pub fn invalidateAtlas(self: *GlesRenderer) void {
        self.atlas_uploaded = false;
    }

    /// Upload atlas changes and draw `list` into the currently bound
    /// framebuffer with viewport `viewport_w x viewport_h` (pixels,
    /// top-left origin). Clears the framebuffer to `clear_rgb` first. Does not
    /// bind a framebuffer, swap buffers or call `glFinish`.
    ///
    /// `atlas` must be the same `Atlas` that was passed to `render_list.build`
    /// for this frame; its pending dirty rect/generation are consumed here.
    pub fn render(
        self: *GlesRenderer,
        list: *const render_list.RenderList,
        atlas: *Atlas,
        clear_rgb: Rgb,
        viewport_w: u32,
        viewport_h: u32,
    ) !void {
        self.stats = .{};
        if (viewport_w == 0 or viewport_h == 0) return error.InvalidViewport;
        if (list.oom) return error.OutOfMemory;

        c.glViewport(0, 0, @intCast(viewport_w), @intCast(viewport_h));
        // Set the state this pipeline depends on explicitly: the host app may
        // share the context with other GL code.
        c.glDisable(@intCast(c.GL_DEPTH_TEST));
        c.glDisable(@intCast(c.GL_CULL_FACE));
        c.glDisable(@intCast(c.GL_SCISSOR_TEST));
        c.glEnable(@intCast(c.GL_BLEND));
        c.glBlendEquation(@intCast(c.GL_FUNC_ADD));
        c.glBlendFunc(@intCast(c.GL_SRC_ALPHA), @intCast(c.GL_ONE_MINUS_SRC_ALPHA));
        c.glColorMask(@intCast(c.GL_TRUE), @intCast(c.GL_TRUE), @intCast(c.GL_TRUE), @intCast(c.GL_TRUE));
        c.glClearColor(
            @as(f32, @floatFromInt(clear_rgb.r)) / 255.0,
            @as(f32, @floatFromInt(clear_rgb.g)) / 255.0,
            @as(f32, @floatFromInt(clear_rgb.b)) / 255.0,
            1.0,
        );
        c.glClear(@intCast(c.GL_COLOR_BUFFER_BIT));

        try self.syncAtlas(atlas);

        const quads = list.quads.items;
        self.stats.quad_count = quads.len;
        self.stats.solid_quads = list.solid_count;
        self.stats.glyph_quads = list.glyph_count;
        if (quads.len == 0) {
            c.glBindTexture(@intCast(c.GL_TEXTURE_2D), 0);
            try checkGl("render");
            return;
        }

        c.glUseProgram(self.program);
        c.glUniform2f(self.u_viewport, @floatFromInt(viewport_w), @floatFromInt(viewport_h));
        c.glUniform1i(self.u_atlas, 0);
        c.glActiveTexture(@intCast(c.GL_TEXTURE0));
        c.glBindTexture(@intCast(c.GL_TEXTURE_2D), self.atlas_tex);

        c.glBindVertexArray(self.vao);
        c.glBindBuffer(@intCast(c.GL_ARRAY_BUFFER), self.instance_vbo);
        const bytes = quads.len * @sizeOf(Quad);
        c.glBufferData(
            @intCast(c.GL_ARRAY_BUFFER),
            @intCast(bytes),
            @ptrCast(quads.ptr),
            @intCast(c.GL_STREAM_DRAW),
        );
        c.glDrawArraysInstanced(@intCast(c.GL_TRIANGLE_STRIP), 0, 4, @intCast(quads.len));

        // Leave shared-context bindings tidy for the presenter/other GL code.
        c.glBindVertexArray(0);
        c.glBindBuffer(@intCast(c.GL_ARRAY_BUFFER), 0);
        c.glBindTexture(@intCast(c.GL_TEXTURE_2D), 0);
        c.glUseProgram(0);

        self.stats.geometry_bytes = bytes;
        self.stats.draw_calls = 1;
        try checkGl("render");
    }

    fn syncAtlas(self: *GlesRenderer, atlas: *Atlas) !void {
        const d = atlas.takeDirty();
        const aw: u32 = atlas.width;
        const ah: u32 = atlas.height;

        // First use, page clear (generation bump) or a different atlas
        // dimension: (re)allocate the R8 texture storage and upload everything.
        const dims_changed = self.atlas_tex_w != aw or self.atlas_tex_h != ah;
        if (!self.atlas_uploaded or d.generation != self.uploaded_generation or dims_changed) {
            if (self.atlas_tex == 0 or dims_changed) {
                if (self.atlas_tex == 0) c.glGenTextures(1, &self.atlas_tex);
                if (self.atlas_tex == 0) return error.GenTextureFailed;
                c.glActiveTexture(@intCast(c.GL_TEXTURE0));
                c.glBindTexture(@intCast(c.GL_TEXTURE_2D), self.atlas_tex);
                c.glTexImage2D(
                    @intCast(c.GL_TEXTURE_2D),
                    0,
                    @intCast(c.GL_R8),
                    @intCast(aw),
                    @intCast(ah),
                    0,
                    @intCast(c.GL_RED),
                    @intCast(c.GL_UNSIGNED_BYTE),
                    null,
                );
                c.glTexParameteri(@intCast(c.GL_TEXTURE_2D), @intCast(c.GL_TEXTURE_MIN_FILTER), @intCast(c.GL_NEAREST));
                c.glTexParameteri(@intCast(c.GL_TEXTURE_2D), @intCast(c.GL_TEXTURE_MAG_FILTER), @intCast(c.GL_NEAREST));
                c.glTexParameteri(@intCast(c.GL_TEXTURE_2D), @intCast(c.GL_TEXTURE_WRAP_S), @intCast(c.GL_CLAMP_TO_EDGE));
                c.glTexParameteri(@intCast(c.GL_TEXTURE_2D), @intCast(c.GL_TEXTURE_WRAP_T), @intCast(c.GL_CLAMP_TO_EDGE));
                self.atlas_tex_w = aw;
                self.atlas_tex_h = ah;
            }
            c.glActiveTexture(@intCast(c.GL_TEXTURE0));
            c.glBindTexture(@intCast(c.GL_TEXTURE_2D), self.atlas_tex);
            c.glPixelStorei(@intCast(c.GL_UNPACK_ALIGNMENT), 1);
            c.glTexSubImage2D(
                @intCast(c.GL_TEXTURE_2D),
                0,
                0,
                0,
                @intCast(aw),
                @intCast(ah),
                @intCast(c.GL_RED),
                @intCast(c.GL_UNSIGNED_BYTE),
                atlas.pixels.ptr,
            );
            self.atlas_uploaded = true;
            self.uploaded_generation = d.generation;
            self.stats.atlas_bytes = @as(usize, aw) * @as(usize, ah);
            self.stats.atlas_full_upload = true;
            return;
        }

        const r = d.rect orelse return;
        // Clamp defensively to the page; `Atlas` only records in-bounds rects.
        const x0: u32 = @min(r.x0, aw);
        const y0: u32 = @min(r.y0, ah);
        const x1: u32 = @min(r.x1, aw);
        const y1: u32 = @min(r.y1, ah);
        if (x1 <= x0 or y1 <= y0) return;
        const w = x1 - x0;
        const h = y1 - y0;
        c.glActiveTexture(@intCast(c.GL_TEXTURE0));
        c.glBindTexture(@intCast(c.GL_TEXTURE_2D), self.atlas_tex);
        c.glPixelStorei(@intCast(c.GL_UNPACK_ALIGNMENT), 1);
        // Sub-rectangle upload straight from the atlas page: row stride is the
        // atlas width, so tell GLES to skip the pixels after each row.
        c.glPixelStorei(@intCast(c.GL_UNPACK_ROW_LENGTH), @intCast(aw));
        c.glTexSubImage2D(
            @intCast(c.GL_TEXTURE_2D),
            0,
            @intCast(x0),
            @intCast(y0),
            @intCast(w),
            @intCast(h),
            @intCast(c.GL_RED),
            @intCast(c.GL_UNSIGNED_BYTE),
            @ptrCast(&atlas.pixels[@as(usize, y0) * aw + x0]),
        );
        c.glPixelStorei(@intCast(c.GL_UNPACK_ROW_LENGTH), 0);
        self.stats.atlas_bytes = @as(usize, w) * @as(usize, h);
        self.stats.atlas_full_upload = false;
    }
};
