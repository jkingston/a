//! Semantic theme model: parsing, validation, template token map and the
//! WCAG contrast gates.

const std = @import("std");
const diag_mod = @import("diag.zig");
const toml = @import("toml.zig");
const color = @import("color.zig");

pub const Rgb = color.Rgb;
pub const Diagnostic = diag_mod.Diagnostic;

pub const SCHEMA_VERSION: i64 = 1;

pub const Appearance = enum {
    light,
    dark,

    pub fn parse(text: []const u8) ?Appearance {
        if (std.mem.eql(u8, text, "light")) return .light;
        if (std.mem.eql(u8, text, "dark")) return .dark;
        return null;
    }

    pub fn label(self: Appearance) []const u8 {
        return switch (self) {
            .light => "light",
            .dark => "dark",
        };
    }

    pub fn other(self: Appearance) Appearance {
        return switch (self) {
            .light => .dark,
            .dark => .light,
        };
    }
};

pub const Meta = struct {
    id: []const u8,
    name: []const u8,
    family: []const u8,
    appearance: Appearance,
    source: []const u8,
    license: []const u8,
};

pub const Error = error{ InvalidTheme, OutOfMemory };

pub const ui_tokens = [_][]const u8{
    "bg",     "surface", "overlay",      "fg",           "muted",  "subtle",
    "border", "accent",  "selection_bg", "selection_fg", "cursor", "cursor_text",
};

pub const semantic_tokens = [_][]const u8{
    "semantic.success",
    "semantic.warning",
    "semantic.error",
    "semantic.info",
};

pub const syntax_tokens = [_][]const u8{
    "syntax.keyword",
    "syntax.string",
    "syntax.function",
    "syntax.type",
    "syntax.comment",
    "syntax.constant",
    "syntax.operator",
};

pub const ANSI_BASE = [_][]const u8{ "black", "red", "green", "yellow", "blue", "magenta", "cyan", "white" };

pub const ANSI_BRIGHT = [_][]const u8{
    "bright_black", "bright_red",     "bright_green", "bright_yellow",
    "bright_blue",  "bright_magenta", "bright_cyan",  "bright_white",
};

const META_KEYS = [_][]const u8{ "id", "name", "family", "appearance", "source", "license" };
const DIFF_REQUIRED = [_][]const u8{ "diff.added", "diff.removed" };
const DIFF_OPTIONAL = [_][]const u8{ "diff.added_bg", "diff.removed_bg" };

/// Validates a theme id / family name: `^[a-z0-9][a-z0-9-]*$`.
pub fn isSlug(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text, 0..) |c, i| {
        const lower = (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9');
        if (i == 0) {
            if (!lower) return false;
        } else if (!lower and c != '-') {
            return false;
        }
    }
    return true;
}

pub const Theme = struct {
    /// Owns every string, token and hash map entry in this value.
    arena: std.heap.ArenaAllocator,
    meta: Meta,
    /// Template placeholder name -> replacement string. Includes meta.*,
    /// every colour token, ANSI slots (ansi.<name>, ansi.extended.colorNN) and the
    /// compiler-derived cterm.* fallback indices.
    tokens: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Colour token name -> parsed RGB. Used by the contrast checker.
    colors: std.StringHashMapUnmanaged(Rgb) = .empty,
    /// Number of sparse xterm 256-colour overrides that were loaded.
    extended_count: usize = 0,

    pub fn deinit(self: *Theme) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn getToken(self: *const Theme, name: []const u8) ?[]const u8 {
        return self.tokens.get(name);
    }

    pub fn getColor(self: *const Theme, name: []const u8) ?Rgb {
        return self.colors.get(name);
    }

    /// ANSI slot lookup by index: 0-7 base names, 8-15 bright_* names,
    /// 16-255 sparse `ansi.extended.colorNN` overrides (null when not overridden).
    pub fn ansiColor(self: *const Theme, index: u8) ?Rgb {
        var buf: [24]u8 = undefined;
        if (index < 8) {
            const name = std.fmt.bufPrint(&buf, "ansi.{s}", .{ANSI_BASE[index]}) catch unreachable;
            return self.colors.get(name);
        }
        if (index < 16) {
            const name = std.fmt.bufPrint(&buf, "ansi.{s}", .{ANSI_BRIGHT[index - 8]}) catch unreachable;
            return self.colors.get(name);
        }
        const name = std.fmt.bufPrint(&buf, "ansi.extended.color{d}", .{index}) catch unreachable;
        return self.colors.get(name);
    }

    pub fn parse(allocator: std.mem.Allocator, text: []const u8, diag: *Diagnostic) Error!Theme {
        diag.clear();
        var tdiag: Diagnostic = .{};
        var doc = toml.Doc.parse(allocator, text, &tdiag) catch |err| switch (err) {
            error.InvalidToml => {
                diag.set(tdiag.line, "{s}", .{tdiag.message()});
                return error.InvalidTheme;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        defer doc.deinit();

        var theme: Theme = .{ .arena = std.heap.ArenaAllocator.init(allocator), .meta = undefined };
        errdefer theme.arena.deinit();
        const a = theme.arena.allocator();
        try theme.tokens.ensureTotalCapacity(a, 96);
        try theme.colors.ensureTotalCapacity(a, 64);

        // --- schema ---------------------------------------------------------
        const schema_raw = doc.get("schema") orelse {
            diag.set(0, "missing required key 'schema'", .{});
            return error.InvalidTheme;
        };
        const schema = switch (schema_raw) {
            .integer => |n| n,
            else => {
                diag.set(0, "'schema' must be an integer", .{});
                return error.InvalidTheme;
            },
        };
        if (schema != SCHEMA_VERSION) {
            diag.set(0, "unsupported theme schema {d} (this compiler understands schema {d})", .{ schema, SCHEMA_VERSION });
            return error.InvalidTheme;
        }

        // --- metadata -------------------------------------------------------
        const id = try requireString(&doc, "meta.id", diag);
        const name = try requireString(&doc, "meta.name", diag);
        const family = try requireString(&doc, "meta.family", diag);
        const appearance_text = try requireString(&doc, "meta.appearance", diag);
        const source = try requireString(&doc, "meta.source", diag);
        const license = try requireString(&doc, "meta.license", diag);

        if (!isSlug(id)) {
            diag.set(0, "meta.id '{s}' must match [a-z0-9][a-z0-9-]*", .{id});
            return error.InvalidTheme;
        }
        if (!isSlug(family)) {
            diag.set(0, "meta.family '{s}' must match [a-z0-9][a-z0-9-]*", .{family});
            return error.InvalidTheme;
        }
        if (name.len == 0 or source.len == 0 or license.len == 0) {
            diag.set(0, "meta.name, meta.source and meta.license must not be empty", .{});
            return error.InvalidTheme;
        }
        const appearance = Appearance.parse(appearance_text) orelse {
            diag.set(0, "meta.appearance must be 'light' or 'dark', got '{s}'", .{appearance_text});
            return error.InvalidTheme;
        };

        // --- reject unknown keys (catches typos) ----------------------------
        var it = doc.entries.iterator();
        while (it.next()) |entry| {
            if (!isKnownKey(entry.key_ptr.*)) {
                diag.set(0, "unknown key '{s}'", .{entry.key_ptr.*});
                return error.InvalidTheme;
            }
        }

        theme.meta = .{
            .id = try a.dupe(u8, id),
            .name = try a.dupe(u8, name),
            .family = try a.dupe(u8, family),
            .appearance = appearance,
            .source = try a.dupe(u8, source),
            .license = try a.dupe(u8, license),
        };

        // --- root UI tokens -------------------------------------------------
        for (ui_tokens) |token| {
            const rgb = try requireColor(&doc, token, diag);
            try addColor(a, &theme, token, rgb);
        }
        for (semantic_tokens) |token| {
            const rgb = try requireColor(&doc, token, diag);
            try addColor(a, &theme, token, rgb);
        }
        for (DIFF_REQUIRED) |token| {
            const rgb = try requireColor(&doc, token, diag);
            try addColor(a, &theme, token, rgb);
        }
        for (DIFF_OPTIONAL) |token| {
            if (!doc.contains(token)) continue;
            const rgb = try requireColor(&doc, token, diag);
            try addColor(a, &theme, token, rgb);
        }
        for (syntax_tokens) |token| {
            const rgb = try requireColor(&doc, token, diag);
            try addColor(a, &theme, token, rgb);
        }

        // --- ANSI 0-15 ------------------------------------------------------
        var base_rgb: [8]Rgb = undefined;
        for (ANSI_BASE, 0..) |name_part, i| {
            const token = try std.fmt.allocPrint(a, "ansi.{s}", .{name_part});
            const rgb = try requireColor(&doc, token, diag);
            try addColor(a, &theme, token, rgb);
            base_rgb[i] = rgb;
        }
        for (ANSI_BRIGHT, 0..) |name_part, i| {
            const token = try std.fmt.allocPrint(a, "ansi.{s}", .{name_part});
            const rgb = if (doc.contains(token))
                try requireColor(&doc, token, diag)
            else
                base_rgb[i]; // schema: bright_X defaults to X
            try addColor(a, &theme, token, rgb);
        }

        // --- optional sparse 256-colour overrides ---------------------------
        var ext_it = doc.entries.iterator();
        while (ext_it.next()) |entry| {
            const key = entry.key_ptr.*;
            const prefix = "ansi.extended.";
            if (!std.mem.startsWith(u8, key, prefix)) continue;
            const suffix = key[prefix.len..];
            const index = parseExtendedIndex(suffix) orelse {
                diag.set(0, "invalid extended ANSI key '{s}' (expected color16..color255)", .{key});
                return error.InvalidTheme;
            };
            const canonical = try std.fmt.allocPrint(a, "color{d}", .{index});
            if (!std.mem.eql(u8, suffix, canonical)) {
                diag.set(0, "extended ANSI key '{s}' must be written as '{s}' (no leading zeros)", .{ key, canonical });
                return error.InvalidTheme;
            }
            const raw = switch (entry.value_ptr.*) {
                .string => |s| s,
                else => {
                    diag.set(0, "extended ANSI key '{s}' must be a \"#rrggbb\" string", .{key});
                    return error.InvalidTheme;
                },
            };
            const rgb = color.parseHex(raw) orelse {
                diag.set(0, "invalid colour for '{s}': '{s}' (expected #rrggbb)", .{ key, raw });
                return error.InvalidTheme;
            };
            const key_owned = try a.dupe(u8, key); // `key` lives in the temporary TOML doc
            const hex = try dupeHex(a, rgb);
            try theme.tokens.put(a, key_owned, hex);
            try theme.colors.put(a, key_owned, rgb);
            theme.extended_count += 1;
        }

        // --- metadata + derived tokens --------------------------------------
        try theme.tokens.put(a, "meta.id", theme.meta.id);
        try theme.tokens.put(a, "meta.name", theme.meta.name);
        try theme.tokens.put(a, "meta.family", theme.meta.family);
        try theme.tokens.put(a, "meta.appearance", appearance.label());
        try theme.tokens.put(a, "meta.source", theme.meta.source);
        try theme.tokens.put(a, "meta.license", theme.meta.license);

        // 16-colour fallback indices for Vim/Neovim cterm attributes.
        const Cterm = struct { fg: []const u8, bg: []const u8, muted: []const u8 };
        const cterm: Cterm = switch (appearance) {
            .dark => .{ .fg = "7", .bg = "0", .muted = "8" },
            .light => .{ .fg = "0", .bg = "7", .muted = "8" },
        };
        try theme.tokens.put(a, "cterm.fg", cterm.fg);
        try theme.tokens.put(a, "cterm.bg", cterm.bg);
        try theme.tokens.put(a, "cterm.muted", cterm.muted);

        return theme;
    }

    /// Checks the theme contrast rules and appends failures to `issues`.
    /// Optional diff-tint rules are skipped when those tokens are absent.
    pub fn checkContrast(
        self: *const Theme,
        allocator: std.mem.Allocator,
        issues: *std.ArrayList(ContrastIssue),
    ) !void {
        for (contrast_rules) |rule| {
            const left = self.colors.get(rule.left) orelse {
                if (rule.optional) continue;
                return error.MissingToken;
            };
            const right = self.colors.get(rule.right) orelse {
                if (rule.optional) continue;
                return error.MissingToken;
            };
            const ratio = color.contrastRatio(left, right);
            const passed = switch (rule.kind) {
                .ratio => ratio + 1e-9 >= rule.minimum,
                .distinct => !left.eql(right),
            };
            if (!passed) {
                try issues.append(allocator, .{
                    .left = rule.left,
                    .right = rule.right,
                    .ratio = ratio,
                    .minimum = rule.minimum,
                    .kind = rule.kind,
                });
            }
        }
    }
};

fn addColor(a: std.mem.Allocator, theme: *Theme, token: []const u8, rgb: Rgb) !void {
    const hex = try dupeHex(a, rgb);
    try theme.tokens.put(a, token, hex);
    try theme.colors.put(a, token, rgb);
}

fn dupeHex(a: std.mem.Allocator, rgb: Rgb) ![]const u8 {
    var buf: [7]u8 = undefined;
    return a.dupe(u8, rgb.hex(&buf));
}

fn requireString(doc: *const toml.Doc, key: []const u8, diag: *Diagnostic) Error![]const u8 {
    if (doc.get(key) == null) {
        diag.set(0, "missing required key '{s}'", .{key});
        return error.InvalidTheme;
    }
    return doc.getString(key) orelse {
        diag.set(0, "key '{s}' must be a string", .{key});
        return error.InvalidTheme;
    };
}

fn requireColor(doc: *const toml.Doc, key: []const u8, diag: *Diagnostic) Error!Rgb {
    if (doc.get(key) == null) {
        diag.set(0, "missing required colour token '{s}'", .{key});
        return error.InvalidTheme;
    }
    const raw = doc.getString(key) orelse {
        diag.set(0, "colour token '{s}' must be a \"#rrggbb\" string", .{key});
        return error.InvalidTheme;
    };
    return color.parseHex(raw) orelse {
        diag.set(0, "invalid colour for '{s}': '{s}' (expected #rrggbb)", .{ key, raw });
        return error.InvalidTheme;
    };
}

fn parseExtendedIndex(suffix: []const u8) ?u16 {
    if (!std.mem.startsWith(u8, suffix, "color")) return null;
    const digits = suffix["color".len..];
    if (digits.len == 0 or digits.len > 3) return null;
    for (digits) |c| {
        if (c < '0' or c > '9') return null;
    }
    const n = std.fmt.parseInt(u16, digits, 10) catch return null;
    if (n < 16 or n > 255) return null;
    return n;
}

fn inList(list: []const []const u8, key: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, key)) return true;
    }
    return false;
}

fn hasSuffixIn(list: []const []const u8, key: []const u8, prefix: []const u8) bool {
    if (!std.mem.startsWith(u8, key, prefix)) return false;
    const suffix = key[prefix.len..];
    for (list) |item| {
        if (std.mem.eql(u8, item, suffix)) return true;
    }
    return false;
}

fn isKnownKey(key: []const u8) bool {
    if (std.mem.eql(u8, key, "schema")) return true;
    if (inList(&ui_tokens, key)) return true;
    if (hasSuffixIn(&META_KEYS, key, "meta.")) return true;
    if (inList(&semantic_tokens, key)) return true;
    if (inList(&DIFF_REQUIRED, key) or inList(&DIFF_OPTIONAL, key)) return true;
    if (inList(&syntax_tokens, key)) return true;
    if (hasSuffixIn(&ANSI_BASE, key, "ansi.")) return true;
    if (hasSuffixIn(&ANSI_BRIGHT, key, "ansi.")) return true;
    if (std.mem.startsWith(u8, key, "ansi.extended.color")) return true;
    return false;
}

// ---------------------------------------------------------------------------
// Contrast rules
// ---------------------------------------------------------------------------

pub const RuleKind = enum { ratio, distinct };

pub const Rule = struct {
    left: []const u8,
    right: []const u8,
    minimum: f64,
    kind: RuleKind = .ratio,
    /// Optional rules only apply when both colours are present (diff tints).
    optional: bool = false,
};

pub const contrast_rules = [_]Rule{
    // Primary text
    .{ .left = "fg", .right = "bg", .minimum = 7.0 },
    .{ .left = "fg", .right = "surface", .minimum = 6.0 },
    .{ .left = "fg", .right = "overlay", .minimum = 4.5 },
    // Secondary and subtle text
    .{ .left = "muted", .right = "bg", .minimum = 4.5 },
    .{ .left = "muted", .right = "surface", .minimum = 4.5 },
    .{ .left = "subtle", .right = "bg", .minimum = 3.0 },
    // Accent and borders
    .{ .left = "accent", .right = "bg", .minimum = 4.5 },
    .{ .left = "accent", .right = "surface", .minimum = 4.0 },
    .{ .left = "border", .right = "bg", .minimum = 1.5 },
    .{ .left = "border", .right = "surface", .minimum = 1.5 },
    // Selection and cursor
    .{ .left = "selection_fg", .right = "selection_bg", .minimum = 4.5 },
    .{ .left = "cursor_text", .right = "cursor", .minimum = 4.5 },
    // Semantic
    .{ .left = "semantic.success", .right = "bg", .minimum = 4.5 },
    .{ .left = "semantic.warning", .right = "bg", .minimum = 4.5 },
    .{ .left = "semantic.error", .right = "bg", .minimum = 4.5 },
    .{ .left = "semantic.info", .right = "bg", .minimum = 4.5 },
    // Syntax (comment is the dimmed tier)
    .{ .left = "syntax.keyword", .right = "bg", .minimum = 4.5 },
    .{ .left = "syntax.string", .right = "bg", .minimum = 4.5 },
    .{ .left = "syntax.function", .right = "bg", .minimum = 4.5 },
    .{ .left = "syntax.type", .right = "bg", .minimum = 4.5 },
    .{ .left = "syntax.constant", .right = "bg", .minimum = 4.5 },
    .{ .left = "syntax.operator", .right = "bg", .minimum = 4.5 },
    .{ .left = "syntax.comment", .right = "bg", .minimum = 3.0 },
    // Chromatic ANSI foregrounds (structural black/white are excluded).
    .{ .left = "ansi.red", .right = "bg", .minimum = 4.5 },
    .{ .left = "ansi.green", .right = "bg", .minimum = 4.5 },
    .{ .left = "ansi.yellow", .right = "bg", .minimum = 4.5 },
    .{ .left = "ansi.blue", .right = "bg", .minimum = 4.5 },
    .{ .left = "ansi.magenta", .right = "bg", .minimum = 4.5 },
    .{ .left = "ansi.cyan", .right = "bg", .minimum = 4.5 },
    .{ .left = "ansi.bright_red", .right = "bg", .minimum = 4.5 },
    .{ .left = "ansi.bright_green", .right = "bg", .minimum = 4.5 },
    .{ .left = "ansi.bright_yellow", .right = "bg", .minimum = 4.5 },
    .{ .left = "ansi.bright_blue", .right = "bg", .minimum = 4.5 },
    .{ .left = "ansi.bright_magenta", .right = "bg", .minimum = 4.5 },
    .{ .left = "ansi.bright_cyan", .right = "bg", .minimum = 4.5 },
    // Diff
    .{ .left = "diff.added", .right = "bg", .minimum = 4.5 },
    .{ .left = "diff.removed", .right = "bg", .minimum = 4.5 },
    .{ .left = "diff.added_bg", .right = "bg", .minimum = 1.08, .optional = true },
    .{ .left = "diff.removed_bg", .right = "bg", .minimum = 1.08, .optional = true },
    .{ .left = "fg", .right = "diff.added_bg", .minimum = 4.5, .optional = true },
    .{ .left = "fg", .right = "diff.removed_bg", .minimum = 4.5, .optional = true },
    .{ .left = "diff.added_bg", .right = "diff.removed_bg", .minimum = 0, .kind = .distinct, .optional = true },
};

pub const ContrastIssue = struct {
    left: []const u8,
    right: []const u8,
    ratio: f64,
    minimum: f64,
    kind: RuleKind,

    /// Formats the issue into `buf` (no allocation).
    pub fn describe(self: ContrastIssue, buf: []u8) []const u8 {
        return switch (self.kind) {
            .ratio => std.fmt.bufPrint(buf, "{s} vs {s}: {d:.2}:1 < {d:.2}:1", .{ self.left, self.right, self.ratio, self.minimum }) catch "contrast issue",
            .distinct => std.fmt.bufPrint(buf, "{s} and {s} must differ", .{ self.left, self.right }) catch "contrast issue",
        };
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const test_theme_min =
    \\schema = 1
    \\bg = "#101010"
    \\surface = "#161616"
    \\overlay = "#242424"
    \\fg = "#f0f0f0"
    \\muted = "#b0b0b0"
    \\subtle = "#808080"
    \\border = "#404040"
    \\accent = "#80c0ff"
    \\selection_bg = "#303030"
    \\selection_fg = "#f0f0f0"
    \\cursor = "#80c0ff"
    \\cursor_text = "#101010"
    \\
    \\[meta]
    \\id = "test-dark"
    \\name = "Test Dark"
    \\family = "test"
    \\appearance = "dark"
    \\source = "local"
    \\license = "MIT"
    \\
    \\[semantic]
    \\success = "#70e080"
    \\warning = "#f0d060"
    \\error = "#ff7080"
    \\info = "#80c0ff"
    \\
    \\[diff]
    \\added = "#70e080"
    \\removed = "#ff7080"
    \\
    \\[syntax]
    \\keyword = "#c090ff"
    \\string = "#70e080"
    \\function = "#80c0ff"
    \\type = "#f0d060"
    \\comment = "#808080"
    \\constant = "#ffa060"
    \\operator = "#60d0d0"
    \\
    \\[ansi]
    \\black = "#303030"
    \\red = "#ff7080"
    \\green = "#70e080"
    \\yellow = "#f0d060"
    \\blue = "#80c0ff"
    \\magenta = "#d090ff"
    \\cyan = "#60d0d0"
    \\white = "#c0c0c0"
    \\
;

test "parse minimal theme, token map and bright fallback" {
    var d: Diagnostic = .{};
    var theme = try Theme.parse(std.testing.allocator, test_theme_min, &d);
    defer theme.deinit();
    try std.testing.expectEqualStrings("test-dark", theme.meta.id);
    try std.testing.expectEqual(Appearance.dark, theme.meta.appearance);
    try std.testing.expectEqualStrings("#101010", theme.getToken("bg").?);
    try std.testing.expectEqualStrings("#ff7080", theme.getToken("semantic.error").?);
    try std.testing.expectEqualStrings("#60d0d0", theme.getToken("syntax.operator").?);
    try std.testing.expectEqualStrings("#80c0ff", theme.getToken("ansi.blue").?);
    // Bright colours are optional and default to their base colour.
    try std.testing.expectEqualStrings("#ff7080", theme.getToken("ansi.bright_red").?);
    try std.testing.expectEqualStrings("#303030", theme.getToken("ansi.bright_black").?);
    // Derived cterm fallback tokens.
    try std.testing.expectEqualStrings("7", theme.getToken("cterm.fg").?);
    try std.testing.expectEqualStrings("0", theme.getToken("cterm.bg").?);
    try std.testing.expectEqualStrings("8", theme.getToken("cterm.muted").?);
    // Diff tints are optional.
    try std.testing.expect(theme.getToken("diff.added_bg") == null);
    try std.testing.expect(theme.ansiColor(1).?.eql(Rgb{ .r = 0xff, .g = 0x70, .b = 0x80 }));
    try std.testing.expect(theme.ansiColor(9).?.eql(Rgb{ .r = 0xff, .g = 0x70, .b = 0x80 }));
    try std.testing.expect(theme.ansiColor(20) == null);
}

test "parse extended ANSI overrides and light cterm tokens" {
    const with_ext = try std.fmt.allocPrint(std.testing.allocator, "{s}\n[ansi.extended]\ncolor16 = \"#ABCDEF\"\ncolor196 = \"#ff0000\"\n", .{test_theme_min});
    defer std.testing.allocator.free(with_ext);
    const light = try std.mem.replaceOwned(u8, std.testing.allocator, with_ext, "\"dark\"", "\"light\"");
    defer std.testing.allocator.free(light);
    var d: Diagnostic = .{};
    var theme = try Theme.parse(std.testing.allocator, light, &d);
    defer theme.deinit();
    try std.testing.expectEqual(Appearance.light, theme.meta.appearance);
    try std.testing.expectEqual(@as(usize, 2), theme.extended_count);
    try std.testing.expectEqualStrings("#abcdef", theme.getToken("ansi.extended.color16").?);
    try std.testing.expectEqualStrings("#ff0000", theme.getToken("ansi.extended.color196").?);
    try std.testing.expect(theme.getToken("ansi.color16") == null);
    try std.testing.expect(theme.ansiColor(196).?.eql(Rgb{ .r = 0xff, .g = 0, .b = 0 }));
    try std.testing.expectEqualStrings("0", theme.getToken("cterm.fg").?);
    try std.testing.expectEqualStrings("7", theme.getToken("cterm.bg").?);
}

test "invalid themes are rejected with diagnostics" {
    const Case = struct { src: []const u8, needle: []const u8 };
    const casing = try std.fmt.allocPrint(std.testing.allocator, "{s}", .{test_theme_min});
    defer std.testing.allocator.free(casing);

    const cases = [_]Case{
        .{ .src = "schema = 1\n", .needle = "missing required key 'meta.id'" },
        .{ .src = "bg = \"#101010\"\n", .needle = "missing required key 'schema'" },
        .{ .src = "schema = 2\n", .needle = "unsupported theme schema 2" },
        .{ .src = "", .needle = "missing required key 'schema'" },
    };
    for (cases) |case| {
        var d: Diagnostic = .{};
        try std.testing.expectError(error.InvalidTheme, Theme.parse(std.testing.allocator, case.src, &d));
        try std.testing.expect(std.mem.indexOf(u8, d.message(), case.needle) != null);
    }

    // Mutations of the valid theme.
    const Mutation = struct { from: []const u8, to: []const u8, needle: []const u8 };
    const mutations = [_]Mutation{
        .{ .from = "bg = \"#101010\"", .to = "bg = \"#10101\"", .needle = "invalid colour for 'bg'" },
        .{ .from = "bg = \"#101010\"", .to = "", .needle = "missing required colour token 'bg'" },
        .{ .from = "fg = \"#f0f0f0\"", .to = "fg = 12", .needle = "must be a \"#rrggbb\" string" },
        .{ .from = "\"dark\"", .to = "\"dim\"", .needle = "meta.appearance must be 'light' or 'dark'" },
        .{ .from = "id = \"test-dark\"", .to = "id = \"Test Dark\"", .needle = "meta.id 'Test Dark' must match" },
        .{ .from = "family = \"test\"", .to = "family = \"test/../x\"", .needle = "meta.family" },
        .{ .from = "name = \"Test Dark\"", .to = "name = \"\"", .needle = "must not be empty" },
        .{ .from = "schema = 1", .to = "schema = 1\nsurprise = \"x\"", .needle = "unknown key 'surprise'" },
        .{ .from = "keyword = \"#c090ff\"", .to = "keyword = \"#c090ff\"\nkeywords = \"#c090ff\"", .needle = "unknown key 'syntax.keywords'" },
        .{ .from = "[ansi]", .to = "[ansi]\ncolor16 = \"#000000\"", .needle = "unknown key 'ansi.color16'" },
        .{ .from = "[syntax]", .to = "[ansi.extended]\ncolor15 = \"#000000\"\n[syntax]", .needle = "invalid extended ANSI key" },
        .{ .from = "[syntax]", .to = "[ansi.extended]\ncolor016 = \"#000000\"\n[syntax]", .needle = "no leading zeros" },
        .{ .from = "[syntax]", .to = "[ansi.extended]\ncolor16 = \"black\"\n[syntax]", .needle = "invalid colour for 'ansi.extended.color16'" },
        .{ .from = "[syntax]\nkeyword", .to = "[syntax]\nkeywordx", .needle = "unknown key 'syntax.keywordx'" },
    };
    for (mutations) |m| {
        const idx = std.mem.indexOf(u8, casing, m.from) orelse return error.TestBug;
        const mutated = try std.fmt.allocPrint(std.testing.allocator, "{s}{s}{s}", .{ casing[0..idx], m.to, casing[idx + m.from.len ..] });
        defer std.testing.allocator.free(mutated);
        var d: Diagnostic = .{};
        const result = Theme.parse(std.testing.allocator, mutated, &d);
        if (result) |ok_theme| {
            var t = ok_theme;
            t.deinit();
            std.debug.print("expected failure for mutation '{s}' -> '{s}'\n", .{ m.from, m.to });
            return error.TestExpectedError;
        } else |err| {
            try std.testing.expectEqual(error.InvalidTheme, err);
            if (std.mem.indexOf(u8, d.message(), m.needle) == null) {
                std.debug.print("diag '{s}' missing '{s}'\n", .{ d.message(), m.needle });
                return error.TestUnexpectedDiagnostic;
            }
        }
    }
}

test "contrast gate catches unreadable secondary and accent colours" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var d: Diagnostic = .{};
    var good = try Theme.parse(a, test_theme_min, &d);
    var issues: std.ArrayList(ContrastIssue) = .empty;
    try good.checkContrast(a, &issues);
    try std.testing.expectEqual(@as(usize, 0), issues.items.len);

    // Dim the secondary text below AA and the accent below 4.5:1 on bg.
    const bad_src = try std.mem.replaceOwned(u8, a, test_theme_min, "muted = \"#b0b0b0\"", "muted = \"#606060\"");
    const bad_src2 = try std.mem.replaceOwned(u8, a, bad_src, "accent = \"#80c0ff\"", "accent = \"#3a5a7a\"");
    var bad = try Theme.parse(a, bad_src2, &d);
    issues.clearRetainingCapacity();
    try bad.checkContrast(a, &issues);
    var saw_muted = false;
    var saw_accent = false;
    for (issues.items) |issue| {
        if (std.mem.eql(u8, issue.left, "muted") and std.mem.eql(u8, issue.right, "bg")) saw_muted = true;
        if (std.mem.eql(u8, issue.left, "accent") and std.mem.eql(u8, issue.right, "bg")) saw_accent = true;
    }
    try std.testing.expect(saw_muted);
    try std.testing.expect(saw_accent);
}

test "contrast gate checks diff tints when present" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Same colour for added_bg and removed_bg must be reported as not distinct.
    const src = try std.mem.replaceOwned(
        u8,
        a,
        test_theme_min,
        "removed = \"#ff7080\"",
        "removed = \"#ff7080\"\nadded_bg = \"#1c2a1c\"\nremoved_bg = \"#1c2a1c\"",
    );
    var d: Diagnostic = .{};
    var theme = try Theme.parse(a, src, &d);
    var issues: std.ArrayList(ContrastIssue) = .empty;
    try theme.checkContrast(a, &issues);
    var saw_distinct = false;
    for (issues.items) |issue| {
        if (issue.kind == .distinct) saw_distinct = true;
    }
    try std.testing.expect(saw_distinct);
}
