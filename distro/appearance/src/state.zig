//! Desired state (`$XDG_CONFIG_HOME/distro/appearance.toml`) and applied
//! state (`$XDG_STATE_HOME/distro/appearance-state.toml`).

const std = @import("std");
const diag_mod = @import("diag.zig");
const toml = @import("toml.zig");
const theme_mod = @import("theme.zig");

pub const Diagnostic = diag_mod.Diagnostic;
pub const SCHEMA_VERSION: i64 = 1;

pub const NEUTRAL_KELVIN: u16 = 6500;
pub const KELVIN_MIN: u16 = 1000;
pub const KELVIN_MAX: u16 = 10000;
pub const DEFAULT_FAMILY = "catppuccin";

pub const Error = error{ InvalidState, OutOfMemory };

pub const Mode = enum {
    light,
    dark,
    auto,

    pub fn parse(text: []const u8) ?Mode {
        if (std.mem.eql(u8, text, "light")) return .light;
        if (std.mem.eql(u8, text, "dark")) return .dark;
        if (std.mem.eql(u8, text, "auto")) return .auto;
        return null;
    }

    pub fn label(self: Mode) []const u8 {
        return switch (self) {
            .light => "light",
            .dark => "dark",
            .auto => "auto",
        };
    }

    /// `mode toggle`: explicit light/dark opposite of the currently effective
    /// appearance. `auto` becomes the explicit opposite of its current
    /// resolution (the caller resolves auto before calling this).
    pub fn toggledEffective(current_effective: theme_mod.Appearance) Mode {
        return switch (current_effective) {
            .light => .dark,
            .dark => .light,
        };
    }
};

pub const Desired = struct {
    family: []const u8,
    mode: Mode,
    color_temperature: u16,
};

pub fn defaultDesired() Desired {
    return .{ .family = DEFAULT_FAMILY, .mode = .auto, .color_temperature = NEUTRAL_KELVIN };
}

/// Parses `light|dark|auto`, a Kelvin value (`4500`, `4500K`) or `neutral`.
pub fn parseModeArg(text: []const u8) ?Mode {
    return Mode.parse(text);
}

/// Parses a temperature argument: `neutral` (= 6500 K), or an integer in
/// [1000, 10000] with an optional K/k suffix. Returns null when invalid.
pub fn parseTemperature(text_raw: []const u8) ?u16 {
    const text = std.mem.trim(u8, text_raw, " \t");
    if (std.mem.eql(u8, text, "neutral")) return NEUTRAL_KELVIN;
    if (text.len == 0) return null;
    var digits = text;
    if (digits[digits.len - 1] == 'K' or digits[digits.len - 1] == 'k') digits = digits[0 .. digits.len - 1];
    if (digits.len == 0) return null;
    for (digits) |c| {
        if (c < '0' or c > '9') return null;
    }
    const value = std.fmt.parseInt(u32, digits, 10) catch return null;
    if (value < KELVIN_MIN or value > KELVIN_MAX) return null;
    return @intCast(value);
}

/// Parses `appearance.toml`. Missing keys take defaults; unknown keys are
/// ignored for forward compatibility; invalid values are errors. `family` is
/// duplicated with `allocator`.
pub fn parseDesired(allocator: std.mem.Allocator, text: []const u8, diag: *Diagnostic) Error!Desired {
    diag.clear();
    var tdiag: Diagnostic = .{};
    var doc = toml.Doc.parse(allocator, text, &tdiag) catch |err| switch (err) {
        error.InvalidToml => {
            diag.set(tdiag.line, "{s}", .{tdiag.message()});
            return error.InvalidState;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer doc.deinit();

    var desired = defaultDesired();
    if (doc.get("schema")) |v| {
        const schema = switch (v) {
            .integer => |n| n,
            else => {
                diag.set(0, "'schema' must be an integer", .{});
                return error.InvalidState;
            },
        };
        if (schema != SCHEMA_VERSION) {
            diag.set(0, "unsupported appearance.toml schema {d} (expected {d})", .{ schema, SCHEMA_VERSION });
            return error.InvalidState;
        }
    }
    if (doc.get("family")) |v| {
        const family = switch (v) {
            .string => |s| s,
            else => {
                diag.set(0, "'family' must be a string", .{});
                return error.InvalidState;
            },
        };
        if (!theme_mod.isSlug(family)) {
            diag.set(0, "'family' must match [a-z0-9][a-z0-9-]*, got '{s}'", .{family});
            return error.InvalidState;
        }
        desired.family = try allocator.dupe(u8, family);
    }
    if (doc.get("mode")) |v| {
        const raw = switch (v) {
            .string => |s| s,
            else => {
                diag.set(0, "'mode' must be a string", .{});
                return error.InvalidState;
            },
        };
        desired.mode = Mode.parse(raw) orelse {
            diag.set(0, "'mode' must be light, dark or auto, got '{s}'", .{raw});
            return error.InvalidState;
        };
    }
    if (doc.get("color_temperature")) |v| {
        const n = switch (v) {
            .integer => |n| n,
            else => {
                diag.set(0, "'color_temperature' must be an integer Kelvin value", .{});
                return error.InvalidState;
            },
        };
        if (n < KELVIN_MIN or n > KELVIN_MAX) {
            diag.set(0, "'color_temperature' {d} is outside {d}..{d} K (use 6500 for neutral)", .{ n, KELVIN_MIN, KELVIN_MAX });
            return error.InvalidState;
        }
        desired.color_temperature = @intCast(n);
    }
    return desired;
}

pub fn renderDesired(allocator: std.mem.Allocator, desired: Desired) ![]u8 {
    return std.fmt.allocPrint(allocator,
        \\# Managed by distro-appearance. Edit through the `appearance` CLI or re-run
        \\# `appearance apply` after changing it.
        \\schema = 1
        \\family = "{s}"
        \\mode = "{s}"
        \\color_temperature = {d}
        \\
    , .{ desired.family, desired.mode.label(), desired.color_temperature });
}

pub const Applied = struct {
    theme_id: []const u8,
    family: []const u8,
    appearance: theme_mod.Appearance,
    mode: Mode,
    color_temperature: u16,
    applied_at: i64,
};

/// Parses the applied-state record. `theme_id` and `family` are duplicated
/// with `allocator`.
pub fn parseApplied(allocator: std.mem.Allocator, text: []const u8, diag: *Diagnostic) Error!Applied {
    diag.clear();
    var tdiag: Diagnostic = .{};
    var doc = toml.Doc.parse(allocator, text, &tdiag) catch |err| switch (err) {
        error.InvalidToml => {
            diag.set(tdiag.line, "{s}", .{tdiag.message()});
            return error.InvalidState;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer doc.deinit();

    const schema = doc.getInt("schema") orelse {
        diag.set(0, "missing 'schema'", .{});
        return error.InvalidState;
    };
    if (schema != SCHEMA_VERSION) {
        diag.set(0, "unsupported state schema {d} (expected {d})", .{ schema, SCHEMA_VERSION });
        return error.InvalidState;
    }
    const theme_id = doc.getString("theme_id") orelse {
        diag.set(0, "missing 'theme_id'", .{});
        return error.InvalidState;
    };
    const family = doc.getString("family") orelse {
        diag.set(0, "missing 'family'", .{});
        return error.InvalidState;
    };
    const appearance_raw = doc.getString("appearance") orelse {
        diag.set(0, "missing 'appearance'", .{});
        return error.InvalidState;
    };
    const appearance = theme_mod.Appearance.parse(appearance_raw) orelse {
        diag.set(0, "'appearance' must be light or dark", .{});
        return error.InvalidState;
    };
    const mode_raw = doc.getString("mode") orelse {
        diag.set(0, "missing 'mode'", .{});
        return error.InvalidState;
    };
    const mode = Mode.parse(mode_raw) orelse {
        diag.set(0, "'mode' must be light, dark or auto", .{});
        return error.InvalidState;
    };
    const temp = doc.getInt("color_temperature") orelse {
        diag.set(0, "missing 'color_temperature'", .{});
        return error.InvalidState;
    };
    if (temp < KELVIN_MIN or temp > KELVIN_MAX) {
        diag.set(0, "'color_temperature' outside {d}..{d}", .{ KELVIN_MIN, KELVIN_MAX });
        return error.InvalidState;
    }
    const applied_at = doc.getInt("applied_at") orelse {
        diag.set(0, "missing 'applied_at'", .{});
        return error.InvalidState;
    };
    return .{
        .theme_id = try allocator.dupe(u8, theme_id),
        .family = try allocator.dupe(u8, family),
        .appearance = appearance,
        .mode = mode,
        .color_temperature = @intCast(temp),
        .applied_at = applied_at,
    };
}

pub fn renderApplied(allocator: std.mem.Allocator, applied: Applied) ![]u8 {
    return std.fmt.allocPrint(allocator,
        \\# Managed by distro-appearance: record of the last successful `apply`.
        \\schema = 1
        \\theme_id = "{s}"
        \\family = "{s}"
        \\appearance = "{s}"
        \\mode = "{s}"
        \\color_temperature = {d}
        \\applied_at = {d}
        \\
    , .{
        applied.theme_id,
        applied.family,
        applied.appearance.label(),
        applied.mode.label(),
        applied.color_temperature,
        applied.applied_at,
    });
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "temperature parsing accepts Kelvin forms and neutral, rejects out of range" {
    try std.testing.expectEqual(@as(?u16, 6500), parseTemperature("neutral"));
    try std.testing.expectEqual(@as(?u16, 4500), parseTemperature("4500"));
    try std.testing.expectEqual(@as(?u16, 4500), parseTemperature("4500K"));
    try std.testing.expectEqual(@as(?u16, 4500), parseTemperature(" 4500k "));
    try std.testing.expectEqual(@as(?u16, 1000), parseTemperature("1000"));
    try std.testing.expectEqual(@as(?u16, 10000), parseTemperature("10000"));
    try std.testing.expect(parseTemperature("999") == null);
    try std.testing.expect(parseTemperature("10001") == null);
    try std.testing.expect(parseTemperature("0") == null);
    try std.testing.expect(parseTemperature("abc") == null);
    try std.testing.expect(parseTemperature("") == null);
    try std.testing.expect(parseTemperature("-100") == null);
    try std.testing.expectEqual(@as(?u16, 4500), parseTemperature("4500K "));
    try std.testing.expect(parseTemperature("4500.5") == null);
}

test "desired state render/parse round trip and defaults" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    const d: Desired = .{ .family = "catppuccin", .mode = .light, .color_temperature = 4200 };
    const text = try renderDesired(aa, d);
    var diag: Diagnostic = .{};
    var parsed = try parseDesired(aa, text, &diag);
    try std.testing.expectEqualStrings("catppuccin", parsed.family);
    try std.testing.expectEqual(Mode.light, parsed.mode);
    try std.testing.expectEqual(@as(u16, 4200), parsed.color_temperature);

    // Missing keys default; unknown keys are ignored.
    parsed = try parseDesired(aa, "schema = 1\nmode = \"dark\"\nfuture_key = \"ignored\"\n", &diag);
    try std.testing.expectEqualStrings(DEFAULT_FAMILY, parsed.family);
    try std.testing.expectEqual(Mode.dark, parsed.mode);
    try std.testing.expectEqual(NEUTRAL_KELVIN, parsed.color_temperature);
}

test "desired state rejects invalid values with diagnostics" {
    const Case = struct { src: []const u8, needle: []const u8 };
    const cases = [_]Case{
        .{ .src = "schema = 2\n", .needle = "unsupported appearance.toml schema 2" },
        .{ .src = "mode = \"sunset\"\n", .needle = "'mode' must be light, dark or auto" },
        .{ .src = "mode = 1\n", .needle = "'mode' must be a string" },
        .{ .src = "family = \"Bad Family\"\n", .needle = "'family' must match" },
        .{ .src = "color_temperature = 500\n", .needle = "outside 1000..10000 K" },
        .{ .src = "color_temperature = 6500.0\n", .needle = "unsupported value" },
        .{ .src = "color_temperature = \"6500\"\n", .needle = "must be an integer Kelvin value" },
        .{ .src = "mode = \n", .needle = "missing value after '='" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var diag: Diagnostic = .{};
        try std.testing.expectError(error.InvalidState, parseDesired(arena.allocator(), case.src, &diag));
        if (std.mem.indexOf(u8, diag.message(), case.needle) == null) {
            std.debug.print("state diag '{s}' missing '{s}'\n", .{ diag.message(), case.needle });
            return error.TestUnexpectedDiagnostic;
        }
    }
}

test "applied state render/parse round trip" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const applied: Applied = .{
        .theme_id = "catppuccin-mocha",
        .family = "catppuccin",
        .appearance = .dark,
        .mode = .auto,
        .color_temperature = 6500,
        .applied_at = 1798533069,
    };
    const text = try renderApplied(a, applied);
    var diag: Diagnostic = .{};
    const parsed = try parseApplied(a, text, &diag);
    try std.testing.expectEqualStrings("catppuccin-mocha", parsed.theme_id);
    try std.testing.expectEqualStrings("catppuccin", parsed.family);
    try std.testing.expectEqual(theme_mod.Appearance.dark, parsed.appearance);
    try std.testing.expectEqual(Mode.auto, parsed.mode);
    try std.testing.expectEqual(@as(u16, 6500), parsed.color_temperature);
    try std.testing.expectEqual(@as(i64, 1798533069), parsed.applied_at);

    try std.testing.expectError(error.InvalidState, parseApplied(a, "schema = 1\n", &diag));
    try std.testing.expectError(error.InvalidState, parseApplied(a, "schema = 1\ntheme_id=\"x\"\nfamily=\"f\"\nappearance=\"dim\"\nmode=\"dark\"\ncolor_temperature=6500\napplied_at=1\n", &diag));
}

test "mode toggle flips the effective appearance explicitly" {
    try std.testing.expectEqual(Mode.light, Mode.toggledEffective(.dark));
    try std.testing.expectEqual(Mode.dark, Mode.toggledEffective(.light));
}
