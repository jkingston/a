//! DRM/KMS output: modeset + double-buffered dumb-buffer presentation.
//!
//! * Prefers the atomic API (DRM_CLIENT_CAP_ATOMIC + UNIVERSAL_PLANES):
//!   -> connector CRTC_ID, CRTC MODE_ID/ACTIVE, primary plane FB_ID/CRTC_*/
//!      SRC_* are committed with DRM_MODE_ATOMIC_ALLOW_MODESET.
//! * Falls back to legacy drmModeSetCrtc + drmModePageFlip when atomic is not
//!   available or the atomic modeset is rejected.
//! * Two XRGB8888 dumb buffers (drm_mode_create_dumb + mmap + drmModeAddFB)
//!   are flipped with a page-flip event. `startFlip` submits asynchronously;
//!   the app polls the DRM fd and calls `drainFlipEvents` (or uses the sync
//!   `waitFlip`/`flipToFb` wrappers).
//! * `deinit` restores the original CRTC state (or disables the CRTC if it was
//!   off), destroys framebuffers/dumb buffers and the mode property blob.
//! * The DRM fd is borrowed from the caller (usually session.DeviceHandle.fd);
//!   `deinit` never closes it.
//! * GBM/EGL buffers are presented through the same plane via `startFlip` /
//!   `flipToFb`.
//! * A legacy KMS cursor buffer (32x32 ARGB) is allocated when possible for
//!   hardware cursor presentation; failure leaves the software cursor path.
//! * Atomic modesets clear stale cursor/overlay planes before taking over, and
//!   page flips can carry `FB_DAMAGE_CLIPS` rectangles.

const std = @import("std");
const c = @import("c");
const device = @import("device.zig");
const gamma = @import("gamma.zig");
const pattern = @import("pattern.zig");

const obj_connector: u32 = @intCast(c.DRM_MODE_OBJECT_CONNECTOR);
const obj_plane: u32 = @intCast(c.DRM_MODE_OBJECT_PLANE);

pub const Backend = enum { atomic, legacy };

pub const Config = struct {
    connector_id: ?u32 = null,
    crtc_id: ?u32 = null,
    /// Try atomic modeset/page flip when the driver exposes everything needed.
    prefer_atomic: bool = true,
    /// Allow falling back to legacy SetCrtc if atomic is unavailable or fails.
    allow_legacy_fallback: bool = true,
    /// Initial pattern drawn into the first framebuffer during modeset.
    initial_fill: pattern.Fill = .bars,
    /// Solid XRGB8888 colour used with `.solid` (and as the modeset fill).
    initial_color: u32 = 0x00101824,
};

pub const FrameBuffer = struct {
    fb_id: u32 = 0,
    handle: u32 = 0,
    pitch: u32 = 0,
    size: u64 = 0,
    map: ?[*]u8 = null,
    width: u32 = 0,
    height: u32 = 0,
};

/// Same layout as DRM `struct drm_mode_rect`: x1/y1 inclusive, x2/y2
/// exclusive. Used for the primary plane `FB_DAMAGE_CLIPS` blob.
pub const DamageRect = c.struct_drm_mode_rect;

const CursorBuffer = struct {
    handle: u32 = 0,
    fb_id: u32 = 0,
    pitch: u32 = 0,
    size: u64 = 0,
    map: ?[*]u8 = null,
    width: u32 = 32,
    height: u32 = 32,
};

const SavedCrtc = struct {
    fb_id: u32 = 0,
    x: u32 = 0,
    y: u32 = 0,
    mode_valid: bool = false,
    mode: c.drmModeModeInfo = std.mem.zeroes(c.drmModeModeInfo),
    connectors: [8]u32 = .{ 0, 0, 0, 0, 0, 0, 0, 0 },
    connector_count: usize = 0,
};

const PlaneProps = struct {
    fb_id: u32 = 0,
    crtc_id: u32 = 0,
    src_x: u32 = 0,
    src_y: u32 = 0,
    src_w: u32 = 0,
    src_h: u32 = 0,
    crtc_x: u32 = 0,
    crtc_y: u32 = 0,
    crtc_w: u32 = 0,
    crtc_h: u32 = 0,
    /// Optional FB_DAMAGE_CLIPS property (0 when unsupported).
    damage_clips: u32 = 0,

    fn allPresent(self: PlaneProps) bool {
        const fields = [_]u32{
            self.fb_id, self.crtc_id, self.src_x,  self.src_y,  self.src_w,
            self.src_h, self.crtc_x,  self.crtc_y, self.crtc_w, self.crtc_h,
        };
        for (fields) |f| {
            if (f == 0) return false;
        }
        return true;
    }
};

pub const Output = struct {
    allocator: std.mem.Allocator,
    fd: c_int = -1,
    backend: Backend = .legacy,
    caps: device.Caps = .{},
    target: device.Target = undefined,
    mode: c.drmModeModeInfo = std.mem.zeroes(c.drmModeModeInfo),
    width: u32 = 0,
    height: u32 = 0,

    // Atomic object property ids.
    crtc_mode_id_prop: u32 = 0,
    crtc_active_prop: u32 = 0,
    conn_crtc_id_prop: u32 = 0,
    connector_dpms_prop: u32 = 0,
    plane_props: PlaneProps = .{},
    cursor_plane_id: u32 = 0,
    cursor_props: PlaneProps = .{},
    mode_blob_id: u32 = 0,

    gamma_caps: device.CrtcGamma = .{},

    fbs: [2]FrameBuffer = .{ .{}, .{} },
    fb_count: usize = 0,
    front: usize = 0,
    modeset_done: bool = false,
    active: bool = false,
    flip_pending: bool = false,
    flip_started_ms: i64 = 0,
    flip_timeout_ms: i32 = 1000,
    saved: SavedCrtc = .{},

    cursor: CursorBuffer = .{},
    cursor_loaded: bool = false,
    cursor_failed: bool = false,
    cursor_last_x: i32 = 0,
    cursor_last_y: i32 = 0,

    pub fn init(self: *Output, allocator: std.mem.Allocator, fd: c_int, config: Config) !void {
        self.* = .{
            .allocator = allocator,
            .fd = fd,
        };
        if (fd < 0) return error.InvalidFd;

        self.caps = device.enableCaps(fd);
        self.target = try device.selectTarget(fd, .{
            .connector_id = config.connector_id,
            .crtc_id = config.crtc_id,
        });
        self.mode = self.target.mode;
        self.width = self.mode.hdisplay;
        self.height = self.mode.vdisplay;
        if (self.width == 0 or self.height == 0) return error.InvalidMode;

        errdefer self.deinit();

        self.saveOriginal();
        const crtc_props = try device.queryCrtcProps(fd, self.target.crtc_id);
        self.gamma_caps = crtc_props.gamma;
        self.crtc_mode_id_prop = crtc_props.mode_id_prop;
        self.crtc_active_prop = crtc_props.active_prop;
        self.connector_dpms_prop = optPropId(fd, self.target.connector_id, obj_connector, "DPMS");

        // --- decide atomic vs legacy --------------------------------------
        var atomic_ok = config.prefer_atomic and
            self.caps.atomic and self.caps.universal_planes and
            self.target.plane_id != 0 and
            self.crtc_mode_id_prop != 0 and self.crtc_active_prop != 0 and
            self.caps.dumb_buffer;

        if (!config.prefer_atomic and !config.allow_legacy_fallback) {
            return error.LegacyNotAllowed;
        }
        if (!atomic_ok and config.prefer_atomic and !config.allow_legacy_fallback) {
            return error.AtomicModesetUnsupported;
        }

        if (atomic_ok) {
            self.conn_crtc_id_prop = optPropId(fd, self.target.connector_id, obj_connector, "CRTC_ID");
            const pid = self.target.plane_id;
            const p: PlaneProps = .{
                .fb_id = optPropId(fd, pid, obj_plane, "FB_ID"),
                .crtc_id = optPropId(fd, pid, obj_plane, "CRTC_ID"),
                .src_x = optPropId(fd, pid, obj_plane, "SRC_X"),
                .src_y = optPropId(fd, pid, obj_plane, "SRC_Y"),
                .src_w = optPropId(fd, pid, obj_plane, "SRC_W"),
                .src_h = optPropId(fd, pid, obj_plane, "SRC_H"),
                .crtc_x = optPropId(fd, pid, obj_plane, "CRTC_X"),
                .crtc_y = optPropId(fd, pid, obj_plane, "CRTC_Y"),
                .crtc_w = optPropId(fd, pid, obj_plane, "CRTC_W"),
                .crtc_h = optPropId(fd, pid, obj_plane, "CRTC_H"),
                .damage_clips = optPropId(fd, pid, obj_plane, "FB_DAMAGE_CLIPS"),
            };
            self.plane_props = p;
            if (self.conn_crtc_id_prop == 0 or !p.allPresent()) atomic_ok = false;
            if (atomic_ok and self.target.cursor_plane_id != 0) {
                const cp = planePropsFor(fd, self.target.cursor_plane_id);
                if (cp.allPresent()) {
                    self.cursor_plane_id = self.target.cursor_plane_id;
                    self.cursor_props = cp;
                }
            }
        }
        self.backend = if (atomic_ok) .atomic else .legacy;

        // --- dumb buffers + framebuffers ----------------------------------
        if (!self.caps.dumb_buffer) return error.DumbBufferUnsupported;
        for (0..self.fbs.len) |i| {
            try self.createDumb(&self.fbs[i]);
            self.fb_count += 1;
        }
        self.draw(&self.fbs[0], config.initial_fill, config.initial_color);
        self.front = 0;

        // --- modeset -------------------------------------------------------
        if (self.backend == .atomic) {
            if (c.drmModeCreatePropertyBlob(
                fd,
                &self.mode,
                @sizeOf(c.drmModeModeInfo),
                &self.mode_blob_id,
            ) != 0) {
                self.mode_blob_id = 0;
                if (!config.allow_legacy_fallback) return error.CreateModeBlobFailed;
                self.backend = .legacy;
            }
        }
        if (self.backend == .atomic) {
            if (self.atomicModeset()) |_| {} else |err| {
                if (!config.allow_legacy_fallback) return err;
                self.backend = .legacy;
            }
        }
        if (self.backend == .legacy) {
            try self.legacyModeset(self.fbs[0].fb_id);
        }

        self.modeset_done = true;
        self.active = true;
        self.createCursor();
    }

    /// Restore the CRTC and release framebuffers/dumb buffers/mode blob.
    /// Idempotent; never closes `fd`.
    pub fn deinit(self: *Output) void {
        if (self.fd >= 0) {
            _ = self.setCursor(0, 0, false);
            self.destroyCursor();
        }
        if (self.fd >= 0 and self.modeset_done) self.restore();
        if (self.fd >= 0) {
            var i: usize = 0;
            while (i < self.fb_count) : (i += 1) self.destroyDumb(&self.fbs[i]);
            self.fb_count = 0;
            if (self.mode_blob_id != 0) {
                _ = c.drmModeDestroyPropertyBlob(self.fd, self.mode_blob_id);
                self.mode_blob_id = 0;
            }
        }
        self.modeset_done = false;
        self.active = false;
    }

    // --- presentation ------------------------------------------------------

    /// Draw `fill` into the back buffer and flip to it, waiting for the page
    /// flip to complete before returning (so the back buffer is free again).
    pub fn present(self: *Output, fill: pattern.Fill, color: u32) !void {
        if (!self.modeset_done or !self.active) return error.OutputInactive;
        if (self.fb_count < 2) return error.NotEnoughBuffers;
        if (self.flip_pending) return error.FlipInFlight;
        const next: usize = 1 - self.front;
        self.draw(&self.fbs[next], fill, color);
        try self.startFlip(self.fbs[next].fb_id, null);
        self.front = next;
        if (self.flip_pending) try self.waitFlip(self.flip_timeout_ms);
    }

    pub fn presentSolid(self: *Output, rgb: u32) !void {
        return self.present(.solid, rgb);
    }

    /// Release the dumb-buffer pair once the GPU path has presented its first
    /// GBM frame. They are only needed for the initial modeset and CPU
    /// fallback; dropping them saves ~2 framebuffers of resident memory.
    pub fn releaseDumbBuffers(self: *Output) void {
        if (self.fd < 0) return;
        if (self.flip_pending) self.waitFlip(250) catch {};
        var i: usize = 0;
        while (i < self.fb_count) : (i += 1) self.destroyDumb(&self.fbs[i]);
        self.fb_count = 0;
        self.front = 0;
    }

    /// Allocate the dumb-buffer pair on demand when falling back to the CPU
    /// presenter after the GPU path released them.
    pub fn ensureDumbBuffers(self: *Output) !void {
        if (self.fb_count >= 2) return;
        if (!self.modeset_done or !self.active) return error.OutputInactive;
        if (!self.caps.dumb_buffer) return error.DumbBufferUnsupported;
        if (self.flip_pending) self.waitFlip(250) catch {};
        while (self.fb_count < 2) {
            const idx = self.fb_count;
            self.createDumb(&self.fbs[idx]) catch |err| {
                var i: usize = 0;
                while (i < self.fb_count) : (i += 1) self.destroyDumb(&self.fbs[i]);
                self.fb_count = 0;
                return err;
            };
            self.fb_count += 1;
        }
        self.front = 0;
    }

    /// Copy a top-left XRGB8888 pixel buffer into the back dumb buffer and
    /// submit the page flip without blocking the event loop.
    pub fn presentPixelsStart(
        self: *Output,
        pixels: []const u32,
        pixel_stride: usize,
        damage: ?[]const DamageRect,
    ) !void {
        if (!self.modeset_done or !self.active) return error.OutputInactive;
        if (self.fb_count < 2) return error.NotEnoughBuffers;
        if (self.flip_pending) return error.FlipInFlight;
        if (pixels.len < pixel_stride * self.height) return error.FrameTooSmall;
        const next: usize = 1 - self.front;
        const fb = &self.fbs[next];
        const map = fb.map orelse return error.NoBufferMap;
        const dst: [*]u32 = @ptrCast(@alignCast(map));
        const dst_stride: usize = fb.pitch / 4;
        for (0..self.height) |y| {
            @memcpy(dst[y * dst_stride ..][0..self.width], pixels[y * pixel_stride ..][0..self.width]);
        }
        try self.startFlip(fb.fb_id, damage);
        self.front = next;
    }

    /// Synchronous CPU present helper (probe tool / legacy callers).
    pub fn presentPixels(self: *Output, pixels: []const u32, pixel_stride: usize) !void {
        try self.presentPixelsStart(pixels, pixel_stride, null);
        if (self.flip_pending) try self.waitFlip(self.flip_timeout_ms);
    }

    /// Submit a page flip for `fb_id`. Returns once the request is accepted;
    /// completion is reported by a later DRM_EVENT_FLIP_COMPLETE on `fd`.
    /// `damage` (optional) is attached as FB_DAMAGE_CLIPS in atomic mode.
    pub fn startFlip(self: *Output, fb_id: u32, damage: ?[]const DamageRect) !void {
        if (!self.modeset_done or !self.active) return error.OutputInactive;
        if (fb_id == 0) return error.InvalidFramebuffer;
        if (self.flip_pending) return error.FlipInFlight;

        switch (self.backend) {
            .atomic => {
                const damage_prop = self.plane_props.damage_clips;
                var blob_id: u32 = 0;
                if (damage) |rects| {
                    if (rects.len > 0 and damage_prop != 0) {
                        if (c.drmModeCreatePropertyBlob(
                            self.fd,
                            @ptrCast(rects.ptr),
                            rects.len * @sizeOf(DamageRect),
                            &blob_id,
                        ) != 0) blob_id = 0;
                    }
                }
                defer if (blob_id != 0) {
                    _ = c.drmModeDestroyPropertyBlob(self.fd, blob_id);
                };

                // Drivers may reject FB_DAMAGE_CLIPS (or a particular damage
                // blob) even though the property is advertised. Retry once as
                // a plain full-plane flip; persistent rejection disables
                // partial-damage hints for this output.
                const flags: u32 = @intCast(c.DRM_MODE_ATOMIC_NONBLOCK | c.DRM_MODE_PAGE_FLIP_EVENT);
                var attempt: u8 = 0;
                while (true) : (attempt += 1) {
                    const req = c.drmModeAtomicAlloc() orelse return error.OutOfMemory;
                    defer c.drmModeAtomicFree(req);
                    var add_ok = c.drmModeAtomicAddProperty(
                        req,
                        self.target.plane_id,
                        self.plane_props.fb_id,
                        fb_id,
                    ) >= 0;
                    if (damage_prop != 0) {
                        const value: u64 = if (attempt == 0) blob_id else 0;
                        add_ok = add_ok and c.drmModeAtomicAddProperty(
                            req,
                            self.target.plane_id,
                            damage_prop,
                            value,
                        ) >= 0;
                    }
                    if (!add_ok) {
                        if (attempt == 0 and blob_id != 0) continue;
                        return error.AtomicAddPropertyFailed;
                    }
                    self.flip_pending = true;
                    self.flip_started_ms = monotonicMs();
                    const rc = c.drmModeAtomicCommit(self.fd, req, flags, null);
                    if (rc == 0) {
                        if (attempt != 0) self.plane_props.damage_clips = 0;
                        return;
                    }
                    self.flip_pending = false;
                    self.flip_started_ms = 0;
                    if (attempt == 0 and blob_id != 0) continue;
                    return error.AtomicFlipFailed;
                }
            },
            .legacy => {
                const flags: u32 = @intCast(c.DRM_MODE_PAGE_FLIP_EVENT);
                self.flip_pending = true;
                self.flip_started_ms = monotonicMs();
                const rc = c.drmModePageFlip(self.fd, self.target.crtc_id, fb_id, flags, null);
                if (rc != 0) {
                    self.flip_pending = false;
                    self.flip_started_ms = 0;
                    // Synchronous fallback (also handles drivers that reject
                    // page flips right after an initial modeset).
                    self.legacyModeset(fb_id) catch return error.LegacyFlipFailed;
                }
                return;
            },
        }
    }

    /// Synchronous flip helper for standalone tools/tests.
    pub fn flipToFb(self: *Output, fb_id: u32) !void {
        try self.startFlip(fb_id, null);
        if (self.flip_pending) try self.waitFlip(self.flip_timeout_ms);
    }

    /// Submit and wait (used by probe/tests). App code should use startFlip and
    /// process flip events from its own poll loop.
    pub fn flipToFbSync(self: *Output, fb_id: u32) !void {
        return self.flipToFb(fb_id);
    }

    pub fn flipPending(self: *const Output) bool {
        return self.flip_pending;
    }

    /// Mark a pending flip cancelled after an error (caller has already
    /// handled presentation resources).
    pub fn cancelFlip(self: *Output) void {
        self.flip_pending = false;
        self.flip_started_ms = 0;
    }

    pub fn flipTimedOut(self: *const Output) bool {
        if (!self.flip_pending) return false;
        return monotonicMs() - self.flip_started_ms >= self.flip_timeout_ms;
    }

    pub fn flipDeadlineMs(self: *const Output) ?u64 {
        if (!self.flip_pending) return null;
        const deadline = self.flip_started_ms + self.flip_timeout_ms;
        return if (deadline <= 0) 0 else @intCast(deadline);
    }

    /// Non-blocking: called when the DRM fd is readable. Reads available
    /// drm_event records and returns true when this output's page flip
    /// completed.
    pub fn drainFlipEvents(self: *Output) !bool {
        if (!self.flip_pending) return false;
        var buf: [1024]u8 align(8) = undefined;
        const n = c.read(self.fd, &buf, buf.len);
        if (n < 0) {
            if (errnoIs(c.EINTR) or errnoIs(c.EAGAIN)) return false;
            self.flip_pending = false;
            self.flip_started_ms = 0;
            return error.ReadFailed;
        }
        const total: usize = @intCast(n);
        var off: usize = 0;
        var completed = false;
        while (off + @sizeOf(c.struct_drm_event) <= total) {
            const ev: *const c.struct_drm_event = @ptrCast(@alignCast(buf[off..].ptr));
            if (ev.length < @sizeOf(c.struct_drm_event)) break;
            if (ev.type == @as(u32, @intCast(c.DRM_EVENT_FLIP_COMPLETE))) completed = true;
            off += ev.length;
        }
        if (completed) {
            self.flip_pending = false;
            self.flip_started_ms = 0;
        }
        return completed;
    }

    /// Wait for DRM_EVENT_FLIP_COMPLETE on the DRM fd. Must only be called
    /// when a page flip event is outstanding (`flip_pending`). Uses poll(2)
    /// with a deadline, reads drm_event records and ignores unrelated events
    /// (e.g. DRM_EVENT_VBLANK).
    pub fn waitFlip(self: *Output, timeout_ms: i32) !void {
        if (!self.flip_pending) return;
        var buf: [1024]u8 align(8) = undefined;
        const start = monotonicMs();

        while (true) {
            const elapsed = monotonicMs() - start;
            const remaining: i32 = @intCast(@max(0, timeout_ms - elapsed));
            var pfd = [_]c.struct_pollfd{.{ .fd = self.fd, .events = @intCast(c.POLLIN), .revents = 0 }};
            const rc = c.poll(&pfd, 1, remaining);
            if (rc < 0) {
                if (errnoIs(c.EINTR)) continue;
                self.flip_pending = false;
                self.flip_started_ms = 0;
                return error.PollFailed;
            }
            if (rc == 0) {
                self.flip_pending = false;
                self.flip_started_ms = 0;
                return error.FlipTimeout;
            }
            const revents: c_int = pfd[0].revents;
            if ((revents & (c.POLLERR | c.POLLHUP | c.POLLNVAL)) != 0) {
                self.flip_pending = false;
                self.flip_started_ms = 0;
                return error.DrmDeviceError;
            }
            if ((revents & c.POLLIN) == 0) continue;

            const n = c.read(self.fd, &buf, buf.len);
            if (n < 0) {
                if (errnoIs(c.EINTR) or errnoIs(c.EAGAIN)) continue;
                self.flip_pending = false;
                self.flip_started_ms = 0;
                return error.ReadFailed;
            }
            const total: usize = @intCast(n);
            var off: usize = 0;
            while (off + @sizeOf(c.struct_drm_event) <= total) {
                const ev: *const c.struct_drm_event = @ptrCast(@alignCast(buf[off..].ptr));
                if (ev.length < @sizeOf(c.struct_drm_event)) break;
                if (ev.type == @as(u32, @intCast(c.DRM_EVENT_FLIP_COMPLETE))) {
                    self.flip_pending = false;
                    self.flip_started_ms = 0;
                    return;
                }
                off += ev.length;
            }
        }
    }

    // --- hardware cursor ---------------------------------------------------

    pub fn hasDamageClips(self: *const Output) bool {
        return self.plane_props.damage_clips != 0;
    }

    pub fn hasHardwareCursor(self: *const Output) bool {
        return self.cursor.handle != 0 and !self.cursor_failed;
    }

    /// Position the hardware cursor. `x`/`y` are the crosshair centre in
    /// output pixels. Prefers an atomic cursor-plane commit (non-blocking,
    /// no page-flip event needed); falls back to the legacy KMS cursor ioctl
    /// and finally the software pointer.
    pub fn setCursor(self: *Output, x: f32, y: f32, visible: bool) bool {
        if (self.cursor.handle == 0 or self.cursor_failed) return false;
        if (!self.modeset_done or !self.active) return false;
        if (visible) {
            if (!std.math.isFinite(x) or !std.math.isFinite(y) or x < 0 or y < 0) return true;
            if (self.cursor.width > self.width or self.cursor.height > self.height) return true;
        }
        const ix: i32 = if (visible) @intFromFloat(@round(x)) else 0;
        const iy: i32 = if (visible) @intFromFloat(@round(y)) else 0;
        const px = ix - @as(i32, @intCast(self.cursor.width / 2));
        const py = iy - @as(i32, @intCast(self.cursor.height / 2));
        if (self.cursor_loaded == visible and (!visible or
            (px == self.cursor_last_x and py == self.cursor_last_y))) return true;

        const use_atomic = self.backend == .atomic and self.cursor_plane_id != 0 and
            self.cursor_props.allPresent() and self.cursor.fb_id != 0;
        if (use_atomic) {
            const req = c.drmModeAtomicAlloc() orelse return false;
            defer c.drmModeAtomicFree(req);
            const p = self.cursor_props;
            const pid = self.cursor_plane_id;
            var ok = true;
            if (visible) {
                ok = ok and c.drmModeAtomicAddProperty(req, pid, p.fb_id, self.cursor.fb_id) >= 0;
                ok = ok and c.drmModeAtomicAddProperty(req, pid, p.crtc_id, self.target.crtc_id) >= 0;
                ok = ok and c.drmModeAtomicAddProperty(req, pid, p.src_x, 0) >= 0;
                ok = ok and c.drmModeAtomicAddProperty(req, pid, p.src_y, 0) >= 0;
                ok = ok and c.drmModeAtomicAddProperty(req, pid, p.src_w, @as(u64, self.cursor.width) << 16) >= 0;
                ok = ok and c.drmModeAtomicAddProperty(req, pid, p.src_h, @as(u64, self.cursor.height) << 16) >= 0;
                ok = ok and c.drmModeAtomicAddProperty(req, pid, p.crtc_x, @as(u64, @bitCast(@as(i64, px)))) >= 0;
                ok = ok and c.drmModeAtomicAddProperty(req, pid, p.crtc_y, @as(u64, @bitCast(@as(i64, py)))) >= 0;
                ok = ok and c.drmModeAtomicAddProperty(req, pid, p.crtc_w, self.cursor.width) >= 0;
                ok = ok and c.drmModeAtomicAddProperty(req, pid, p.crtc_h, self.cursor.height) >= 0;
            } else {
                ok = ok and c.drmModeAtomicAddProperty(req, pid, p.fb_id, 0) >= 0;
                ok = ok and c.drmModeAtomicAddProperty(req, pid, p.crtc_id, 0) >= 0;
            }
            if (ok) {
                const flags: u32 = @intCast(c.DRM_MODE_ATOMIC_NONBLOCK);
                if (c.drmModeAtomicCommit(self.fd, req, flags, null) == 0) {
                    self.cursor_loaded = visible;
                    self.cursor_last_x = px;
                    self.cursor_last_y = py;
                    return true;
                }
            }
            // fall through to legacy KMS cursor ioctls from a clean state
            self.cursor_loaded = false;
        }

        if (!visible) {
            if (self.cursor_loaded) {
                if (c.drmModeSetCursor(self.fd, self.target.crtc_id, 0, 0, 0) != 0) {
                    self.cursor_failed = true;
                    self.cursor_loaded = false;
                    return false;
                }
                self.cursor_loaded = false;
            }
            return true;
        }
        if (!self.cursor_loaded) {
            if (c.drmModeSetCursor(
                self.fd,
                self.target.crtc_id,
                self.cursor.handle,
                self.cursor.width,
                self.cursor.height,
            ) != 0) {
                self.cursor_failed = true;
                return false;
            }
            self.cursor_loaded = true;
            self.cursor_last_x = std.math.minInt(i32);
            self.cursor_last_y = std.math.minInt(i32);
        }
        if (px != self.cursor_last_x or py != self.cursor_last_y) {
            if (c.drmModeMoveCursor(self.fd, self.target.crtc_id, px, py) != 0) {
                _ = c.drmModeSetCursor(self.fd, self.target.crtc_id, 0, 0, 0);
                self.cursor_loaded = false;
                self.cursor_failed = true;
                return false;
            }
            self.cursor_last_x = px;
            self.cursor_last_y = py;
        }
        return true;
    }

    fn createCursor(self: *Output) void {
        var create = std.mem.zeroes(c.struct_drm_mode_create_dumb);
        create.width = 32;
        create.height = 32;
        create.bpp = 32;
        if (c.drmIoctl(self.fd, c.DRM_IOCTL_MODE_CREATE_DUMB, &create) != 0) return;
        var map = std.mem.zeroes(c.struct_drm_mode_map_dumb);
        map.handle = create.handle;
        if (c.drmIoctl(self.fd, c.DRM_IOCTL_MODE_MAP_DUMB, &map) != 0) {
            var destroy = c.struct_drm_mode_destroy_dumb{ .handle = create.handle };
            _ = c.drmIoctl(self.fd, c.DRM_IOCTL_MODE_DESTROY_DUMB, &destroy);
            return;
        }
        const raw_ptr = c.mmap(
            null,
            @intCast(create.size),
            c.PROT_READ | c.PROT_WRITE,
            c.MAP_SHARED,
            self.fd,
            @intCast(map.offset),
        );
        if (raw_ptr == c.MAP_FAILED or raw_ptr == null) {
            var destroy = c.struct_drm_mode_destroy_dumb{ .handle = create.handle };
            _ = c.drmIoctl(self.fd, c.DRM_IOCTL_MODE_DESTROY_DUMB, &destroy);
            return;
        }
        var handles = [_]u32{ create.handle, 0, 0, 0 };
        var pitches = [_]u32{ create.pitch, 0, 0, 0 };
        var offsets = [_]u32{ 0, 0, 0, 0 };
        var cursor_fb_id: u32 = 0;
        if (c.drmModeAddFB2(
            self.fd,
            32,
            32,
            device.argb8888,
            &handles,
            &pitches,
            &offsets,
            &cursor_fb_id,
            0,
        ) != 0) cursor_fb_id = 0;
        self.cursor = .{
            .handle = create.handle,
            .fb_id = cursor_fb_id,
            .pitch = create.pitch,
            .size = create.size,
            .map = @ptrCast(raw_ptr),
        };
        self.cursor_failed = false;
        self.cursor_loaded = false;
        self.drawCursorPattern();
    }

    fn drawCursorPattern(self: *Output) void {
        const map = self.cursor.map orelse return;
        const ptr: [*]u32 = @ptrCast(@alignCast(map));
        const stride: usize = self.cursor.pitch / 4;
        const total: usize = stride * self.cursor.height;
        @memset(ptr[0..total], 0);
        // ARGB8888 (little-endian: 0xAARRGGBB).
        const black: u32 = 0xFF000000;
        const white: u32 = 0xFFFFFFFF;
        const cx: u32 = 16;
        const cy: u32 = 16;
        fillCursorRect(ptr, stride, cx - 7, cy - 1, 15, 3, black);
        fillCursorRect(ptr, stride, cx - 1, cy - 7, 3, 15, black);
        fillCursorRect(ptr, stride, cx - 6, cy, 13, 1, white);
        fillCursorRect(ptr, stride, cx, cy - 6, 1, 13, white);
    }

    fn destroyCursor(self: *Output) void {
        if (self.cursor.handle != 0 and self.fd >= 0) {
            if (self.cursor.fb_id != 0) _ = c.drmModeRmFB(self.fd, self.cursor.fb_id);
            if (self.cursor.map) |m| {
                _ = c.munmap(@ptrCast(m), @intCast(self.cursor.size));
            }
            var destroy = c.struct_drm_mode_destroy_dumb{ .handle = self.cursor.handle };
            _ = c.drmIoctl(self.fd, c.DRM_IOCTL_MODE_DESTROY_DUMB, &destroy);
        }
        self.cursor = .{};
        self.cursor_loaded = false;
        self.cursor_failed = true;
    }

    // --- gamma -------------------------------------------------------------

    /// Turn the connector on/off via its DPMS property. Returns false when the
    /// connector/kernel does not expose DPMS; callers may fall back to blanking.
    pub fn setDpms(self: *Output, on: bool) bool {
        if (self.fd < 0 or self.modeset_done == false) return false;
        if (self.connector_dpms_prop == 0) return false;
        const value: u64 = if (on) 0 else 3; // DRM_MODE_DPMS_ON / DRM_MODE_DPMS_OFF
        if (c.drmModeConnectorSetProperty(self.fd, self.target.connector_id, self.connector_dpms_prop, value) != 0) {
            return false;
        }
        return true;
    }

    pub fn setGamma(self: *Output, kelvin: f64, mode: gamma.ApplyMode) !gamma.ApplyResult {
        if (!self.modeset_done) return error.OutputInactive;
        return gamma.apply(self.allocator, self.fd, self.target.crtc_id, self.gamma_caps, kelvin, mode);
    }

    pub fn verifyGamma(self: *Output, kelvin: f64, mode: gamma.ApplyMode, tolerance: u32) !gamma.VerifyResult {
        if (!self.modeset_done) return error.OutputInactive;
        return gamma.verifyRoundTrip(
            self.allocator,
            self.fd,
            self.target.crtc_id,
            self.gamma_caps,
            kelvin,
            mode,
            tolerance,
        );
    }

    // --- internals ---------------------------------------------------------

    fn saveOriginal(self: *Output) void {
        const raw = c.drmModeGetCrtc(self.fd, self.target.crtc_id);
        if (raw == null) return;
        const crtc: *c.drmModeCrtc = @ptrCast(raw);
        defer c.drmModeFreeCrtc(crtc);
        self.saved.fb_id = crtc.buffer_id;
        self.saved.x = crtc.x;
        self.saved.y = crtc.y;
        self.saved.mode_valid = crtc.mode_valid != 0;
        self.saved.mode = crtc.mode;
        self.saved.connector_count = device.connectorsOnCrtc(self.fd, self.target.crtc_id, &self.saved.connectors);
    }

    fn restore(self: *Output) void {
        if (!self.modeset_done) return;
        if (self.flip_pending) self.waitFlip(250) catch {};

        // If the CRTC was driving an fb+mode before we touched it, put that
        // exact state back (legacy ioctl works regardless of client caps).
        if (self.saved.mode_valid and self.saved.fb_id != 0 and self.saved.connector_count > 0) {
            var mode = self.saved.mode;
            if (c.drmModeSetCrtc(
                self.fd,
                self.target.crtc_id,
                self.saved.fb_id,
                self.saved.x,
                self.saved.y,
                @constCast(&self.saved.connectors),
                @intCast(self.saved.connector_count),
                &mode,
            ) == 0) {
                self.modeset_done = false;
                return;
            }
        }

        // Originally inactive (or restoring another master's fb failed):
        // turn the CRTC/connector/plane off.
        if (self.backend == .atomic and self.atomicDisable()) {
            self.modeset_done = false;
            return;
        }
        _ = c.drmModeSetCrtc(self.fd, self.target.crtc_id, 0, 0, 0, null, 0, null);
        self.modeset_done = false;
    }

    fn atomicDisable(self: *Output) bool {
        if (self.conn_crtc_id_prop == 0 or !self.plane_props.allPresent()) return false;
        const req = c.drmModeAtomicAlloc() orelse return false;
        defer c.drmModeAtomicFree(req);
        self.addDisableOtherPlanes(req);
        if (c.drmModeAtomicAddProperty(req, self.target.connector_id, self.conn_crtc_id_prop, 0) < 0) return false;
        if (c.drmModeAtomicAddProperty(req, self.target.crtc_id, self.crtc_active_prop, 0) < 0) return false;
        if (c.drmModeAtomicAddProperty(req, self.target.crtc_id, self.crtc_mode_id_prop, 0) < 0) return false;
        if (c.drmModeAtomicAddProperty(req, self.target.plane_id, self.plane_props.fb_id, 0) < 0) return false;
        if (c.drmModeAtomicAddProperty(req, self.target.plane_id, self.plane_props.crtc_id, 0) < 0) return false;
        const flags: u32 = @intCast(c.DRM_MODE_ATOMIC_ALLOW_MODESET);
        return c.drmModeAtomicCommit(self.fd, req, flags, null) == 0;
    }

    fn addProp(self: *Output, req: c.drmModeAtomicReqPtr, obj: u32, prop: u32, value: u64) !void {
        _ = self;
        if (c.drmModeAtomicAddProperty(req, obj, prop, value) < 0) return error.AtomicAddPropertyFailed;
    }

    fn addPlaneProps(self: *Output, req: c.drmModeAtomicReqPtr, fb_id: u32) !void {
        const p = self.plane_props;
        const pid = self.target.plane_id;
        try self.addProp(req, pid, p.fb_id, fb_id);
        try self.addProp(req, pid, p.crtc_id, self.target.crtc_id);
        try self.addProp(req, pid, p.src_x, 0);
        try self.addProp(req, pid, p.src_y, 0);
        try self.addProp(req, pid, p.src_w, @as(u64, self.width) << 16);
        try self.addProp(req, pid, p.src_h, @as(u64, self.height) << 16);
        try self.addProp(req, pid, p.crtc_x, 0);
        try self.addProp(req, pid, p.crtc_y, 0);
        try self.addProp(req, pid, p.crtc_w, self.width);
        try self.addProp(req, pid, p.crtc_h, self.height);
    }

    fn addDisableOtherPlanes(self: *Output, req: c.drmModeAtomicReqPtr) void {
        if (self.target.crtc_index >= 32) return;
        const raw = c.drmModeGetPlaneResources(self.fd) orelse return;
        defer c.drmModeFreePlaneResources(raw);
        const planes = if (raw.*.planes == null) return else raw.*.planes[0..@intCast(raw.*.count_planes)];
        const bit: u32 = @as(u32, 1) << @intCast(self.target.crtc_index);
        for (planes) |pid| {
            if (pid == self.target.plane_id) continue;
            const plane = @as(?*c.drmModePlane, @ptrCast(c.drmModeGetPlane(self.fd, pid))) orelse continue;
            defer c.drmModeFreePlane(plane);
            if ((plane.*.possible_crtcs & bit) == 0) continue;
            const kind = device.planeKindFromProp(self.fd, pid);
            if (kind != .cursor and kind != .overlay) continue;
            const crtc_prop = optPropId(self.fd, pid, obj_plane, "CRTC_ID");
            const fb_prop = optPropId(self.fd, pid, obj_plane, "FB_ID");
            if (crtc_prop != 0) _ = c.drmModeAtomicAddProperty(req, pid, crtc_prop, 0);
            if (fb_prop != 0) _ = c.drmModeAtomicAddProperty(req, pid, fb_prop, 0);
            const damage_prop = optPropId(self.fd, pid, obj_plane, "FB_DAMAGE_CLIPS");
            if (damage_prop != 0) _ = c.drmModeAtomicAddProperty(req, pid, damage_prop, 0);
        }
    }

    fn atomicModeset(self: *Output) !void {
        const req = c.drmModeAtomicAlloc() orelse return error.OutOfMemory;
        defer c.drmModeAtomicFree(req);
        self.addDisableOtherPlanes(req);
        try self.addProp(req, self.target.connector_id, self.conn_crtc_id_prop, self.target.crtc_id);
        try self.addProp(req, self.target.crtc_id, self.crtc_mode_id_prop, self.mode_blob_id);
        try self.addProp(req, self.target.crtc_id, self.crtc_active_prop, 1);
        try self.addPlaneProps(req, self.fbs[0].fb_id);
        const flags: u32 = @intCast(c.DRM_MODE_ATOMIC_ALLOW_MODESET);
        if (c.drmModeAtomicCommit(self.fd, req, flags, null) != 0) return error.AtomicModesetFailed;
    }

    fn legacyModeset(self: *Output, fb_id: u32) !void {
        // Clear any stale hardware cursor from a previous DRM master.
        _ = c.drmModeSetCursor(self.fd, self.target.crtc_id, 0, 0, 0);
        const conns = [_]u32{self.target.connector_id};
        var mode = self.mode;
        if (c.drmModeSetCrtc(
            self.fd,
            self.target.crtc_id,
            fb_id,
            0,
            0,
            @constCast(&conns),
            1,
            &mode,
        ) != 0) return error.LegacyModesetFailed;
    }

    fn draw(self: *const Output, fb: *FrameBuffer, fill: pattern.Fill, color: u32) void {
        const map = fb.map orelse return;
        const ptr: [*]u32 = @ptrCast(@alignCast(map));
        const stride_px: usize = fb.pitch / 4;
        const total: usize = stride_px * @as(usize, fb.height);
        pattern.fill(ptr[0..total], stride_px, @intCast(self.width), @intCast(self.height), fill, color);
    }

    fn createDumb(self: *Output, fb: *FrameBuffer) !void {
        var create = std.mem.zeroes(c.struct_drm_mode_create_dumb);
        create.width = self.width;
        create.height = self.height;
        create.bpp = 32;
        if (c.drmIoctl(self.fd, c.DRM_IOCTL_MODE_CREATE_DUMB, &create) != 0) {
            return error.CreateDumbFailed;
        }
        errdefer {
            var destroy = c.struct_drm_mode_destroy_dumb{ .handle = create.handle };
            _ = c.drmIoctl(self.fd, c.DRM_IOCTL_MODE_DESTROY_DUMB, &destroy);
        }

        var fb_id: u32 = 0;
        if (c.drmModeAddFB(self.fd, self.width, self.height, 24, 32, create.pitch, create.handle, &fb_id) != 0) {
            return error.AddFbFailed;
        }
        errdefer _ = c.drmModeRmFB(self.fd, fb_id);

        var map = std.mem.zeroes(c.struct_drm_mode_map_dumb);
        map.handle = create.handle;
        if (c.drmIoctl(self.fd, c.DRM_IOCTL_MODE_MAP_DUMB, &map) != 0) {
            return error.MapDumbFailed;
        }
        const raw_ptr = c.mmap(
            null,
            @intCast(create.size),
            c.PROT_READ | c.PROT_WRITE,
            c.MAP_SHARED,
            self.fd,
            @intCast(map.offset),
        );
        if (raw_ptr == c.MAP_FAILED or raw_ptr == null) return error.MmapFailed;

        fb.* = .{
            .fb_id = fb_id,
            .handle = create.handle,
            .pitch = create.pitch,
            .size = create.size,
            .map = @ptrCast(raw_ptr),
            .width = self.width,
            .height = self.height,
        };
    }

    fn destroyDumb(self: *Output, fb: *FrameBuffer) void {
        if (fb.fb_id != 0) {
            _ = c.drmModeRmFB(self.fd, fb.fb_id);
            fb.fb_id = 0;
        }
        if (fb.map) |m| {
            _ = c.munmap(@ptrCast(m), @intCast(fb.size));
            fb.map = null;
        }
        if (fb.handle != 0) {
            var destroy = c.struct_drm_mode_destroy_dumb{ .handle = fb.handle };
            _ = c.drmIoctl(self.fd, c.DRM_IOCTL_MODE_DESTROY_DUMB, &destroy);
            fb.handle = 0;
        }
    }
};

fn optPropId(fd: c_int, obj: u32, obj_type: u32, prop_name: []const u8) u32 {
    const p = (device.findProp(fd, obj, obj_type, prop_name) catch return 0) orelse return 0;
    return p.id;
}

fn planePropsFor(fd: c_int, pid: u32) PlaneProps {
    return .{
        .fb_id = optPropId(fd, pid, obj_plane, "FB_ID"),
        .crtc_id = optPropId(fd, pid, obj_plane, "CRTC_ID"),
        .src_x = optPropId(fd, pid, obj_plane, "SRC_X"),
        .src_y = optPropId(fd, pid, obj_plane, "SRC_Y"),
        .src_w = optPropId(fd, pid, obj_plane, "SRC_W"),
        .src_h = optPropId(fd, pid, obj_plane, "SRC_H"),
        .crtc_x = optPropId(fd, pid, obj_plane, "CRTC_X"),
        .crtc_y = optPropId(fd, pid, obj_plane, "CRTC_Y"),
        .crtc_w = optPropId(fd, pid, obj_plane, "CRTC_W"),
        .crtc_h = optPropId(fd, pid, obj_plane, "CRTC_H"),
        .damage_clips = optPropId(fd, pid, obj_plane, "FB_DAMAGE_CLIPS"),
    };
}

fn errnoIs(e: c_int) bool {
    return std.c._errno().* == e;
}

fn monotonicMs() i64 {
    var ts: c.struct_timespec = undefined;
    if (c.clock_gettime(@intCast(c.CLOCK_MONOTONIC), &ts) != 0) return 0;
    const sec: i64 = @intCast(ts.tv_sec);
    const nsec: i64 = @intCast(ts.tv_nsec);
    return sec * 1000 + @divTrunc(nsec, 1_000_000);
}

fn fillCursorRect(ptr: [*]u32, stride: usize, x0: i32, y0: i32, w: u32, h: u32, color: u32) void {
    var y = y0;
    while (y < y0 + @as(i32, @intCast(h))) : (y += 1) {
        if (y < 0 or y >= 32) continue;
        var x = x0;
        while (x < x0 + @as(i32, @intCast(w))) : (x += 1) {
            if (x < 0 or x >= 32) continue;
            ptr[@as(usize, @intCast(y)) * stride + @as(usize, @intCast(x))] = color;
        }
    }
}
