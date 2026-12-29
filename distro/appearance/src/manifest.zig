//! Template manifest: which templates exist, where they are written and which
//! reload hook applies. See distro/themes/schema.md section 5.

const std = @import("std");
const diag_mod = @import("diag.zig");
const toml = @import("toml.zig");
const theme_mod = @import("theme.zig");

pub const Diagnostic = diag_mod.Diagnostic;
pub const SCHEMA_VERSION: i64 = 1;

pub const Error = error{ InvalidManifest, OutOfMemory };

pub const Hook = struct {
    name: []const u8,
    argv: []const []const u8,
    optional: bool = true,
};

pub const Template = struct {
    id: []const u8,
    source: []const u8,
    target: []const u8,
    reload: []const u8 = "",
    enabled: bool = true,
};

pub const Btop = struct {
    conf: []const u8 = "btop/btop.conf",
    color_theme: []const u8 = "distro-{id}",
};

/// Preferred apply order; extra template ids follow sorted by name.
pub const preferred_order = [_][]const u8{ "tmux", "btop", "nvim" };

pub const Manifest = struct {
    arena: std.heap.ArenaAllocator,
    btop: Btop,
    hooks: []Hook,
    templates: []Template,

    pub fn deinit(self: *Manifest) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn template(self: *const Manifest, id: []const u8) ?*const Template {
        for (self.templates) |*tpl| {
            if (std.mem.eql(u8, tpl.id, id)) return tpl;
        }
        return null;
    }

    pub fn hook(self: *const Manifest, name: []const u8) ?*const Hook {
        for (self.hooks) |*h| {
            if (std.mem.eql(u8, h.name, name)) return h;
        }
        return null;
    }

    pub fn parse(allocator: std.mem.Allocator, text: []const u8, diag: *Diagnostic) Error!Manifest {
        diag.clear();
        var tdiag: Diagnostic = .{};
        var doc = toml.Doc.parse(allocator, text, &tdiag) catch |err| switch (err) {
            error.InvalidToml => {
                diag.set(tdiag.line, "{s}", .{tdiag.message()});
                return error.InvalidManifest;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        defer doc.deinit();

        var m: Manifest = .{
            .arena = std.heap.ArenaAllocator.init(allocator),
            .btop = .{},
            .hooks = &.{},
            .templates = &.{},
        };
        errdefer m.arena.deinit();
        const a = m.arena.allocator();

        const schema_raw = doc.get("schema") orelse {
            diag.set(0, "missing required key 'schema'", .{});
            return error.InvalidManifest;
        };
        const schema = switch (schema_raw) {
            .integer => |n| n,
            else => {
                diag.set(0, "'schema' must be an integer", .{});
                return error.InvalidManifest;
            },
        };
        if (schema != SCHEMA_VERSION) {
            diag.set(0, "unsupported manifest schema {d} (this compiler understands schema {d})", .{ schema, SCHEMA_VERSION });
            return error.InvalidManifest;
        }

        // --- btop settings --------------------------------------------------
        if (doc.get("btop.conf")) |v| {
            const s = switch (v) {
                .string => |s| s,
                else => {
                    diag.set(0, "btop.conf must be a string", .{});
                    return error.InvalidManifest;
                },
            };
            if (!isSafeRelative(s)) {
                diag.set(0, "btop.conf '{s}' must be a relative path inside $XDG_CONFIG_HOME", .{s});
                return error.InvalidManifest;
            }
            m.btop.conf = try a.dupe(u8, s);
        }
        if (doc.get("btop.color_theme")) |v| {
            const s = switch (v) {
                .string => |s| s,
                else => {
                    diag.set(0, "btop.color_theme must be a string", .{});
                    return error.InvalidManifest;
                },
            };
            if (s.len == 0) {
                diag.set(0, "btop.color_theme must not be empty", .{});
                return error.InvalidManifest;
            }
            m.btop.color_theme = try a.dupe(u8, s);
        }

        // --- hooks ----------------------------------------------------------
        var hook_map: std.StringHashMapUnmanaged(Hook) = .empty;
        var hook_names: std.ArrayList([]const u8) = .empty;
        var tit = doc.entries.iterator();
        while (tit.next()) |entry| {
            const key = entry.key_ptr.*;
            if (!std.mem.startsWith(u8, key, "hooks.")) continue;
            const rest = key["hooks.".len..];
            const dot = std.mem.indexOfScalar(u8, rest, '.') orelse {
                diag.set(0, "invalid hook key '{s}' (expected hooks.<name>.<field>)", .{key});
                return error.InvalidManifest;
            };
            if (!theme_mod.isSlug(rest[0..dot])) {
                diag.set(0, "invalid hook name '{s}'", .{rest[0..dot]});
                return error.InvalidManifest;
            }
            const name = try a.dupe(u8, rest[0..dot]); // doc keys die with `doc`
            const field = rest[dot + 1 ..];
            const gop = try hook_map.getOrPut(a, name);
            if (!gop.found_existing) {
                gop.value_ptr.* = .{ .name = name, .argv = &.{}, .optional = true };
                try hook_names.append(a, name);
            }
            if (std.mem.eql(u8, field, "argv")) {
                const list = switch (entry.value_ptr.*) {
                    .strings => |list| list,
                    else => {
                        diag.set(0, "hooks.{s}.argv must be an array of strings", .{name});
                        return error.InvalidManifest;
                    },
                };
                if (list.len == 0) {
                    diag.set(0, "hooks.{s}.argv must not be empty", .{name});
                    return error.InvalidManifest;
                }
                const owned = try a.alloc([]const u8, list.len);
                for (list, 0..) |item, i| {
                    if (item.len == 0) {
                        diag.set(0, "hooks.{s}.argv entries must not be empty", .{name});
                        return error.InvalidManifest;
                    }
                    owned[i] = try a.dupe(u8, item);
                }
                gop.value_ptr.argv = owned;
            } else if (std.mem.eql(u8, field, "optional")) {
                const b = switch (entry.value_ptr.*) {
                    .boolean => |b| b,
                    else => {
                        diag.set(0, "hooks.{s}.optional must be a boolean", .{name});
                        return error.InvalidManifest;
                    },
                };
                gop.value_ptr.optional = b;
            } else {
                diag.set(0, "unknown key '{s}'", .{key});
                return error.InvalidManifest;
            }
        }
        // Hook names are already unique via hook_map.
        for (hook_names.items) |name| {
            const h = hook_map.get(name).?;
            if (h.argv.len == 0) {
                diag.set(0, "hooks.{s} is missing its argv array", .{name});
                return error.InvalidManifest;
            }
        }
        sortHookNames(hook_names.items);
        const hooks = try a.alloc(Hook, hook_names.items.len);
        for (hook_names.items, 0..) |name, i| hooks[i] = hook_map.get(name).?;

        // --- templates ------------------------------------------------------
        var tpl_map: std.StringHashMapUnmanaged(Template) = .empty;
        var extra_ids: std.ArrayList([]const u8) = .empty;
        tit = doc.entries.iterator();
        while (tit.next()) |entry| {
            const key = entry.key_ptr.*;
            if (!std.mem.startsWith(u8, key, "templates.")) continue;
            const rest = key["templates.".len..];
            const dot = std.mem.indexOfScalar(u8, rest, '.') orelse {
                diag.set(0, "invalid template key '{s}' (expected templates.<id>.<field>)", .{key});
                return error.InvalidManifest;
            };
            if (!theme_mod.isSlug(rest[0..dot])) {
                diag.set(0, "invalid template id '{s}'", .{rest[0..dot]});
                return error.InvalidManifest;
            }
            const id = try a.dupe(u8, rest[0..dot]); // doc keys die with `doc`
            const field = rest[dot + 1 ..];
            const gop = try tpl_map.getOrPut(a, id);
            if (!gop.found_existing) {
                gop.value_ptr.* = .{ .id = id, .source = "", .target = "", .reload = "", .enabled = true };
                var preferred = false;
                for (preferred_order) |p| {
                    if (std.mem.eql(u8, p, id)) preferred = true;
                }
                if (!preferred) try extra_ids.append(a, id);
            }
            if (std.mem.eql(u8, field, "enabled")) {
                gop.value_ptr.enabled = switch (entry.value_ptr.*) {
                    .boolean => |b| b,
                    else => {
                        diag.set(0, "templates.{s}.enabled must be a boolean", .{id});
                        return error.InvalidManifest;
                    },
                };
            } else if (std.mem.eql(u8, field, "source")) {
                gop.value_ptr.source = (try dupeManifestString(a, entry.value_ptr.*, key, diag)) orelse return error.InvalidManifest;
                if (!isSafeRelative(gop.value_ptr.source)) {
                    diag.set(0, "templates.{s}.source '{s}' must be a relative path without '..'", .{ id, gop.value_ptr.source });
                    return error.InvalidManifest;
                }
            } else if (std.mem.eql(u8, field, "target")) {
                gop.value_ptr.target = (try dupeManifestString(a, entry.value_ptr.*, key, diag)) orelse return error.InvalidManifest;
                if (!isSafeRelative(gop.value_ptr.target)) {
                    diag.set(0, "templates.{s}.target '{s}' must be a relative path without '..'", .{ id, gop.value_ptr.target });
                    return error.InvalidManifest;
                }
            } else if (std.mem.eql(u8, field, "reload")) {
                gop.value_ptr.reload = (try dupeManifestString(a, entry.value_ptr.*, key, diag)) orelse return error.InvalidManifest;
            } else {
                diag.set(0, "unknown key '{s}'", .{key});
                return error.InvalidManifest;
            }
        }

        // Finalise order: preferred ids first (if present), then extra ids sorted.
        var ordered: std.ArrayList(Template) = .empty;
        for (preferred_order) |id| {
            if (tpl_map.get(id)) |tpl| try ordered.append(a, tpl);
        }
        sortHookNames(extra_ids.items);
        for (extra_ids.items) |id| {
            if (tpl_map.get(id)) |tpl| try ordered.append(a, tpl);
        }
        for (ordered.items) |tpl| {
            if (tpl.source.len == 0) {
                diag.set(0, "templates.{s} is missing 'source'", .{tpl.id});
                return error.InvalidManifest;
            }
            if (tpl.target.len == 0) {
                diag.set(0, "templates.{s} is missing 'target'", .{tpl.id});
                return error.InvalidManifest;
            }
            if (tpl.reload.len > 0 and !hook_map.contains(tpl.reload)) {
                diag.set(0, "templates.{s}.reload references unknown hook '{s}'", .{ tpl.id, tpl.reload });
                return error.InvalidManifest;
            }
        }

        // Reject any other top-level key (catches typos).
        tit = doc.entries.iterator();
        while (tit.next()) |entry| {
            const key = entry.key_ptr.*;
            if (std.mem.eql(u8, key, "schema")) continue;
            if (std.mem.eql(u8, key, "btop.conf") or std.mem.eql(u8, key, "btop.color_theme")) continue;
            if (std.mem.startsWith(u8, key, "hooks.")) continue;
            if (std.mem.startsWith(u8, key, "templates.")) continue;
            diag.set(0, "unknown key '{s}'", .{key});
            return error.InvalidManifest;
        }

        m.btop = .{
            .conf = if (doc.contains("btop.conf")) m.btop.conf else try a.dupe(u8, "btop/btop.conf"),
            .color_theme = if (doc.contains("btop.color_theme")) m.btop.color_theme else try a.dupe(u8, "distro-{id}"),
        };
        m.hooks = hooks;
        m.templates = try ordered.toOwnedSlice(a);
        return m;
    }
};

fn dupeManifestString(a: std.mem.Allocator, v: toml.Value, key: []const u8, diag: *Diagnostic) Error!?[]const u8 {
    switch (v) {
        .string => |s| return try a.dupe(u8, s),
        else => {
            diag.set(0, "key '{s}' must be a string", .{key});
            return null;
        },
    }
}

fn sortHookNames(names: [][]const u8) void {
    std.mem.sort([]const u8, names, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
}

/// True when `path` stays inside its base directory: non-empty, not absolute,
/// no empty, "." or ".." components, no backslashes or NUL bytes.
pub fn isSafeRelative(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/') return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (part.len == 0) return false;
        if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
        for (part) |c| {
            if (c == '\\' or c == 0) return false;
        }
    }
    return true;
}

// ---------------------------------------------------------------------------
// Placeholder expansion for manifest patterns ({id}, {config}, {target}, ...)
// ---------------------------------------------------------------------------

pub const Var = struct { name: []const u8, value: []const u8 };

pub const ExpandError = error{ UnknownVariable, UnclosedVariable, OutOfMemory };

pub const ExpandDiagnostic = struct {
    message: []const u8 = "",
    name: []const u8 = "",
};

pub fn expand(
    allocator: std.mem.Allocator,
    pattern: []const u8,
    vars: []const Var,
    diag: ?*ExpandDiagnostic,
) ExpandError![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < pattern.len) {
        const c = pattern[i];
        if (c != '{') {
            try out.append(allocator, c);
            i += 1;
            continue;
        }
        const close = std.mem.indexOfScalarPos(u8, pattern, i + 1, '}') orelse {
            if (diag) |d| d.* = .{ .message = "unclosed '{' variable", .name = pattern[i..] };
            return error.UnclosedVariable;
        };
        const raw = pattern[i + 1 .. close];
        const name = std.mem.trim(u8, raw, " \t");
        if (name.len == 0) {
            if (diag) |d| d.* = .{ .message = "empty variable name", .name = raw };
            return error.UnknownVariable;
        }
        var found = false;
        for (vars) |v| {
            if (std.mem.eql(u8, v.name, name)) {
                try out.appendSlice(allocator, v.value);
                found = true;
                break;
            }
        }
        if (!found) {
            if (diag) |d| d.* = .{ .message = "unknown variable", .name = name };
            return error.UnknownVariable;
        }
        i = close + 1;
    }
    return out.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const sample_manifest =
    \\schema = 1
    \\
    \\[btop]
    \\conf = "btop/btop.conf"
    \\color_theme = "distro-{id}"
    \\
    \\[hooks.tmux]
    \\argv = ["tmux", "source-file", "{target}"]
    \\optional = true
    \\
    \\[hooks.btop]
    \\argv = ["pkill", "-USR2", "-x", "btop"]
    \\
    \\[templates.nvim]
    \\source = "nvim/distro.vim.tmpl"
    \\target = "nvim/colors/distro.vim"
    \\
    \\[templates.tmux]
    \\source = "tmux/distro-theme.conf.tmpl"
    \\target = "tmux/distro-theme.conf"
    \\reload = "tmux"
    \\
    \\[templates.btop]
    \\source = "btop/distro.theme.tmpl"
    \\target = "btop/themes/distro-{id}.theme"
    \\reload = "btop"
    \\
    \\[templates.zzz-extra]
    \\enabled = false
    \\source = "extra/x.tmpl"
    \\target = "extra/x"
    \\
;

test "manifest parses templates in fixed order with hooks and btop settings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: Diagnostic = .{};
    var m = try Manifest.parse(a, sample_manifest, &diag);
    try std.testing.expectEqual(@as(usize, 4), m.templates.len);
    try std.testing.expectEqualStrings("tmux", m.templates[0].id);
    try std.testing.expectEqualStrings("btop", m.templates[1].id);
    try std.testing.expectEqualStrings("nvim", m.templates[2].id);
    try std.testing.expectEqualStrings("zzz-extra", m.templates[3].id);
    try std.testing.expect(!m.templates[3].enabled);
    try std.testing.expectEqualStrings("", m.templates[2].reload);
    try std.testing.expectEqualStrings("tmux", m.templates[0].reload);
    try std.testing.expectEqualStrings("btop/btop.conf", m.btop.conf);
    try std.testing.expectEqualStrings("distro-{id}", m.btop.color_theme);

    const tmux_hook = m.hook("tmux").?;
    try std.testing.expectEqual(@as(usize, 3), tmux_hook.argv.len);
    try std.testing.expectEqualStrings("source-file", tmux_hook.argv[1]);
    try std.testing.expect(tmux_hook.optional);
    const btop_hook = m.hook("btop").?;
    try std.testing.expectEqualStrings("pkill", btop_hook.argv[0]);
    try std.testing.expect(btop_hook.optional); // default true
    try std.testing.expect(m.hook("nope") == null);
    try std.testing.expect(m.template("nvim") != null);
}

test "manifest defaults and empty template list" {
    var diag: Diagnostic = .{};
    var m = try Manifest.parse(std.testing.allocator, "schema = 1\n", &diag);
    defer m.deinit();
    try std.testing.expectEqualStrings("btop/btop.conf", m.btop.conf);
    try std.testing.expectEqualStrings("distro-{id}", m.btop.color_theme);
    try std.testing.expectEqual(@as(usize, 0), m.templates.len);
    try std.testing.expectEqual(@as(usize, 0), m.hooks.len);
}

test "manifest rejects invalid content with diagnostics" {
    const Case = struct { src: []const u8, needle: []const u8 };
    const cases = [_]Case{
        .{ .src = "", .needle = "missing required key 'schema'" },
        .{ .src = "schema = 2\n", .needle = "unsupported manifest schema 2" },
        .{ .src = "schema = 1\nsurprise = 1\n", .needle = "unknown key 'surprise'" },
        .{ .src = "schema = 1\n[btop]\nconf = \"../escape\"\n", .needle = "must be a relative path" },
        .{ .src = "schema = 1\n[btop]\nconf = \"/abs\"\n", .needle = "must be a relative path" },
        .{ .src = "schema = 1\n[btop]\ncolor_theme = \"\"\n", .needle = "must not be empty" },
        .{ .src = "schema = 1\n[templates.tmux]\nsource = \"a\"\ntarget = \"b\"\nreload = \"nope\"\n", .needle = "unknown hook 'nope'" },
        .{ .src = "schema = 1\n[templates.tmux]\nsource = \"a\"\n", .needle = "missing 'target'" },
        .{ .src = "schema = 1\n[templates.tmux]\ntarget = \"b\"\n", .needle = "missing 'source'" },
        .{ .src = "schema = 1\n[templates.tmux]\nsource = \"../a\"\ntarget = \"b\"\n", .needle = "must be a relative path" },
        .{ .src = "schema = 1\n[templates.tmux]\nsource = \"a\"\ntarget = \"b/../c\"\n", .needle = "must be a relative path" },
        .{ .src = "schema = 1\n[templates.tmux]\nsource = \"a\"\ntarget = \"b\"\nbogus = 1\n", .needle = "unknown key 'templates.tmux.bogus'" },
        .{ .src = "schema = 1\n[templates.Bad]\nsource = \"a\"\ntarget = \"b\"\n", .needle = "invalid template id 'Bad'" },
        .{ .src = "schema = 1\n[hooks.tmux]\noptional = true\n", .needle = "missing its argv" },
        .{ .src = "schema = 1\n[hooks.tmux]\nargv = \"not-an-array\"\n", .needle = "must be an array of strings" },
        .{ .src = "schema = 1\n[hooks.tmux]\nargv = []\n", .needle = "must not be empty" },
        .{ .src = "schema = 1\n[hooks.tmux]\nargv = [\"a\"]\nbogus = true\n", .needle = "unknown key 'hooks.tmux.bogus'" },
    };
    for (cases) |case| {
        var diag: Diagnostic = .{};
        const res = Manifest.parse(std.testing.allocator, case.src, &diag);
        if (res) |m_ok| {
            var m = m_ok;
            m.deinit();
            std.debug.print("expected failure for manifest:\n{s}\n", .{case.src});
            return error.TestExpectedError;
        } else |err| {
            try std.testing.expectEqual(error.InvalidManifest, err);
            if (std.mem.indexOf(u8, diag.message(), case.needle) == null) {
                std.debug.print("manifest diag '{s}' missing '{s}'\n", .{ diag.message(), case.needle });
                return error.TestUnexpectedDiagnostic;
            }
        }
    }
}

test "expand substitutes variables and reports unknown or unclosed ones" {
    const a = std.testing.allocator;
    const vars = [_]Var{
        .{ .name = "config", .value = "/home/u/.config" },
        .{ .name = "id", .value = "catppuccin-mocha" },
    };
    const out = try expand(a, "{config}/btop/themes/distro-{id}.theme", &vars, null);
    defer a.free(out);
    try std.testing.expectEqualStrings("/home/u/.config/btop/themes/distro-catppuccin-mocha.theme", out);
}

test "expand edge cases" {
    const a = std.testing.allocator;
    const vars = [_]Var{.{ .name = "id", .value = "x" }};
    {
        // Repeated variables and literal '-' / '.' text.
        const out = try expand(a, "distro-{id}-{id}.theme", &vars, null);
        defer a.free(out);
        try std.testing.expectEqualStrings("distro-x-x.theme", out);
    }
    {
        var d: ExpandDiagnostic = .{};
        try std.testing.expectError(error.UnknownVariable, expand(a, "theme-{other}", &vars, &d));
        try std.testing.expectEqualStrings("other", d.name);
        try std.testing.expectEqualStrings("unknown variable", d.message);
    }
    {
        var d: ExpandDiagnostic = .{};
        try std.testing.expectError(error.UnclosedVariable, expand(a, "theme-{id", &vars, &d));
        try std.testing.expectEqualStrings("unclosed '{' variable", d.message);
    }
}

test "isSafeRelative" {
    try std.testing.expect(isSafeRelative("tmux/distro-theme.conf"));
    try std.testing.expect(isSafeRelative("btop/themes/distro-catppuccin-mocha.theme"));
    try std.testing.expect(!isSafeRelative(""));
    try std.testing.expect(!isSafeRelative("/etc/passwd"));
    try std.testing.expect(!isSafeRelative("../x"));
    try std.testing.expect(!isSafeRelative("a/../b"));
    try std.testing.expect(!isSafeRelative("a//b"));
    try std.testing.expect(!isSafeRelative("a/./b"));
    try std.testing.expect(!isSafeRelative("a\\b"));
}
