//! Environment access and XDG-only path resolution.
//!
//! `Env` is injectable so tests (and any future broker embedding) never touch
//! the real process environment. Paths follow the XDG Base Directory spec:
//! relative or empty environment values are ignored and replaced by the
//! documented defaults under `$HOME`.

const std = @import("std");
const Io = std.Io;

pub const Env = union(enum) {
    pairs: []const Entry,
    process_map: *const std.process.Environ.Map,

    pub const Entry = struct { key: []const u8, value: []const u8 };

    pub fn fromPairs(pairs: []const Entry) Env {
        return .{ .pairs = pairs };
    }

    pub fn get(self: Env, key: []const u8) ?[]const u8 {
        switch (self) {
            .pairs => |entries| {
                for (entries) |entry| {
                    if (std.mem.eql(u8, entry.key, key)) return entry.value;
                }
                return null;
            },
            .process_map => |map| return map.get(key),
        }
    }
};

pub const Error = error{ MissingHome, OutOfMemory };

pub const Paths = struct {
    /// Owns every string in this struct and the slices returned by the
    /// path-building helpers below.
    arena: std.heap.ArenaAllocator,
    home: ?[]const u8,
    config_home: []const u8,
    data_home: []const u8,
    state_home: []const u8,
    cache_home: []const u8,
    runtime_dir: ?[]const u8,
    data_dirs: []const []const u8,
    /// `$A_THEMES_DIR` (absolute, dev/test override) when set. The
    /// deprecated `$DISTRO_THEMES_DIR` fallback is honored when the new
    /// variable is absent or invalid.
    themes_override: ?[]const u8,

    pub fn deinit(self: *Paths) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn fromEnv(backing: std.mem.Allocator, env: Env) Error!Paths {
        var paths: Paths = .{
            .arena = std.heap.ArenaAllocator.init(backing),
            .home = null,
            .config_home = "",
            .data_home = "",
            .state_home = "",
            .cache_home = "",
            .runtime_dir = null,
            .data_dirs = &.{},
            .themes_override = null,
        };
        errdefer paths.arena.deinit();
        const a = paths.arena.allocator();

        if (env.get("HOME")) |home| {
            if (home.len > 0 and std.fs.path.isAbsolute(home)) paths.home = try a.dupe(u8, home);
        }

        paths.config_home = try xdgBase(a, env.get("XDG_CONFIG_HOME"), paths.home, ".config");
        paths.data_home = try xdgBase(a, env.get("XDG_DATA_HOME"), paths.home, ".local/share");
        paths.state_home = try xdgBase(a, env.get("XDG_STATE_HOME"), paths.home, ".local/state");
        paths.cache_home = try xdgBase(a, env.get("XDG_CACHE_HOME"), paths.home, ".cache");

        // XDG_RUNTIME_DIR has no default: if it is unset or relative there is
        // no socket path and the shell control channel is simply unavailable.
        if (env.get("XDG_RUNTIME_DIR")) |run| {
            if (run.len > 0 and std.fs.path.isAbsolute(run)) paths.runtime_dir = try a.dupe(u8, run);
        }

        var dirs: std.ArrayList([]const u8) = .empty;
        if (env.get("XDG_DATA_DIRS")) |raw| {
            var it = std.mem.splitScalar(u8, raw, ':');
            while (it.next()) |part| {
                if (part.len == 0 or !std.fs.path.isAbsolute(part)) continue;
                try dirs.append(a, try a.dupe(u8, part));
            }
        }
        if (dirs.items.len == 0) {
            try dirs.append(a, "/usr/local/share");
            try dirs.append(a, "/usr/share");
        }
        paths.data_dirs = try dirs.toOwnedSlice(a);

        // Dev-only override: `A_THEMES_DIR` is primary; the deprecated
        // `DISTRO_THEMES_DIR` is accepted as a fallback for one cycle. Like
        // the XDG variables the value must be absolute so path resolution
        // stays independent of the cwd.
        if (absoluteOverride(env, "A_THEMES_DIR", "DISTRO_THEMES_DIR")) |override| {
            paths.themes_override = try a.dupe(u8, override);
        }
        return paths;
    }

    /// Desired-state file: `$XDG_CONFIG_HOME/a/appearance.toml`.
    pub fn configFile(self: *const Paths, a: std.mem.Allocator) ![]const u8 {
        return std.fs.path.join(a, &.{ self.config_home, "a", "appearance.toml" });
    }

    /// Applied-state file: `$XDG_STATE_HOME/a/appearance-state.toml`.
    pub fn stateFile(self: *const Paths, a: std.mem.Allocator) ![]const u8 {
        return std.fs.path.join(a, &.{ self.state_home, "a", "appearance-state.toml" });
    }

    /// Shell-renderable theme generated from the resolved semantic theme:
    /// `$XDG_DATA_HOME/a/themes/<id>.toml` (the location `a` reads).
    pub fn shellThemeFile(self: *const Paths, a: std.mem.Allocator, id: []const u8) ![]const u8 {
        return std.fs.path.join(a, &.{ self.data_home, "a", "themes", try std.fmt.allocPrint(a, "{s}.toml", .{id}) });
    }

    /// Shell control socket: `$XDG_RUNTIME_DIR/a/control.sock` (null when
    /// XDG_RUNTIME_DIR is unavailable).
    pub fn socketPath(self: *const Paths, a: std.mem.Allocator) !?[]const u8 {
        const run = self.runtime_dir orelse return null;
        return try std.fs.path.join(a, &.{ run, "a", "control.sock" });
    }

    /// Resolves a path relative to `$XDG_CONFIG_HOME` (used for manifest
    /// targets such as `tmux/a-theme.conf`).
    pub fn configTarget(self: *const Paths, a: std.mem.Allocator, relative: []const u8) ![]const u8 {
        return std.fs.path.join(a, &.{ self.config_home, relative });
    }

    /// Number of leading catalog roots that belong to the user layer.
    /// With A_THEMES_DIR set the single override root counts as system.
    pub fn userRootCount(self: *const Paths) usize {
        return if (self.themes_override != null) 0 else 1;
    }

    /// Semantic theme catalog roots in precedence order:
    ///   user:   $XDG_DATA_HOME/a/catalog
    ///   system: for each $XDG_DATA_DIRS entry: <dir>/a/catalog
    /// With A_THEMES_DIR set there is exactly one root: the override
    /// directory itself. Flat shell themes live separately in
    /// `$XDG_DATA_HOME/a/themes` and are compiled from this catalog.
    pub fn catalogRoots(self: *const Paths, a: std.mem.Allocator) ![]const []const u8 {
        var roots: std.ArrayList([]const u8) = .empty;
        if (self.themes_override) |override| {
            try roots.append(a, try a.dupe(u8, override));
            return roots.toOwnedSlice(a);
        }
        try roots.append(a, try std.fs.path.join(a, &.{ self.data_home, "a", "catalog" }));
        for (self.data_dirs) |dir| {
            try roots.append(a, try std.fs.path.join(a, &.{ dir, "a", "catalog" }));
        }
        return roots.toOwnedSlice(a);
    }

    pub fn templatesRoot(self: *const Paths, io: Io, a: std.mem.Allocator) !?[]const u8 {
        if (self.themes_override) |override| {
            return try std.fs.path.join(a, &.{ override, "templates" });
        }
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const sa = scratch.allocator();
        var candidates: std.ArrayList([]const u8) = .empty;
        try candidates.append(sa, try std.fs.path.join(sa, &.{ self.data_home, "a", "catalog" }));
        for (self.data_dirs) |dir| {
            try candidates.append(sa, try std.fs.path.join(sa, &.{ dir, "a", "catalog" }));
        }
        for (candidates.items) |root| {
            if (try hasManifest(io, sa, root)) return try std.fs.path.join(a, &.{ root, "templates" });
        }
        return null;
    }
};

/// Returns the first absolute, non-empty override from the primary variable
/// or the deprecated alias (accepted for one cycle).
fn absoluteOverride(env: Env, primary: []const u8, deprecated: []const u8) ?[]const u8 {
    for ([_][]const u8{ primary, deprecated }) |key| {
        if (env.get(key)) |value| {
            if (value.len > 0 and std.fs.path.isAbsolute(value)) return value;
        }
    }
    return null;
}

fn hasManifest(io: Io, a: std.mem.Allocator, theme_root: []const u8) !bool {
    const manifest = try std.fs.path.join(a, &.{ theme_root, "templates", "manifest.toml" });
    _ = Io.Dir.cwd().statFile(io, manifest, .{}) catch return false;
    return true;
}

fn xdgBase(a: std.mem.Allocator, value: ?[]const u8, home: ?[]const u8, suffix: []const u8) Error![]const u8 {
    if (value) |v| {
        if (v.len > 0 and std.fs.path.isAbsolute(v)) return a.dupe(u8, v);
    }
    const h = home orelse return error.MissingHome;
    return std.fs.path.join(a, &.{ h, suffix });
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn envOf(pairs: []const Env.Entry) Env {
    return Env.fromPairs(pairs);
}

test "XDG defaults derive from HOME" {
    const pairs = [_]Env.Entry{
        .{ .key = "HOME", .value = "/home/alice" },
        .{ .key = "XDG_CONFIG_HOME", .value = "relative/config" }, // ignored
        .{ .key = "XDG_DATA_HOME", .value = "" }, // ignored
    };
    var paths = try Paths.fromEnv(std.testing.allocator, envOf(&pairs));
    defer paths.deinit();
    try std.testing.expectEqualStrings("/home/alice/.config", paths.config_home);
    try std.testing.expectEqualStrings("/home/alice/.local/share", paths.data_home);
    try std.testing.expectEqualStrings("/home/alice/.local/state", paths.state_home);
    try std.testing.expectEqualStrings("/home/alice/.cache", paths.cache_home);
    try std.testing.expect(paths.runtime_dir == null);
    try std.testing.expectEqualStrings("/usr/local/share", paths.data_dirs[0]);
    try std.testing.expectEqualStrings("/usr/share", paths.data_dirs[1]);
    try std.testing.expectEqual(@as(usize, 2), paths.data_dirs.len);
    try std.testing.expect((try paths.socketPath(std.testing.allocator)) == null);
}

test "absolute XDG variables win and data dirs are filtered" {
    const pairs = [_]Env.Entry{
        .{ .key = "HOME", .value = "/home/alice" },
        .{ .key = "XDG_CONFIG_HOME", .value = "/cfg" },
        .{ .key = "XDG_DATA_HOME", .value = "/data" },
        .{ .key = "XDG_STATE_HOME", .value = "/state/" },
        .{ .key = "XDG_CACHE_HOME", .value = "/cache" },
        .{ .key = "XDG_RUNTIME_DIR", .value = "/run/user/1000" },
        .{ .key = "XDG_DATA_DIRS", .value = "relative/share:/opt/share::/usr/share/" },
    };
    var paths = try Paths.fromEnv(std.testing.allocator, envOf(&pairs));
    defer paths.deinit();
    try std.testing.expectEqualStrings("/cfg", paths.config_home);
    try std.testing.expectEqualStrings("/data", paths.data_home);
    try std.testing.expectEqualStrings("/state/", paths.state_home);
    try std.testing.expectEqualStrings("/cache", paths.cache_home);
    try std.testing.expectEqualStrings("/run/user/1000", paths.runtime_dir.?);
    try std.testing.expectEqual(@as(usize, 2), paths.data_dirs.len);
    try std.testing.expectEqualStrings("/opt/share", paths.data_dirs[0]);
    try std.testing.expectEqualStrings("/usr/share/", paths.data_dirs[1]);

    const a = std.testing.allocator;
    const cfg_file = try paths.configFile(a);
    defer a.free(cfg_file);
    try std.testing.expectEqualStrings("/cfg/a/appearance.toml", cfg_file);
    const st_file = try paths.stateFile(a);
    defer a.free(st_file);
    try std.testing.expectEqualStrings("/state/a/appearance-state.toml", st_file);
    const sock = (try paths.socketPath(a)).?;
    defer a.free(sock);
    try std.testing.expectEqualStrings("/run/user/1000/a/control.sock", sock);

    const roots = try paths.catalogRoots(a);
    defer {
        for (roots) |r| a.free(r);
        a.free(roots);
    }
    try std.testing.expectEqual(@as(usize, 3), roots.len);
    try std.testing.expectEqual(@as(usize, 1), paths.userRootCount());
    try std.testing.expectEqualStrings("/data/a/catalog", roots[0]);
    try std.testing.expectEqualStrings("/opt/share/a/catalog", roots[1]);
    try std.testing.expectEqualStrings("/usr/share/a/catalog", roots[2]);
}

test "relative XDG_RUNTIME_DIR is ignored and missing HOME is an error only when needed" {
    {
        const pairs = [_]Env.Entry{
            .{ .key = "HOME", .value = "/home/alice" },
            .{ .key = "XDG_RUNTIME_DIR", .value = "run/user/1000" },
        };
        var paths = try Paths.fromEnv(std.testing.allocator, envOf(&pairs));
        defer paths.deinit();
        try std.testing.expect(paths.runtime_dir == null);
    }
    {
        // Every base directory is explicit: HOME is not required.
        const pairs = [_]Env.Entry{
            .{ .key = "XDG_CONFIG_HOME", .value = "/cfg" },
            .{ .key = "XDG_DATA_HOME", .value = "/data" },
            .{ .key = "XDG_STATE_HOME", .value = "/state" },
            .{ .key = "XDG_CACHE_HOME", .value = "/cache" },
            .{ .key = "XDG_DATA_DIRS", .value = "/usr/share" },
        };
        var paths = try Paths.fromEnv(std.testing.allocator, envOf(&pairs));
        defer paths.deinit();
        try std.testing.expectEqualStrings("/cfg", paths.config_home);
    }
    {
        const pairs = [_]Env.Entry{};
        try std.testing.expectError(error.MissingHome, Paths.fromEnv(std.testing.allocator, envOf(&pairs)));
    }
}

test "A_THEMES_DIR override replaces catalog roots and templates root" {
    {
        // Relative override values are ignored (like relative XDG values).
        const rel_pairs = [_]Env.Entry{
            .{ .key = "HOME", .value = "/home/alice" },
            .{ .key = "A_THEMES_DIR", .value = "themes" },
        };
        var rel_paths = try Paths.fromEnv(std.testing.allocator, envOf(&rel_pairs));
        defer rel_paths.deinit();
        try std.testing.expect(rel_paths.themes_override == null);
    }
    const pairs = [_]Env.Entry{
        .{ .key = "HOME", .value = "/home/alice" },
        .{ .key = "A_THEMES_DIR", .value = "/opt/dev/themes" },
    };
    var paths = try Paths.fromEnv(std.testing.allocator, envOf(&pairs));
    defer paths.deinit();
    const a = std.testing.allocator;
    try std.testing.expectEqualStrings("/opt/dev/themes", paths.themes_override.?);
    const roots = try paths.catalogRoots(a);
    defer {
        for (roots) |r| a.free(r);
        a.free(roots);
    }
    try std.testing.expectEqual(@as(usize, 1), roots.len);
    try std.testing.expectEqualStrings("/opt/dev/themes", roots[0]);
    try std.testing.expectEqual(@as(usize, 0), paths.userRootCount());
    const troot = (try paths.templatesRoot(std.testing.io, a)).?;
    defer a.free(troot);
    try std.testing.expectEqualStrings("/opt/dev/themes/templates", troot);
}

test "A_THEMES_DIR wins over deprecated DISTRO_THEMES_DIR fallback" {
    const pairs = [_]Env.Entry{
        .{ .key = "HOME", .value = "/home/alice" },
        .{ .key = "A_THEMES_DIR", .value = "/opt/new/themes" },
        .{ .key = "DISTRO_THEMES_DIR", .value = "/opt/old/themes" },
    };
    var paths = try Paths.fromEnv(std.testing.allocator, envOf(&pairs));
    defer paths.deinit();
    try std.testing.expectEqualStrings("/opt/new/themes", paths.themes_override.?);

    // Deprecated fallback still works when the new variable is absent.
    const fallback_pairs = [_]Env.Entry{
        .{ .key = "HOME", .value = "/home/alice" },
        .{ .key = "DISTRO_THEMES_DIR", .value = "/opt/legacy/themes" },
    };
    var fallback_paths = try Paths.fromEnv(std.testing.allocator, envOf(&fallback_pairs));
    defer fallback_paths.deinit();
    try std.testing.expectEqualStrings("/opt/legacy/themes", fallback_paths.themes_override.?);
}

test "templatesRoot picks the first root containing templates/manifest.toml" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    const a = std.testing.allocator;
    var rbuf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &rbuf);
    const base = rbuf[0..len];

    const user_themes = try std.fs.path.join(a, &.{ base, "xdg-data", "a", "catalog" });
    defer a.free(user_themes);
    const sys_themes = try std.fs.path.join(a, &.{ base, "sys-share", "a", "catalog" });
    defer a.free(sys_themes);
    try tmp.dir.createDirPath(io, "xdg-data/a/catalog/catppuccin");
    try tmp.dir.createDirPath(io, "sys-share/a/catalog/templates");
    try tmp.dir.writeFile(io, .{ .sub_path = "sys-share/a/catalog/templates/manifest.toml", .data = "schema = 1\n" });

    const user_data = try std.fs.path.join(a, &.{ base, "xdg-data" });
    defer a.free(user_data);
    const sys_share = try std.fs.path.join(a, &.{ base, "sys-share" });
    defer a.free(sys_share);
    const pairs = [_]Env.Entry{
        .{ .key = "HOME", .value = base },
        .{ .key = "XDG_DATA_HOME", .value = user_data },
        .{ .key = "XDG_DATA_DIRS", .value = sys_share },
    };
    var paths = try Paths.fromEnv(a, envOf(&pairs));
    defer paths.deinit();

    const first = (try paths.templatesRoot(io, a)).?;
    defer a.free(first);
    const expected = try std.fs.path.join(a, &.{ sys_themes, "templates" });
    defer a.free(expected);
    try std.testing.expectEqualStrings(expected, first);

    // Once the user root carries a manifest it wins.
    try tmp.dir.createDirPath(io, "xdg-data/a/catalog/templates");
    try tmp.dir.writeFile(io, .{ .sub_path = "xdg-data/a/catalog/templates/manifest.toml", .data = "schema = 1\n" });
    const second = (try paths.templatesRoot(io, a)).?;
    defer a.free(second);
    const expected_user = try std.fs.path.join(a, &.{ user_themes, "templates" });
    defer a.free(expected_user);
    try std.testing.expectEqualStrings(expected_user, second);
}
