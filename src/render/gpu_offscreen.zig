//! Offscreen EGL-surfaceless GLES3 target for GPU tests and the benchmark.
//!
//! Test/tooling helper only — never imported by the production renderer. It
//! creates an EGL display via `EGL_PLATFORM_SURFACELESS_MESA`, a GLES 3.0
//! context (no window/pbuffer; `EGL_KHR_surfaceless_context`), and an RGBA8
//! FBO that stands in for the GBM/EGL window surface used by
//! `src/platform/drm/egl.zig`. Readback flips rows to top-down XRGB8888 so the
//! pixels can be compared with the CPU `render.frame.Frame` reference.
//!
//! Imports the translated EGL/GLES bindings as `c_gles` (see build.zig).

const std = @import("std");
const c = @import("c_gles");

fn logErr(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("gpu_offscreen: " ++ fmt ++ "\n", args);
}

pub const Offscreen = struct {
    allocator: std.mem.Allocator,
    width: u32,
    height: u32,
    display: c.EGLDisplay = null,
    context: c.EGLContext = null,
    config: c.EGLConfig = null,
    egl_initialized: bool = false,
    fbo: c.GLuint = 0,
    color_tex: c.GLuint = 0,
    renderer_buf: [160]u8 = undefined,
    renderer_len: usize = 0,
    version_buf: [160]u8 = undefined,
    version_len: usize = 0,

    pub fn init(allocator: std.mem.Allocator, width: u32, height: u32) !Offscreen {
        if (width == 0 or height == 0) return error.InvalidSize;
        var self: Offscreen = .{ .allocator = allocator, .width = width, .height = height };
        errdefer self.deinit();

        var display: c.EGLDisplay = c.eglGetPlatformDisplay(
            @intCast(c.EGL_PLATFORM_SURFACELESS_MESA),
            null,
            null,
        );
        if (display == null or display == c.EGL_NO_DISPLAY) display = c.eglGetDisplay(null);
        if (display == null or display == c.EGL_NO_DISPLAY) {
            logErr("no EGL display (surfaceless and default failed; try LIBGL_ALWAYS_SOFTWARE=1)", .{});
            return error.EglNoDisplay;
        }
        self.display = display;

        if (c.eglBindAPI(@intCast(c.EGL_OPENGL_ES_API)) == 0) return error.EglBindApiFailed;
        var emaj: c.EGLint = 0;
        var emin: c.EGLint = 0;
        if (c.eglInitialize(self.display, &emaj, &emin) == 0) {
            logErr("eglInitialize failed (0x{x})", .{c.eglGetError()});
            return error.EglInitializeFailed;
        }
        self.egl_initialized = true;

        // Surfaceless context: no surface type required, GLES 3 renderable.
        const config_attribs = [_]c.EGLint{
            @intCast(c.EGL_SURFACE_TYPE),    0,
            @intCast(c.EGL_RENDERABLE_TYPE), @intCast(c.EGL_OPENGL_ES3_BIT),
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
            logErr("eglChooseConfig failed for GLES3 (err 0x{x})", .{c.eglGetError()});
            return error.EglChooseConfigFailed;
        }
        self.config = cfg;

        const ctx_attribs = [_]c.EGLint{
            @intCast(c.EGL_CONTEXT_CLIENT_VERSION), 3,
            @intCast(c.EGL_NONE),
        };
        const ctx = c.eglCreateContext(self.display, self.config, c.EGL_NO_CONTEXT, &ctx_attribs);
        if (ctx == null or ctx == c.EGL_NO_CONTEXT) {
            logErr("eglCreateContext(GLES3) failed (err 0x{x})", .{c.eglGetError()});
            return error.EglCreateContextFailed;
        }
        self.context = ctx;
        if (c.eglMakeCurrent(self.display, c.EGL_NO_SURFACE, c.EGL_NO_SURFACE, self.context) == 0) {
            logErr("eglMakeCurrent(surfaceless) failed (err 0x{x})", .{c.eglGetError()});
            return error.EglMakeCurrentFailed;
        }

        self.version_len = copyGlString(c.GL_VERSION, &self.version_buf);
        self.renderer_len = copyGlString(c.GL_RENDERER, &self.renderer_buf);
        if (!std.mem.startsWith(u8, self.glVersion(), "OpenGL ES 3")) {
            logErr("expected a GLES3 context, got: {s}", .{self.glVersion()});
            return error.NotGles3;
        }

        c.glGenFramebuffers(1, &self.fbo);
        if (self.fbo == 0) return error.GenFramebufferFailed;
        c.glBindFramebuffer(@intCast(c.GL_FRAMEBUFFER), self.fbo);
        c.glGenTextures(1, &self.color_tex);
        if (self.color_tex == 0) return error.GenTextureFailed;
        c.glBindTexture(@intCast(c.GL_TEXTURE_2D), self.color_tex);
        c.glTexImage2D(
            @intCast(c.GL_TEXTURE_2D),
            0,
            @intCast(c.GL_RGBA8),
            @intCast(width),
            @intCast(height),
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
        if (c.glCheckFramebufferStatus(@intCast(c.GL_FRAMEBUFFER)) != @as(c.GLenum, @intCast(c.GL_FRAMEBUFFER_COMPLETE))) {
            return error.FramebufferIncomplete;
        }
        c.glBindTexture(@intCast(c.GL_TEXTURE_2D), 0);
        return self;
    }

    pub fn glVersion(self: *const Offscreen) []const u8 {
        return self.version_buf[0..self.version_len];
    }

    pub fn glRenderer(self: *const Offscreen) []const u8 {
        return self.renderer_buf[0..self.renderer_len];
    }

    /// Bind the offscreen FBO and viewport before calling `GlesRenderer.render`.
    pub fn begin(self: *Offscreen) void {
        c.glBindFramebuffer(@intCast(c.GL_FRAMEBUFFER), self.fbo);
        c.glViewport(0, 0, @intCast(self.width), @intCast(self.height));
        c.glDisable(@intCast(c.GL_SCISSOR_TEST));
    }

    /// Wait for rendering and read the FBO back as top-down XRGB8888.
    pub fn readXrgb(self: *Offscreen, allocator: std.mem.Allocator) ![]u32 {
        c.glFinish();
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
