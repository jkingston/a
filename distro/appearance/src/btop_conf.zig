//! Surgical edits to btop.conf: only the active `color_theme = "..."` line
//! is replaced (or appended). Comments, other keys, formatting and line
//! endings are preserved byte for byte.

const std = @import("std");

pub const Error = error{ InvalidThemeName, OutOfMemory };

pub const Update = struct {
    text: []u8,
    changed: bool,
};

fn validThemeName(name: []const u8) bool {
    if (name.len == 0 or name.len > 128) return false;
    for (name) |c| {
        if (c == '"' or c == '\\' or c == '\n' or c == '\r' or c == 0) return false;
        if (c < 0x20) return false;
    }
    return true;
}

const Line = struct {
    content: []const u8, // without terminator
    term: []const u8, // "\n", "\r\n" or ""
};

const LineIterator = struct {
    rest: []const u8,

    fn next(self: *LineIterator) ?Line {
        if (self.rest.len == 0) return null;
        const nl = std.mem.indexOfScalar(u8, self.rest, '\n') orelse {
            const line: Line = .{ .content = self.rest, .term = "" };
            self.rest = self.rest[self.rest.len..];
            return line;
        };
        const content_end = if (nl > 0 and self.rest[nl - 1] == '\r') nl - 1 else nl;
        const line: Line = .{ .content = self.rest[0..content_end], .term = self.rest[content_end .. nl + 1] };
        self.rest = self.rest[nl + 1 ..];
        return line;
    }
};

/// True when `line` is an active (not commented) `color_theme = ...` line.
fn isActiveColorTheme(line: []const u8) bool {
    const trimmed = std.mem.trim(u8, line, " \t");
    if (trimmed.len == 0 or trimmed[0] == '#') return false;
    const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse return false;
    const key = std.mem.trim(u8, trimmed[0..eq], " \t");
    return std.mem.eql(u8, key, "color_theme");
}

/// Returns the updated file content. `existing == null` means btop.conf does
/// not exist yet and a minimal one is produced (btop fills in defaults for
/// keys it does not find).
pub fn setColorTheme(allocator: std.mem.Allocator, existing: ?[]const u8, theme_name: []const u8) Error!Update {
    if (!validThemeName(theme_name)) return error.InvalidThemeName;

    const desired = try std.fmt.allocPrint(allocator, "color_theme = \"{s}\"", .{theme_name});
    // From here on `desired` is owned by the caller's allocator lifetime; it is
    // either returned directly or copied into the result buffer.
    errdefer allocator.free(desired);

    const old = existing orelse {
        const text = try std.fmt.allocPrint(allocator,
            \\# Minimal btop.conf written by distro-appearance; btop fills in defaults
            \\# for missing keys on startup. Other settings can be added freely.
            \\{s}
            \\
        , .{desired});
        allocator.free(desired);
        return .{ .text = text, .changed = true };
    };

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var replaced = false;
    var it: LineIterator = .{ .rest = old };
    while (it.next()) |line| {
        if (isActiveColorTheme(line.content)) {
            try out.appendSlice(allocator, desired);
            replaced = true;
        } else {
            try out.appendSlice(allocator, line.content);
        }
        try out.appendSlice(allocator, line.term);
    }

    if (!replaced) {
        if (old.len > 0 and old[old.len - 1] != '\n') try out.append(allocator, '\n');
        try out.appendSlice(allocator, desired);
        try out.append(allocator, '\n');
    }

    const text = try out.toOwnedSlice(allocator);
    const changed = !std.mem.eql(u8, text, old);
    allocator.free(desired);
    return .{ .text = text, .changed = changed };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "missing btop.conf yields a minimal config selecting the theme" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const upd = try setColorTheme(a, null, "distro-catppuccin-mocha");
    try std.testing.expect(upd.changed);
    try std.testing.expect(std.mem.indexOf(u8, upd.text, "color_theme = \"distro-catppuccin-mocha\"\n") != null);
    // Must parse back to the same active value.
    const again = try setColorTheme(a, upd.text, "distro-catppuccin-mocha");
    try std.testing.expect(!again.changed);
    try std.testing.expectEqualStrings(upd.text, again.text);
}

test "existing btop.conf keeps comments, keys, ordering and line endings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const existing =
        \\# btop config
        \\color_theme = "Default"
        \\proc_sorting = "cpu lazy"
        \\# a comment with color_theme = "nope"
        \\update_ms = 1000
        \\
    ;
    const upd = try setColorTheme(a, existing, "distro-catppuccin-latte");
    try std.testing.expect(upd.changed);
    const expected =
        \\# btop config
        \\color_theme = "distro-catppuccin-latte"
        \\proc_sorting = "cpu lazy"
        \\# a comment with color_theme = "nope"
        \\update_ms = 1000
        \\
    ;
    try std.testing.expectEqualStrings(expected, upd.text);

    // Idempotent: same theme -> unchanged, byte-identical.
    const again = try setColorTheme(a, upd.text, "distro-catppuccin-latte");
    try std.testing.expect(!again.changed);
    try std.testing.expectEqualStrings(expected, again.text);
}

test "commented color_theme is left alone and an active line is appended" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const existing =
        \\#color_theme = "Default"
        \\update_ms = 2000
    ; // no trailing newline on purpose
    const upd = try setColorTheme(a, existing, "distro-catppuccin-mocha");
    try std.testing.expect(upd.changed);
    const expected =
        \\#color_theme = "Default"
        \\update_ms = 2000
        \\color_theme = "distro-catppuccin-mocha"
        \\
    ;
    try std.testing.expectEqualStrings(expected, upd.text);
    // The commented default is still there.
    try std.testing.expect(std.mem.startsWith(u8, upd.text, "#color_theme = \"Default\"\n"));
}

test "CRLF, indentation, multiple assignments and invalid names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const existing = "  color_theme = \"Old\"\r\nother = 1\r\ncolor_theme=\"Older\"";
    const upd = try setColorTheme(a, existing, "distro-x");
    try std.testing.expect(upd.changed);
    const expected = "color_theme = \"distro-x\"\r\nother = 1\r\ncolor_theme = \"distro-x\"";
    try std.testing.expectEqualStrings(expected, upd.text);

    // Empty existing file: just the line.
    const empty = try setColorTheme(a, "", "distro-x");
    try std.testing.expectEqualStrings("color_theme = \"distro-x\"\n", empty.text);
    try std.testing.expect(empty.changed);

    try std.testing.expectError(error.InvalidThemeName, setColorTheme(a, existing, "bad\"name"));
    try std.testing.expectError(error.InvalidThemeName, setColorTheme(a, existing, "bad\nname"));
    try std.testing.expectError(error.InvalidThemeName, setColorTheme(a, existing, ""));
}
