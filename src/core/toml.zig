//! Minimal TOML reader used by `config.zig` and `theme.zig`.
//!
//! Zig 0.17's standard library does not ship a TOML parser, and `a` avoids
//! external package dependencies, so the core carries this small, strict
//! subset:
//!
//!   * comments (`# ...`), bare/quoted/dotted keys
//!   * `[table]` and `[table.sub]` headers (no `[[array.of.tables]]`)
//!   * basic strings (`"..."`, single line, with escapes incl. `\u`/`\U`),
//!     literal strings (`'...'`, single line)
//!   * integers (decimal, `0x`, `0o`, `0b`, `_` separators), floats, booleans
//!   * arrays (multi-line, trailing comma allowed) and inline tables
//!
//! Values that are out of this subset (dates, multi-line strings, arrays of
//! tables) are rejected with `error.InvalidToml`.
//!
//! All memory is owned by the returned `Document`'s arena; call `deinit`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const StringArrayHashMap = std.StringArrayHashMapUnmanaged;

pub const Error = error{
    OutOfMemory,
    InvalidToml,
};

pub const Value = union(enum) {
    string: []const u8,
    integer: i64,
    float: f64,
    boolean: bool,
    array: []const Value,
    table: *Table,
};

pub const Table = StringArrayHashMap(Value);

pub const Document = struct {
    arena: std.heap.ArenaAllocator,
    root: *Table,

    pub fn deinit(self: *Document) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Look up a value by path, e.g. `&.{ "font", "size" }`.
    pub fn get(self: *const Document, path: []const []const u8) ?Value {
        return lookup(self.root, path);
    }

    /// Look up a table by path; an empty path yields the root table.
    pub fn tableAt(self: *const Document, path: []const []const u8) ?*const Table {
        var table = self.root;
        for (path) |key| {
            const v = table.get(key) orelse return null;
            switch (v) {
                .table => |t| table = t,
                else => return null,
            }
        }
        return table;
    }
};

/// Look up a value by path inside `table`.
pub fn lookup(table: *const Table, path: []const []const u8) ?Value {
    if (path.len == 0) return null;
    var current = table;
    for (path[0 .. path.len - 1]) |key| {
        const v = current.get(key) orelse return null;
        switch (v) {
            .table => |t| current = t,
            else => return null,
        }
    }
    return current.get(path[path.len - 1]);
}

/// Parse a TOML document. The returned document owns all allocations.
pub fn parse(gpa: Allocator, source: []const u8) Error!Document {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();

    var parser: Parser = .{ .src = source, .arena = arena.allocator() };
    const root = try parser.arena.create(Table);
    root.* = .empty;
    var current: *Table = root;

    while (true) {
        parser.skipWsAndNewlines();
        if (parser.eof()) break;

        if (parser.peek() == '[') {
            if (parser.peekAt(1) == '[') {
                // Arrays of tables are outside the supported subset.
                return error.InvalidToml;
            }
            parser.pos += 1;
            const path = try parser.parseKeyPath();
            parser.skipInlineWs();
            if (parser.peek() != ']') return error.InvalidToml;
            parser.pos += 1;
            try parser.finishLine();

            current = root;
            for (path) |key| {
                if (current.getPtr(key)) |existing| {
                    switch (existing.*) {
                        .table => |t| current = t,
                        else => return error.InvalidToml,
                    }
                } else {
                    const t = try parser.arena.create(Table);
                    t.* = .empty;
                    try current.put(parser.arena, key, .{ .table = t });
                    current = t;
                }
            }
        } else {
            const path = try parser.parseKeyPath();
            parser.skipInlineWs();
            if (parser.peek() != '=') return error.InvalidToml;
            parser.pos += 1;
            parser.skipInlineWs();
            const value = try parser.parseValue();
            try parser.finishLine();
            try parser.setPath(current, path, value);
        }
    }

    return .{ .arena = arena, .root = root };
}

const Parser = struct {
    src: []const u8,
    pos: usize = 0,
    arena: Allocator,

    fn eof(self: *const Parser) bool {
        return self.pos >= self.src.len;
    }

    fn peek(self: *const Parser) u8 {
        return if (self.pos < self.src.len) self.src[self.pos] else 0;
    }

    fn peekAt(self: *const Parser, offset: usize) u8 {
        return if (self.pos + offset < self.src.len) self.src[self.pos + offset] else 0;
    }

    fn skipInlineWs(self: *Parser) void {
        while (!self.eof()) {
            switch (self.src[self.pos]) {
                ' ', '\t', '\r' => self.pos += 1,
                else => break,
            }
        }
    }

    fn skipComment(self: *Parser) void {
        if (!self.eof() and self.src[self.pos] == '#') {
            while (!self.eof() and self.src[self.pos] != '\n') self.pos += 1;
        }
    }

    fn skipWsAndNewlines(self: *Parser) void {
        while (!self.eof()) {
            switch (self.src[self.pos]) {
                ' ', '\t', '\r', '\n' => self.pos += 1,
                '#' => self.skipComment(),
                else => return,
            }
        }
    }

    /// Consume trailing whitespace/comment and require end of line.
    fn finishLine(self: *Parser) Error!void {
        self.skipInlineWs();
        self.skipComment();
        if (self.eof()) return;
        if (self.src[self.pos] != '\n') return error.InvalidToml;
        self.pos += 1;
    }

    fn isBareKeyChar(c: u8) bool {
        return (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or
            (c >= '0' and c <= '9') or c == '_' or c == '-';
    }

    fn parseKeyPath(self: *Parser) Error![]const []const u8 {
        var keys: std.ArrayList([]const u8) = .empty;
        while (true) {
            self.skipInlineWs();
            const key = try self.parseSimpleKey();
            try keys.append(self.arena, key);
            self.skipInlineWs();
            if (self.peek() == '.') {
                self.pos += 1;
                continue;
            }
            break;
        }
        return keys.toOwnedSlice(self.arena);
    }

    fn parseSimpleKey(self: *Parser) Error![]const u8 {
        if (self.eof()) return error.InvalidToml;
        switch (self.src[self.pos]) {
            '"' => return self.parseBasicString(),
            '\'' => return self.parseLiteralString(),
            else => {},
        }
        const start = self.pos;
        while (!self.eof() and isBareKeyChar(self.src[self.pos])) self.pos += 1;
        if (self.pos == start) return error.InvalidToml;
        return self.arena.dupe(u8, self.src[start..self.pos]);
    }

    fn parseValue(self: *Parser) Error!Value {
        if (self.eof()) return error.InvalidToml;
        switch (self.src[self.pos]) {
            '"' => return .{ .string = try self.parseBasicString() },
            '\'' => return .{ .string = try self.parseLiteralString() },
            '[' => return self.parseArray(),
            '{' => return self.parseInlineTable(),
            else => return self.parseScalar(),
        }
    }

    fn parseBasicString(self: *Parser) Error![]const u8 {
        std.debug.assert(self.peek() == '"');
        self.pos += 1;
        var out: std.ArrayList(u8) = .empty;
        while (true) {
            if (self.eof()) return error.InvalidToml;
            const c = self.src[self.pos];
            self.pos += 1;
            switch (c) {
                '"' => break,
                '\n' => return error.InvalidToml,
                '\\' => {
                    if (self.eof()) return error.InvalidToml;
                    const esc = self.src[self.pos];
                    self.pos += 1;
                    switch (esc) {
                        'b' => try out.append(self.arena, 0x08),
                        't' => try out.append(self.arena, '\t'),
                        'n' => try out.append(self.arena, '\n'),
                        'f' => try out.append(self.arena, 0x0c),
                        'r' => try out.append(self.arena, '\r'),
                        '"' => try out.append(self.arena, '"'),
                        '\\' => try out.append(self.arena, '\\'),
                        'u', 'U' => {
                            const digits: usize = if (esc == 'u') 4 else 8;
                            if (self.pos + digits > self.src.len) return error.InvalidToml;
                            const cp = std.fmt.parseInt(u21, self.src[self.pos .. self.pos + digits], 16) catch
                                return error.InvalidToml;
                            self.pos += digits;
                            var buf: [4]u8 = undefined;
                            const n = std.unicode.utf8Encode(cp, &buf) catch return error.InvalidToml;
                            try out.appendSlice(self.arena, buf[0..n]);
                        },
                        else => return error.InvalidToml,
                    }
                },
                else => try out.append(self.arena, c),
            }
        }
        return out.toOwnedSlice(self.arena);
    }

    fn parseLiteralString(self: *Parser) Error![]const u8 {
        std.debug.assert(self.peek() == '\'');
        self.pos += 1;
        const start = self.pos;
        while (!self.eof() and self.src[self.pos] != '\'') {
            if (self.src[self.pos] == '\n') return error.InvalidToml;
            self.pos += 1;
        }
        if (self.eof()) return error.InvalidToml;
        const s = self.src[start..self.pos];
        self.pos += 1;
        return self.arena.dupe(u8, s);
    }

    fn parseArray(self: *Parser) Error!Value {
        std.debug.assert(self.peek() == '[');
        self.pos += 1;
        var items: std.ArrayList(Value) = .empty;
        while (true) {
            self.skipWsAndNewlines();
            if (self.eof()) return error.InvalidToml;
            if (self.peek() == ']') {
                self.pos += 1;
                break;
            }
            const v = try self.parseValue();
            try items.append(self.arena, v);
            self.skipWsAndNewlines();
            if (self.peek() == ',') {
                self.pos += 1;
                continue;
            }
            if (self.peek() == ']') {
                self.pos += 1;
                break;
            }
            return error.InvalidToml;
        }
        return .{ .array = try items.toOwnedSlice(self.arena) };
    }

    fn parseInlineTable(self: *Parser) Error!Value {
        std.debug.assert(self.peek() == '{');
        self.pos += 1;
        const table = try self.arena.create(Table);
        table.* = .empty;
        self.skipInlineWs();
        if (self.peek() == '}') {
            self.pos += 1;
            return .{ .table = table };
        }
        while (true) {
            self.skipInlineWs();
            const path = try self.parseKeyPath();
            self.skipInlineWs();
            if (self.peek() != '=') return error.InvalidToml;
            self.pos += 1;
            self.skipInlineWs();
            const v = try self.parseValue();
            try self.setPath(table, path, v);
            self.skipInlineWs();
            if (self.peek() == ',') {
                self.pos += 1;
                continue;
            }
            if (self.peek() == '}') {
                self.pos += 1;
                break;
            }
            return error.InvalidToml;
        }
        return .{ .table = table };
    }

    fn parseScalar(self: *Parser) Error!Value {
        const start = self.pos;
        while (!self.eof()) {
            switch (self.src[self.pos]) {
                ' ', '\t', '\r', '\n', ',', ']', '}', '#' => break,
                else => self.pos += 1,
            }
        }
        const token = self.src[start..self.pos];
        if (token.len == 0) return error.InvalidToml;
        if (std.mem.eql(u8, token, "true")) return .{ .boolean = true };
        if (std.mem.eql(u8, token, "false")) return .{ .boolean = false };

        // Strip TOML underscore separators.
        var buf: [128]u8 = undefined;
        if (token.len > buf.len) return error.InvalidToml;
        var n: usize = 0;
        for (token, 0..) |c, i| {
            if (c == '_') {
                // Underscores must sit between digits.
                if (i == 0 or i + 1 == token.len) return error.InvalidToml;
                continue;
            }
            buf[n] = c;
            n += 1;
        }
        const clean = buf[0..n];
        if (clean.len == 0) return error.InvalidToml;

        if (clean.len > 2 and clean[0] == '0') {
            const base: ?u8 = switch (clean[1]) {
                'x', 'X' => 16,
                'o', 'O' => 8,
                'b', 'B' => 2,
                else => null,
            };
            if (base) |b| {
                const v = std.fmt.parseInt(i64, clean[2..], b) catch return error.InvalidToml;
                return .{ .integer = v };
            }
        }
        if (std.mem.indexOfAny(u8, clean, ".eE") != null) {
            const v = std.fmt.parseFloat(f64, clean) catch return error.InvalidToml;
            if (!std.math.isFinite(v)) return error.InvalidToml;
            return .{ .float = v };
        }
        const v = std.fmt.parseInt(i64, clean, 10) catch return error.InvalidToml;
        return .{ .integer = v };
    }

    fn setPath(self: *Parser, base: *Table, path: []const []const u8, value: Value) Error!void {
        if (path.len == 0) return error.InvalidToml;
        var current = base;
        for (path[0 .. path.len - 1]) |key| {
            if (current.getPtr(key)) |existing| {
                switch (existing.*) {
                    .table => |t| current = t,
                    else => return error.InvalidToml,
                }
            } else {
                const t = try self.arena.create(Table);
                t.* = .empty;
                try current.put(self.arena, key, .{ .table = t });
                current = t;
            }
        }
        const last = path[path.len - 1];
        if (current.contains(last)) return error.InvalidToml;
        try current.put(self.arena, last, value);
    }
};

const testing = std.testing;

test "parse basic document" {
    const src =
        \\# comment
        \\backend = "headless"
        \\count = 1_000
        \\ratio = 3.5
        \\enabled = true
        \\hex = 0x1f
        \\inline = { a = 1, b = [ "x", "y", ] }
        \\
        \\[font]
        \\family = "CaskaydiaMono Nerd Font"
        \\size = 13.5
        \\
        \\[pointer]
        \\accel_profile = 'flat'
        \\
        \\[font.metrics] # nested table via dotted header
        \\line_height = 1.2
        \\
        \\[keys]
        \\"ctrl+shift+c" = "copy"
        \\"ctrl+shift+v" = "paste"
    ;
    var doc = try parse(testing.allocator, src);
    defer doc.deinit();

    try testing.expectEqualStrings("headless", doc.get(&.{"backend"}).?.string);
    try testing.expectEqual(@as(i64, 1000), doc.get(&.{"count"}).?.integer);
    try testing.expectEqual(@as(f64, 3.5), doc.get(&.{"ratio"}).?.float);
    try testing.expect(doc.get(&.{"enabled"}).?.boolean);
    try testing.expectEqual(@as(i64, 31), doc.get(&.{"hex"}).?.integer);
    try testing.expectEqualStrings(
        "CaskaydiaMono Nerd Font",
        doc.get(&.{ "font", "family" }).?.string,
    );
    try testing.expectEqual(@as(f64, 13.5), doc.get(&.{ "font", "size" }).?.float);
    try testing.expectEqualStrings("flat", doc.get(&.{ "pointer", "accel_profile" }).?.string);
    try testing.expectEqual(@as(f64, 1.2), doc.get(&.{ "font", "metrics", "line_height" }).?.float);
    try testing.expectEqualStrings("copy", doc.get(&.{ "keys", "ctrl+shift+c" }).?.string);
    try testing.expectEqual(@as(i64, 1), doc.get(&.{ "inline", "a" }).?.integer);
    try testing.expectEqualStrings("y", doc.get(&.{ "inline", "b" }).?.array[1].string);
    try testing.expect(doc.get(&.{ "font", "missing" }) == null);
    try testing.expect(doc.get(&.{ "backend", "nested" }) == null);
}

test "escapes and literal strings" {
    const src =
        \\a = "tab\there\nnew \"quote\" \u00e9 \U0001F600"
        \\b = 'C:\raw\path'
        \\dotted.key = 5
    ;
    var doc = try parse(testing.allocator, src);
    defer doc.deinit();
    try testing.expectEqualStrings("tab\there\nnew \"quote\" \u{00e9} \u{1F600}", doc.get(&.{"a"}).?.string);
    try testing.expectEqualStrings("C:\\raw\\path", doc.get(&.{"b"}).?.string);
    try testing.expectEqual(@as(i64, 5), doc.get(&.{ "dotted", "key" }).?.integer);
}

test "invalid documents are rejected" {
    const bad = [_][]const u8{
        "key = ",
        "key = \"unterminated",
        "key = 1\nkey = 2\n",
        "key value\n",
        "[table\n",
        "key = 1 trailing\n",
        "key = [1, 2\n",
        "key = { a = 1\n",
        "[[array.of.tables]]\n",
        "key = null\n",
        "a = 1\n[a]\nb = 2\n",
    };
    for (bad) |src| {
        try testing.expectError(error.InvalidToml, parse(testing.allocator, src));
    }
}

test "empty and comment-only documents" {
    var doc = try parse(testing.allocator, "# nothing\n\n");
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 0), doc.root.count());
}
