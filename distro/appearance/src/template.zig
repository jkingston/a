//! Strict `{{token}}` template renderer.
//!
//! Single braces are literal text (tmux `#{...}`, Lua/Vim `{...}`), only
//! double braces introduce a placeholder. Whitespace inside `{{ name }}` is
//! ignored. Unknown or unclosed placeholders are hard errors so a typo in a
//! template can never silently produce a broken config file.

const std = @import("std");

pub const Error = error{ UnknownPlaceholder, UnclosedPlaceholder, OutOfMemory };

pub const Diagnostic = struct {
    /// Static description; placeholder/offset carry the dynamic detail.
    message: []const u8 = "",
    /// Slice into the template source (valid while the source is alive).
    placeholder: []const u8 = "",
    offset: usize = 0,
};

pub const Tokens = std.StringHashMapUnmanaged([]const u8);

pub fn render(
    allocator: std.mem.Allocator,
    source: []const u8,
    tokens: *const Tokens,
    diag: ?*Diagnostic,
) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    while (i < source.len) {
        const open = std.mem.indexOfPos(u8, source, i, "{{") orelse {
            try out.appendSlice(allocator, source[i..]);
            break;
        };
        try out.appendSlice(allocator, source[i..open]);

        const close = std.mem.indexOfPos(u8, source, open + 2, "}}") orelse {
            if (diag) |d| d.* = .{ .message = "unclosed '{{' placeholder", .placeholder = source[open..], .offset = open };
            return error.UnclosedPlaceholder;
        };
        const raw = source[open + 2 .. close];
        // A nested opener means the earlier "{{" was never closed properly.
        if (std.mem.indexOf(u8, raw, "{{") != null) {
            if (diag) |d| d.* = .{ .message = "nested '{{' inside placeholder", .placeholder = raw, .offset = open };
            return error.UnclosedPlaceholder;
        }
        const name = std.mem.trim(u8, raw, " \t\r\n");
        const value = tokens.get(name) orelse {
            if (diag) |d| d.* = .{ .message = "unknown placeholder", .placeholder = name, .offset = open };
            return error.UnknownPlaceholder;
        };
        try out.appendSlice(allocator, value);
        i = close + 2;
    }
    return out.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "render substitutes double-brace placeholders and ignores whitespace and single braces" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var map: Tokens = .empty;
    try map.put(a, "fg", "#cdd6f4");
    try map.put(a, "bg", "#1e1e2e");
    try map.put(a, "syntax.keyword", "#cba6f7");
    try map.put(a, "meta.id", "catppuccin-mocha");

    const src =
        \\set -g status-style "fg={{fg}},bg={{ bg }}"
        \\set -g status-left "#[fg={{syntax.keyword}}] #S #{session_name}"
        \\local t = { fg = "{{meta.id}}" }
        \\same = {{fg}}/{{fg}}
    ;
    var diag: Diagnostic = .{};
    const out = try render(a, src, &map, &diag);
    try std.testing.expectEqualStrings(
        \\set -g status-style "fg=#cdd6f4,bg=#1e1e2e"
        \\set -g status-left "#[fg=#cba6f7] #S #{session_name}"
        \\local t = { fg = "catppuccin-mocha" }
        \\same = #cdd6f4/#cdd6f4
    , out);
}

test "render with no placeholders copies the source verbatim" {
    var map: Tokens = .empty;
    const src = "# no placeholders here { } #{window_name}\n";
    const out = try render(std.testing.allocator, src, &map, null);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings(src, out);
}

test "unknown placeholder is an error carrying its name" {
    var map: Tokens = .empty;
    const src = "color = {{missing.token}}\n";
    var diag: Diagnostic = .{};
    try std.testing.expectError(error.UnknownPlaceholder, render(std.testing.allocator, src, &map, &diag));
    try std.testing.expectEqualStrings("missing.token", diag.placeholder);
    try std.testing.expectEqualStrings("unknown placeholder", diag.message);
    try std.testing.expectEqual(@as(usize, 8), diag.offset);
}

test "unclosed and nested placeholders are errors" {
    var map: Tokens = .empty;
    var diag: Diagnostic = .{};
    try std.testing.expectError(error.UnclosedPlaceholder, render(std.testing.allocator, "a = {{fg\n", &map, &diag));
    try std.testing.expectEqualStrings("unclosed '{{' placeholder", diag.message);
    try std.testing.expectError(error.UnclosedPlaceholder, render(std.testing.allocator, "a = {{fg {{bg}}\n", &map, &diag));
    try std.testing.expectEqualStrings("nested '{{' inside placeholder", diag.message);
    try std.testing.expectError(error.UnclosedPlaceholder, render(std.testing.allocator, "tail {{\n", &map, &diag));
}
