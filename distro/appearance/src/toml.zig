//! Strict, small TOML subset parser used for theme files, the template
//! manifest, appearance.toml and state files.
//!
//! Supported: `#` comments, `[table]` / `[table.subtable]` headers, bare and
//! dotted keys, basic (double-quoted, with common escapes) and literal
//! (single-quoted) strings, integers, booleans and single-line arrays of
//! strings. Array-of-tables, inline tables, multi-line strings/arrays and
//! dates are rejected so malformed input fails loudly instead of being
//! misread.

const std = @import("std");
const diag_mod = @import("diag.zig");

pub const Diagnostic = diag_mod.Diagnostic;

pub const Value = union(enum) {
    string: []const u8,
    integer: i64,
    boolean: bool,
    strings: []const []const u8,
};

pub const Error = error{ InvalidToml, OutOfMemory };

pub const Doc = struct {
    /// Owns every key, value and string in `entries`.
    arena: std.heap.ArenaAllocator,
    /// Full dotted paths (for example "meta.id", "ansi.extended.color16").
    entries: std.StringHashMapUnmanaged(Value) = .empty,

    pub fn deinit(self: *Doc) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn parse(allocator: std.mem.Allocator, text: []const u8, diag: ?*Diagnostic) Error!Doc {
        var doc: Doc = .{ .arena = std.heap.ArenaAllocator.init(allocator) };
        errdefer doc.arena.deinit();
        const a = doc.arena.allocator();

        var tables: std.StringHashMapUnmanaged(void) = .empty;
        var prefix: []const u8 = "";
        var line_no: usize = 0;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw_line| {
            line_no += 1;
            const line = std.mem.trim(u8, stripComment(raw_line), " \t\r");
            if (line.len == 0) continue;

            if (line[0] == '[') {
                if (line.len < 3 or line[line.len - 1] != ']')
                    return fail(diag, line_no, "malformed table header (expected [name] on one line)");
                if (line[1] == '[')
                    return fail(diag, line_no, "array-of-tables ([[...]]) is not supported");
                const inner = std.mem.trim(u8, line[1 .. line.len - 1], " \t");
                const norm = try normalizeDottedKey(a, inner, diag, line_no);
                if (tables.contains(norm))
                    return fail(diag, line_no, "duplicate table header");
                if (doc.entries.contains(norm))
                    return fail(diag, line_no, "table header conflicts with an existing key");
                try tables.put(a, norm, {});
                prefix = norm;
                continue;
            }

            const eq = std.mem.indexOfScalar(u8, line, '=') orelse
                return fail(diag, line_no, "expected 'key = value'");
            const raw_key = std.mem.trim(u8, line[0..eq], " \t");
            const raw_value = std.mem.trim(u8, line[eq + 1 ..], " \t");
            if (raw_key.len == 0) return fail(diag, line_no, "missing key before '='");
            if (raw_value.len == 0) return fail(diag, line_no, "missing value after '='");

            const key_norm = try normalizeDottedKey(a, raw_key, diag, line_no);
            const full_key = if (prefix.len == 0)
                key_norm
            else
                try std.fmt.allocPrint(a, "{s}.{s}", .{ prefix, key_norm });
            if (doc.entries.contains(full_key))
                return fail(diag, line_no, "duplicate key");
            if (tables.contains(full_key))
                return fail(diag, line_no, "key conflicts with an existing table");

            const parsed = try parseValue(a, raw_value, diag, line_no);
            // The value slices may point into `text` (caller-owned) or the
            // temporary arena inside parseValue; duplicate them into the
            // document arena so Doc owns everything it returns.
            const owned: Value = switch (parsed) {
                .string => |s| .{ .string = try a.dupe(u8, s) },
                .strings => |list| blk: {
                    const copy = try a.alloc([]const u8, list.len);
                    for (list, 0..) |item, i| copy[i] = try a.dupe(u8, item);
                    break :blk .{ .strings = copy };
                },
                else => parsed,
            };
            try doc.entries.put(a, full_key, owned);
        }
        return doc;
    }

    pub fn get(self: *const Doc, path: []const u8) ?Value {
        return self.entries.get(path);
    }

    pub fn contains(self: *const Doc, path: []const u8) bool {
        return self.entries.contains(path);
    }

    pub fn getString(self: *const Doc, path: []const u8) ?[]const u8 {
        const v = self.entries.get(path) orelse return null;
        return switch (v) {
            .string => |s| s,
            else => null,
        };
    }

    pub fn getInt(self: *const Doc, path: []const u8) ?i64 {
        const v = self.entries.get(path) orelse return null;
        return switch (v) {
            .integer => |n| n,
            else => null,
        };
    }

    pub fn getBool(self: *const Doc, path: []const u8) ?bool {
        const v = self.entries.get(path) orelse return null;
        return switch (v) {
            .boolean => |b| b,
            else => null,
        };
    }

    pub fn getStrings(self: *const Doc, path: []const u8) ?[]const []const u8 {
        const v = self.entries.get(path) orelse return null;
        return switch (v) {
            .strings => |list| list,
            else => null,
        };
    }
};

fn fail(diag: ?*Diagnostic, line_no: usize, message: []const u8) Error {
    if (diag) |d| d.set(line_no, "{s}", .{message});
    return error.InvalidToml;
}

/// Removes a trailing `#` comment while respecting quoted strings.
fn stripComment(line: []const u8) []const u8 {
    var in_basic = false;
    var in_literal = false;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (in_basic) {
            if (c == '\\') {
                i += 1;
            } else if (c == '"') {
                in_basic = false;
            }
        } else if (in_literal) {
            if (c == '\'') in_literal = false;
        } else if (c == '"') {
            in_basic = true;
        } else if (c == '\'') {
            in_literal = true;
        } else if (c == '#') {
            return line[0..i];
        }
    }
    return line;
}

fn isBareKeyChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or
        (c >= '0' and c <= '9') or c == '_' or c == '-';
}

/// Validates `a.b.c` (bare keys separated by dots) and returns a normalised
/// copy with surrounding whitespace removed.
fn normalizeDottedKey(a: std.mem.Allocator, key: []const u8, diag: ?*Diagnostic, line_no: usize) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var parts = std.mem.splitScalar(u8, key, '.');
    var count: usize = 0;
    while (parts.next()) |raw_part| {
        const part = std.mem.trim(u8, raw_part, " \t");
        if (part.len == 0) return fail(diag, line_no, "empty key segment");
        for (part) |c| {
            if (!isBareKeyChar(c)) return fail(diag, line_no, "invalid key (bare keys are letters, digits, '_' and '-')");
        }
        if (count > 0) try out.append(a, '.');
        try out.appendSlice(a, part);
        count += 1;
    }
    if (count == 0) return fail(diag, line_no, "empty key");
    return try out.toOwnedSlice(a);
}

const StringScan = struct {
    value: []const u8,
    rest: []const u8,
};

fn parseBasicString(a: std.mem.Allocator, s: []const u8, diag: ?*Diagnostic, line_no: usize) Error!StringScan {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 1; // skip opening quote
    while (i < s.len) {
        const c = s[i];
        if (c == '"') {
            return .{ .value = try out.toOwnedSlice(a), .rest = s[i + 1 ..] };
        }
        if (c == '\\') {
            i += 1;
            if (i >= s.len) return fail(diag, line_no, "unterminated string escape");
            switch (s[i]) {
                'n' => try out.append(a, '\n'),
                't' => try out.append(a, '\t'),
                'r' => try out.append(a, '\r'),
                'b' => try out.append(a, 0x08),
                'f' => try out.append(a, 0x0c),
                '"' => try out.append(a, '"'),
                '\\' => try out.append(a, '\\'),
                'u' => {
                    if (i + 4 >= s.len) return fail(diag, line_no, "incomplete \\u escape");
                    var cp: u21 = 0;
                    for (s[i + 1 .. i + 5]) |h| {
                        const d = std.fmt.charToDigit(h, 16) catch
                            return fail(diag, line_no, "invalid \\u escape");
                        cp = cp * 16 + d;
                    }
                    var buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(cp, &buf) catch
                        return fail(diag, line_no, "invalid unicode scalar in \\u escape");
                    try out.appendSlice(a, buf[0..n]);
                    i += 4;
                },
                else => return fail(diag, line_no, "unsupported string escape"),
            }
            i += 1;
            continue;
        }
        if (c < 0x20) return fail(diag, line_no, "control character in string");
        try out.append(a, c);
        i += 1;
    }
    return fail(diag, line_no, "unterminated string");
}

fn parseLiteralString(s: []const u8, diag: ?*Diagnostic, line_no: usize) Error!StringScan {
    const end = std.mem.indexOfScalarPos(u8, s, 1, '\'') orelse
        return fail(diag, line_no, "unterminated literal string");
    return .{ .value = s[1..end], .rest = s[end + 1 ..] };
}

fn parseValue(a: std.mem.Allocator, s: []const u8, diag: ?*Diagnostic, line_no: usize) Error!Value {
    if (s.len == 0) return fail(diag, line_no, "missing value");
    switch (s[0]) {
        '"' => {
            const scanned = try parseBasicString(a, s, diag, line_no);
            const rest = std.mem.trim(u8, scanned.rest, " \t\r");
            if (rest.len != 0) return fail(diag, line_no, "unexpected characters after string");
            return .{ .string = scanned.value };
        },
        '\'' => {
            const scanned = try parseLiteralString(s, diag, line_no);
            const rest = std.mem.trim(u8, scanned.rest, " \t\r");
            if (rest.len != 0) return fail(diag, line_no, "unexpected characters after string");
            return .{ .string = scanned.value };
        },
        '[' => return parseStringArray(a, s, diag, line_no),
        else => {},
    }
    if (std.mem.eql(u8, s, "true")) return .{ .boolean = true };
    if (std.mem.eql(u8, s, "false")) return .{ .boolean = false };
    const n = std.fmt.parseInt(i64, s, 10) catch
        return fail(diag, line_no, "unsupported value (expected string, integer, boolean or string array)");
    return .{ .integer = n };
}

fn parseStringArray(a: std.mem.Allocator, s: []const u8, diag: ?*Diagnostic, line_no: usize) Error!Value {
    var items: std.ArrayList([]const u8) = .empty;
    var i: usize = 1;
    while (true) {
        while (i < s.len and (s[i] == ' ' or s[i] == '\t' or s[i] == '\r')) i += 1;
        if (i >= s.len) return fail(diag, line_no, "unterminated array");
        if (s[i] == ']') {
            i += 1;
            break;
        }
        if (s[i] != '"' and s[i] != '\'')
            return fail(diag, line_no, "arrays may only contain strings");
        const scanned = if (s[i] == '"')
            try parseBasicString(a, s[i..], diag, line_no)
        else
            try parseLiteralString(s[i..], diag, line_no);
        try items.append(a, scanned.value);
        i = s.len - scanned.rest.len;
        while (i < s.len and (s[i] == ' ' or s[i] == '\t' or s[i] == '\r')) i += 1;
        if (i >= s.len) return fail(diag, line_no, "unterminated array");
        if (s[i] == ',') {
            i += 1;
            continue;
        }
        if (s[i] == ']') {
            i += 1;
            break;
        }
        return fail(diag, line_no, "expected ',' or ']' in array");
    }
    while (i < s.len and (s[i] == ' ' or s[i] == '\t' or s[i] == '\r')) i += 1;
    if (i != s.len) return fail(diag, line_no, "unexpected characters after array");
    return .{ .strings = try items.toOwnedSlice(a) };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "parse scalars, tables, comments and arrays" {
    const src =
        \\# leading comment
        \\schema = 1
        \\bg = "#1e1e2e" # trailing comment
        \\name = 'literal # not a comment'
        \\enabled = true
        \\argv = ["tmux", "source-file", "{target}"] # hook
        \\
        \\[meta]
        \\id = "demo-one"
        \\escaped = "a\"b\\c\n"
        \\
        \\[ansi.extended]
        \\color16 = "#000000"
    ;
    var diag: Diagnostic = .{};
    var doc = try Doc.parse(std.testing.allocator, src, &diag);
    defer doc.deinit();
    try std.testing.expectEqual(@as(i64, 1), doc.getInt("schema").?);
    try std.testing.expectEqualStrings("#1e1e2e", doc.getString("bg").?);
    try std.testing.expectEqualStrings("literal # not a comment", doc.getString("name").?);
    try std.testing.expectEqual(true, doc.getBool("enabled").?);
    const argv = doc.getStrings("argv").?;
    try std.testing.expectEqual(@as(usize, 3), argv.len);
    try std.testing.expectEqualStrings("{target}", argv[2]);
    try std.testing.expectEqualStrings("demo-one", doc.getString("meta.id").?);
    try std.testing.expectEqualStrings("a\"b\\c\n", doc.getString("meta.escaped").?);
    try std.testing.expectEqualStrings("#000000", doc.getString("ansi.extended.color16").?);
    try std.testing.expect(doc.get("missing") == null);
    try std.testing.expect(doc.getString("schema") == null);
}

test "parse empty array and literal strings in arrays" {
    var diag: Diagnostic = .{};
    var doc = try Doc.parse(std.testing.allocator, "a = []\nb = ['x', \"y\"]\n", &diag);
    defer doc.deinit();
    try std.testing.expectEqual(@as(usize, 0), doc.getStrings("a").?.len);
    try std.testing.expectEqual(@as(usize, 2), doc.getStrings("b").?.len);
    try std.testing.expectEqualStrings("y", doc.getStrings("b").?[1]);
}

test "duplicate keys and tables are rejected" {
    const cases = [_][]const u8{
        "a = 1\na = 2\n",
        "[t]\nx = 1\n[t]\ny = 2\n",
        "a = 1\n[a]\n",
        "[t]\nx = 1\n[t.x]\ny = 2\n",
    };
    for (cases) |src| {
        var diag: Diagnostic = .{};
        try std.testing.expectError(error.InvalidToml, Doc.parse(std.testing.allocator, src, &diag));
        try std.testing.expect(diag.line > 0);
        try std.testing.expect(diag.isSet());
    }
}

test "malformed input reports line numbers" {
    const Case = struct { src: []const u8, line: usize };
    const cases = [_]Case{
        .{ .src = "a = \"unterminated\n", .line = 1 },
        .{ .src = "ok = 1\nbroken\n", .line = 2 },
        .{ .src = "ok = 1\n[bad\n", .line = 2 },
        .{ .src = "ok = 1\n[[arr]]\n", .line = 2 },
        .{ .src = "a = [\"x\", 2]\n", .line = 1 },
        .{ .src = "a = 1.5\n", .line = 1 },
        .{ .src = "a b = 1\n", .line = 1 },
        .{ .src = "a = \"x\" junk\n", .line = 1 },
        .{ .src = "a = 'x' junk\n", .line = 1 },
    };
    for (cases) |case| {
        var diag: Diagnostic = .{};
        try std.testing.expectError(error.InvalidToml, Doc.parse(std.testing.allocator, case.src, &diag));
        try std.testing.expectEqual(case.line, diag.line);
    }
}

test "unicode escapes and booleans" {
    var diag: Diagnostic = .{};
    var doc = try Doc.parse(std.testing.allocator, "s = \"\\u00e9\"\nf = false\n", &diag);
    defer doc.deinit();
    try std.testing.expectEqualStrings("\u{00e9}", doc.getString("s").?);
    try std.testing.expectEqual(false, doc.getBool("f").?);
}
