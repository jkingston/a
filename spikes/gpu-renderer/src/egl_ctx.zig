//! EGL surfaceless offscreen context + FBO + readback.
//!
//! This is the headless test/present path for the spike (no /dev/dri needed):
//! `EGL_PLATFORM_SURFACELESS_MESA` + `EGL_NO_SURFACE` (EGL_KHR_surfaceless_context)
//! and an RGBA8 FBO that stands in for the GBM/EGL window surface that
//! `src/platform/drm/egl.zig` presents on real hardware. GL calls are the same;
//! only the surface/swap step and the DRM flip differ.

const std = @import("std");
const c = @import("c");
const util = @import("util.zig");

pub const Api = enum {
    gles3,
    gles2,

    pub fn label(self: Api) []const u8 {
        return switch (self) {
            .gles3 => "es3",
            .gles2 => "es2",
        };
    }

    pub fn parse(s: []const u8) ?Api {
        if (std.mem.eql(u8, s, "es3") or std.mem.eql(u8, s, "gles3") or std.mem.eql(u8, s, "3")) return .gles3;
        if (std.mem.eql(u8, s, "es2") or std.mem.eql(u8, s, "gles2") or std.mem.eql(u8, s, "2")) return .gles2;
        return null;
    }
};

fn logErr(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "egl_ctx: " ++ fmt, args) catch return;
    _ = c.write(2, s.ptr, s.len);
}

pub const Offscreen = struct {
    allocator: std.mem.Allocator,
    api: Api,
    width: u32,
    height: u32,

    display: c.EGLDisplay = null,
    context: c.EGLContext = null,
    config: c.EGLConfig = null,
    egl_initialized: bool = false,
    current: bool = false,

    fbo: c.GLuint = 0,
    color_tex: c.GLuint = 0,

    version_buf: [160]u8 = undefined,
    version_len: usize = 0,
    renderer_buf: [160]u8 = undefined,
    renderer_len: usize = 0,
    vendor_buf: [160]u8 = undefined,
    vendor_len: usize = 0,
    glsl_buf: [160]u8 = undefined,
    glsl_len: usize = 0,
    egl_version_buf: [160]u8 = undefined,
    egl_version_len: usize = 0,

    pub fn glVersion(self: *const Offscreen) []const u8 {
        return self.version_buf[0..self.version_len];
    }
    pub fn glRenderer(self: *const Offscreen) []const u8 {
        return self.renderer_buf[0..self.renderer_len];
    }
    pub fn glVendor(self: *const Offscreen) []const u8 {
        return self.vendor_buf[0..self.vendor_len];
    }
    pub fn glslVersion(self: *const Offscreen) []const u8 {
        return self.glsl_buf[0..self.glsl_len];
    }
    pub fn eglVersion(self: *const Offscreen) []const u8 {
        return self.egl_version_buf[0..self.egl_version_len];
    }

    pub fn init(allocator: std.mem.Allocator, api: Api, width: u32, height: u32) !Offscreen {
        if (width == 0 or height == 0) return error.InvalidSize;
        var self: Offscreen = .{
            .allocator = allocator,
            .api = api,
            .width = width,
            .height = height,
        };
        errdefer self.deinit();

        // EGL 1.5 surfaceless platform (Mesa). Fall back to the default display
        // (works when EGL_PLATFORM=surfaceless / GBM / device is configured).
        var display: c.EGLDisplay = c.eglGetPlatformDisplay(
            @intCast(c.EGL_PLATFORM_SURFACELESS_MESA),
            null,
            null,
        );
        if (display == null or display == c.EGL_NO_DISPLAY) {
            display = c.eglGetDisplay(null);
        }
        if (display == null or display == c.EGL_NO_DISPLAY) {
            logErr("no EGL display (surfaceless/default failed)\n", .{});
            return error.EglNoDisplay;
        }
        self.display = display;

        if (c.eglBindAPI(@intCast(c.EGL_OPENGL_ES_API)) == 0) return error.EglBindApiFailed;
        var emaj: c.EGLint = 0;
        var emin: c.EGLint = 0;
        if (c.eglInitialize(self.display, &emaj, &emin) == 0) {
            logErr("eglInitialize failed (0x{x})\n", .{c.eglGetError()});
            return error.EglInitializeFailed;
        }
        self.egl_initialized = true;
        self.egl_version_len = if (std.fmt.bufPrint(&self.egl_version_buf, "EGL {d}.{d}", .{ emaj, emin })) |s| s.len else |_| 0;

        // Surfaceless context: no surface type required. ES3 configs first;
        // the ES2 path only asks for ES2 renderable.
        const renderable: c.EGLint = switch (api) {
            .gles3 => @intCast(c.EGL_OPENGL_ES3_BIT),
            .gles2 => @intCast(c.EGL_OPENGL_ES2_BIT),
        };
        const config_attribs = [_]c.EGLint{
            @intCast(c.EGL_SURFACE_TYPE),    0,
            @intCast(c.EGL_RENDERABLE_TYPE), renderable,
            @intCast(c.EGL_RED_SIZE),        8,
            @intCast(c.EGL_GREEN_SIZE),      8,
            @intCast(c.EGL_BLUE_SIZE),       8,
            @intCast(c.EGL_ALPHA_SIZE),      8,
            @intCast(c.EGL_DEPTH_SIZE),      0,
            @intCast(c.EGL_STENCIL_SIZE),    0,
            @intCast(c.EGL_NONE),
        };
        var cfg: c.EGLConfig = null;
        var num: c.EGLint = 0;
        if (c.eglChooseConfig(self.display, &config_attribs, &cfg, 1, &num) == 0 or num < 1) {
            logErr("eglChooseConfig failed for {s} (err 0x{x})\n", .{ api.label(), c.eglGetError() });
            return error.EglChooseConfigFailed;
        }
        self.config = cfg;

        const client_version: c.EGLint = switch (api) {
            .gles3 => 3,
            .gles2 => 2,
        };
        const ctx_attribs = [_]c.EGLint{
            @intCast(c.EGL_CONTEXT_CLIENT_VERSION), client_version,
            @intCast(c.EGL_NONE),
        };
        const ctx = c.eglCreateContext(self.display, self.config, c.EGL_NO_CONTEXT, &ctx_attribs);
        if (ctx == null or ctx == c.EGL_NO_CONTEXT) {
            logErr("eglCreateContext({s}) failed (err 0x{x})\n", .{ api.label(), c.eglGetError() });
            return error.EglCreateContextFailed;
        }
        self.context = ctx;

        // EGL_KHR_surfaceless_context: make current with no surface and render
        // to an FBO. No pbuffer/window is needed for the offscreen path.
        if (c.eglMakeCurrent(self.display, c.EGL_NO_SURFACE, c.EGL_NO_SURFACE, self.context) == 0) {
            logErr("eglMakeCurrent(surfaceless) failed (err 0x{x})\n", .{c.eglGetError()});
            return error.EglMakeCurrentFailed;
        }
        self.current = true;

        self.version_len = copyGlString(c.GL_VERSION, &self.version_buf);
        self.renderer_len = copyGlString(c.GL_RENDERER, &self.renderer_buf);
        self.vendor_len = copyGlString(c.GL_VENDOR, &self.vendor_buf);
        self.glsl_len = copyGlString(c.GL_SHADING_LANGUAGE_VERSION, &self.glsl_buf);

        try self.createFbo();
        return self;
    }

    fn createFbo(self: *Offscreen) !void {
        c.glGenFramebuffers(1, &self.fbo);
        if (self.fbo == 0) return error.GenFramebufferFailed;
        c.glBindFramebuffer(@intCast(c.GL_FRAMEBUFFER), self.fbo);

        c.glGenTextures(1, &self.color_tex);
        if (self.color_tex == 0) return error.GenTextureFailed;
        c.glBindTexture(@intCast(c.GL_TEXTURE_2D), self.color_tex);
        const w: c.GLsizei = @intCast(self.width);
        const h: c.GLsizei = @intCast(self.height);
        const internal: c.GLint = switch (self.api) {
            .gles3 => @intCast(c.GL_RGBA8),
            .gles2 => @intCast(c.GL_RGBA),
        };
        c.glTexImage2D(
            @intCast(c.GL_TEXTURE_2D),
            0,
            internal,
            w,
            h,
            0,
            @intCast(c.GL_RGBA),
            @intCast(c.GL_UNSIGNED_BYTE),
            null,
        );
        c.glTexParameteri(@intCast(c.GL_TEXTURE_2D), @intCast(c.GL_TEXTURE_MIN_FILTER), @intCast(c.GL_NEAREST));
        c.glTexParameteri(@intCast(c.GL_TEXTURE_2D), @intCast(c.GL_TEXTURE_MAG_FILTER), @intCast(c.GL_NEAREST));
        c.glTexParameteri(@intCast(c.GL_TEXTURE_2D), @intCast(c.GL_TEXTURE_WRAP_S), @intCast(c.GL_CLAMP_TO_EDGE));
        c.glTexParameteri(@intCast(c.GL_TEXTURE_2D), @intCast(c.GL_TEXTURE_WRAP_T), @intCast(c.GL_CLAMP_TO_EDGE));
        c.glFramebufferTexture2D(
            @intCast(c.GL_FRAMEBUFFER),
            @intCast(c.GL_COLOR_ATTACHMENT0),
            @intCast(c.GL_TEXTURE_2D),
            self.color_tex,
            0,
        );
        const status = c.glCheckFramebufferStatus(@intCast(c.GL_FRAMEBUFFER));
        if (status != @as(c.GLenum, @intCast(c.GL_FRAMEBUFFER_COMPLETE))) {
            logErr("FBO incomplete: 0x{x}\n", .{status});
            return error.FramebufferIncomplete;
        }
        c.glBindTexture(@intCast(c.GL_TEXTURE_2D), 0);
    }

    /// Bind the offscreen target and set the viewport for a frame.
    pub fn begin(self: *Offscreen) void {
        c.glBindFramebuffer(@intCast(c.GL_FRAMEBUFFER), self.fbo);
        c.glViewport(0, 0, @intCast(self.width), @intCast(self.height));
        c.glDisable(@intCast(c.GL_SCISSOR_TEST));
    }

    /// Read back the FBO as top-down XRGB8888 (`0xFFRRGGBB`), matching
    /// `render.frame.Frame`. `glReadPixels` returns bottom-up rows, so rows are
    /// flipped here; alpha is discarded (the scanout buffer is XRGB).
    pub fn readXrgb(self: *Offscreen, allocator: std.mem.Allocator) ![]u32 {
        const n: usize = @as(usize, self.width) * @as(usize, self.height);
        const rgba = try allocator.alloc(u8, n * 4);
        defer allocator.free(rgba);
        c.glPixelStorei(@intCast(c.GL_PACK_ALIGNMENT), 1);
        c.glReadPixels(0, 0, @intCast(self.width), @intCast(self.height), @intCast(c.GL_RGBA), @intCast(c.GL_UNSIGNED_BYTE), rgba.ptr);
        const out = try allocator.alloc(u32, n);
        for (0..self.height) |y| {
            const src_row = (@as(usize, self.height) - 1 - y) * @as(usize, self.width);
            const dst_row = y * @as(usize, self.width);
            for (0..self.width) |x| {
                const s = (src_row + x) * 4;
                const r: u32 = rgba[s + 0];
                const g: u32 = rgba[s + 1];
                const b: u32 = rgba[s + 2];
                out[dst_row + x] = 0xFF000000 | (r << 16) | (g << 8) | b;
            }
        }
        return out;
    }

    /// Read back RGBA bytes (bottom-up, as GL returns them).
    pub fn readRgbaRaw(self: *Offscreen, buf: []u8) void {
        c.glPixelStorei(@intCast(c.GL_PACK_ALIGNMENT), 1);
        c.glReadPixels(0, 0, @intCast(self.width), @intCast(self.height), @intCast(c.GL_RGBA), @intCast(c.GL_UNSIGNED_BYTE), buf.ptr);
    }

    /// True when `name` is advertised. ES3 needs glGetStringi; ES2 uses the
    /// space-separated GL_EXTENSIONS string.
    pub fn hasExtension(self: *Offscreen, name: []const u8) bool {
        switch (self.api) {
            .gles3 => {
                var count: c.GLint = 0;
                c.glGetIntegerv(@intCast(c.GL_NUM_EXTENSIONS), &count);
                var i: c.GLuint = 0;
                while (i < @as(c.GLuint, @intCast(count))) : (i += 1) {
                    const p = c.glGetStringi(@intCast(c.GL_EXTENSIONS), i);
                    if (p == null) continue;
                    const s = std.mem.span(@as([*:0]const u8, @ptrCast(p)));
                    if (std.mem.eql(u8, s, name)) return true;
                }
                return false;
            },
            .gles2 => {
                const p = c.glGetString(@intCast(c.GL_EXTENSIONS));
                if (p == null) return false;
                const s = std.mem.span(@as([*:0]const u8, @ptrCast(p)));
                var it = std.mem.tokenizeScalar(u8, s, ' ');
                while (it.next()) |tok| {
                    if (std.mem.eql(u8, tok, name)) return true;
                }
                return false;
            },
        }
    }

    pub fn extensionCount(self: *Offscreen) usize {
        switch (self.api) {
            .gles3 => {
                var count: c.GLint = 0;
                c.glGetIntegerv(@intCast(c.GL_NUM_EXTENSIONS), &count);
                return @intCast(@max(count, 0));
            },
            .gles2 => {
                const p = c.glGetString(@intCast(c.GL_EXTENSIONS));
                if (p == null) return 0;
                const s = std.mem.span(@as([*:0]const u8, @ptrCast(p)));
                var n: usize = 0;
                var it = std.mem.tokenizeScalar(u8, s, ' ');
                while (it.next()) |_| n += 1;
                return n;
            },
        }
    }

    pub fn makeCurrent(self: *Offscreen) !void {
        if (self.current) return;
        if (c.eglMakeCurrent(self.display, c.EGL_NO_SURFACE, c.EGL_NO_SURFACE, self.context) == 0) {
            return error.EglMakeCurrentFailed;
        }
        self.current = true;
    }

    pub fn releaseCurrent(self: *Offscreen) void {
        if (!self.current) return;
        _ = c.eglMakeCurrent(self.display, c.EGL_NO_SURFACE, c.EGL_NO_SURFACE, c.EGL_NO_CONTEXT);
        self.current = false;
    }

    pub fn deinit(self: *Offscreen) void {
        if (self.display != null) {
            _ = c.eglMakeCurrent(self.display, c.EGL_NO_SURFACE, c.EGL_NO_SURFACE, self.context);
            if (self.fbo != 0) {
                c.glDeleteFramebuffers(1, &self.fbo);
                self.fbo = 0;
            }
            if (self.color_tex != 0) {
                c.glDeleteTextures(1, &self.color_tex);
                self.color_tex = 0;
            }
            _ = c.eglMakeCurrent(self.display, c.EGL_NO_SURFACE, c.EGL_NO_SURFACE, c.EGL_NO_CONTEXT);
            if (self.context != null and self.context != c.EGL_NO_CONTEXT) {
                _ = c.eglDestroyContext(self.display, self.context);
                self.context = null;
            }
            if (self.egl_initialized) {
                _ = c.eglTerminate(self.display);
                self.egl_initialized = false;
            }
            _ = c.eglReleaseThread();
            self.display = null;
        }
        self.current = false;
    }
};

fn copyGlString(which: c_int, dst: []u8) usize {
    const p = c.glGetString(@intCast(which));
    if (p == null) return 0;
    const s = std.mem.span(@as([*:0]const u8, @ptrCast(p)));
    const n = @min(s.len, dst.len - 1);
    @memcpy(dst[0..n], s[0..n]);
    return n;
}

test "Api parsing" {
    const testing = std.testing;
    try testing.expectEqual(Api.gles3, Api.parse("es3").?);
    try testing.expectEqual(Api.gles2, Api.parse("es2").?);
    try testing.expect(Api.parse("vulkan") == null);
}

comptime {
    _ = util;
}
