//! Theme schema, TOML parsing and XDG discovery for `a`.
//!
//! Search path for `<name>.toml`:
//!   1. `$XDG_DATA_HOME/a/themes` (or `$HOME/.local/share/a/themes`)
//!   2. `/usr/share/a/themes`
//!
//! File format (see `default_dark_text` / `default_light_text` for complete
//! examples):
//!
//! ```toml
//! name = "a-dark"
//! appearance = "dark"           # "light" | "dark"
//!
//! [colors]
//! background = "#0f1117"        # #rgb or #rrggbb
//! foreground = "#d7dae0"
//! cursor = "#f0f2f5"
//! selection_background = "#2d3a55"
//! selection_foreground = "#f0f2f5"   # optional, defaults to foreground
//! ansi = [ 16 color strings ]        # indices 0..15
//! palette256 = [ 256 color strings ] # optional; indices 0..255
//! ```

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const toml = @import("toml.zig");

/// 24-bit color.
pub const Rgb = struct {
    r: u8,
    g: u8,
    b: u8,

    pub fn eql(a: Rgb, b: Rgb) bool {
        return a.r == b.r and a.g == b.g and a.b == b.b;
    }

    pub fn fromU32(v: u32) Rgb {
        return .{
            .r = @intCast((v >> 16) & 0xff),
            .g = @intCast((v >> 8) & 0xff),
            .b = @intCast(v & 0xff),
        };
    }

    pub fn toU32(self: Rgb) u32 {
        return (@as(u32, self.r) << 16) | (@as(u32, self.g) << 8) | @as(u32, self.b);
    }

    /// Parse `#rgb` or `#rrggbb` (hex digits, case-insensitive).
    pub fn parseHex(text: []const u8) error{InvalidColor}!Rgb {
        if (text.len == 4 and text[0] == '#') {
            const r = try hexNibble(text[1]);
            const g = try hexNibble(text[2]);
            const b = try hexNibble(text[3]);
            return .{ .r = r * 17, .g = g * 17, .b = b * 17 };
        }
        if (text.len == 7 and text[0] == '#') {
            return .{
                .r = try hexByte(text[1..3]),
                .g = try hexByte(text[3..5]),
                .b = try hexByte(text[5..7]),
            };
        }
        return error.InvalidColor;
    }

    /// Format as `#rrggbb` into `buf`.
    pub fn hex(self: Rgb, buf: *[7]u8) []const u8 {
        const digits = "0123456789abcdef";
        buf[0] = '#';
        buf[1] = digits[self.r >> 4];
        buf[2] = digits[self.r & 0x0f];
        buf[3] = digits[self.g >> 4];
        buf[4] = digits[self.g & 0x0f];
        buf[5] = digits[self.b >> 4];
        buf[6] = digits[self.b & 0x0f];
        return buf[0..7];
    }
};

fn hexNibble(c: u8) error{InvalidColor}!u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => error.InvalidColor,
    };
}

fn hexByte(s: []const u8) error{InvalidColor}!u8 {
    return (try hexNibble(s[0])) * 16 + (try hexNibble(s[1]));
}

/// Parse a `#rgb` / `#rrggbb` color string.
pub fn parseRgb(text: []const u8) error{InvalidColor}!Rgb {
    return Rgb.parseHex(text);
}

pub const Appearance = enum {
    light,
    dark,

    pub fn parse(text: []const u8) ?Appearance {
        if (std.mem.eql(u8, text, "light")) return .light;
        if (std.mem.eql(u8, text, "dark")) return .dark;
        return null;
    }

    pub fn name(self: Appearance) []const u8 {
        return switch (self) {
            .light => "light",
            .dark => "dark",
        };
    }

    pub fn opposite(self: Appearance) Appearance {
        return switch (self) {
            .light => .dark,
            .dark => .light,
        };
    }
};

pub const ParseError = toml.Error || error{
    MissingField,
    InvalidAppearance,
    InvalidColor,
    InvalidThemeName,
    InvalidPalette,
    InvalidOptionType,
    UnknownOption,
};

/// Theme names double as file stems: `[A-Za-z0-9][A-Za-z0-9._-]*`.
pub fn isValidName(name: []const u8) bool {
    if (name.len == 0 or name.len > 128) return false;
    if (name[0] == '.' or name[0] == '-') return false;
    for (name) |c| {
        const ok = (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or
            (c >= '0' and c <= '9') or c == '.' or c == '_' or c == '-';
        if (!ok) return false;
    }
    return true;
}

pub const Theme = struct {
    arena: std.heap.ArenaAllocator,
    name: []const u8,
    appearance: Appearance,
    background: Rgb,
    foreground: Rgb,
    cursor: Rgb,
    selection_background: Rgb,
    selection_foreground: Rgb,
    /// ANSI colors 0..15 (normal 0..7, bright 8..15).
    ansi: [16]Rgb,
    /// Optional full 256-color palette (indices 0..255).
    palette256: ?[256]Rgb = null,

    pub fn deinit(self: *Theme) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Resolve a palette index: 0..15 come from `ansi`; 16..255 require
    /// `palette256` to be present.
    pub fn color(self: *const Theme, index: u8) ?Rgb {
        if (self.palette256) |p| return p[index];
        if (index < 16) return self.ansi[index];
        return null;
    }

    /// Serialize as JSON:
    /// `{"name":..,"appearance":..,"colors":{"background":"#..",..,"ansi":[..],"palette256":[..]?}}`
    pub fn writeJson(self: *const Theme, writer: *Io.Writer) Io.Writer.Error!void {
        var s: std.json.Stringify = .{ .writer = writer };
        try s.beginObject();
        try s.objectField("name");
        try s.write(self.name);
        try s.objectField("appearance");
        try s.write(self.appearance.name());
        try s.objectField("colors");
        try s.beginObject();
        try s.objectField("background");
        try writeHex(&s, self.background);
        try s.objectField("foreground");
        try writeHex(&s, self.foreground);
        try s.objectField("cursor");
        try writeHex(&s, self.cursor);
        try s.objectField("selection_background");
        try writeHex(&s, self.selection_background);
        try s.objectField("selection_foreground");
        try writeHex(&s, self.selection_foreground);
        try s.objectField("ansi");
        try s.beginArray();
        for (self.ansi) |c| try writeHex(&s, c);
        try s.endArray();
        if (self.palette256) |p| {
            try s.objectField("palette256");
            try s.beginArray();
            for (p) |c| try writeHex(&s, c);
            try s.endArray();
        }
        try s.endObject();
        try s.endObject();
    }
};

fn writeHex(s: *std.json.Stringify, c: Rgb) std.json.Stringify.Error!void {
    var buf: [7]u8 = undefined;
    try s.write(c.hex(&buf));
}

fn asString(v: toml.Value) ParseError![]const u8 {
    return switch (v) {
        .string => |s| s,
        else => error.InvalidOptionType,
    };
}

fn asColor(v: toml.Value) ParseError!Rgb {
    return Rgb.parseHex(try asString(v)) catch error.InvalidColor;
}

fn parsePalette(arena: Allocator, v: toml.Value, comptime len: usize) ParseError![]Rgb {
    const arr = switch (v) {
        .array => |a| a,
        else => return error.InvalidOptionType,
    };
    if (arr.len != len) return error.InvalidPalette;
    const colors = try arena.alloc(Rgb, len);
    for (arr, 0..) |item, i| {
        colors[i] = try asColor(item);
    }
    return colors;
}

/// Parse theme TOML. All returned strings live in the theme's arena.
pub fn parse(gpa: Allocator, source: []const u8) ParseError!Theme {
    var doc = try toml.parse(gpa, source);
    errdefer doc.deinit();

    var theme: Theme = .{
        .arena = doc.arena,
        .name = "",
        .appearance = .dark,
        .background = undefined,
        .foreground = undefined,
        .cursor = undefined,
        .selection_background = undefined,
        .selection_foreground = undefined,
        .ansi = undefined,
    };

    const name_val = doc.root.get("name") orelse return error.MissingField;
    theme.name = try asString(name_val);
    if (!isValidName(theme.name)) return error.InvalidThemeName;

    const appearance_val = doc.root.get("appearance") orelse return error.MissingField;
    theme.appearance = Appearance.parse(try asString(appearance_val)) orelse return error.InvalidAppearance;

    var it = doc.root.iterator();
    while (it.next()) |entry| {
        if (std.mem.eql(u8, entry.key_ptr.*, "name") or
            std.mem.eql(u8, entry.key_ptr.*, "appearance")) continue;
        if (!std.mem.eql(u8, entry.key_ptr.*, "colors")) return error.UnknownOption;
    }

    const colors = switch (doc.root.get("colors") orelse return error.MissingField) {
        .table => |t| t,
        else => return error.InvalidOptionType,
    };

    var have_bg = false;
    var have_fg = false;
    var have_cursor = false;
    var have_sel_bg = false;
    var have_sel_fg = false;
    var have_ansi = false;

    var cit = colors.iterator();
    while (cit.next()) |entry| {
        const key = entry.key_ptr.*;
        const val = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "background")) {
            theme.background = try asColor(val);
            have_bg = true;
        } else if (std.mem.eql(u8, key, "foreground")) {
            theme.foreground = try asColor(val);
            have_fg = true;
        } else if (std.mem.eql(u8, key, "cursor")) {
            theme.cursor = try asColor(val);
            have_cursor = true;
        } else if (std.mem.eql(u8, key, "selection_background")) {
            theme.selection_background = try asColor(val);
            have_sel_bg = true;
        } else if (std.mem.eql(u8, key, "selection_foreground")) {
            theme.selection_foreground = try asColor(val);
            have_sel_fg = true;
        } else if (std.mem.eql(u8, key, "ansi")) {
            const colors16 = try parsePalette(doc.arena.allocator(), val, 16);
            theme.ansi = colors16[0..16].*;
            have_ansi = true;
        } else if (std.mem.eql(u8, key, "palette256")) {
            const colors256 = try parsePalette(doc.arena.allocator(), val, 256);
            theme.palette256 = colors256[0..256].*;
        } else {
            return error.UnknownOption;
        }
    }

    if (!have_bg or !have_fg or !have_cursor or !have_sel_bg or !have_ansi) return error.MissingField;
    if (!have_sel_fg) theme.selection_foreground = theme.foreground;

    // Everything lives in the document's arena; transfer ownership.
    const arena = doc.arena;
    doc = undefined;
    theme.arena = arena;
    return theme;
}

pub const system_theme_dir = "/usr/share/a/themes";

/// `$XDG_DATA_HOME/a/themes`, falling back to `$HOME/.local/share/a/themes`.
pub fn userThemeDir(gpa: Allocator, environ: std.process.Environ) ![]u8 {
    if (std.process.Environ.getPosix(environ, "XDG_DATA_HOME")) |xdg| {
        if (xdg.len > 0 and std.fs.path.isAbsolute(xdg)) {
            return std.fs.path.join(gpa, &.{ xdg, "a", "themes" });
        }
    }
    const home = std.process.Environ.getPosix(environ, "HOME") orelse return error.HomeNotSet;
    if (home.len == 0) return error.HomeNotSet;
    return std.fs.path.join(gpa, &.{ home, ".local", "share", "a", "themes" });
}

/// Locate `<name>.toml` in the user dir, then each `$XDG_DATA_DIRS` base dir
/// (default `/usr/local/share:/usr/share`) under `<base>/a/themes`.
/// Caller owns the returned path.
pub fn find(io: Io, gpa: Allocator, environ: std.process.Environ, name: []const u8) !?[]u8 {
    if (!isValidName(name)) return error.InvalidThemeName;
    const file_name = try std.fmt.allocPrint(gpa, "{s}.toml", .{name});
    defer gpa.free(file_name);

    // A system service may have no HOME; still search system theme dirs.
    const user_dir: ?[]u8 = userThemeDir(gpa, environ) catch |err| switch (err) {
        error.HomeNotSet => null,
        else => return err,
    };
    if (user_dir) |ud| {
        defer gpa.free(ud);
        const user_path = try std.fs.path.join(gpa, &.{ ud, file_name });
        if (exists(io, user_path)) return user_path;
        gpa.free(user_path);
    }

    const dirs = std.process.Environ.getPosix(environ, "XDG_DATA_DIRS");
    const default_dirs = "/usr/local/share:/usr/share";
    const dir_list = if (dirs) |d| if (d.len > 0) d else default_dirs else default_dirs;
    var it = std.mem.tokenizeScalar(u8, dir_list, ':');
    while (it.next()) |base| {
        if (!std.fs.path.isAbsolute(base)) continue;
        const theme_dir = try std.fs.path.join(gpa, &.{ base, "a", "themes" });
        defer gpa.free(theme_dir);
        const path = try std.fs.path.join(gpa, &.{ theme_dir, file_name });
        if (exists(io, path)) return path;
        gpa.free(path);
    }
    return null;
}

fn exists(io: Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// Load `<name>.toml` from the theme search path.
pub fn load(io: Io, gpa: Allocator, environ: std.process.Environ, name: []const u8) !Theme {
    const path = (try find(io, gpa, environ, name)) orelse return error.ThemeNotFound;
    defer gpa.free(path);
    var theme = try loadFile(io, gpa, path);
    errdefer theme.deinit();
    if (!std.mem.eql(u8, theme.name, name)) return error.ThemeNameMismatch;
    return theme;
}

/// Load and parse a theme file by path (does not check the file stem).
pub fn loadFile(io: Io, gpa: Allocator, path: []const u8) !Theme {
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_theme_bytes));
    defer gpa.free(text);
    return parse(gpa, text);
}

pub const max_theme_bytes: usize = 1 << 20;

/// Sorted, de-duplicated list of valid theme names (`<name>.toml`) from the
/// user dir and `$XDG_DATA_DIRS`. Earlier dirs shadow later ones; files that do
/// not parse as a shell theme or whose `name` does not match the file stem are
/// skipped. Caller owns each name and the outer slice (see `freeNames`).
pub fn list(io: Io, gpa: Allocator, environ: std.process.Environ) ![][]u8 {
    var seen: std.StringArrayHashMapUnmanaged(void) = .empty;
    errdefer {
        for (seen.keys()) |k| gpa.free(k);
        seen.deinit(gpa);
    }

    const user_dir: ?[]u8 = userThemeDir(gpa, environ) catch |err| switch (err) {
        error.HomeNotSet => null,
        else => return err,
    };
    if (user_dir) |ud| {
        defer gpa.free(ud);
        try collectNames(io, gpa, ud, &seen);
    }
    const dirs = std.process.Environ.getPosix(environ, "XDG_DATA_DIRS");
    const default_dirs = "/usr/local/share:/usr/share";
    const data_dirs = if (dirs) |d| if (d.len > 0) d else default_dirs else default_dirs;
    var it = std.mem.tokenizeScalar(u8, data_dirs, ':');
    while (it.next()) |base| {
        if (!std.fs.path.isAbsolute(base)) continue;
        const theme_dir = try std.fs.path.join(gpa, &.{ base, "a", "themes" });
        defer gpa.free(theme_dir);
        try collectNames(io, gpa, theme_dir, &seen);
    }

    const out = try gpa.alloc([]u8, seen.count());
    for (seen.keys(), 0..) |k, i| out[i] = @constCast(k);
    std.mem.sort([]u8, out, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    // Ownership of the key strings moved to `out`; free only the map storage.
    seen.deinit(gpa);
    return out;
}

/// Remove duplicates from a caller-owned name list (kept for API compatibility).
pub fn freeNames(gpa: Allocator, names: [][]u8) void {
    for (names) |n| gpa.free(n);
    gpa.free(names);
}

fn collectNames(io: Io, gpa: Allocator, dir_path: []const u8, seen: *std.StringArrayHashMapUnmanaged(void)) !void {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.AccessDenied => return,
        else => return err,
    };
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        if (!std.mem.endsWith(u8, entry.name, ".toml")) continue;
        const stem = entry.name[0 .. entry.name.len - ".toml".len];
        if (!isValidName(stem)) continue;
        if (seen.contains(stem)) continue;

        const path = try std.fs.path.join(gpa, &.{ dir_path, entry.name });
        defer gpa.free(path);
        var parsed = loadFile(io, gpa, path) catch continue;
        defer parsed.deinit();
        if (!std.mem.eql(u8, parsed.name, stem)) continue;

        const key = try gpa.dupe(u8, stem);
        errdefer gpa.free(key);
        try seen.put(gpa, key, {});
    }
}

/// Default theme names referenced by `config.ThemeConfig` defaults.
pub const default_dark_name = "a-dark";
pub const default_light_name = "a-light";

/// Built-in `a-dark` theme TOML, usable as a fallback when no theme file is
/// installed.
pub const default_dark_text =
    \\name = "a-dark"
    \\appearance = "dark"
    \\
    \\[colors]
    \\background = "#0f1117"
    \\foreground = "#d7dae0"
    \\cursor = "#f0f2f5"
    \\selection_background = "#2d3a55"
    \\selection_foreground = "#f0f2f5"
    \\ansi = [
    \\  "#15171e", "#e06c75", "#98c379", "#e5c07b",
    \\  "#61afef", "#c678dd", "#56b6c2", "#c8ccd4",
    \\  "#5c6370", "#ff7b86", "#b5e890", "#ffd68a",
    \\  "#82c4ff", "#e29bf0", "#7ed6e0", "#ffffff",
    \\]
;

/// Built-in `a-light` theme TOML.
pub const default_light_text =
    \\name = "a-light"
    \\appearance = "light"
    \\
    \\[colors]
    \\background = "#fafafa"
    \\foreground = "#1f2328"
    \\cursor = "#1f2328"
    \\selection_background = "#cfe3ff"
    \\selection_foreground = "#1f2328"
    \\ansi = [
    \\  "#1f2328", "#cf222e", "#116329", "#7d4e00",
    \\  "#0969da", "#8250df", "#1b7c83", "#6e7781",
    \\  "#57606a", "#a40e26", "#1a7f37", "#9a6700",
    \\  "#218bff", "#a475f9", "#3192aa", "#8c959f",
    \\]
;

/// Built-in theme for the requested appearance; never touches the filesystem.
pub fn builtin(gpa: Allocator, appearance: Appearance) !Theme {
    return parse(gpa, switch (appearance) {
        .dark => default_dark_text,
        .light => default_light_text,
    });
}

const testing = std.testing;

test "parseRgb accepts #rgb and #rrggbb" {
    try testing.expectEqual(Rgb{ .r = 0xff, .g = 0x00, .b = 0x88 }, try parseRgb("#f08"));
    try testing.expectEqual(Rgb{ .r = 0x0f, .g = 0x11, .b = 0x17 }, try parseRgb("#0F1117"));
    try testing.expectEqual(Rgb{ .r = 0, .g = 0, .b = 0 }, try parseRgb("#000"));
    try testing.expectEqual(Rgb{ .r = 255, .g = 255, .b = 255 }, try parseRgb("#ffffff"));
    try testing.expectError(error.InvalidColor, parseRgb(""));
    try testing.expectError(error.InvalidColor, parseRgb("#ff"));
    try testing.expectError(error.InvalidColor, parseRgb("#ffff"));
    try testing.expectError(error.InvalidColor, parseRgb("ffffff"));
    try testing.expectError(error.InvalidColor, parseRgb("#gggggg"));
    try testing.expectError(error.InvalidColor, parseRgb("#1122334"));
}

test "Rgb hex roundtrip" {
    const c = Rgb{ .r = 0x0a, .g = 0xbc, .b = 0xde };
    var buf: [7]u8 = undefined;
    try testing.expectEqualStrings("#0abcde", c.hex(&buf));
    try testing.expect((try parseRgb(c.hex(&buf))).eql(c));
    try testing.expectEqual(@as(u32, 0x0abcde), c.toU32());
    try testing.expect(Rgb.fromU32(0x0abcde).eql(c));
}

test "builtin themes parse and expose palette" {
    var dark = try builtin(testing.allocator, .dark);
    defer dark.deinit();
    try testing.expectEqualStrings("a-dark", dark.name);
    try testing.expectEqual(Appearance.dark, dark.appearance);
    try testing.expect(dark.background.eql(try parseRgb("#0f1117")));
    try testing.expect(dark.selection_foreground.eql(try parseRgb("#f0f2f5")));
    try testing.expect(dark.palette256 == null);
    try testing.expect(dark.color(1).?.eql(try parseRgb("#e06c75")));
    try testing.expect(dark.color(16) == null);

    var light = try builtin(testing.allocator, .light);
    defer light.deinit();
    try testing.expectEqualStrings("a-light", light.name);
    try testing.expectEqual(Appearance.light, light.appearance);

    // Builtin text must be valid seed content.
    var parsed = try parse(testing.allocator, default_light_text);
    defer parsed.deinit();
    try testing.expectEqual(Appearance.light, parsed.appearance);
}

test "parse theme with 256 palette and JSON output" {
    const src =
        \\name = "custom"
        \\appearance = "dark"
        \\[colors]
        \\background = "#000"
        \\foreground = "#fff"
        \\cursor = "#abc"
        \\selection_background = "#123456"
        \\ansi = ["#000000","#110000","#001100","#111100","#000011","#110011","#001111","#111111","#222222","#ff0000","#00ff00","#ffff00","#0000ff","#ff00ff","#00ffff","#ffffff"]
        \\palette256 = [PALETTE]
    ;
    const palette_text = try testing.allocator.alloc(u8, 256 * 10);
    defer testing.allocator.free(palette_text);
    for (0..256) |i| {
        const start = i * 10;
        @memcpy(palette_text[start..][0..10], "\"#010203\",");
    }
    palette_text[palette_text.len - 1] = ' ';

    const full = try std.fmt.allocPrint(testing.allocator, "{s}", .{src});
    defer testing.allocator.free(full);
    const replaced = try std.mem.replaceOwned(u8, testing.allocator, full, "PALETTE", palette_text);
    defer testing.allocator.free(replaced);

    var theme = try parse(testing.allocator, replaced);
    defer theme.deinit();
    try testing.expectEqualStrings("custom", theme.name);
    try testing.expectEqual(Rgb{ .r = 0xaa, .g = 0xbb, .b = 0xcc }, theme.cursor);
    try testing.expect(theme.selection_foreground.eql(theme.foreground));
    try testing.expect(theme.palette256 != null);
    try testing.expect(theme.color(255).?.eql(Rgb{ .r = 1, .g = 2, .b = 3 }));

    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try theme.writeJson(&out.writer);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, out.written(), .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("custom", obj.get("name").?.string);
    try testing.expectEqualStrings("dark", obj.get("appearance").?.string);
    const colors = obj.get("colors").?.object;
    try testing.expectEqualStrings("#000000", colors.get("background").?.string);
    try testing.expectEqualStrings("#aabbcc", colors.get("cursor").?.string);
    try testing.expectEqual(@as(usize, 16), colors.get("ansi").?.array.items.len);
    try testing.expectEqual(@as(usize, 256), colors.get("palette256").?.array.items.len);
}

test "invalid themes are rejected" {
    try testing.expectError(error.InvalidToml, parse(testing.allocator, "not toml"));

    const missing_color =
        \\name = "x"
        \\appearance = "dark"
        \\[colors]
        \\background = "#000"
        \\foreground = "#fff"
        \\cursor = "#fff"
        \\selection_background = "#333"
        \\ansi = ["#000000"]
    ;
    try testing.expectError(error.InvalidPalette, parse(testing.allocator, missing_color));

    const bad_appearance =
        \\name = "x"
        \\appearance = "sepia"
        \\[colors]
        \\background = "#000"
        \\foreground = "#fff"
        \\cursor = "#fff"
        \\selection_background = "#333"
        \\ansi = ["#000000","#000001","#000002","#000003","#000004","#000005","#000006","#000007","#000008","#000009","#00000a","#00000b","#00000c","#00000d","#00000e","#00000f"]
    ;
    try testing.expectError(error.InvalidAppearance, parse(testing.allocator, bad_appearance));

    try testing.expect(!isValidName(""));
    try testing.expect(!isValidName("../evil"));
    try testing.expect(!isValidName(".hidden"));
    try testing.expect(!isValidName("has space"));
    try testing.expect(isValidName("a-dark.v2"));
}

test "discover, list and load themes from XDG data dir" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    const data_home = path_buf[0..n];

    // Build a fake environment with XDG_DATA_HOME pointing at the temp dir.
    var map: std.process.Environ.Map = .init(testing.allocator);
    defer map.deinit();
    try map.put("XDG_DATA_HOME", data_home);
    try map.put("HOME", data_home);
    const block = try map.createPosixBlock(testing.allocator, .{});
    defer block.deinit(testing.allocator);
    const environ: std.process.Environ = .{ .block = block };

    // Initially no themes.
    const empty = try list(io, testing.allocator, environ);
    defer freeNames(testing.allocator, empty);
    try testing.expectEqual(@as(usize, 0), empty.len);
    try testing.expect((try find(io, testing.allocator, environ, "a-dark")) == null);

    // Install two user themes plus one invalid file name.
    const themes_dir = try std.fs.path.join(testing.allocator, &.{ data_home, "a", "themes" });
    defer testing.allocator.free(themes_dir);
    try std.Io.Dir.cwd().createDirPath(io, themes_dir);

    const dark_path = try std.fs.path.join(testing.allocator, &.{ themes_dir, "a-dark.toml" });
    defer testing.allocator.free(dark_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dark_path, .data = default_dark_text });

    const light_path = try std.fs.path.join(testing.allocator, &.{ themes_dir, "a-light.toml" });
    defer testing.allocator.free(light_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = light_path, .data = default_light_text });

    const junk_path = try std.fs.path.join(testing.allocator, &.{ themes_dir, "notes.txt" });
    defer testing.allocator.free(junk_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = junk_path, .data = "ignore me" });

    const names = try list(io, testing.allocator, environ);
    defer freeNames(testing.allocator, names);
    try testing.expectEqual(@as(usize, 2), names.len);
    try testing.expectEqualStrings("a-dark", names[0]);
    try testing.expectEqualStrings("a-light", names[1]);

    const found = (try find(io, testing.allocator, environ, "a-light")).?;
    defer testing.allocator.free(found);
    try testing.expectEqualStrings(light_path, found);

    var theme = try load(io, testing.allocator, environ, "a-dark");
    defer theme.deinit();
    try testing.expectEqualStrings("a-dark", theme.name);
    try testing.expectEqual(Appearance.dark, theme.appearance);

    try testing.expectError(error.ThemeNotFound, load(io, testing.allocator, environ, "missing"));
    try testing.expectError(error.InvalidThemeName, find(io, testing.allocator, environ, "../x"));
}

test "XDG_DATA_DIRS search order and invalid theme filtering" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..n];

    const sys1 = try std.fs.path.join(testing.allocator, &.{ root, "sys1" });
    defer testing.allocator.free(sys1);
    const sys2 = try std.fs.path.join(testing.allocator, &.{ root, "sys2" });
    defer testing.allocator.free(sys2);
    const themes1 = try std.fs.path.join(testing.allocator, &.{ sys1, "a", "themes" });
    defer testing.allocator.free(themes1);
    const themes2 = try std.fs.path.join(testing.allocator, &.{ sys2, "a", "themes" });
    defer testing.allocator.free(themes2);
    try std.Io.Dir.cwd().createDirPath(io, themes1);
    try std.Io.Dir.cwd().createDirPath(io, themes2);

    const dark_path = try std.fs.path.join(testing.allocator, &.{ themes1, "a-dark.toml" });
    defer testing.allocator.free(dark_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dark_path, .data = default_dark_text });

    const junk_path = try std.fs.path.join(testing.allocator, &.{ themes1, "example.toml" });
    defer testing.allocator.free(junk_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = junk_path, .data = "not a shell theme" });

    const light_path = try std.fs.path.join(testing.allocator, &.{ themes2, "a-light.toml" });
    defer testing.allocator.free(light_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = light_path, .data = default_light_text });

    var map: std.process.Environ.Map = .init(testing.allocator);
    defer map.deinit();
    try map.put("HOME", root);
    try map.put("XDG_DATA_HOME", root);
    var dirs_buf: [std.fs.max_path_bytes * 2 + 2]u8 = undefined;
    const data_dirs = try std.fmt.bufPrint(&dirs_buf, "{s}:{s}", .{ sys1, sys2 });
    try map.put("XDG_DATA_DIRS", data_dirs);
    const block = try map.createPosixBlock(testing.allocator, .{});
    defer block.deinit(testing.allocator);
    const environ: std.process.Environ = .{ .block = block };

    const names = try list(io, testing.allocator, environ);
    defer freeNames(testing.allocator, names);
    try testing.expectEqual(@as(usize, 2), names.len);
    try testing.expectEqualStrings("a-dark", names[0]);
    try testing.expectEqualStrings("a-light", names[1]);

    const found = (try find(io, testing.allocator, environ, "a-light")).?;
    defer testing.allocator.free(found);
    try testing.expectEqualStrings(light_path, found);
}

test "theme lookup tolerates an unset HOME" {
    const io = testing.io;
    const empty_env: std.process.Environ = .{ .block = .empty };
    // No user dir, but system lookup must not fail with HomeNotSet.
    const found = try find(io, testing.allocator, empty_env, "a-dark");
    if (found) |p| testing.allocator.free(p);
    const names = try list(io, testing.allocator, empty_env);
    freeNames(testing.allocator, names);
}
