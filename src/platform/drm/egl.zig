//! GBM + EGL presenter for the DRM/KMS backend.
//!
//! Presentation path only (no rendering, no shaders, no CPU framebuffer
//! upload):
//!
//!   DRM fd -> gbm_create_device (dup'ed fd) -> gbm_surface
//!   (GBM_FORMAT_XRGB8888, GBM_BO_USE_SCANOUT | GBM_BO_USE_RENDERING)
//!   -> EGL display via eglGetPlatformDisplay(EGL_PLATFORM_GBM_KHR)
//!   -> EGL config/context (GLES 3.x preferred, GLES 2 fallback)
//!   -> window surface + eglMakeCurrent
//!   -> [caller renders with src/render/gles_renderer.zig into the default
//!       framebuffer, or clears with GL directly]
//!   -> present(): eglSwapBuffers -> gbm_surface_lock_front_buffer
//!      -> addFb2FromBo (AddFB2 / AddFB2WithModifiers)
//!      -> output.flipToFb (atomic plane commit or legacy page flip, waits)
//!      -> drmModeRmFB + gbm_surface_release_buffer of the previous BO.
//!
//! The terminal renderer lives in `src/render/` (`render_list.build` +
//! `gles_renderer.GlesRenderer`); this file only owns GBM, EGL and the
//! swap-chain/DRM flip. The CPU fallback (headless or emergency) uses
//! `Output.presentPixels` on the dumb-buffer path in `output.zig`, not this
//! file.
//!
//! Typical GPU frame:
//!
//!     presenter.beginFrame();               // default framebuffer + viewport
//!     try gpu.render(&list, &atlas, theme_bg, w, h);
//!     try presenter.present(&out);          // swap + AddFB2 + flip + cleanup
//!
//! Teardown order matters: destroy the GL renderer while this context is
//! current, then call `output.deinit()` (restore/disable CRTC) BEFORE
//! `presenter.deinit()` so the framebuffer/BO currently on screen is no longer
//! scanned out when it is destroyed. On VT switch / suspend, tear both down in
//! `on_disable` and re-init in `on_enable`; the CPU-side atlas/font can stay
//! alive and is re-uploaded on the first frame after the new context exists.
//!
//! Validated with Mesa 26.3 / libdrm 2.4.x / libseat 0.9.x on llvmpipe+vkms
//! (see NOTES.md); Intel i915 hardware validation is still on the checklist.

const std = @import("std");
const c = @import("c");
const output = @import("output.zig");
const modifier_mod = @import("modifier.zig");

fn logErr(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "egl: " ++ fmt, args) catch return;
    _ = c.write(2, s.ptr, s.len);
}

pub const Presenter = struct {
    allocator: std.mem.Allocator,
    drm_fd: c_int = -1,
    /// dup() of drm_fd handed to GBM; owned (closed) by gbm_device_destroy.
    gbm_fd: c_int = -1,
    gbm: ?*c.struct_gbm_device = null,
    gbm_surface: ?*c.struct_gbm_surface = null,

    display: c.EGLDisplay = null,
    egl_surface: c.EGLSurface = null,
    context: c.EGLContext = null,
    config: c.EGLConfig = null,
    egl_initialized: bool = false,
    /// Actual context major version (3 when requested and available,
    /// otherwise 2). The GPU renderer needs 3; clearing works in both.
    gles_major: c_int = 2,
    egl_major: c_int = 0,
    egl_minor: c_int = 0,

    width: u32 = 0,
    height: u32 = 0,
    /// Frames presented through this presenter.
    frames: u64 = 0,

    /// Front buffer currently on screen (GBM BO + DRM framebuffer id).
    current_bo: ?*c.struct_gbm_bo = null,
    current_fb_id: u32 = 0,
    /// Buffer submitted by `presentStart` whose page flip is still in flight.
    pending_bo: ?*c.struct_gbm_bo = null,
    pending_fb_id: u32 = 0,
    /// How the GBM surface's buffer layout/modifier contract was established.
    surface_mode: modifier_mod.SurfaceMode = .implicit,

    version_buf: [128]u8 = undefined,
    version_len: usize = 0,
    renderer_buf: [128]u8 = undefined,
    renderer_len: usize = 0,

    pub fn glVersion(self: *const Presenter) []const u8 {
        return self.version_buf[0..self.version_len];
    }

    pub fn glRenderer(self: *const Presenter) []const u8 {
        return self.renderer_buf[0..self.renderer_len];
    }

    /// Request a GLES context major version (`3` preferred; falls back to a
    /// GLES 2 config/context when ES3 is unavailable). Creates the GBM device
    /// and surface, the EGL display/config/context/window surface and makes
    /// the context current on the calling thread.
    pub fn init(
        self: *Presenter,
        allocator: std.mem.Allocator,
        drm_fd: c_int,
        width: u32,
        height: u32,
        gles_major_request: u8,
    ) !void {
        self.* = .{ .allocator = allocator, .drm_fd = drm_fd, .width = width, .height = height };
        if (drm_fd < 0) return error.InvalidFd;
        if (width == 0 or height == 0) return error.InvalidSize;
        errdefer self.deinit();

        // --- GBM device + surface ------------------------------------------
        // Give GBM its own dup of the DRM fd so its lifetime is independent of
        // the session device handle. gbm_device_destroy closes it.
        self.gbm_fd = c.dup(drm_fd);
        if (self.gbm_fd < 0) return error.DupFailed;
        const gbm = c.gbm_create_device(self.gbm_fd);
        if (gbm == null) return error.GbmCreateDeviceFailed;
        self.gbm = gbm;

        const gbm_flags: u32 = @intCast(c.GBM_BO_USE_SCANOUT | c.GBM_BO_USE_RENDERING);
        // Ask GBM for an explicitly linear, scanout-safe surface. Plain
        // gbm_surface_create() lets Mesa 26.3 iris choose a 64K Ys-tiled
        // layout that has no DRM modifier; gbm_bo_get_modifier() then returns
        // garbage/DRM_FORMAT_MOD_INVALID and KMS scans the buffer with the
        // wrong layout (black/corrupt output on Intel). DRM_FORMAT_MOD_LINEAR
        // is 0 and supported by every KMS primary plane.
        const linear_modifiers = [_]u64{modifier_mod.linear};
        var surface_mode: modifier_mod.SurfaceMode = .explicit_linear;
        var surface = c.gbm_surface_create_with_modifiers2(
            self.gbm,
            width,
            height,
            @intCast(c.GBM_FORMAT_XRGB8888),
            &linear_modifiers,
            linear_modifiers.len,
            gbm_flags,
        );
        if (surface == null) {
            // Older drivers/GBM implementations without modifier surfaces:
            // request linear tiling explicitly through the legacy API.
            surface_mode = .linear_flag;
            surface = c.gbm_surface_create(
                self.gbm,
                width,
                height,
                @intCast(c.GBM_FORMAT_XRGB8888),
                gbm_flags | @as(u32, @intCast(c.GBM_BO_USE_LINEAR)),
            );
        }
        if (surface == null) {
            surface_mode = .implicit;
            surface = c.gbm_surface_create(
                self.gbm,
                width,
                height,
                @intCast(c.GBM_FORMAT_XRGB8888),
                gbm_flags,
            );
        }
        if (surface == null) return error.GbmSurfaceCreateFailed;
        self.gbm_surface = surface;
        self.surface_mode = surface_mode;

        // --- EGL display ---------------------------------------------------
        var display: c.EGLDisplay = c.eglGetPlatformDisplay(
            @intCast(c.EGL_PLATFORM_GBM_KHR),
            @ptrCast(self.gbm),
            null,
        );
        if (display == null or display == c.EGL_NO_DISPLAY) {
            display = c.eglGetDisplay(self.gbm);
        }
        if (display == null or display == c.EGL_NO_DISPLAY) return error.EglNoDisplay;
        self.display = display;

        if (c.eglBindAPI(@intCast(c.EGL_OPENGL_ES_API)) == 0) return error.EglBindApiFailed;
        if (c.eglInitialize(self.display, &self.egl_major, &self.egl_minor) == 0) {
            return error.EglInitializeFailed;
        }
        self.egl_initialized = true;

        // --- config + context ----------------------------------------------
        var want_major: c_int = if (gles_major_request >= 3) 3 else 2;
        var config = chooseConfig(self.display, want_major >= 3);
        if (config == null and want_major >= 3) {
            // ES3 config unavailable (old GLES driver): retry with ES2.
            want_major = 2;
            config = chooseConfig(self.display, false);
        }
        const chosen = config orelse return error.EglChooseConfigFailed;
        self.config = chosen;
        self.gles_major = want_major;

        const ctx_attribs = [_]c.EGLint{
            @intCast(c.EGL_CONTEXT_CLIENT_VERSION), want_major,
            @intCast(c.EGL_NONE),
        };
        const ctx = c.eglCreateContext(self.display, self.config, c.EGL_NO_CONTEXT, &ctx_attribs);
        if (ctx == null or ctx == c.EGL_NO_CONTEXT) return error.EglCreateContextFailed;
        self.context = ctx;

        const win: c.EGLNativeWindowType = @ptrCast(self.gbm_surface.?);
        const surf = c.eglCreateWindowSurface(self.display, self.config, win, null);
        if (surf == null or surf == c.EGL_NO_SURFACE) return error.EglCreateWindowSurfaceFailed;
        self.egl_surface = surf;

        if (c.eglMakeCurrent(self.display, self.egl_surface, self.egl_surface, self.context) == 0) {
            return error.EglMakeCurrentFailed;
        }

        self.version_len = copyGlString(c.GL_VERSION, &self.version_buf);
        self.renderer_len = copyGlString(c.GL_RENDERER, &self.renderer_buf);
    }

    /// Make this presenter's EGL context current and bind the GBM surface's
    /// default framebuffer + viewport, ready for rendering. Call before the
    /// GPU renderer (or raw GL clears) and before `present`.
    pub fn beginFrame(self: *Presenter) void {
        _ = c.eglMakeCurrent(self.display, self.egl_surface, self.egl_surface, self.context);
        c.glBindFramebuffer(@intCast(c.GL_FRAMEBUFFER), 0);
        c.glViewport(0, 0, @intCast(self.width), @intCast(self.height));
    }

    /// Make this presenter's EGL context current without touching the
    /// framebuffer/viewport (used when an external renderer manages its own
    /// targets; `makeCurrent` is idempotent).
    pub fn makeCurrent(self: *Presenter) !void {
        if (self.display == null or self.egl_surface == null) return error.PresenterNotInitialized;
        if (c.eglMakeCurrent(self.display, self.egl_surface, self.egl_surface, self.context) == 0) {
            return error.EglMakeCurrentFailed;
        }
    }

    /// Swap the EGL window surface and submit the new GBM front buffer as an
    /// asynchronous page flip. The caller must call `completeFlip(out)` after
    /// the matching DRM flip-complete event (or `abortPending(out)` on error).
    pub fn presentStart(
        self: *Presenter,
        out: *output.Output,
        damage: ?[]const output.DamageRect,
    ) !void {
        if (self.display == null or self.egl_surface == null) return error.PresenterNotInitialized;
        if (self.pending_fb_id != 0 or out.flipPending()) return error.FlipInFlight;
        if (c.eglSwapBuffers(self.display, self.egl_surface) == 0) {
            return error.EglSwapBuffersFailed;
        }
        const new_bo = c.gbm_surface_lock_front_buffer(self.gbm_surface) orelse {
            return error.GbmLockFrontBufferFailed;
        };
        const fb_id = addFb2FromBo(out.fd, new_bo, self.surface_mode) catch |err| {
            c.gbm_surface_release_buffer(self.gbm_surface, new_bo);
            return err;
        };
        out.startFlip(fb_id, damage) catch |err| {
            _ = c.drmModeRmFB(out.fd, fb_id);
            c.gbm_surface_release_buffer(self.gbm_surface, new_bo);
            return err;
        };
        self.pending_bo = new_bo;
        self.pending_fb_id = fb_id;
    }

    /// Move the completed pending buffer to current and release the previous
    /// front buffer. Safe to call when nothing is pending.
    pub fn completeFlip(self: *Presenter, out: *output.Output) void {
        if (self.pending_fb_id == 0) return;
        if (self.current_fb_id != 0) _ = c.drmModeRmFB(out.fd, self.current_fb_id);
        if (self.current_bo) |old_bo| {
            if (self.gbm_surface != null) c.gbm_surface_release_buffer(self.gbm_surface, old_bo);
        }
        self.current_bo = self.pending_bo;
        self.current_fb_id = self.pending_fb_id;
        self.pending_bo = null;
        self.pending_fb_id = 0;
        self.frames += 1;
    }

    /// Drop an in-flight buffer without making it current (after a flip
    /// timeout or abort). The previous front buffer stays current.
    pub fn abortPending(self: *Presenter, out: *output.Output) void {
        if (self.pending_fb_id == 0) return;
        _ = c.drmModeRmFB(out.fd, self.pending_fb_id);
        if (self.pending_bo) |bo| {
            if (self.gbm_surface != null) c.gbm_surface_release_buffer(self.gbm_surface, bo);
        }
        self.pending_bo = null;
        self.pending_fb_id = 0;
    }

    pub fn hasPending(self: *const Presenter) bool {
        return self.pending_fb_id != 0;
    }

    /// Synchronous convenience wrapper (probe tool / legacy callers): submit
    /// a frame, wait for the page flip, then release the previous buffer.
    pub fn present(self: *Presenter, out: *output.Output) !void {
        if (self.display == null or self.egl_surface == null) return error.PresenterNotInitialized;
        if (out.flipPending()) try out.waitFlip(out.flip_timeout_ms);
        try self.presentStart(out, null);
        if (out.flipPending()) {
            out.waitFlip(out.flip_timeout_ms) catch |err| {
                self.abortPending(out);
                return err;
            };
        }
        self.completeFlip(out);
    }

    /// Tear down GL-adjacent presenter state. Call `output.deinit()` first so
    /// the front buffer is no longer scanned out, and destroy the GL renderer
    /// (e.g. `GlesRenderer.deinit`) before this so its objects are deleted
    /// while the context is still current. Idempotent.
    pub fn deinit(self: *Presenter) void {
        // Destroy the framebuffer referencing the last GBM BO (safe once the
        // CRTC no longer scans it out).
        if (self.drm_fd >= 0 and self.current_fb_id != 0) {
            _ = c.drmModeRmFB(self.drm_fd, self.current_fb_id);
            self.current_fb_id = 0;
        }
        if (self.gbm_surface != null and self.pending_bo != null) {
            c.gbm_surface_release_buffer(self.gbm_surface, self.pending_bo);
            self.pending_bo = null;
        }
        if (self.pending_fb_id != 0) {
            if (self.drm_fd >= 0) _ = c.drmModeRmFB(self.drm_fd, self.pending_fb_id);
            self.pending_fb_id = 0;
        }
        if (self.gbm_surface != null and self.current_bo != null) {
            c.gbm_surface_release_buffer(self.gbm_surface, self.current_bo);
            self.current_bo = null;
        }

        if (self.display != null) {
            if (self.context != null and self.egl_surface != null) {
                _ = c.eglMakeCurrent(self.display, c.EGL_NO_SURFACE, c.EGL_NO_SURFACE, c.EGL_NO_CONTEXT);
            }
            if (self.egl_surface != null) {
                _ = c.eglDestroySurface(self.display, self.egl_surface);
                self.egl_surface = null;
            }
            if (self.context != null) {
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

        if (self.gbm_surface != null) {
            c.gbm_surface_destroy(self.gbm_surface);
            self.gbm_surface = null;
        }
        if (self.gbm != null) {
            c.gbm_device_destroy(self.gbm);
            self.gbm = null;
            self.gbm_fd = -1; // closed by gbm_device_destroy
        } else if (self.gbm_fd >= 0) {
            _ = c.close(self.gbm_fd);
            self.gbm_fd = -1;
        }
    }
};

fn chooseConfig(display: c.EGLDisplay, es3: bool) ?c.EGLConfig {
    const attribs = [_]c.EGLint{
        @intCast(c.EGL_SURFACE_TYPE),    @intCast(c.EGL_WINDOW_BIT),
        @intCast(c.EGL_RENDERABLE_TYPE), if (es3) @intCast(c.EGL_OPENGL_ES3_BIT) else @intCast(c.EGL_OPENGL_ES2_BIT),
        @intCast(c.EGL_RED_SIZE),        8,
        @intCast(c.EGL_GREEN_SIZE),      8,
        @intCast(c.EGL_BLUE_SIZE),       8,
        @intCast(c.EGL_ALPHA_SIZE),      8,
        @intCast(c.EGL_DEPTH_SIZE),      0,
        @intCast(c.EGL_STENCIL_SIZE),    0,
        @intCast(c.EGL_NONE),
    };
    var config: c.EGLConfig = null;
    var num: c.EGLint = 0;
    if (c.eglChooseConfig(display, &attribs, &config, 1, &num) == 0) return null;
    if (num < 1) return null;
    return config;
}

/// Wrap a GBM BO in a DRM framebuffer according to the surface's modifier
/// contract. Linear/implicit layouts use plain AddFB2; a valid non-linear
/// modifier uses AddFB2WithModifiers and is never silently downgraded to a
/// plain framebuffer (which would make KMS scan tiled memory with the wrong
/// layout).
pub fn addFb2FromBo(fd: c_int, bo: *c.struct_gbm_bo, mode: modifier_mod.SurfaceMode) !u32 {
    var handles = [_]u32{ c.gbm_bo_get_handle(bo).u32, 0, 0, 0 };
    var pitches = [_]u32{ c.gbm_bo_get_stride(bo), 0, 0, 0 };
    var offsets = [_]u32{ c.gbm_bo_get_offset(bo, 0), 0, 0, 0 };

    const width = c.gbm_bo_get_width(bo);
    const height = c.gbm_bo_get_height(bo);
    const format = c.gbm_bo_get_format(bo);
    const modifier = c.gbm_bo_get_modifier(bo);

    const action = modifier_mod.addFbAction(modifier, mode) catch |err| {
        logErr(
            "rejecting GBM buffer: {d}x{d} fmt=0x{x} modifier=0x{x} does not match {s} contract\n",
            .{ width, height, format, modifier, @tagName(mode) },
        );
        return err;
    };

    var fb_id: u32 = 0;
    const rc: c_int = switch (action) {
        .plain => c.drmModeAddFB2(fd, width, height, format, &handles, &pitches, &offsets, &fb_id, 0),
        .modifiers => c.drmModeAddFB2WithModifiers(
            fd,
            width,
            height,
            format,
            &handles,
            &pitches,
            &offsets,
            &modifier,
            &fb_id,
            @intCast(c.DRM_MODE_FB_MODIFIERS),
        ),
    };
    if (rc != 0) {
        logErr(
            "AddFB2 failed: {d}x{d} fmt=0x{x} handle={d} pitch={d} offset={d} modifier=0x{x} mode={s} errno={d}\n",
            .{ width, height, format, handles[0], pitches[0], offsets[0], modifier, @tagName(mode), std.c._errno().* },
        );
        return error.AddFb2Failed;
    }
    return fb_id;
}

fn copyGlString(which: c_int, dst: []u8) usize {
    const p = c.glGetString(@intCast(which));
    if (p == null) return 0;
    const s = std.mem.span(@as([*:0]const u8, @ptrCast(p)));
    const n = @min(s.len, dst.len - 1);
    @memcpy(dst[0..n], s[0..n]);
    return n;
}
