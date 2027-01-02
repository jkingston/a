//! DRM/KMS device probing and topology selection (libdrm, no C sources).
//!
//! Responsibilities:
//!  * open /dev/dri/card{0..31} and enable DRM client capabilities
//!    (DRM_CLIENT_CAP_ATOMIC, DRM_CLIENT_CAP_UNIVERSAL_PLANES)
//!  * enumerate connectors / encoders / CRTCs / planes
//!  * pick a connected connector, its preferred mode, a usable CRTC and the
//!    primary plane for that CRTC
//!  * report gamma LUT capabilities: atomic GAMMA_LUT / GAMMA_LUT_SIZE
//!    properties and the legacy gamma ramp size
//!
//! Nothing here changes modes; `probeCard` only reads state and prints it.

const std = @import("std");
const c = @import("c");

pub const xrgb8888: u32 = 0x34325258; // DRM_FORMAT_XRGB8888 ('XR24')
pub const argb8888: u32 = 0x34325241; // DRM_FORMAT_ARGB8888 ('AR24')

/// Minimal line-oriented sink that writes through libc `write(2)` (avoids
/// std.fs/std.Io churn between Zig dev snapshots).
pub const Log = struct {
    fd: c_int = 1,

    pub fn print(self: Log, comptime fmt: []const u8, args: anytype) void {
        var buf: [2048]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
        _ = c.write(self.fd, s.ptr, s.len);
    }

    pub fn flush(self: Log) void {
        _ = self;
    }
};

inline fn opt(comptime T: type, ptr: [*c]T) ?*T {
    if (ptr == null) return null;
    return @ptrCast(ptr);
}

inline fn cSlice(comptime T: type, ptr: [*c]T, count: usize) []const T {
    if (ptr == null or count == 0) return &[_]T{};
    return ptr[0..count];
}

fn cBytes(ptr: [*c]const u8, len: c_int) []const u8 {
    if (ptr == null or len <= 0) return "";
    return ptr[0..@intCast(len)];
}

pub fn cStr(ptr: [*c]const u8) []const u8 {
    if (ptr == null) return "";
    return std.mem.span(ptr);
}

pub fn nameSlice(buf: []const u8) []const u8 {
    return std.mem.sliceTo(buf, 0);
}

// --- ABI constants we compare against (values from <xf86drmMode.h>) ---------
pub const drm_mode_connected: c_uint = @intCast(c.DRM_MODE_CONNECTED);
const obj_crtc: u32 = @intCast(c.DRM_MODE_OBJECT_CRTC);
const obj_connector: u32 = @intCast(c.DRM_MODE_OBJECT_CONNECTOR);
const obj_plane: u32 = @intCast(c.DRM_MODE_OBJECT_PLANE);
const plane_type_primary: u64 = @intCast(c.DRM_PLANE_TYPE_PRIMARY);
const mode_type_preferred: u32 = @intCast(c.DRM_MODE_TYPE_PREFERRED);
const mode_type_driver: u32 = @intCast(c.DRM_MODE_TYPE_DRIVER);

// ---------------------------------------------------------------------------
// Device handle / capabilities
// ---------------------------------------------------------------------------

pub const Caps = struct {
    dumb_buffer: bool = false,
    atomic: bool = false,
    universal_planes: bool = false,
};

pub const Device = struct {
    fd: c_int = -1,
    path_buf: [64]u8 = undefined,
    path_len: usize = 0,
    caps: Caps = .{},

    pub fn path(self: *const Device) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    /// Open a DRM character device (O_RDWR | O_CLOEXEC) and query/enable caps.
    pub fn openPath(dev_path: []const u8) !Device {
        if (dev_path.len >= 64) return error.PathTooLong;
        var zbuf: [128]u8 = undefined;
        @memcpy(zbuf[0..dev_path.len], dev_path);
        zbuf[dev_path.len] = 0;

        const fd = c.open(@ptrCast(&zbuf), c.O_RDWR | c.O_CLOEXEC);
        if (fd < 0) return error.OpenFailed;

        var dev: Device = .{ .fd = fd };
        @memcpy(dev.path_buf[0..dev_path.len], dev_path);
        dev.path_len = dev_path.len;
        dev.caps = enableCaps(fd);
        return dev;
    }

    /// Try /dev/dri/card0 .. card31 and return the first one that opens and
    /// exposes KMS resources (drmModeGetResources succeeds).
    pub fn openFirst() !Device {
        var pbuf: [64]u8 = undefined;
        var last_err: anyerror = error.NoDrmDevice;
        for (0..32) |i| {
            const p = std.fmt.bufPrint(&pbuf, "/dev/dri/card{d}", .{i}) catch continue;
            const dev = Device.openPath(p) catch |err| {
                last_err = err;
                continue;
            };
            const raw = c.drmModeGetResources(dev.fd);
            if (raw == null) {
                var d = dev;
                d.close();
                last_err = error.NotKmsDevice;
                continue;
            }
            c.drmModeFreeResources(raw);
            return dev;
        }
        return last_err;
    }

    pub fn close(self: *Device) void {
        if (self.fd >= 0) {
            _ = c.close(self.fd);
            self.fd = -1;
        }
    }
};

/// Query DRM_CAP_DUMB_BUFFER and try to enable the atomic + universal planes
/// client capabilities. Client caps are per-fd state.
pub fn enableCaps(fd: c_int) Caps {
    var caps: Caps = .{};
    var v: u64 = 0;
    if (c.drmGetCap(fd, @intCast(c.DRM_CAP_DUMB_BUFFER), &v) == 0) caps.dumb_buffer = v != 0;
    caps.atomic = c.drmSetClientCap(fd, @intCast(c.DRM_CLIENT_CAP_ATOMIC), 1) == 0;
    caps.universal_planes = c.drmSetClientCap(fd, @intCast(c.DRM_CLIENT_CAP_UNIVERSAL_PLANES), 1) == 0;
    return caps;
}

pub const VersionInfo = struct {
    name: []const u8,
    date: []const u8,
    desc: []const u8,
};

/// Driver name/date/desc. Slices point into `buf`, which must outlive them.
pub fn versionInfo(fd: c_int, buf: *[192]u8) VersionInfo {
    const ver = opt(c.drmVersion, c.drmGetVersion(fd)) orelse return .{ .name = "", .date = "", .desc = "" };
    defer c.drmFreeVersion(ver);

    var out: VersionInfo = .{ .name = "", .date = "", .desc = "" };
    var off: usize = 0;
    const parts = [_]struct { src: []const u8, dst: *[]const u8 }{
        .{ .src = cBytes(ver.name, ver.name_len), .dst = &out.name },
        .{ .src = cBytes(ver.date, ver.date_len), .dst = &out.date },
        .{ .src = cBytes(ver.desc, ver.desc_len), .dst = &out.desc },
    };
    for (parts, 0..) |part, idx| {
        const max = if (idx == 2) buf.len - off else @min(part.src.len, 63);
        const n = @min(part.src.len, max);
        @memcpy(buf[off .. off + n], part.src[0..n]);
        part.dst.* = buf[off .. off + n];
        off += n;
        if (idx < 2 and off < buf.len) {
            buf[off] = ' ';
            off += 1;
        }
    }
    return out;
}

pub fn connectorTypeName(connector_type: u32) []const u8 {
    const n = cStr(c.drmModeGetConnectorTypeName(connector_type));
    return if (n.len > 0) n else "Unknown";
}

// ---------------------------------------------------------------------------
// Object properties
// ---------------------------------------------------------------------------

pub const ObjectProp = struct {
    id: u32,
    value: u64,
};

/// Look up a property by name on a DRM object (CRTC, connector, plane, ...).
/// Returns its property id and current value, or null if absent / on error.
pub fn findProp(fd: c_int, object_id: u32, object_type: u32, prop_name: []const u8) !?ObjectProp {
    const raw = c.drmModeObjectGetProperties(fd, object_id, object_type);
    const props = opt(c.drmModeObjectProperties, raw) orelse return null;
    defer c.drmModeFreeObjectProperties(props);

    const count: usize = props.count_props;
    for (0..count) |i| {
        const pid = props.props[i];
        const prop = opt(c.drmModePropertyRes, c.drmModeGetProperty(fd, pid)) orelse continue;
        defer c.drmModeFreeProperty(prop);
        if (std.mem.eql(u8, nameSlice(prop.name[0..]), prop_name)) {
            return .{ .id = pid, .value = props.prop_values[i] };
        }
    }
    return null;
}

fn propValue(fd: c_int, object_id: u32, object_type: u32, prop_name: []const u8) ?u64 {
    const p = (findProp(fd, object_id, object_type, prop_name) catch return null) orelse return null;
    return p.value;
}

// ---------------------------------------------------------------------------
// Gamma capability reporting for a CRTC
// ---------------------------------------------------------------------------

pub const CrtcGamma = struct {
    /// Property id of CRTC "GAMMA_LUT" (atomic colour management), 0 if none.
    gamma_lut_prop: u32 = 0,
    /// Property id of CRTC "GAMMA_LUT_SIZE" (read-only range), 0 if none.
    gamma_lut_size_prop: u32 = 0,
    /// Number of entries the atomic GAMMA_LUT blob must contain.
    gamma_lut_size: u32 = 0,
    /// Blob id currently attached to GAMMA_LUT (0 if none).
    gamma_lut_current_blob: u32 = 0,
    /// Legacy drmModeCrtcSetGamma size (drmModeCrtc.gamma_size), 0 if none.
    legacy_gamma_size: u32 = 0,

    pub fn hasAtomic(self: CrtcGamma) bool {
        return self.gamma_lut_prop != 0 and self.gamma_lut_size_prop != 0 and self.gamma_lut_size >= 2;
    }

    pub fn hasLegacy(self: CrtcGamma) bool {
        return self.legacy_gamma_size >= 2;
    }

    pub fn summary(self: CrtcGamma) []const u8 {
        if (self.hasAtomic()) return "atomic GAMMA_LUT blob";
        if (self.hasLegacy()) return "legacy drmModeCrtcSetGamma";
        return "none";
    }
};

pub const CrtcProps = struct {
    mode_id_prop: u32 = 0,
    active_prop: u32 = 0,
    gamma: CrtcGamma = .{},
};

/// Query GAMMA_LUT / GAMMA_LUT_SIZE and the legacy gamma size for a CRTC.
pub fn queryCrtcGamma(fd: c_int, crtc_id: u32) !CrtcGamma {
    var out: CrtcGamma = .{};

    if (try findProp(fd, crtc_id, obj_crtc, "GAMMA_LUT")) |p| {
        out.gamma_lut_prop = p.id;
        out.gamma_lut_current_blob = lowU32(p.value);
    }
    if (try findProp(fd, crtc_id, obj_crtc, "GAMMA_LUT_SIZE")) |p| {
        out.gamma_lut_size_prop = p.id;
        out.gamma_lut_size = lowU32(p.value);
    }
    if (opt(c.drmModeCrtc, c.drmModeGetCrtc(fd, crtc_id))) |crtc| {
        defer c.drmModeFreeCrtc(crtc);
        if (crtc.gamma_size > 0) out.legacy_gamma_size = @intCast(crtc.gamma_size);
    }
    return out;
}

pub fn queryCrtcProps(fd: c_int, crtc_id: u32) !CrtcProps {
    var out: CrtcProps = .{};
    if (try findProp(fd, crtc_id, obj_crtc, "MODE_ID")) |p| out.mode_id_prop = p.id;
    if (try findProp(fd, crtc_id, obj_crtc, "ACTIVE")) |p| out.active_prop = p.id;
    out.gamma = try queryCrtcGamma(fd, crtc_id);
    return out;
}

fn lowU32(v: u64) u32 {
    return @intCast(v & 0xffff_ffff);
}

// ---------------------------------------------------------------------------
// Modes / planes / connectors / CRTC selection
// ---------------------------------------------------------------------------

/// A mode copied by value from drmModeConnector.modes[].
pub const Mode = c.drmModeModeInfo;

pub fn modeName(mode: *const Mode) []const u8 {
    return std.mem.sliceTo(mode.name[0..], 0);
}

pub fn modeIsPreferred(mode: *const Mode) bool {
    return (mode.type & mode_type_preferred) != 0;
}

pub fn modeIsDriver(mode: *const Mode) bool {
    return (mode.type & mode_type_driver) != 0;
}

pub fn modeRefreshHz(mode: *const Mode) u32 {
    if (mode.vrefresh > 0) return mode.vrefresh;
    // Estimate from pixel clock when the kernel leaves vrefresh unset.
    const total = @as(u64, mode.htotal) * @as(u64, mode.vtotal);
    if (total == 0) return 0;
    return @intCast((@as(u64, mode.clock) * 1000 + total / 2) / total);
}

/// Preferred mode if flagged, else best DRIVER-flagged mode by area*refresh,
/// else the largest mode, else the first mode.
pub fn pickMode(conn: *const c.drmModeConnector) ?Mode {
    const modes = cSlice(c.drmModeModeInfo, conn.modes, @intCast(@max(0, conn.count_modes)));
    if (modes.len == 0) return null;

    for (modes) |m| {
        if (modeIsPreferred(&m)) return m;
    }

    var best: ?Mode = null;
    var best_score: u64 = 0;
    for (modes) |m| {
        if (!modeIsDriver(&m)) continue;
        const score = @as(u64, m.hdisplay) * @as(u64, m.vdisplay) * @as(u64, @max(1, m.vrefresh));
        if (best == null or score > best_score) {
            best = m;
            best_score = score;
        }
    }
    if (best) |b| return b;

    for (modes) |m| {
        const score = @as(u64, m.hdisplay) * @as(u64, m.vdisplay) * @as(u64, @max(1, m.vrefresh));
        if (best == null or score > best_score) {
            best = m;
            best_score = score;
        }
    }
    return best;
}

pub const PlaneKind = enum(u32) { overlay = 0, primary = 1, cursor = 2, unknown = 0xff };

pub fn planeKindFromProp(fd: c_int, plane_id: u32) PlaneKind {
    const v = propValue(fd, plane_id, obj_plane, "type") orelse return .unknown;
    return switch (v) {
        0 => .overlay,
        1 => .primary,
        2 => .cursor,
        else => .unknown,
    };
}

pub fn planeSupportsFormat(plane: *const c.drmModePlane, format: u32) bool {
    const formats = cSlice(u32, plane.formats, @intCast(plane.count_formats));
    for (formats) |f| {
        if (f == format) return true;
    }
    return false;
}

/// Find the primary plane for CRTC index `crtc_index` that can scan out
/// `want_format`. Requires DRM_CLIENT_CAP_UNIVERSAL_PLANES; returns null when
/// no matching primary plane is reported.
pub fn findPrimaryPlane(fd: c_int, crtc_index: usize, want_format: u32) ?u32 {
    return findPlaneForCrtc(fd, crtc_index, .primary, want_format);
}

/// Find a cursor plane for CRTC index `crtc_index` supporting ARGB8888.
pub fn findCursorPlane(fd: c_int, crtc_index: usize) ?u32 {
    return findPlaneForCrtc(fd, crtc_index, .cursor, argb8888);
}

fn findPlaneForCrtc(fd: c_int, crtc_index: usize, want_kind: PlaneKind, want_format: u32) ?u32 {
    if (crtc_index >= 32) return null;
    const raw = c.drmModeGetPlaneResources(fd);
    const pres = opt(c.drmModePlaneRes, raw) orelse return null;
    defer c.drmModeFreePlaneResources(pres);

    const bit: u32 = @as(u32, 1) << @intCast(crtc_index);
    const planes = cSlice(u32, pres.planes, pres.count_planes);
    for (planes) |pid| {
        const plane = opt(c.drmModePlane, c.drmModeGetPlane(fd, pid)) orelse continue;
        defer c.drmModeFreePlane(plane);
        if ((plane.possible_crtcs & bit) == 0) continue;
        if (!planeSupportsFormat(plane, want_format)) continue;
        if (planeKindFromProp(fd, pid) == want_kind) return pid;
    }
    return null;
}

fn crtcIsActive(fd: c_int, crtc_id: u32) bool {
    const crtc = opt(c.drmModeCrtc, c.drmModeGetCrtc(fd, crtc_id)) orelse return false;
    defer c.drmModeFreeCrtc(crtc);
    return crtc.mode_valid != 0;
}

fn pickCrtcFromMask(fd: c_int, crtc_ids: []const u32, mask: u32) ?usize {
    var fallback: ?usize = null;
    for (crtc_ids, 0..) |id, idx| {
        if (idx >= 32) break;
        if ((mask & (@as(u32, 1) << @intCast(idx))) == 0) continue;
        if (fallback == null) fallback = idx;
        // Prefer a CRTC that is currently off so we do not disturb another
        // active output when a free one exists.
        if (!crtcIsActive(fd, id)) return idx;
    }
    return fallback;
}

pub const SelectOptions = struct {
    connector_id: ?u32 = null,
    crtc_id: ?u32 = null,
};

pub const Target = struct {
    connector_id: u32,
    connector_type: u32,
    connector_type_id: u32,
    crtc_id: u32,
    crtc_index: usize,
    encoder_id: u32 = 0,
    /// Primary plane for this CRTC supporting XRGB8888; 0 if not found.
    plane_id: u32 = 0,
    /// Cursor plane for this CRTC supporting ARGB8888; 0 if not found.
    cursor_plane_id: u32 = 0,
    mode: Mode,
    /// Connector physical dimensions from EDID (0 when unavailable).
    mm_width: u32 = 0,
    mm_height: u32 = 0,
    gamma: CrtcGamma,

    pub fn width(self: *const Target) u32 {
        return self.mode.hdisplay;
    }
    pub fn height(self: *const Target) u32 {
        return self.mode.vdisplay;
    }
    pub fn refresh(self: *const Target) u32 {
        return modeRefreshHz(&self.mode);
    }
    pub fn connectorTypeLabel(self: *const Target) []const u8 {
        return connectorTypeName(self.connector_type);
    }
};

/// Pick a connected connector with modes, its preferred mode, a CRTC and
/// (when universal planes are available) the primary plane.
pub fn selectTarget(fd: c_int, opts: SelectOptions) !Target {
    const raw_res = c.drmModeGetResources(fd);
    const res = opt(c.drmModeRes, raw_res) orelse return error.NoKmsResources;
    defer c.drmModeFreeResources(res);

    const crtc_ids = cSlice(u32, res.crtcs, @intCast(@max(0, res.count_crtcs)));
    if (crtc_ids.len == 0) return error.NoCrtc;

    const conn_ids = cSlice(u32, res.connectors, @intCast(@max(0, res.count_connectors)));
    var chosen: ?*c.drmModeConnector = null;
    defer if (chosen) |p| c.drmModeFreeConnector(p);

    for (conn_ids) |cid| {
        if (opts.connector_id) |want| {
            if (want != cid) continue;
        }
        const conn = opt(c.drmModeConnector, c.drmModeGetConnector(fd, cid)) orelse continue;
        if (conn.connection == drm_mode_connected and conn.count_modes > 0) {
            chosen = conn;
            break;
        }
        c.drmModeFreeConnector(conn);
    }
    const conn = chosen orelse return error.NoConnectedConnector;
    const mode = pickMode(conn) orelse return error.NoModes;

    var crtc_index: ?usize = null;
    if (opts.crtc_id) |want_crtc| {
        for (crtc_ids, 0..) |id, idx| {
            if (id == want_crtc) {
                crtc_index = idx;
                break;
            }
        }
        if (crtc_index == null) return error.RequestedCrtcNotFound;
    }

    var encoder_id: u32 = conn.encoder_id;
    if (crtc_index == null and conn.encoder_id != 0) {
        if (opt(c.drmModeEncoder, c.drmModeGetEncoder(fd, conn.encoder_id))) |enc| {
            defer c.drmModeFreeEncoder(enc);
            if (enc.crtc_id != 0) {
                for (crtc_ids, 0..) |id, idx| {
                    if (id == enc.crtc_id) {
                        crtc_index = idx;
                        break;
                    }
                }
            }
            if (crtc_index == null) crtc_index = pickCrtcFromMask(fd, crtc_ids, enc.possible_crtcs);
        }
    }
    if (crtc_index == null) {
        const enc_ids = cSlice(u32, conn.encoders, @intCast(@max(0, conn.count_encoders)));
        for (enc_ids) |eid| {
            const enc = opt(c.drmModeEncoder, c.drmModeGetEncoder(fd, eid)) orelse continue;
            defer c.drmModeFreeEncoder(enc);
            if (enc.crtc_id != 0) {
                for (crtc_ids, 0..) |id, idx| {
                    if (id == enc.crtc_id) {
                        crtc_index = idx;
                        encoder_id = eid;
                        break;
                    }
                }
            }
            if (crtc_index == null) crtc_index = pickCrtcFromMask(fd, crtc_ids, enc.possible_crtcs);
            if (crtc_index != null) {
                encoder_id = eid;
                break;
            }
        }
    }
    if (crtc_index == null) {
        // Connector is not currently bound to an encoder/CRTC (common after
        // boot with an unlit panel). Prefer an inactive CRTC; atomic modeset
        // can bind connector -> CRTC directly.
        for (crtc_ids, 0..) |id, idx| {
            if (!crtcIsActive(fd, id)) {
                crtc_index = idx;
                break;
            }
        }
        if (crtc_index == null) crtc_index = 0;
    }

    const cidx = crtc_index.?;
    const crtc_id = crtc_ids[cidx];
    const plane_id = findPrimaryPlane(fd, cidx, xrgb8888) orelse 0;
    const cursor_plane_id = findCursorPlane(fd, cidx) orelse 0;
    const gamma = try queryCrtcGamma(fd, crtc_id);

    return .{
        .connector_id = conn.connector_id,
        .connector_type = conn.connector_type,
        .connector_type_id = conn.connector_type_id,
        .crtc_id = crtc_id,
        .crtc_index = cidx,
        .encoder_id = encoder_id,
        .plane_id = plane_id,
        .cursor_plane_id = cursor_plane_id,
        .mode = mode,
        .mm_width = conn.mmWidth,
        .mm_height = conn.mmHeight,
        .gamma = gamma,
    };
}

/// Connectors currently bound to `crtc_id` (via their CRTC_ID property).
/// Returns the number written into `out`.
pub fn connectorsOnCrtc(fd: c_int, crtc_id: u32, out: []u32) usize {
    const raw_res = c.drmModeGetResources(fd);
    const res = opt(c.drmModeRes, raw_res) orelse return 0;
    defer c.drmModeFreeResources(res);
    const conn_ids = cSlice(u32, res.connectors, @intCast(@max(0, res.count_connectors)));
    var n: usize = 0;
    for (conn_ids) |cid| {
        if (n >= out.len) break;
        const v = propValue(fd, cid, obj_connector, "CRTC_ID") orelse continue;
        if (v == crtc_id) {
            out[n] = cid;
            n += 1;
        }
    }
    return n;
}

// ---------------------------------------------------------------------------
// Human-readable probe output (used by probe.zig)
// ---------------------------------------------------------------------------

pub const ProbeSummary = struct {
    kms: bool = false,
    connector_count: usize = 0,
    connected_count: usize = 0,
    target: ?Target = null,
};

pub fn probeCard(fd: c_int, label: []const u8, out: Log, select: SelectOptions) !ProbeSummary {
    var summary: ProbeSummary = .{};
    out.print("== {s} ==\n", .{label});

    var vbuf: [192]u8 = undefined;
    const ver = versionInfo(fd, &vbuf);
    out.print("driver: {s} {s}\n", .{ ver.name, ver.date });

    const caps = enableCaps(fd);
    out.print("caps: dumb-buffer={} atomic={} universal-planes={}\n", .{
        caps.dumb_buffer, caps.atomic, caps.universal_planes,
    });

    const raw_res = c.drmModeGetResources(fd);
    const res = opt(c.drmModeRes, raw_res) orelse {
        out.print("not a KMS device (drmModeGetResources failed)\n", .{});
        return summary;
    };
    defer c.drmModeFreeResources(res);
    summary.kms = true;

    out.print("resources: crtcs={d} connectors={d} encoders={d} fbs={d} width=[{d},{d}] height=[{d},{d}]\n", .{
        res.count_crtcs,    res.count_connectors,
        res.count_encoders, res.count_fbs,
        res.min_width,      res.max_width,
        res.min_height,     res.max_height,
    });

    // --- connectors + modes ------------------------------------------------
    const conn_ids = cSlice(u32, res.connectors, @intCast(@max(0, res.count_connectors)));
    summary.connector_count = conn_ids.len;
    for (conn_ids) |cid| {
        const conn = opt(c.drmModeConnector, c.drmModeGetConnector(fd, cid)) orelse {
            out.print("  connector {d}: <failed to query>\n", .{cid});
            continue;
        };
        defer c.drmModeFreeConnector(conn);

        const connected = conn.connection == drm_mode_connected;
        if (connected) summary.connected_count += 1;
        const state: []const u8 = if (connected) "connected" else "disconnected";
        out.print("  connector {d}: {s}-{d} [{s}] {d}x{d}mm encoder={d} modes={d}\n", .{
            conn.connector_id,
            connectorTypeName(conn.connector_type),
            conn.connector_type_id,
            state,
            conn.mmWidth,
            conn.mmHeight,
            conn.encoder_id,
            conn.count_modes,
        });

        const modes = cSlice(c.drmModeModeInfo, conn.modes, @intCast(@max(0, conn.count_modes)));
        for (modes) |*m| {
            const flags: []const u8 = if (modeIsPreferred(m)) " preferred" else if (modeIsDriver(m)) " driver" else "";
            out.print("      {s: <16} {d: >5}x{d:<5} @ {d: >3}Hz clock={d: >6}kHz type=0x{x}{s}\n", .{
                modeName(m),
                m.hdisplay,
                m.vdisplay,
                modeRefreshHz(m),
                m.clock,
                m.type,
                flags,
            });
        }
    }

    // --- encoders ----------------------------------------------------------
    const enc_ids = cSlice(u32, res.encoders, @intCast(@max(0, res.count_encoders)));
    out.print("encoders: {d}\n", .{enc_ids.len});
    for (enc_ids) |eid| {
        const enc = opt(c.drmModeEncoder, c.drmModeGetEncoder(fd, eid)) orelse continue;
        defer c.drmModeFreeEncoder(enc);
        out.print("  encoder {d}: type={d} crtc={d} possible_crtcs=0x{x} possible_clones=0x{x}\n", .{
            enc.encoder_id,
            enc.encoder_type,
            enc.crtc_id,
            enc.possible_crtcs,
            enc.possible_clones,
        });
    }

    // --- CRTCs + gamma capability -----------------------------------------
    const crtc_ids = cSlice(u32, res.crtcs, @intCast(@max(0, res.count_crtcs)));
    out.print("crtcs: {d}\n", .{crtc_ids.len});
    for (crtc_ids) |crtc_id| {
        const active = propValue(fd, crtc_id, obj_crtc, "ACTIVE") orelse 0;
        const mode_blob = propValue(fd, crtc_id, obj_crtc, "MODE_ID") orelse 0;
        const gamma = queryCrtcGamma(fd, crtc_id) catch CrtcGamma{};
        out.print("  crtc {d}: active={d} mode-blob={d} gamma-lut-prop={d} gamma-lut-size-prop={d} gamma-lut-size={d} current-blob={d} legacy-gamma-size={d}\n", .{
            crtc_id,
            active,
            mode_blob & 0xffff_ffff,
            gamma.gamma_lut_prop,
            gamma.gamma_lut_size_prop,
            gamma.gamma_lut_size,
            gamma.gamma_lut_current_blob,
            gamma.legacy_gamma_size,
        });
    }

    // --- planes ------------------------------------------------------------
    if (opt(c.drmModePlaneRes, c.drmModeGetPlaneResources(fd))) |pres| {
        defer c.drmModeFreePlaneResources(pres);
        const planes = cSlice(u32, pres.planes, pres.count_planes);
        out.print("planes: {d}\n", .{planes.len});
        for (planes) |pid| {
            const plane = opt(c.drmModePlane, c.drmModeGetPlane(fd, pid)) orelse continue;
            defer c.drmModeFreePlane(plane);
            const kind = planeKindFromProp(fd, pid);
            const kind_str: []const u8 = switch (kind) {
                .overlay => "overlay",
                .primary => "primary",
                .cursor => "cursor",
                .unknown => "unknown",
            };
            out.print("  plane {d}: type={s} crtc={d} fb={d} possible_crtcs=0x{x} formats={d} xrgb8888={}\n", .{
                plane.plane_id,
                kind_str,
                plane.crtc_id,
                plane.fb_id,
                plane.possible_crtcs,
                plane.count_formats,
                planeSupportsFormat(plane, xrgb8888),
            });
        }
    } else {
        out.print("planes: <drmModeGetPlaneResources failed>\n", .{});
    }

    // --- selected target ---------------------------------------------------
    if (selectTarget(fd, select)) |target| {
        summary.target = target;
        const gamma = target.gamma;
        out.print("selected: connector={d} ({s}-{d}) crtc={d} (index {d}) encoder={d} plane={d}\n", .{
            target.connector_id,
            target.connectorTypeLabel(),
            target.connector_type_id,
            target.crtc_id,
            target.crtc_index,
            target.encoder_id,
            target.plane_id,
        });
        out.print("selected-mode: {s} {d}x{d} @ {d}Hz (clock {d} kHz, type 0x{x})\n", .{
            modeName(&target.mode),
            target.mode.hdisplay,
            target.mode.vdisplay,
            target.refresh(),
            target.mode.clock,
            target.mode.type,
        });
        out.print("gamma: {s}; atomic GAMMA_LUT={d} GAMMA_LUT_SIZE={d} size={d}; legacy gamma_size={d}\n", .{
            gamma.summary(),
            gamma.gamma_lut_prop,
            gamma.gamma_lut_size_prop,
            gamma.gamma_lut_size,
            gamma.legacy_gamma_size,
        });
    } else |err| {
        out.print("selected: none ({s})\n", .{@errorName(err)});
    }

    return summary;
}
