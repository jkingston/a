//! GPU quad renderers over GLES:
//!   * `.gles3`: one instanced draw call (`glDrawArraysInstanced`, 4-vertex
//!     template + 36-byte `Quad` instance attributes with divisor 1).
//!   * `.gles2`: non-instanced batched quads (4 vertices/quad + static 16-bit
//!     index buffer, `glDrawElements`, flushed every 16383 quads).
//!
//! Both render the same ordered `RenderList` (solid fills + R8 glyph coverage
//! quads) into the currently bound framebuffer, with straight-alpha blending
//! in the same sRGB-encoded space as the CPU `Frame` renderer (so alpha
//! coverage blending is byte-for-byte comparable with the reference and the
//! scanout XRGB8888 buffer never needs an sRGB convert).
//!
//! `CpuUploadRenderer` implements the current bridge (CPU raster -> RGBA8
//! full-frame texture upload -> fullscreen quad), mirroring
//! `src/platform/drm/egl.zig:presentFrame`, for the benchmark comparison.

const std = @import("std");
const c = @import("c");
const rmod = @import("render_bridge.zig").render;
const rl = @import("render_list.zig");
const egl_ctx = @import("egl_ctx.zig");
const util = @import("util.zig");

pub const Api = egl_ctx.Api;
pub const Quad = rl.Quad;

fn logErr(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "gles: " ++ fmt, args) catch return;
    _ = c.write(2, s.ptr, s.len);
}

// ---------------------------------------------------------------------------
// Shaders
// ---------------------------------------------------------------------------

const es3_vertex_src: [*:0]const u8 =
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

const es3_fragment_src: [*:0]const u8 =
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

const es2_vertex_src: [*:0]const u8 =
    \\attribute vec2 a_pos;
    \\attribute vec2 a_uv;
    \\attribute vec4 a_color;
    \\uniform vec2 u_viewport;
    \\varying vec2 v_uv;
    \\varying vec4 v_color;
    \\varying float v_tex;
    \\void main() {
    \\    vec2 ndc = vec2(a_pos.x / u_viewport.x * 2.0 - 1.0,
    \\                    1.0 - a_pos.y / u_viewport.y * 2.0);
    \\    gl_Position = vec4(ndc, 0.0, 1.0);
    \\    v_uv = a_uv;
    \\    v_color = a_color;
    \\    v_tex = step(0.0, a_uv.x);
    \\}
;

const es2_fragment_src: [*:0]const u8 =
    \\precision mediump float;
    \\varying vec2 v_uv;
    \\varying vec4 v_color;
    \\varying float v_tex;
    \\uniform sampler2D u_atlas;
    \\void main() {
    \\    float cov = mix(1.0, texture2D(u_atlas, v_uv).a, v_tex);
    \\    gl_FragColor = vec4(v_color.rgb, v_color.a * cov);
    \\}
;

// ---------------------------------------------------------------------------
// Shared GL helpers
// ---------------------------------------------------------------------------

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
        logErr("shader compile failed:\n{s}\n", .{log_buf[0..n]});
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
        logErr("program link failed:\n{s}\n", .{log_buf[0..n]});
        return error.ProgramLinkFailed;
    }
    return prog;
}

fn ptrAt(offset: usize) ?*const anyopaque {
    return @ptrFromInt(offset);
}

// ---------------------------------------------------------------------------
// Glyph/quad renderer
// ---------------------------------------------------------------------------

const QuadVertex = extern struct {
    x: f32,
    y: f32,
    u: f32,
    v: f32,
    rgba: [4]u8,
};

comptime {
    if (@sizeOf(QuadVertex) != 20) @compileError("QuadVertex must be 20 bytes");
}

/// 16383 quads * 4 vertices = 65532 < 65536: largest batch that fits a 16-bit
/// index buffer (GLES2 core has no 32-bit indices without OES_element_index_uint).
pub const es2_max_batch_quads: usize = 16383;

const corners = [_]f32{
    0.0, 0.0, // top-left
    1.0, 0.0, // top-right
    0.0, 1.0, // bottom-left
    1.0, 1.0, // bottom-right
};

pub const FrameStats = struct {
    draw_calls: usize = 0,
    quad_count: usize = 0,
    solid_quads: usize = 0,
    glyph_quads: usize = 0,
    /// Bytes uploaded for quad geometry this frame (36 B/quad ES3, 80 B/quad ES2).
    geometry_bytes: usize = 0,
    /// Bytes uploaded for glyph atlas updates this frame (dirty rect or full page).
    atlas_bytes: usize = 0,
    atlas_full_upload: bool = false,
    atlas_rects: usize = 0,
    /// CPU time spent filling/uploading quad buffers this frame.
    buffer_ns: u64 = 0,
    /// CPU time spent recording the draw call(s) this frame (llvmpipe does
    /// vertex/instance setup here; a hardware driver mostly submits asynchronously).
    draw_ns: u64 = 0,
};

pub const GlesRenderer = struct {
    allocator: std.mem.Allocator,
    api: Api,
    program: c.GLuint = 0,
    vao: c.GLuint = 0,
    corner_vbo: c.GLuint = 0,
    instance_vbo: c.GLuint = 0,
    vertex_vbo: c.GLuint = 0,
    index_vbo: c.GLuint = 0,
    attrib_pos: c.GLint = -1,
    attrib_uv: c.GLint = -1,
    attrib_color: c.GLint = -1,
    u_viewport: c.GLint = -1,
    u_atlas: c.GLint = -1,

    atlas_tex: c.GLuint = 0,
    atlas_tex_w: u32 = 0,
    atlas_tex_h: u32 = 0,
    upload_scratch: std.ArrayListUnmanaged(u8) = .empty,
    verts: std.ArrayListUnmanaged(QuadVertex) = .empty,

    stats: FrameStats = .{},

    pub fn init(allocator: std.mem.Allocator, api: Api) !GlesRenderer {
        var self: GlesRenderer = .{ .allocator = allocator, .api = api };
        errdefer self.deinit();
        const vs = switch (api) {
            .gles3 => es3_vertex_src,
            .gles2 => es2_vertex_src,
        };
        const fs = switch (api) {
            .gles3 => es3_fragment_src,
            .gles2 => es2_fragment_src,
        };
        self.program = try linkProgram(vs, fs);
        self.u_viewport = c.glGetUniformLocation(self.program, "u_viewport");
        self.u_atlas = c.glGetUniformLocation(self.program, "u_atlas");
        if (self.u_viewport < 0 or self.u_atlas < 0) return error.MissingUniform;

        switch (api) {
            .gles3 => {
                c.glGenVertexArrays(1, &self.vao);
                c.glBindVertexArray(self.vao);
                c.glGenBuffers(1, &self.corner_vbo);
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
            },
            .gles2 => {
                self.attrib_pos = c.glGetAttribLocation(self.program, "a_pos");
                self.attrib_uv = c.glGetAttribLocation(self.program, "a_uv");
                self.attrib_color = c.glGetAttribLocation(self.program, "a_color");
                if (self.attrib_pos < 0 or self.attrib_uv < 0 or self.attrib_color < 0) return error.MissingAttribute;

                c.glGenBuffers(1, &self.vertex_vbo);
                c.glGenBuffers(1, &self.index_vbo);
                c.glBindBuffer(@intCast(c.GL_ELEMENT_ARRAY_BUFFER), self.index_vbo);
                const idx = try allocator.alloc(u16, es2_max_batch_quads * 6);
                defer allocator.free(idx);
                for (0..es2_max_batch_quads) |i| {
                    const b: u16 = @intCast(i * 4);
                    idx[i * 6 + 0] = b + 0;
                    idx[i * 6 + 1] = b + 1;
                    idx[i * 6 + 2] = b + 2;
                    idx[i * 6 + 3] = b + 2;
                    idx[i * 6 + 4] = b + 1;
                    idx[i * 6 + 5] = b + 3;
                }
                c.glBufferData(
                    @intCast(c.GL_ELEMENT_ARRAY_BUFFER),
                    @intCast(idx.len * @sizeOf(u16)),
                    idx.ptr,
                    @intCast(c.GL_STATIC_DRAW),
                );
                c.glBindBuffer(@intCast(c.GL_ELEMENT_ARRAY_BUFFER), 0);
                try self.verts.ensureTotalCapacity(allocator, es2_max_batch_quads * 4);
            },
        }

        c.glDisable(@intCast(c.GL_DEPTH_TEST));
        c.glDisable(@intCast(c.GL_CULL_FACE));
        c.glDisable(@intCast(c.GL_SCISSOR_TEST));
        c.glEnable(@intCast(c.GL_BLEND));
        c.glBlendEquation(@intCast(c.GL_FUNC_ADD));
        c.glBlendFunc(@intCast(c.GL_SRC_ALPHA), @intCast(c.GL_ONE_MINUS_SRC_ALPHA));
        c.glColorMask(@intCast(c.GL_TRUE), @intCast(c.GL_TRUE), @intCast(c.GL_TRUE), @intCast(c.GL_TRUE));
        c.glPixelStorei(@intCast(c.GL_UNPACK_ALIGNMENT), 1);
        c.glUseProgram(self.program);
        c.glUniform1i(self.u_atlas, 0);
        return self;
    }

    pub fn deinit(self: *GlesRenderer) void {
        if (self.program != 0) c.glDeleteProgram(self.program);
        if (self.vao != 0) c.glDeleteVertexArrays(1, &self.vao);
        if (self.corner_vbo != 0) c.glDeleteBuffers(1, &self.corner_vbo);
        if (self.instance_vbo != 0) c.glDeleteBuffers(1, &self.instance_vbo);
        if (self.vertex_vbo != 0) c.glDeleteBuffers(1, &self.vertex_vbo);
        if (self.index_vbo != 0) c.glDeleteBuffers(1, &self.index_vbo);
        if (self.atlas_tex != 0) c.glDeleteTextures(1, &self.atlas_tex);
        self.upload_scratch.deinit(self.allocator);
        self.verts.deinit(self.allocator);
        self.* = undefined;
    }

    /// Create the atlas texture lazily (first sync) and upload dirty texels.
    /// ES3: GL_R8/GL_RED + GL_UNPACK_ROW_LENGTH sub-rect upload, shader reads .r.
    /// ES2: GL_ALPHA/GL_ALPHA (GL_R8/GL_RED are not core in ES2), rows packed
    /// into a scratch buffer because GL_UNPACK_ROW_LENGTH is ES3-only.
    fn syncAtlas(self: *GlesRenderer, gpu_atlas: *rl.GpuAtlas) !void {
        const atlas = &gpu_atlas.atlas;
        if (self.atlas_tex == 0) {
            c.glGenTextures(1, &self.atlas_tex);
            if (self.atlas_tex == 0) return error.GenTextureFailed;
            c.glActiveTexture(@intCast(c.GL_TEXTURE0));
            c.glBindTexture(@intCast(c.GL_TEXTURE_2D), self.atlas_tex);
            const internal: c.GLint = switch (self.api) {
                .gles3 => @intCast(c.GL_R8),
                .gles2 => @intCast(c.GL_ALPHA),
            };
            const format: c.GLenum = switch (self.api) {
                .gles3 => @intCast(c.GL_RED),
                .gles2 => @intCast(c.GL_ALPHA),
            };
            c.glTexImage2D(
                @intCast(c.GL_TEXTURE_2D),
                0,
                internal,
                @intCast(atlas.width),
                @intCast(atlas.height),
                0,
                format,
                @intCast(c.GL_UNSIGNED_BYTE),
                null,
            );
            c.glTexParameteri(@intCast(c.GL_TEXTURE_2D), @intCast(c.GL_TEXTURE_MIN_FILTER), @intCast(c.GL_NEAREST));
            c.glTexParameteri(@intCast(c.GL_TEXTURE_2D), @intCast(c.GL_TEXTURE_MAG_FILTER), @intCast(c.GL_NEAREST));
            c.glTexParameteri(@intCast(c.GL_TEXTURE_2D), @intCast(c.GL_TEXTURE_WRAP_S), @intCast(c.GL_CLAMP_TO_EDGE));
            c.glTexParameteri(@intCast(c.GL_TEXTURE_2D), @intCast(c.GL_TEXTURE_WRAP_T), @intCast(c.GL_CLAMP_TO_EDGE));
            self.atlas_tex_w = atlas.width;
            self.atlas_tex_h = atlas.height;
            gpu_atlas.full_upload = true;
        }
        c.glActiveTexture(@intCast(c.GL_TEXTURE0));
        c.glBindTexture(@intCast(c.GL_TEXTURE_2D), self.atlas_tex);
        const format: c.GLenum = switch (self.api) {
            .gles3 => @intCast(c.GL_RED),
            .gles2 => @intCast(c.GL_ALPHA),
        };
        const aw: u32 = atlas.width;
        const ah: u32 = atlas.height;

        if (gpu_atlas.full_upload) {
            c.glTexSubImage2D(
                @intCast(c.GL_TEXTURE_2D),
                0,
                0,
                0,
                @intCast(aw),
                @intCast(ah),
                format,
                @intCast(c.GL_UNSIGNED_BYTE),
                atlas.pixels.ptr,
            );
            self.stats.atlas_bytes += @as(usize, aw) * @as(usize, ah);
            self.stats.atlas_full_upload = true;
            self.stats.atlas_rects += 1;
            gpu_atlas.full_upload = false;
            gpu_atlas.dirty = null;
            return;
        }
        if (gpu_atlas.dirty) |r| {
            const w = r.width();
            const h = r.height();
            if (w == 0 or h == 0) {
                gpu_atlas.dirty = null;
                return;
            }
            switch (self.api) {
                .gles3 => {
                    c.glPixelStorei(@intCast(c.GL_UNPACK_ROW_LENGTH), @intCast(aw));
                    c.glTexSubImage2D(
                        @intCast(c.GL_TEXTURE_2D),
                        0,
                        @intCast(r.x0),
                        @intCast(r.y0),
                        @intCast(w),
                        @intCast(h),
                        format,
                        @intCast(c.GL_UNSIGNED_BYTE),
                        @ptrCast(&atlas.pixels[@as(usize, r.y0) * aw + r.x0]),
                    );
                    c.glPixelStorei(@intCast(c.GL_UNPACK_ROW_LENGTH), 0);
                },
                .gles2 => {
                    const n: usize = @as(usize, w) * @as(usize, h);
                    try self.upload_scratch.resize(self.allocator, n);
                    const dst = self.upload_scratch.items;
                    for (0..h) |row| {
                        const src_off = (@as(usize, r.y0) + row) * aw + r.x0;
                        @memcpy(dst[row * w ..][0..w], atlas.pixels[src_off .. src_off + w]);
                    }
                    c.glTexSubImage2D(
                        @intCast(c.GL_TEXTURE_2D),
                        0,
                        @intCast(r.x0),
                        @intCast(r.y0),
                        @intCast(w),
                        @intCast(h),
                        format,
                        @intCast(c.GL_UNSIGNED_BYTE),
                        dst.ptr,
                    );
                },
            }
            self.stats.atlas_bytes += @as(usize, w) * @as(usize, h);
            self.stats.atlas_rects += 1;
            gpu_atlas.dirty = null;
        }
    }

    /// Clear, upload atlas deltas, upload quads and issue the draw call(s).
    /// Does not call glFinish: the caller can time submission and rasterization
    /// separately (`submit_ns` vs `finish_ns`).
    pub fn render(
        self: *GlesRenderer,
        list: *const rl.RenderList,
        gpu_atlas: *rl.GpuAtlas,
        clear_rgb: rmod.color.Rgb,
        viewport_w: u32,
        viewport_h: u32,
    ) !void {
        self.stats = .{};
        c.glViewport(0, 0, @intCast(viewport_w), @intCast(viewport_h));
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

        try self.syncAtlas(gpu_atlas);

        const quads = list.quads.items;
        self.stats.quad_count = quads.len;
        self.stats.solid_quads = list.solid_count;
        self.stats.glyph_quads = list.glyph_count;
        if (quads.len == 0) return;

        c.glUseProgram(self.program);
        c.glUniform2f(self.u_viewport, @floatFromInt(viewport_w), @floatFromInt(viewport_h));
        c.glUniform1i(self.u_atlas, 0);
        c.glActiveTexture(@intCast(c.GL_TEXTURE0));
        c.glBindTexture(@intCast(c.GL_TEXTURE_2D), self.atlas_tex);

        switch (self.api) {
            .gles3 => {
                c.glBindVertexArray(self.vao);
                c.glBindBuffer(@intCast(c.GL_ARRAY_BUFFER), self.instance_vbo);
                const bytes = quads.len * @sizeOf(Quad);
                const bu0 = util.nowNs();
                c.glBufferData(
                    @intCast(c.GL_ARRAY_BUFFER),
                    @intCast(bytes),
                    @ptrCast(quads.ptr),
                    @intCast(c.GL_STREAM_DRAW),
                );
                const bu1 = util.nowNs();
                c.glDrawArraysInstanced(@intCast(c.GL_TRIANGLE_STRIP), 0, 4, @intCast(quads.len));
                const bu2 = util.nowNs();
                self.stats.buffer_ns += bu1 - bu0;
                self.stats.draw_ns += bu2 - bu1;
                c.glBindVertexArray(0);
                self.stats.geometry_bytes += bytes;
                self.stats.draw_calls += 1;
            },
            .gles2 => {
                c.glBindBuffer(@intCast(c.GL_ARRAY_BUFFER), self.vertex_vbo);
                c.glBindBuffer(@intCast(c.GL_ELEMENT_ARRAY_BUFFER), self.index_vbo);
                c.glEnableVertexAttribArray(@intCast(self.attrib_pos));
                c.glEnableVertexAttribArray(@intCast(self.attrib_uv));
                c.glEnableVertexAttribArray(@intCast(self.attrib_color));
                const stride: c.GLsizei = @sizeOf(QuadVertex);
                c.glVertexAttribPointer(@intCast(self.attrib_pos), 2, @intCast(c.GL_FLOAT), @intCast(c.GL_FALSE), stride, ptrAt(0));
                c.glVertexAttribPointer(@intCast(self.attrib_uv), 2, @intCast(c.GL_FLOAT), @intCast(c.GL_FALSE), stride, ptrAt(8));
                c.glVertexAttribPointer(@intCast(self.attrib_color), 4, @intCast(c.GL_UNSIGNED_BYTE), @intCast(c.GL_TRUE), stride, ptrAt(16));

                var start: usize = 0;
                while (start < quads.len) {
                    const end = @min(start + es2_max_batch_quads, quads.len);
                    const n = end - start;
                    const be0 = util.nowNs();
                    self.verts.clearRetainingCapacity();
                    for (quads[start..end]) |q| {
                        const rgba = q.rgba;
                        self.verts.appendAssumeCapacity(.{ .x = q.x, .y = q.y, .u = q.u0, .v = q.v0, .rgba = rgba });
                        self.verts.appendAssumeCapacity(.{ .x = q.x + q.w, .y = q.y, .u = q.u1, .v = q.v0, .rgba = rgba });
                        self.verts.appendAssumeCapacity(.{ .x = q.x, .y = q.y + q.h, .u = q.u0, .v = q.v1, .rgba = rgba });
                        self.verts.appendAssumeCapacity(.{ .x = q.x + q.w, .y = q.y + q.h, .u = q.u1, .v = q.v1, .rgba = rgba });
                    }
                    const bytes = self.verts.items.len * @sizeOf(QuadVertex);
                    c.glBufferData(
                        @intCast(c.GL_ARRAY_BUFFER),
                        @intCast(bytes),
                        @ptrCast(self.verts.items.ptr),
                        @intCast(c.GL_STREAM_DRAW),
                    );
                    const be1 = util.nowNs();
                    c.glDrawElements(@intCast(c.GL_TRIANGLES), @intCast(n * 6), @intCast(c.GL_UNSIGNED_SHORT), null);
                    const be2 = util.nowNs();
                    self.stats.buffer_ns += be1 - be0;
                    self.stats.draw_ns += be2 - be1;
                    self.stats.geometry_bytes += bytes;
                    self.stats.draw_calls += 1;
                    start = end;
                }
                c.glDisableVertexAttribArray(@intCast(self.attrib_pos));
                c.glDisableVertexAttribArray(@intCast(self.attrib_uv));
                c.glDisableVertexAttribArray(@intCast(self.attrib_color));
                c.glBindBuffer(@intCast(c.GL_ELEMENT_ARRAY_BUFFER), 0);
            },
        }
    }
};

// ---------------------------------------------------------------------------
// CPU raster + full-frame texture upload bridge (current drm/egl.zig path)
// ---------------------------------------------------------------------------

const full_quad = [_]f32{
    // x, y, u, v (top-left origin pixels -> NDC with v=0 at top)
    -1.0, -1.0, 0.0, 1.0,
    1.0,  -1.0, 1.0, 1.0,
    -1.0, 1.0,  0.0, 0.0,
    1.0,  1.0,  1.0, 0.0,
};

const upload_es3_vs: [*:0]const u8 =
    \\#version 300 es
    \\precision highp float;
    \\layout(location=0) in vec2 a_pos;
    \\layout(location=1) in vec2 a_uv;
    \\out vec2 v_uv;
    \\void main() { v_uv = a_uv; gl_Position = vec4(a_pos, 0.0, 1.0); }
;
const upload_es3_fs: [*:0]const u8 =
    \\#version 300 es
    \\precision highp float;
    \\in vec2 v_uv;
    \\uniform sampler2D u_tex;
    \\out vec4 out_color;
    \\void main() { out_color = texture(u_tex, v_uv); }
;
const upload_es2_vs: [*:0]const u8 =
    \\attribute vec2 a_pos;
    \\attribute vec2 a_uv;
    \\varying vec2 v_uv;
    \\void main() { v_uv = a_uv; gl_Position = vec4(a_pos, 0.0, 1.0); }
;
const upload_es2_fs: [*:0]const u8 =
    \\precision mediump float;
    \\varying vec2 v_uv;
    \\uniform sampler2D u_tex;
    \\void main() { gl_FragColor = texture2D(u_tex, v_uv); }
;

pub const CpuUploadRenderer = struct {
    allocator: std.mem.Allocator,
    api: Api,
    program: c.GLuint = 0,
    vbo: c.GLuint = 0,
    tex: c.GLuint = 0,
    attrib_pos: c.GLint = -1,
    attrib_uv: c.GLint = -1,
    u_tex: c.GLint = -1,
    rgba: std.ArrayListUnmanaged(u8) = .empty,
    width: u32 = 0,
    height: u32 = 0,
    upload_bytes: usize = 0,

    pub fn init(allocator: std.mem.Allocator, api: Api, width: u32, height: u32) !CpuUploadRenderer {
        var self: CpuUploadRenderer = .{
            .allocator = allocator,
            .api = api,
            .width = width,
            .height = height,
        };
        errdefer self.deinit();
        self.program = try linkProgram(
            if (api == .gles3) upload_es3_vs else upload_es2_vs,
            if (api == .gles3) upload_es3_fs else upload_es2_fs,
        );
        self.u_tex = c.glGetUniformLocation(self.program, "u_tex");
        if (api == .gles3) {
            self.attrib_pos = 0;
            self.attrib_uv = 1;
        } else {
            self.attrib_pos = c.glGetAttribLocation(self.program, "a_pos");
            self.attrib_uv = c.glGetAttribLocation(self.program, "a_uv");
        }
        if (self.attrib_pos < 0 or self.attrib_uv < 0 or self.u_tex < 0) return error.MissingAttribute;

        c.glGenBuffers(1, &self.vbo);
        c.glBindBuffer(@intCast(c.GL_ARRAY_BUFFER), self.vbo);
        c.glBufferData(
            @intCast(c.GL_ARRAY_BUFFER),
            @intCast(@sizeOf(@TypeOf(full_quad))),
            &full_quad,
            @intCast(c.GL_STATIC_DRAW),
        );
        c.glGenTextures(1, &self.tex);
        c.glActiveTexture(@intCast(c.GL_TEXTURE0));
        c.glBindTexture(@intCast(c.GL_TEXTURE_2D), self.tex);
        c.glTexParameteri(@intCast(c.GL_TEXTURE_2D), @intCast(c.GL_TEXTURE_MIN_FILTER), @intCast(c.GL_NEAREST));
        c.glTexParameteri(@intCast(c.GL_TEXTURE_2D), @intCast(c.GL_TEXTURE_MAG_FILTER), @intCast(c.GL_NEAREST));
        c.glTexParameteri(@intCast(c.GL_TEXTURE_2D), @intCast(c.GL_TEXTURE_WRAP_S), @intCast(c.GL_CLAMP_TO_EDGE));
        c.glTexParameteri(@intCast(c.GL_TEXTURE_2D), @intCast(c.GL_TEXTURE_WRAP_T), @intCast(c.GL_CLAMP_TO_EDGE));
        try self.rgba.resize(allocator, @as(usize, width) * @as(usize, height) * 4);
        return self;
    }

    pub fn deinit(self: *CpuUploadRenderer) void {
        if (self.program != 0) c.glDeleteProgram(self.program);
        if (self.vbo != 0) c.glDeleteBuffers(1, &self.vbo);
        if (self.tex != 0) c.glDeleteTextures(1, &self.tex);
        self.rgba.deinit(self.allocator);
        self.* = undefined;
    }

    /// Mirrors drm/egl.zig:presentFrame: XRGB8888 -> RGBA8888 byte swizzle,
    /// full-frame glTexImage2D, fullscreen quad, straight-alpha blend.
    pub fn render(self: *CpuUploadRenderer, pixels: []const u32) !void {
        const n: usize = @as(usize, self.width) * @as(usize, self.height);
        if (pixels.len < n) return error.ShortFrame;
        const dst = self.rgba.items;
        for (0..n) |i| {
            const px = pixels[i];
            dst[i * 4 + 0] = @intCast((px >> 16) & 0xFF);
            dst[i * 4 + 1] = @intCast((px >> 8) & 0xFF);
            dst[i * 4 + 2] = @intCast(px & 0xFF);
            dst[i * 4 + 3] = 255;
        }
        c.glViewport(0, 0, @intCast(self.width), @intCast(self.height));
        c.glDisable(@intCast(c.GL_DEPTH_TEST));
        c.glDisable(@intCast(c.GL_CULL_FACE));
        c.glDisable(@intCast(c.GL_SCISSOR_TEST));
        c.glEnable(@intCast(c.GL_BLEND));
        c.glBlendFunc(@intCast(c.GL_SRC_ALPHA), @intCast(c.GL_ONE_MINUS_SRC_ALPHA));
        c.glUseProgram(self.program);
        c.glActiveTexture(@intCast(c.GL_TEXTURE0));
        c.glBindTexture(@intCast(c.GL_TEXTURE_2D), self.tex);
        c.glPixelStorei(@intCast(c.GL_UNPACK_ALIGNMENT), 1);
        c.glTexImage2D(
            @intCast(c.GL_TEXTURE_2D),
            0,
            @intCast(c.GL_RGBA),
            @intCast(self.width),
            @intCast(self.height),
            0,
            @intCast(c.GL_RGBA),
            @intCast(c.GL_UNSIGNED_BYTE),
            dst.ptr,
        );
        c.glUniform1i(self.u_tex, 0);
        c.glBindBuffer(@intCast(c.GL_ARRAY_BUFFER), self.vbo);
        c.glEnableVertexAttribArray(@intCast(self.attrib_pos));
        c.glEnableVertexAttribArray(@intCast(self.attrib_uv));
        c.glVertexAttribPointer(@intCast(self.attrib_pos), 2, @intCast(c.GL_FLOAT), @intCast(c.GL_FALSE), 4 * @sizeOf(f32), ptrAt(0));
        c.glVertexAttribPointer(@intCast(self.attrib_uv), 2, @intCast(c.GL_FLOAT), @intCast(c.GL_FALSE), 4 * @sizeOf(f32), ptrAt(2 * @sizeOf(f32)));
        c.glDrawArrays(@intCast(c.GL_TRIANGLE_STRIP), 0, 4);
        c.glDisableVertexAttribArray(@intCast(self.attrib_pos));
        c.glDisableVertexAttribArray(@intCast(self.attrib_uv));
        c.glBindTexture(@intCast(c.GL_TEXTURE_2D), 0);
        self.upload_bytes = n * 4;
    }
};
