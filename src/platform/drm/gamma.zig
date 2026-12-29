//! Colour temperature -> CRTC gamma LUT.
//!
//! Pure-Zig math (blackbody white point, LUT fill, unit tests) lives in the
//! first half and needs no DRM or kernel headers, so
//! `zig test src/platform/drm/gamma.zig` works on any host.
//!
//! The second half applies the LUT to a CRTC, preferring the atomic
//! `GAMMA_LUT` blob property (with `GAMMA_LUT_SIZE` entries) and falling back
//! to the legacy `drmModeCrtcSetGamma` ioctl, plus a readback helper used to
//! verify what the kernel actually stored.
//!
//! Model
//! -----
//! * 6500 K is the neutral white point: the LUT is the exact identity ramp
//!   `i * 65535 / (size - 1)` on all three channels.
//! * For other temperatures we locate the blackbody (Planckian locus) white
//!   point using Kim et al.'s cubic approximation of CIE 1931 (x, y) as a
//!   function of CCT (1667 K..25000 K), convert that XYZ colour to linear
//!   sRGB (D65 primaries), clamp negative out-of-gamut components to zero and
//!   divide channel-wise by the same quantity at 6500 K. The resulting linear
//!   channel gains are normalised so the largest is 1.0.
//! * A CRTC gamma ramp multiplies the *encoded* framebuffer value, and an
//!   identity ramp leaves the panel's native ~gamma 2.2 transfer intact.
//!   Scaling linear light by `g` therefore becomes multiplying the identity
//!   ramp by `srgbEncode(g)` (since `(g^(1/2.2) * v)^2.2 == g * v^2.2`).
//!   This is the standard "gamma ramp gain" approach used by redshift /
//!   gammastep-style tools. Warm temperatures (< 6500 K) keep red at 1.0 and
//!   attenuate green and blue; cool temperatures (> 6500 K) keep blue at 1.0
//!   and attenuate red and green.
//! * Because everything is anchored to 6500 K, applying 6500 K is a guaranteed
//!   no-op and round-tripping to neutral restores an exact identity LUT.
//! * The curve is continuous across the CIE fit's segment joins at 2222 K and
//!   4000 K (verified by unit tests); inputs outside the supported range are
//!   clamped.

const std = @import("std");
const c = @import("c");
const device = @import("device.zig");

pub const neutral_kelvin: f64 = 6500.0;
/// Supported input range (clamped outside); same range as the CIE fit.
pub const min_kelvin: f64 = 1667.0;
pub const max_kelvin: f64 = 25000.0;
/// Default warm target for night-time use.
pub const default_warm_kelvin: f64 = 4300.0;
/// Upper bound on LUT entries we are willing to allocate (i915 uses 262144).
pub const max_lut_size: u32 = 1 << 20;

pub const Rgb = struct {
    r: f64,
    g: f64,
    b: f64,
};

fn clamp01(v: f64) f64 {
    if (!(v > 0.0)) return 0.0; // also catches NaN
    if (v > 1.0) return 1.0;
    return v;
}

fn clampPos(v: f64) f64 {
    if (!(v > 0.0)) return 0.0;
    return v;
}

pub fn clampKelvin(kelvin: f64) f64 {
    if (std.math.isNan(kelvin)) return neutral_kelvin;
    if (kelvin < min_kelvin) return min_kelvin;
    if (kelvin > max_kelvin) return max_kelvin;
    return kelvin;
}

pub const Chromaticity = struct { x: f64, y: f64 };

/// CIE 1931 (x, y) chromaticity of a blackbody at `kelvin` (clamped to
/// [1667, 25000] K) using Kim et al.'s cubic spline approximation of the
/// Planckian locus (valid for that range).
pub fn blackbodyXy(kelvin: f64) Chromaticity {
    const t = clampKelvin(kelvin);
    const t2 = t * t;
    const t3 = t2 * t;

    // x_c(T)
    const x = if (t < 4000.0)
        -0.2661239e9 / t3 - 0.2343589e6 / t2 + 0.8776956e3 / t + 0.179910
    else
        -3.0258469e9 / t3 + 2.1070379e6 / t2 + 0.2226347e3 / t + 0.240390;

    // y_c(x)
    const x2 = x * x;
    const x3 = x2 * x;
    const y = if (t < 2222.0)
        -1.1063814 * x3 - 1.34811020 * x2 + 2.18555832 * x - 0.20219683
    else if (t < 4000.0)
        -0.9549476 * x3 - 1.37418593 * x2 + 2.09137015 * x - 0.16748867
    else
        3.0817580 * x3 - 5.87338670 * x2 + 3.75112997 * x - 0.37001483;

    return .{ .x = x, .y = y };
}

/// Blackbody colour in linear sRGB (D65 primaries, Y = 1), negative
/// out-of-gamut components clamped to 0, NOT normalised.
pub fn blackbodyLinearSrgb(kelvin: f64) Rgb {
    const xy = blackbodyXy(kelvin);
    const x_big = xy.x / xy.y;
    const y_big = 1.0;
    const z_big = (1.0 - xy.x - xy.y) / xy.y;

    // CIE XYZ -> linear sRGB (IEC 61966-2-1, D65).
    const r = 3.2406 * x_big - 1.5372 * y_big - 0.4986 * z_big;
    const g = -0.9689 * x_big + 1.8758 * y_big + 0.0415 * z_big;
    const b = 0.0557 * x_big - 0.2040 * y_big + 1.0570 * z_big;
    return .{ .r = clampPos(r), .g = clampPos(g), .b = clampPos(b) };
}

/// Linear-light -> sRGB (IEC 61966-2-1) encoding of a non-negative value.
pub fn srgbEncode(linear: f64) f64 {
    const l = clampPos(linear);
    if (l >= 1.0) return 1.0; // (1.055 * 1 - 0.055) is not exact in f64
    if (l <= 0.0031308) return 12.92 * l;
    return 1.055 * std.math.pow(f64, l, 1.0 / 2.4) - 0.055;
}

/// Linear-light -> sRGB decoding.
pub fn srgbDecode(encoded: f64) f64 {
    const e = clamp01(encoded);
    if (e <= 0.04045) return e / 12.92;
    return std.math.pow(f64, (e + 0.055) / 1.055, 2.4);
}

/// Approximate normalised sRGB-encoded blackbody colour at `kelvin`
/// (peak channel == 1.0), for display/reporting. Feeding this through
/// `srgbDecode` recovers the normalised linear channel gains.
pub fn blackbodyRgb(kelvin: f64) Rgb {
    const lin = blackbodyLinearSrgb(kelvin);
    const peak = @max(lin.r, @max(lin.g, lin.b));
    if (!(peak > 0.0)) return .{ .r = 1.0, .g = 1.0, .b = 1.0 };
    return .{
        .r = srgbEncode(lin.r / peak),
        .g = srgbEncode(lin.g / peak),
        .b = srgbEncode(lin.b / peak),
    };
}

/// Linear-light channel gains relative to 6500 K, normalised so the largest
/// channel is 1.0. (1, 1, 0) at 1667 K .. (1, 1, 1) at 6500 K .. blue-dominant
/// for higher temperatures.
pub fn channelScalesLinear(kelvin: f64) Rgb {
    const neutral = blackbodyLinearSrgb(neutral_kelvin);
    const target = blackbodyLinearSrgb(kelvin);

    const r_raw = if (neutral.r > 0.0) target.r / neutral.r else 1.0;
    const g_raw = if (neutral.g > 0.0) target.g / neutral.g else 1.0;
    const b_raw = if (neutral.b > 0.0) target.b / neutral.b else 1.0;

    const peak = @max(r_raw, @max(g_raw, b_raw));
    if (!(peak > 0.0)) return .{ .r = 1.0, .g = 1.0, .b = 1.0 };

    return .{
        .r = clamp01(r_raw / peak),
        .g = clamp01(g_raw / peak),
        .b = clamp01(b_raw / peak),
    };
}

/// Per-channel multiplier for the identity gamma ramp at `kelvin`, anchored so
/// that 6500 K yields exactly (1, 1, 1) and the largest channel is always 1.0.
/// This is `srgbEncode(channelScalesLinear(k))`.
pub fn channelScales(kelvin: f64) Rgb {
    const lin = channelScalesLinear(kelvin);
    return .{
        .r = srgbEncode(lin.r),
        .g = srgbEncode(lin.g),
        .b = srgbEncode(lin.b),
    };
}

/// Convert a 0..1 value to a 16-bit LUT entry, rounding and clamping.
pub fn unitToU16(v: f64) u16 {
    const clamped = clamp01(v) * 65535.0;
    const rounded = @round(clamped);
    if (!(rounded > 0.0)) return 0;
    if (rounded >= 65535.0) return 65535;
    return @intFromFloat(rounded);
}

fn rampAt(i: usize, size: usize, scale: f64) u16 {
    if (size < 2) return 0;
    const denom: f64 = @floatFromInt(size - 1);
    const num: f64 = @floatFromInt(i);
    const rounded = @round((num * 65535.0 / denom) * scale);
    if (!(rounded > 0.0)) return 0;
    if (rounded >= 65535.0) return 65535;
    return @intFromFloat(rounded);
}

/// Identity ramp entry for index `i` of `size` entries.
pub fn identityAt(i: usize, size: usize) u16 {
    return rampAt(i, size, 1.0);
}

/// Fill caller-provided 16-bit LUT slices (legacy gamma format, 0..65535).
/// All three slices must have the same length >= 2.
pub fn fillLut(red: []u16, green: []u16, blue: []u16, kelvin: f64) !void {
    const size = red.len;
    if (green.len != size or blue.len != size) return error.LutLengthMismatch;
    if (size < 2) return error.LutTooSmall;
    if (size > max_lut_size) return error.LutTooLarge;

    const k = clampKelvin(kelvin);
    const scales = channelScales(k);

    for (0..size) |i| {
        red[i] = rampAt(i, size, scales.r);
        green[i] = rampAt(i, size, scales.g);
        blue[i] = rampAt(i, size, scales.b);
    }
}

/// Owned RGB LUT (three equal-length u16 slices).
pub const Lut = struct {
    red: []u16,
    green: []u16,
    blue: []u16,

    pub fn init(allocator: std.mem.Allocator, size: u32, kelvin: f64) !Lut {
        if (size < 2) return error.LutTooSmall;
        if (size > max_lut_size) return error.LutTooLarge;
        const n: usize = size;
        const red = try allocator.alloc(u16, n);
        errdefer allocator.free(red);
        const green = try allocator.alloc(u16, n);
        errdefer allocator.free(green);
        const blue = try allocator.alloc(u16, n);
        errdefer allocator.free(blue);
        const lut: Lut = .{ .red = red, .green = green, .blue = blue };
        try fillLut(lut.red, lut.green, lut.blue, kelvin);
        return lut;
    }

    pub fn deinit(self: *Lut, allocator: std.mem.Allocator) void {
        allocator.free(self.red);
        allocator.free(self.green);
        allocator.free(self.blue);
        self.* = undefined;
    }

    pub fn len(self: *const Lut) usize {
        return self.red.len;
    }
};

// ===========================================================================
// DRM application + readback (Linux only; lazily analysed, so the tests above
// do not require the C bindings module).
// ===========================================================================

pub const ApplyMode = enum { auto, atomic, legacy };

pub const Transport = enum { atomic, legacy };

pub const ApplyResult = struct {
    transport: Transport,
    size: u32,
    kelvin: f64,
    scales: Rgb,
    /// Blob id used for the atomic commit (already destroyed after commit;
    /// informational only).
    blob_id: u32 = 0,
};

fn chooseTransport(caps: device.CrtcGamma, mode: ApplyMode) !Transport {
    return switch (mode) {
        .atomic => if (caps.hasAtomic()) .atomic else error.AtomicGammaUnsupported,
        .legacy => if (caps.hasLegacy()) .legacy else error.LegacyGammaUnsupported,
        .auto => if (caps.hasAtomic()) .atomic else if (caps.hasLegacy()) .legacy else error.NoGammaSupport,
    };
}

/// Build a `drm_color_lut` array from 16-bit LUTs. Caller frees the result.
fn buildBlobLut(allocator: std.mem.Allocator, lut: *const Lut) ![]c.struct_drm_color_lut {
    const blob = try allocator.alloc(c.struct_drm_color_lut, lut.len());
    for (blob, 0..) |*entry, i| {
        entry.* = .{
            .red = lut.red[i],
            .green = lut.green[i],
            .blue = lut.blue[i],
            .reserved = 0,
        };
    }
    return blob;
}

/// Apply the LUT for `kelvin` to `crtc_id`.
///
/// * atomic: creates a `drm_color_lut` property blob and commits it via
///   `GAMMA_LUT` on the CRTC (blocking commit, no modeset allowed).
/// * legacy: calls `drmModeCrtcSetGamma` with `legacy_gamma_size` entries.
///
/// `auto` prefers the atomic property when the CRTC exposes both
/// `GAMMA_LUT` and `GAMMA_LUT_SIZE` (kernel 4.10+), otherwise legacy.
pub fn apply(
    allocator: std.mem.Allocator,
    fd: c_int,
    crtc_id: u32,
    caps: device.CrtcGamma,
    kelvin: f64,
    mode: ApplyMode,
) !ApplyResult {
    const k = clampKelvin(kelvin);
    const scales = channelScales(k);
    const transport = try chooseTransport(caps, mode);

    switch (transport) {
        .atomic => {
            const size = caps.gamma_lut_size;
            if (size < 2 or size > max_lut_size) return error.InvalidGammaSize;
            var lut = try Lut.init(allocator, size, k);
            defer lut.deinit(allocator);

            const blob_entries = try buildBlobLut(allocator, &lut);
            defer allocator.free(blob_entries);

            var blob_id: u32 = 0;
            if (c.drmModeCreatePropertyBlob(
                fd,
                blob_entries.ptr,
                blob_entries.len * @sizeOf(c.struct_drm_color_lut),
                &blob_id,
            ) != 0) return error.CreateBlobFailed;
            errdefer _ = c.drmModeDestroyPropertyBlob(fd, blob_id);

            const req = c.drmModeAtomicAlloc() orelse return error.OutOfMemory;
            defer c.drmModeAtomicFree(req);

            if (c.drmModeAtomicAddProperty(req, crtc_id, caps.gamma_lut_prop, blob_id) < 0) {
                return error.AtomicAddPropertyFailed;
            }
            // Blocking, no ALLOW_MODESET: gamma-only property update.
            if (c.drmModeAtomicCommit(fd, req, 0, null) != 0) {
                return error.AtomicCommitFailed;
            }
            // The committed state holds its own reference to the blob.
            _ = c.drmModeDestroyPropertyBlob(fd, blob_id);

            return .{
                .transport = .atomic,
                .size = size,
                .kelvin = k,
                .scales = scales,
                .blob_id = blob_id,
            };
        },
        .legacy => {
            const size = caps.legacy_gamma_size;
            if (size < 2 or size > max_lut_size) return error.InvalidGammaSize;
            var lut = try Lut.init(allocator, size, k);
            defer lut.deinit(allocator);

            if (c.drmModeCrtcSetGamma(
                fd,
                crtc_id,
                size,
                lut.red.ptr,
                lut.green.ptr,
                lut.blue.ptr,
            ) != 0) return error.SetGammaFailed;

            return .{
                .transport = .legacy,
                .size = size,
                .kelvin = k,
                .scales = scales,
            };
        },
    }
}

/// Read the CRTC's currently programmed gamma LUT back into caller-provided
/// 16-bit slices. `transport` selects atomic blob readback vs legacy
/// `drmModeCrtcGetGamma`; all slices must have the same length.
pub fn readback(
    fd: c_int,
    crtc_id: u32,
    transport: Transport,
    red: []u16,
    green: []u16,
    blue: []u16,
) !void {
    const size = red.len;
    if (green.len != size or blue.len != size) return error.LutLengthMismatch;
    if (size == 0) return error.LutTooSmall;

    switch (transport) {
        .atomic => {
            const prop = (try device.findProp(fd, crtc_id, c.DRM_MODE_OBJECT_CRTC, "GAMMA_LUT")) orelse
                return error.GammaLutPropertyMissing;
            const blob_id: u32 = @intCast(prop.value & 0xffff_ffff);
            if (blob_id == 0) return error.NoGammaBlob;
            const raw_blob = c.drmModeGetPropertyBlob(fd, blob_id);
            if (raw_blob == null) return error.GetBlobFailed;
            const blob: *c.drmModePropertyBlobRes = @ptrCast(raw_blob);
            defer c.drmModeFreePropertyBlob(blob);

            const entry_size = @sizeOf(c.struct_drm_color_lut);
            const count: usize = blob.length / entry_size;
            if (count != size) return error.LutSizeMismatch;
            const data = blob.data orelse return error.NoGammaBlob;
            const entries: [*]const c.struct_drm_color_lut = @ptrCast(@alignCast(data));
            for (0..size) |i| {
                red[i] = entries[i].red;
                green[i] = entries[i].green;
                blue[i] = entries[i].blue;
            }
        },
        .legacy => {
            if (c.drmModeCrtcGetGamma(fd, crtc_id, @intCast(size), red.ptr, green.ptr, blue.ptr) != 0) {
                return error.GetGammaFailed;
            }
        },
    }
}

pub const VerifyResult = struct {
    transport: Transport,
    size: u32,
    kelvin: f64,
    max_diff: u32,
    tolerance: u32,
    matched: bool,

    pub fn format(self: VerifyResult, writer: anytype) !void {
        try writer.print(
            "gamma verify: transport={s} kelvin={d:.1} size={d} max_diff={d} tol={d} matched={}",
            .{ @tagName(self.transport), self.kelvin, self.size, self.max_diff, self.tolerance, self.matched },
        );
    }
};

/// Apply `kelvin`, read the LUT back and compare against the freshly computed
/// expected LUT. Leaves the LUT applied; callers that want neutrality should
/// call `apply(..., neutral_kelvin, .auto)` afterwards.
pub fn verifyRoundTrip(
    allocator: std.mem.Allocator,
    fd: c_int,
    crtc_id: u32,
    caps: device.CrtcGamma,
    kelvin: f64,
    mode: ApplyMode,
    tolerance: u32,
) !VerifyResult {
    const applied = try apply(allocator, fd, crtc_id, caps, kelvin, mode);

    const size: usize = applied.size;
    const red = try allocator.alloc(u16, size);
    defer allocator.free(red);
    const green = try allocator.alloc(u16, size);
    defer allocator.free(green);
    const blue = try allocator.alloc(u16, size);
    defer allocator.free(blue);
    @memset(red, 0);
    @memset(green, 0);
    @memset(blue, 0);

    try readback(fd, crtc_id, applied.transport, red, green, blue);

    var expected = try Lut.init(allocator, applied.size, kelvin);
    defer expected.deinit(allocator);

    var max_diff: u32 = 0;
    for (0..size) |i| {
        max_diff = @max(max_diff, absDiff(red[i], expected.red[i]));
        max_diff = @max(max_diff, absDiff(green[i], expected.green[i]));
        max_diff = @max(max_diff, absDiff(blue[i], expected.blue[i]));
    }

    return .{
        .transport = applied.transport,
        .size = applied.size,
        .kelvin = applied.kelvin,
        .max_diff = max_diff,
        .tolerance = tolerance,
        .matched = max_diff <= tolerance,
    };
}

fn absDiff(a: u16, b: u16) u32 {
    return if (a > b) a - b else b - a;
}

// ===========================================================================
// Unit tests (pure Zig, no DRM needed).
// ===========================================================================

fn expectLutEqual(expected: []const u16, actual: []const u16) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |e, a| try std.testing.expectEqual(e, a);
}

fn expectedIdentity(allocator: std.mem.Allocator, size: usize) ![]u16 {
    const out = try allocator.alloc(u16, size);
    for (0..size) |i| {
        const v = @round(@as(f64, @floatFromInt(i)) * 65535.0 / @as(f64, @floatFromInt(size - 1)));
        out[i] = @intFromFloat(v);
    }
    return out;
}

test "6500K is an exact identity ramp for several LUT sizes" {
    const allocator = std.testing.allocator;
    for ([_]usize{ 2, 3, 16, 256, 1024 }) |size| {
        const expected = try expectedIdentity(allocator, size);
        defer allocator.free(expected);

        // Exactly 6500K: bit-exact identity on every channel.
        var lut = try Lut.init(allocator, @intCast(size), 6500.0);
        defer lut.deinit(allocator);
        try expectLutEqual(expected, lut.red);
        try expectLutEqual(expected, lut.green);
        try expectLutEqual(expected, lut.blue);

        // Black stays black and white stays white.
        try std.testing.expectEqual(@as(u16, 0), lut.red[0]);
        try std.testing.expectEqual(@as(u16, 65535), lut.red[size - 1]);
        try std.testing.expectEqual(@as(u16, 65535), lut.green[size - 1]);
        try std.testing.expectEqual(@as(u16, 65535), lut.blue[size - 1]);

        // Infinitesimally off 6500K: at most 1 LSB of rounding difference.
        for ([_]f64{ 6500.0000001, 6499.9999999 }) |k| {
            var near = try Lut.init(allocator, @intCast(size), k);
            defer near.deinit(allocator);
            for (expected, near.red, near.green, near.blue) |e, r, g, b| {
                try std.testing.expect(absDiff(r, e) <= 1);
                try std.testing.expect(absDiff(g, e) <= 1);
                try std.testing.expect(absDiff(b, e) <= 1);
            }
        }
    }
}

test "channel scales: neutral exactly (1,1,1), peak normalised to 1" {
    const n = channelScales(neutral_kelvin);
    try std.testing.expectEqual(@as(f64, 1.0), n.r);
    try std.testing.expectEqual(@as(f64, 1.0), n.g);
    try std.testing.expectEqual(@as(f64, 1.0), n.b);

    const n_lin = channelScalesLinear(neutral_kelvin);
    try std.testing.expectEqual(@as(f64, 1.0), n_lin.r);
    try std.testing.expectEqual(@as(f64, 1.0), n_lin.g);
    try std.testing.expectEqual(@as(f64, 1.0), n_lin.b);

    for ([_]f64{ 1667.0, 1900.0, 2700.0, 3500.0, 4300.0, 5500.0, 6500.0, 7000.0, 9300.0, 12000.0, 20000.0, 25000.0 }) |k| {
        const s = channelScales(k);
        const peak = @max(s.r, @max(s.g, s.b));
        try std.testing.expectEqual(@as(f64, 1.0), peak);
        try std.testing.expect(s.r >= 0.0 and s.r <= 1.0);
        try std.testing.expect(s.g >= 0.0 and s.g <= 1.0);
        try std.testing.expect(s.b >= 0.0 and s.b <= 1.0);

        const lin = channelScalesLinear(k);
        const lin_peak = @max(lin.r, @max(lin.g, lin.b));
        try std.testing.expectApproxEqAbs(@as(f64, 1.0), lin_peak, 1e-12);
    }
}

test "sRGB transfer function round-trips and pins endpoints" {
    try std.testing.expectEqual(@as(f64, 0.0), srgbEncode(0.0));
    try std.testing.expectEqual(@as(f64, 1.0), srgbEncode(1.0));
    try std.testing.expectEqual(@as(f64, 1.0), srgbEncode(2.0));
    try std.testing.expectEqual(@as(f64, 0.0), srgbEncode(-1.0));
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), srgbEncode(0.21404114), 1e-6);
    for ([_]f64{ 0.0, 0.001, 0.0031308, 0.01, 0.2, 0.5, 0.9, 1.0 }) |lin| {
        try std.testing.expectApproxEqAbs(lin, srgbDecode(srgbEncode(lin)), 1e-9);
    }
}

test "warm 4300K keeps red, attenuates green, attenuates blue more" {
    const s = channelScales(4300.0);
    const lin = channelScalesLinear(4300.0);
    try std.testing.expectEqual(@as(f64, 1.0), s.r);
    try std.testing.expect(s.g < s.r);
    try std.testing.expect(s.b < s.g);
    // Linear gains from the Planckian-locus fit anchored at 6500K.
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), lin.r, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0.7406), lin.g, 0.002);
    try std.testing.expectApproxEqAbs(@as(f64, 0.4553), lin.b, 0.002);
    // Encoded-space ramp multipliers = srgbEncode(linear gains).
    try std.testing.expectApproxEqAbs(@as(f64, 0.8759), s.g, 0.003);
    try std.testing.expectApproxEqAbs(@as(f64, 0.7051), s.b, 0.003);
    try std.testing.expectApproxEqAbs(lin.g, srgbDecode(s.g), 1e-9);
    try std.testing.expectApproxEqAbs(lin.b, srgbDecode(s.b), 1e-9);
}

test "warm temperatures get monotonically warmer below 6500K" {
    // As Kelvin decreases, blue and green gains decrease monotonically.
    var k: f64 = 6500.0;
    var prev = channelScales(k);
    while (k > 2000.0) {
        k -= 250.0;
        const cur = channelScales(k);
        try std.testing.expect(cur.g <= prev.g + 1e-12);
        try std.testing.expect(cur.b <= prev.b + 1e-12);
        try std.testing.expectEqual(@as(f64, 1.0), cur.r);
        prev = cur;
    }
    // 1667K is the deep-warm end of the supported range: blue is gated off.
    const deep = channelScalesLinear(min_kelvin);
    try std.testing.expectEqual(@as(f64, 1.0), deep.r);
    try std.testing.expect(deep.g < 0.3);
    try std.testing.expectEqual(@as(f64, 0.0), deep.b);
}

test "cool 9300K keeps blue, attenuates red more than green" {
    const s = channelScales(9300.0);
    const lin = channelScalesLinear(9300.0);
    try std.testing.expectEqual(@as(f64, 1.0), s.b);
    try std.testing.expect(s.r < s.g);
    try std.testing.expect(s.g < s.b);
    try std.testing.expectApproxEqAbs(@as(f64, 0.6476), lin.r, 0.003);
    try std.testing.expectApproxEqAbs(@as(f64, 0.7629), lin.g, 0.003);
    try std.testing.expectApproxEqAbs(@as(f64, 0.8253), s.r, 0.004);
    try std.testing.expectApproxEqAbs(@as(f64, 0.8875), s.g, 0.004);
}

test "blackbody locus is continuous across spline joins and clamped at range ends" {
    const joins = [_]f64{ 2222.0, 4000.0 };
    for (joins) |j| {
        const a = channelScales(j - 1e-6);
        const b = channelScales(j + 1e-6);
        // Kim et al.'s published spline coefficients join within ~1.5e-4
        // (quantisation of the coefficients), far below a visible step.
        try std.testing.expectApproxEqAbs(a.r, b.r, 5e-4);
        try std.testing.expectApproxEqAbs(a.g, b.g, 5e-4);
        try std.testing.expectApproxEqAbs(a.b, b.b, 5e-4);

        const xy_a = blackbodyXy(j - 1e-6);
        const xy_b = blackbodyXy(j + 1e-6);
        try std.testing.expectApproxEqAbs(xy_a.x, xy_b.x, 1e-4);
        try std.testing.expectApproxEqAbs(xy_a.y, xy_b.y, 1e-3);
    }

    // Raw 6500K blackbody in D65 sRGB is slightly green-deficient compared to
    // D65 white; anchoring the ratios at 6500K removes this baseline.
    const lin65 = blackbodyLinearSrgb(neutral_kelvin);
    const peak = @max(lin65.r, @max(lin65.g, lin65.b));
    try std.testing.expectEqual(@as(f64, 1.0), lin65.r / peak);
    try std.testing.expectApproxEqAbs(@as(f64, 0.9436), lin65.g / peak, 0.01);
    try std.testing.expectApproxEqAbs(@as(f64, 0.9926), lin65.b / peak, 0.01);

    // Out-of-range temperatures are clamped to [min_kelvin, max_kelvin].
    const lo = channelScales(100.0);
    const lo_clamped = channelScales(min_kelvin);
    try std.testing.expectEqual(lo_clamped.r, lo.r);
    try std.testing.expectEqual(lo_clamped.g, lo.g);
    try std.testing.expectEqual(lo_clamped.b, lo.b);

    const hi = channelScales(100000.0);
    const hi_clamped = channelScales(max_kelvin);
    try std.testing.expectEqual(hi_clamped.r, hi.r);
    try std.testing.expectEqual(hi_clamped.g, hi.g);
    try std.testing.expectEqual(hi_clamped.b, hi.b);

    // NaN falls back to neutral rather than propagating.
    const nan_scales = channelScales(std.math.nan(f64));
    try std.testing.expectEqual(@as(f64, 1.0), nan_scales.r);
    try std.testing.expectEqual(@as(f64, 1.0), nan_scales.g);
    try std.testing.expectEqual(@as(f64, 1.0), nan_scales.b);
}

test "4300K LUT: monotonic, black at 0, warm white point, channel ordering" {
    const allocator = std.testing.allocator;
    var lut = try Lut.init(allocator, 256, 4300.0);
    defer lut.deinit(allocator);

    const scales = channelScales(4300.0);
    try std.testing.expectEqual(@as(u16, 0), lut.red[0]);
    try std.testing.expectEqual(@as(u16, 0), lut.green[0]);
    try std.testing.expectEqual(@as(u16, 0), lut.blue[0]);

    // Endpoint: white maps to the warm white point.
    try std.testing.expectEqual(@as(u16, 65535), lut.red[255]);
    try std.testing.expectEqual(unitToU16(scales.g), lut.green[255]);
    try std.testing.expectEqual(unitToU16(scales.b), lut.blue[255]);
    try std.testing.expect(lut.blue[255] < lut.green[255]);
    try std.testing.expect(lut.green[255] < lut.red[255]);

    // Every channel is non-decreasing and red strictly increases.
    for (1..256) |i| {
        try std.testing.expect(lut.red[i] >= lut.red[i - 1]);
        try std.testing.expect(lut.green[i] >= lut.green[i - 1]);
        try std.testing.expect(lut.blue[i] >= lut.blue[i - 1]);
        try std.testing.expect(lut.red[i] > lut.red[i - 1]);
    }
}

test "LUT fill validates sizes and rejects mismatched slices" {
    var a = [_]u16{ 0, 0 };
    var b = [_]u16{ 0, 0, 0 };
    var d = [_]u16{ 0, 0, 0 };
    try std.testing.expectError(error.LutLengthMismatch, fillLut(&a, &b, &d, 6500.0));
    try std.testing.expectError(error.LutTooSmall, fillLut(a[0..1], a[0..1], a[0..1], 6500.0));
    try std.testing.expectError(error.LutTooSmall, Lut.init(std.testing.allocator, 1, 6500.0));
}

test "unitToU16 clamps and rounds" {
    try std.testing.expectEqual(@as(u16, 0), unitToU16(-1.0));
    try std.testing.expectEqual(@as(u16, 0), unitToU16(0.0));
    try std.testing.expectEqual(@as(u16, 65535), unitToU16(1.0));
    try std.testing.expectEqual(@as(u16, 65535), unitToU16(1.5));
    try std.testing.expectEqual(@as(u16, 32768), unitToU16(0.5 + 1.0 / 131072.0));
    try std.testing.expectEqual(@as(u16, 32896), unitToU16(128.0 / 255.0));
}
