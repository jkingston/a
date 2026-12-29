//! Theme catalog discovery with XDG precedence and user overrides.
//!
//! Roots are scanned in order (user data home, then system data dirs). The
//! first layer defining a `meta.id` wins, so dropping a file with the same id
//! into `$XDG_DATA_HOME/distro/themes/<family>/` overrides that system theme.

const std = @import("std");
const Io = std.Io;
const env_mod = @import("env.zig");
const theme_mod = @import("theme.zig");
const fsutil = @import("fsutil.zig");

pub const Origin = enum {
    user,
    system,

    pub fn label(self: Origin) []const u8 {
        return switch (self) {
            .user => "user",
            .system => "system",
        };
    }
};

pub const Entry = struct {
    theme: theme_mod.Theme,
    path: []const u8,
    origin: Origin,
};

pub const Catalog = struct {
    /// Owns entries, paths, diagnostics and family names.
    arena: std.heap.ArenaAllocator,
    entries: []Entry = &.{},
    /// Sorted unique family names that have at least one valid theme.
    families: []const []const u8 = &.{},
    /// Human-readable notices (malformed theme, family mismatch, duplicates).
    diagnostics: []const []const u8 = &.{},

    pub fn deinit(self: *Catalog) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn themes(self: *const Catalog) []const Entry {
        return self.entries;
    }

    pub fn findById(self: *const Catalog, id: []const u8) ?*const Entry {
        for (self.entries) |*entry| {
            if (std.mem.eql(u8, entry.theme.meta.id, id)) return entry;
        }
        return null;
    }

    /// Deterministic selection: among themes in `family` with `appearance`,
    /// the lexicographically smallest `meta.id` wins.
    pub fn resolve(self: *const Catalog, family: []const u8, appearance: theme_mod.Appearance) ?*const Entry {
        var best: ?*const Entry = null;
        for (self.entries) |*entry| {
            if (!std.mem.eql(u8, entry.theme.meta.family, family)) continue;
            if (entry.theme.meta.appearance != appearance) continue;
            if (best == null or std.mem.order(u8, entry.theme.meta.id, best.?.theme.meta.id) == .lt) {
                best = entry;
            }
        }
        return best;
    }

    pub fn hasFamily(self: *const Catalog, family: []const u8) bool {
        for (self.families) |name| {
            if (std.mem.eql(u8, name, family)) return true;
        }
        return false;
    }

    pub fn load(backing: std.mem.Allocator, io: Io, paths: *const env_mod.Paths) !Catalog {
        var catalog: Catalog = .{ .arena = std.heap.ArenaAllocator.init(backing) };
        errdefer catalog.arena.deinit();
        const a = catalog.arena.allocator();

        var list: std.ArrayList(Entry) = .empty;
        var diags: std.ArrayList([]const u8) = .empty;
        var fam_set: std.StringHashMapUnmanaged(void) = .empty;

        const roots = try paths.catalogRoots(a);
        const user_roots = paths.userRootCount();
        for (roots, 0..) |root, root_index| {
            const origin: Origin = if (root_index < user_roots) .user else .system;

            var root_dir = Io.Dir.openDirAbsolute(io, root, .{ .iterate = true }) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => continue,
                else => {
                    try diags.append(a, try std.fmt.allocPrint(a, "{s}: cannot open theme root: {s}", .{ root, @errorName(err) }));
                    continue;
                },
            };
            defer root_dir.close(io);

            // Collect family directories, deterministically sorted.
            var family_names: std.ArrayList([]const u8) = .empty;
            var root_it = root_dir.iterate();
            while (try root_it.next(io)) |entry| {
                if (entry.kind != .directory) continue;
                if (entry.name.len == 0 or entry.name[0] == '.') continue;
                if (std.mem.eql(u8, entry.name, "templates")) continue; // reserved
                try family_names.append(a, try a.dupe(u8, entry.name));
            }
            sortNames(family_names.items);

            for (family_names.items) |family_dir_name| {
                var fam_dir = root_dir.openDir(io, family_dir_name, .{ .iterate = true }) catch |err| {
                    try diags.append(a, try std.fmt.allocPrint(a, "{s}/{s}: cannot open family directory: {s}", .{ root, family_dir_name, @errorName(err) }));
                    continue;
                };
                defer fam_dir.close(io);

                var file_names: std.ArrayList([]const u8) = .empty;
                var fam_it = fam_dir.iterate();
                while (try fam_it.next(io)) |entry| {
                    if (entry.kind != .file) continue;
                    if (entry.name.len == 0 or entry.name[0] == '.') continue;
                    if (!std.mem.eql(u8, std.fs.path.extension(entry.name), ".toml")) continue;
                    try file_names.append(a, try a.dupe(u8, entry.name));
                }
                sortNames(file_names.items);

                for (file_names.items) |file_name| {
                    const path = try std.fs.path.join(a, &.{ root, family_dir_name, file_name });
                    const text = fsutil.readFile(io, a, path, fsutil.max_theme_bytes) catch |err| {
                        try diags.append(a, try std.fmt.allocPrint(a, "{s}: cannot read: {s}", .{ path, @errorName(err) }));
                        continue;
                    };

                    var tdiag: theme_mod.Diagnostic = .{};
                    var parsed = theme_mod.Theme.parse(a, text, &tdiag) catch |err| switch (err) {
                        error.InvalidTheme => {
                            if (tdiag.line > 0) {
                                try diags.append(a, try std.fmt.allocPrint(a, "{s}:{d}: {s}", .{ path, tdiag.line, tdiag.message() }));
                            } else {
                                try diags.append(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ path, tdiag.message() }));
                            }
                            continue;
                        },
                        error.OutOfMemory => return error.OutOfMemory,
                    };
                    errdefer parsed.deinit();

                    if (!std.mem.eql(u8, parsed.meta.family, family_dir_name)) {
                        try diags.append(a, try std.fmt.allocPrint(
                            a,
                            "{s}: meta.family '{s}' does not match directory '{s}'; theme skipped",
                            .{ path, parsed.meta.family, family_dir_name },
                        ));
                        parsed.deinit();
                        continue;
                    }

                    var shadowed_or_duplicate = false;
                    for (list.items) |existing| {
                        if (!std.mem.eql(u8, existing.theme.meta.id, parsed.meta.id)) continue;
                        if (existing.origin == .system and origin == .user) {
                            // Higher precedence layer arrives after a lower one
                            // (only possible with exotic override setups):
                            // replace it below.
                            break;
                        }
                        if (existing.origin == origin) {
                            try diags.append(a, try std.fmt.allocPrint(
                                a,
                                "{s}: duplicate theme id '{s}' already provided by {s}; ignored",
                                .{ path, parsed.meta.id, existing.path },
                            ));
                        }
                        // User theme shadows the system theme silently.
                        shadowed_or_duplicate = true;
                        break;
                    }
                    if (shadowed_or_duplicate) {
                        parsed.deinit();
                        continue;
                    }

                    // Replace a shadowed lower-precedence entry if one exists.
                    if (origin == .user) {
                        var replaced = false;
                        for (list.items) |*existing| {
                            if (std.mem.eql(u8, existing.theme.meta.id, parsed.meta.id) and existing.origin == .system) {
                                existing.* = .{ .theme = parsed, .path = path, .origin = origin };
                                replaced = true;
                                break;
                            }
                        }
                        if (!replaced) {
                            try list.append(a, .{ .theme = parsed, .path = path, .origin = origin });
                        }
                    } else {
                        try list.append(a, .{ .theme = parsed, .path = path, .origin = origin });
                    }

                    if (!fam_set.contains(family_dir_name)) {
                        try fam_set.put(a, family_dir_name, {});
                    }
                }
            }
        }

        // Sort entries by (family, appearance, id) for stable listings.
        sortEntries(list.items);

        var families: std.ArrayList([]const u8) = .empty;
        var fam_keys = fam_set.keyIterator();
        while (fam_keys.next()) |name_ptr| try families.append(a, name_ptr.*);
        sortNames(families.items);

        catalog.entries = try list.toOwnedSlice(a);
        catalog.families = try families.toOwnedSlice(a);
        catalog.diagnostics = try diags.toOwnedSlice(a);
        return catalog;
    }
};

fn sortNames(names: [][]const u8) void {
    std.mem.sort([]const u8, names, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
}

fn sortEntries(entries: []Entry) void {
    std.mem.sort(Entry, entries, {}, struct {
        fn lt(_: void, x: Entry, y: Entry) bool {
            const fam = std.mem.order(u8, x.theme.meta.family, y.theme.meta.family);
            if (fam != .eq) return fam == .lt;
            const app = @backingInt(x.theme.meta.appearance) < @backingInt(y.theme.meta.appearance);
            if (x.theme.meta.appearance != y.theme.meta.appearance) return app;
            return std.mem.order(u8, x.theme.meta.id, y.theme.meta.id) == .lt;
        }
    }.lt);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

pub fn testThemeSource(a: std.mem.Allocator, id: []const u8, family: []const u8, appearance: []const u8, accent: []const u8) ![]u8 {
    return std.fmt.allocPrint(a,
        \\schema = 1
        \\bg = "#101010"
        \\surface = "#161616"
        \\overlay = "#242424"
        \\fg = "#f0f0f0"
        \\muted = "#b0b0b0"
        \\subtle = "#808080"
        \\border = "#404040"
        \\accent = "{s}"
        \\selection_bg = "#303030"
        \\selection_fg = "#f0f0f0"
        \\cursor = "{s}"
        \\cursor_text = "#101010"
        \\[meta]
        \\id = "{s}"
        \\name = "Theme {s}"
        \\family = "{s}"
        \\appearance = "{s}"
        \\source = "local"
        \\license = "MIT"
        \\[semantic]
        \\success = "#70e080"
        \\warning = "#f0d060"
        \\error = "#ff7080"
        \\info = "#80c0ff"
        \\[diff]
        \\added = "#70e080"
        \\removed = "#ff7080"
        \\[syntax]
        \\keyword = "#c090ff"
        \\string = "#70e080"
        \\function = "#80c0ff"
        \\type = "#f0d060"
        \\comment = "#808080"
        \\constant = "#ffa060"
        \\operator = "#60d0d0"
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
    , .{ accent, accent, id, id, family, appearance });
}

test "catalog resolves system themes and applies user override by id" {
    const io = testing.io;
    const a = testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var rbuf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &rbuf);
    const base = rbuf[0..len];

    // Fake system share and XDG data home.
    const sys_share = try std.fs.path.join(a, &.{ base, "sys" });
    defer a.free(sys_share);
    const data_home = try std.fs.path.join(a, &.{ base, "home/.local/share" });
    defer a.free(data_home);
    const empty_templates_dir = try std.fs.path.join(a, &.{ base, "sys/distro/themes/templates" });
    defer a.free(empty_templates_dir);

    try tmp.dir.createDirPath(io, "sys/distro/themes/catppuccin");
    try tmp.dir.createDirPath(io, "sys/distro/themes/templates");
    try tmp.dir.createDirPath(io, "home/.local/share/distro/themes/catppuccin");

    // The manifest and notes inside templates/ must never be catalogued.
    try tmp.dir.writeFile(io, .{ .sub_path = "sys/distro/themes/templates/manifest.toml", .data = "schema = 1\n" });

    const sys_dark = try testThemeSource(a, "catppuccin-mocha", "catppuccin", "dark", "#cba6f7");
    defer a.free(sys_dark);
    const sys_light = try testThemeSource(a, "catppuccin-latte", "catppuccin", "light", "#8839ef");
    defer a.free(sys_light);
    const sys_text = try std.fs.path.join(a, &.{ sys_share, "distro/themes/catppuccin/mocha.toml" });
    defer a.free(sys_text);
    try tmp.dir.writeFile(io, .{ .sub_path = "sys/distro/themes/catppuccin/mocha.toml", .data = sys_dark });
    try tmp.dir.writeFile(io, .{ .sub_path = "sys/distro/themes/catppuccin/latte.toml", .data = sys_light });

    const pairs = [_]env_mod.Env.Entry{
        .{ .key = "HOME", .value = base },
        .{ .key = "XDG_DATA_HOME", .value = data_home },
        .{ .key = "XDG_DATA_DIRS", .value = sys_share },
    };
    var paths = try env_mod.Paths.fromEnv(a, env_mod.Env.fromPairs(&pairs));
    defer paths.deinit();

    {
        var cat = try Catalog.load(a, io, &paths);
        defer cat.deinit();
        try testing.expectEqual(@as(usize, 0), cat.diagnostics.len);
        try testing.expectEqual(@as(usize, 1), cat.families.len);
        try testing.expectEqualStrings("catppuccin", cat.families[0]);
        try testing.expectEqual(@as(usize, 2), cat.entries.len);
        const dark = cat.resolve("catppuccin", .dark).?;
        try testing.expectEqualStrings("catppuccin-mocha", dark.theme.meta.id);
        try testing.expectEqual(Origin.system, dark.origin);
        try testing.expectEqualStrings(sys_text, dark.path);
        const light = cat.resolve("catppuccin", .light).?;
        try testing.expectEqualStrings("catppuccin-latte", light.theme.meta.id);
        try testing.expect(cat.resolve("catppuccin", .dark) != null);
        try testing.expect(cat.resolve("nonexistent", .dark) == null);
        try testing.expect(cat.hasFamily("catppuccin"));
        try testing.expect(!cat.hasFamily("templates"));
    }

    // User override: same id, same family, different accent, in the user layer.
    const user_dark = try testThemeSource(a, "catppuccin-mocha", "catppuccin", "dark", "#ff00aa");
    defer a.free(user_dark);
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.local/share/distro/themes/catppuccin/mocha.toml", .data = user_dark });

    var cat = try Catalog.load(a, io, &paths);
    defer cat.deinit();
    try testing.expectEqual(@as(usize, 0), cat.diagnostics.len);
    try testing.expectEqual(@as(usize, 2), cat.entries.len); // replaced, not duplicated
    const dark = cat.resolve("catppuccin", .dark).?;
    try testing.expectEqual(Origin.user, dark.origin);
    try testing.expectEqualStrings("#ff00aa", dark.theme.getToken("accent").?);
    try testing.expectEqualStrings("#8839ef", cat.resolve("catppuccin", .light).?.theme.getToken("accent").?);
}

test "catalog reports malformed files, family mismatches and same-layer duplicates" {
    const io = testing.io;
    const a = testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var rbuf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &rbuf);
    const base = rbuf[0..len];
    const themes_root = try std.fs.path.join(a, &.{ base, "themes" });
    defer a.free(themes_root);

    try tmp.dir.createDirPath(io, "themes/gruvbox");
    try tmp.dir.createDirPath(io, "themes/other");
    try tmp.dir.createDirPath(io, "themes/templates");
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/templates/manifest.toml", .data = "schema = 1\n" });

    const good = try testThemeSource(a, "gruvbox-dark", "gruvbox", "dark", "#fabd2f");
    defer a.free(good);
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/gruvbox/b.toml", .data = good });
    // Same id in the same layer: first file (a.toml sorts first) wins.
    const dup_accent = try testThemeSource(a, "gruvbox-dark", "gruvbox", "dark", "#123456");
    defer a.free(dup_accent);
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/gruvbox/a.toml", .data = good });
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/gruvbox/c.toml", .data = dup_accent });
    // Broken TOML and unknown key.
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/gruvbox/broken.toml", .data = "schema = 1\nbg = \n" });
    // Wrong directory for its declared family.
    const wrong_dir = try testThemeSource(a, "solarized-dark", "other", "dark", "#268bd2");
    defer a.free(wrong_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/gruvbox/wrong.toml", .data = wrong_dir });
    // Hidden file and non-toml files are ignored.
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/gruvbox/.hidden.toml", .data = "not toml at all" });
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/gruvbox/README.md", .data = "# notes\n" });

    var paths = try env_mod.Paths.fromEnv(a, env_mod.Env.fromPairs(&[_]env_mod.Env.Entry{
        .{ .key = "HOME", .value = base },
        .{ .key = "DISTRO_THEMES_DIR", .value = themes_root },
    }));
    defer paths.deinit();

    var cat = try Catalog.load(a, io, &paths);
    defer cat.deinit();
    try testing.expectEqual(@as(usize, 1), cat.entries.len);
    try testing.expectEqualStrings("#fabd2f", cat.resolve("gruvbox", .dark).?.theme.getToken("accent").?);
    try testing.expectEqual(@as(usize, 1), cat.families.len);
    try testing.expectEqualStrings("gruvbox", cat.families[0]);
    // 4 diagnostics: a.toml wins; b.toml and c.toml are duplicate ids; plus
    // broken TOML and a family/directory mismatch.
    try testing.expectEqual(@as(usize, 4), cat.diagnostics.len);
    var saw_dup = false;
    var saw_broken = false;
    var saw_mismatch = false;
    for (cat.diagnostics) |d| {
        if (std.mem.indexOf(u8, d, "duplicate theme id 'gruvbox-dark'") != null) saw_dup = true;
        if (std.mem.indexOf(u8, d, "broken.toml") != null) saw_broken = true;
        if (std.mem.indexOf(u8, d, "does not match directory 'gruvbox'") != null) saw_mismatch = true;
    }
    try testing.expect(saw_dup);
    try testing.expect(saw_broken);
    try testing.expect(saw_mismatch);
}

test "catalog on missing roots is empty, not an error" {
    const a = testing.allocator;
    var paths = try env_mod.Paths.fromEnv(a, env_mod.Env.fromPairs(&[_]env_mod.Env.Entry{
        .{ .key = "HOME", .value = "/nonexistent-home-for-test" },
        .{ .key = "XDG_DATA_DIRS", .value = "/nonexistent-share-for-test" },
    }));
    defer paths.deinit();
    var cat = try Catalog.load(a, testing.io, &paths);
    defer cat.deinit();
    try testing.expectEqual(@as(usize, 0), cat.entries.len);
    try testing.expectEqual(@as(usize, 0), cat.families.len);
    try testing.expectEqual(@as(usize, 0), cat.diagnostics.len);
    try testing.expect(cat.resolve("catppuccin", .dark) == null);
}
