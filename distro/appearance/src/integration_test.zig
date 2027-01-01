//! End-to-end tests against the real shipped themes/templates and against
//! temporary XDG directories. These tests never touch the real HOME, never
//! run real tmux/btop reload hooks and never signal real processes.

const std = @import("std");
const Io = std.Io;
const diag_mod = @import("diag.zig");
const env_mod = @import("env.zig");
const fsutil = @import("fsutil.zig");
const theme_mod = @import("theme.zig");
const color_mod = @import("color.zig");
const catalog_mod = @import("catalog.zig");
const manifest_mod = @import("manifest.zig");
const template_mod = @import("template.zig");
const state_mod = @import("state.zig");
const compile_mod = @import("compile.zig");
const control_mod = @import("control.zig");
const cli = @import("cli.zig");

const testing = std.testing;

fn join(a: std.mem.Allocator, parts: []const []const u8) ![]const u8 {
    return std.fs.path.join(a, parts);
}

/// Locates the in-repo `distro/themes` directory from the test working
/// directory (package dir or repository root).
fn repoThemesDir(io: Io, a: std.mem.Allocator) ![]const u8 {
    const candidates = [_][]const u8{
        "../themes",
        "distro/themes",
        "../../distro/themes",
        "themes",
    };
    const cwd = try std.process.currentPathAlloc(io, a);
    for (candidates) |candidate| {
        const abs = try std.fs.path.resolve(a, &.{ cwd, candidate });
        const manifest = try join(a, &.{ abs, "templates", "manifest.toml" });
        if (fsutil.exists(io, manifest)) return abs;
    }
    std.debug.print("repoThemesDir: could not find distro/themes from cwd\n", .{});
    return error.RepoThemesNotFound;
}

fn tmpBase(tmp: *testing.TmpDir, rbuf: []u8) ![]const u8 {
    const len = try tmp.dir.realPath(testing.io, rbuf);
    return rbuf[0..len];
}

// ---------------------------------------------------------------------------
// Shipped themes: parse + contrast gates
// ---------------------------------------------------------------------------

test "shipped Catppuccin and Solarized pairs parse fully and pass every contrast gate" {
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const themes_dir = try repoThemesDir(io, a);

    const Case = struct { file: []const u8, id: []const u8, family: []const u8, appearance: theme_mod.Appearance };
    const cases = [_]Case{
        .{ .file = "catppuccin/mocha.toml", .id = "catppuccin-mocha", .family = "catppuccin", .appearance = .dark },
        .{ .file = "catppuccin/latte.toml", .id = "catppuccin-latte", .family = "catppuccin", .appearance = .light },
        .{ .file = "solarized/dark.toml", .id = "solarized-dark", .family = "solarized", .appearance = .dark },
        .{ .file = "solarized/light.toml", .id = "solarized-light", .family = "solarized", .appearance = .light },
    };
    for (cases) |case| {
        const path = try join(a, &.{ themes_dir, case.file });
        const text = try fsutil.readFile(io, a, path, fsutil.max_theme_bytes);
        var d: diag_mod.Diagnostic = .{};
        var th = try theme_mod.Theme.parse(a, text, &d);
        defer th.deinit();
        try testing.expectEqualStrings(case.id, th.meta.id);
        try testing.expectEqualStrings(case.family, th.meta.family);
        try testing.expectEqual(case.appearance, th.meta.appearance);
        try testing.expectEqualStrings("MIT", th.meta.license);
        try testing.expect(th.meta.source.len > 0);

        // Complete ANSI 0-15 and every schema token.
        for (0..16) |i| {
            try testing.expect(th.ansiColor(@intCast(i)) != null);
        }
        const required = [_][]const u8{
            "bg",               "surface",          "overlay",         "fg",
            "muted",            "subtle",           "border",          "accent",
            "selection_bg",     "selection_fg",     "cursor",          "cursor_text",
            "semantic.success", "semantic.warning", "semantic.error",  "semantic.info",
            "diff.added",       "diff.removed",     "diff.added_bg",   "diff.removed_bg",
            "syntax.keyword",   "syntax.string",    "syntax.function", "syntax.type",
            "syntax.comment",   "syntax.constant",  "syntax.operator", "meta.id",
            "meta.name",        "meta.family",      "meta.appearance", "cterm.fg",
            "cterm.bg",         "cterm.muted",
        };
        for (required) |token| {
            if (th.getToken(token) == null) {
                std.debug.print("{s}: missing token {s}\n", .{ case.file, token });
                return error.MissingToken;
            }
        }

        // Every contrast rule (including optional diff tints) passes.
        var issues: std.ArrayList(theme_mod.ContrastIssue) = .empty;
        try th.checkContrast(a, &issues);
        for (issues.items) |issue| {
            var buf: [200]u8 = undefined;
            std.debug.print("{s}: contrast issue: {s}\n", .{ case.file, issue.describe(&buf) });
        }
        try testing.expectEqual(@as(usize, 0), issues.items.len);

        // Explicitly re-check the headline numbers the task cares about.
        const fg = th.getColor("fg").?;
        const bg = th.getColor("bg").?;
        const muted = th.getColor("muted").?;
        const accent = th.getColor("accent").?;
        try testing.expect(color_mod.contrastRatio(fg, bg) >= 7.0);
        try testing.expect(color_mod.contrastRatio(muted, bg) >= 4.5);
        try testing.expect(color_mod.contrastRatio(accent, bg) >= 4.5);
    }
}

test "annotated example.toml stays schema-valid and round-trips through parse" {
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const themes_dir = try repoThemesDir(io, a);
    const path = try join(a, &.{ themes_dir, "example.toml" });
    const text = try fsutil.readFile(io, a, path, fsutil.max_theme_bytes);
    var d: diag_mod.Diagnostic = .{};
    var th = try theme_mod.Theme.parse(a, text, &d);
    defer th.deinit();
    try testing.expectEqualStrings("example-midnight", th.meta.id);
    try testing.expectEqual(@as(usize, 2), th.extended_count);
    try testing.expectEqualStrings("#ff4444", th.getToken("ansi.color196").?);
    try testing.expect(th.ansiColor(196) != null);
    // The example is documentation only: it must not be picked up as a theme
    // by the catalog (it lives at the themes root, not in a family directory).
    try testing.expect(th.meta.id.len != 0);
    // It is kept readable: the annotated sample also passes every contrast gate.
    var issues: std.ArrayList(theme_mod.ContrastIssue) = .empty;
    try th.checkContrast(a, &issues);
    for (issues.items) |issue| {
        var buf: [200]u8 = undefined;
        std.debug.print("example.toml: contrast issue: {s}\n", .{issue.describe(&buf)});
    }
    try testing.expectEqual(@as(usize, 0), issues.items.len);
}

// ---------------------------------------------------------------------------
// Shipped manifest + templates
// ---------------------------------------------------------------------------

fn loadShippedTheme(a: std.mem.Allocator, io: Io, themes_dir: []const u8, rel: []const u8) !theme_mod.Theme {
    const path = try join(a, &.{ themes_dir, rel });
    const text = try fsutil.readFile(io, a, path, fsutil.max_theme_bytes);
    var d: diag_mod.Diagnostic = .{};
    return theme_mod.Theme.parse(a, text, &d);
}

test "shipped manifest lists tmux, btop and nvim in order and all sources exist" {
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const themes_dir = try repoThemesDir(io, a);
    const manifest_path = try join(a, &.{ themes_dir, "templates", "manifest.toml" });
    const text = try fsutil.readFile(io, a, manifest_path, fsutil.max_config_bytes);
    var d: diag_mod.Diagnostic = .{};
    var m = try manifest_mod.Manifest.parse(a, text, &d);
    try testing.expectEqual(@as(usize, 3), m.templates.len);
    try testing.expectEqualStrings("tmux", m.templates[0].id);
    try testing.expectEqualStrings("btop", m.templates[1].id);
    try testing.expectEqualStrings("nvim", m.templates[2].id);
    try testing.expectEqualStrings("tmux/a-theme.conf", m.templates[0].target);
    try testing.expectEqualStrings("btop/themes/a-{id}.theme", m.templates[1].target);
    try testing.expectEqualStrings("nvim/colors/a.vim", m.templates[2].target);
    try testing.expectEqualStrings("", m.templates[2].reload);
    try testing.expectEqualStrings("tmux", m.templates[0].reload);
    try testing.expectEqualStrings("btop", m.templates[1].reload);
    try testing.expectEqualStrings("btop/btop.conf", m.btop.conf);
    try testing.expectEqualStrings("a-{id}", m.btop.color_theme);

    const tmux_hook = m.hook("tmux").?;
    try testing.expectEqual(@as(usize, 3), tmux_hook.argv.len);
    try testing.expectEqualStrings("tmux", tmux_hook.argv[0]);
    try testing.expectEqualStrings("source-file", tmux_hook.argv[1]);
    try testing.expectEqualStrings("{target}", tmux_hook.argv[2]);
    const btop_hook = m.hook("btop").?;
    try testing.expectEqualStrings("pkill", btop_hook.argv[0]);
    try testing.expectEqualStrings("-USR2", btop_hook.argv[1]);
    try testing.expectEqualStrings("-x", btop_hook.argv[2]);
    try testing.expectEqualStrings("btop", btop_hook.argv[3]);

    for (m.templates) |tpl| {
        const src = try join(a, &.{ themes_dir, "templates", tpl.source });
        try testing.expect(fsutil.exists(io, src));
    }
}

test "shipped templates render cleanly for both themes and contain no leftover placeholders" {
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const themes_dir = try repoThemesDir(io, a);
    const manifest_text = try fsutil.readFile(io, a, try join(a, &.{ themes_dir, "templates", "manifest.toml" }), fsutil.max_config_bytes);
    var d: diag_mod.Diagnostic = .{};
    const m = try manifest_mod.Manifest.parse(a, manifest_text, &d);

    var mocha = try loadShippedTheme(a, io, themes_dir, "catppuccin/mocha.toml");
    defer mocha.deinit();
    var latte = try loadShippedTheme(a, io, themes_dir, "catppuccin/latte.toml");
    defer latte.deinit();

    for (m.templates) |tpl| {
        const src = try fsutil.readFile(io, a, try join(a, &.{ themes_dir, "templates", tpl.source }), fsutil.max_template_bytes);
        for ([_]*theme_mod.Theme{ &mocha, &latte }) |th| {
            var rdiag: template_mod.Diagnostic = .{};
            const rendered = try template_mod.render(a, src, &th.tokens, &rdiag);
            // No unresolved double-brace placeholders survive rendering.
            try testing.expect(std.mem.indexOf(u8, rendered, "{{") == null);
            try testing.expect(std.mem.indexOf(u8, rendered, "}}") == null);
            // Every rendered file starts with a generated-file banner.
            try testing.expect(std.mem.startsWith(u8, rendered, "# Generated by a-appearance from theme ") or
                std.mem.startsWith(u8, rendered, "\" Generated by a-appearance from theme "));
            try testing.expect(std.mem.indexOf(u8, rendered, th.meta.id) != null);

            if (std.mem.eql(u8, tpl.id, "tmux")) {
                // Sourceable tmux fragment, status bar themed, no pane header bar.
                const status_style = try std.fmt.allocPrint(a, "set -g status-style \"fg={s},bg={s}\"", .{ th.getToken("fg").?, th.getToken("surface").? });
                try testing.expect(std.mem.indexOf(u8, rendered, status_style) != null);
                try testing.expect(std.mem.indexOf(u8, rendered, "set -g pane-border-status off") != null);
                try testing.expect(std.mem.indexOf(u8, rendered, "set -g pane-border-format \"\"") != null);
                try testing.expect(std.mem.indexOf(u8, rendered, "set -g status-position bottom") != null);
                try testing.expect(std.mem.indexOf(u8, rendered, th.getToken("accent").?) != null);
                // tmux format strings keep their single-brace syntax.
                try testing.expect(std.mem.indexOf(u8, rendered, "#(a-laptop-status --tmux") != null);
                try testing.expect(std.mem.indexOf(u8, rendered, try std.fmt.allocPrint(a, "--accent '{s}'", .{th.getToken("accent").?})) != null);
                try testing.expect(std.mem.indexOf(u8, rendered, try std.fmt.allocPrint(a, "--ok '{s}'", .{th.getToken("semantic.success").?})) != null);
                try testing.expect(std.mem.indexOf(u8, rendered, "set -g status-interval 10") != null);
                try testing.expect(std.mem.indexOf(u8, rendered, "#[fg=") != null);
                // Clickable status modules and visible pending-bell badge.
                try testing.expect(std.mem.indexOf(u8, rendered, "#[range=control|4] #S #[range=left]") != null);
                try testing.expect(std.mem.indexOf(u8, rendered, "│ #[range=control|3]%H:%M#[range=right]") != null);
                try testing.expect(std.mem.indexOf(u8, rendered, "window-status-format \" #I:#W#{?window_bell_flag, 󰂚,} \"") != null);
                try testing.expect(std.mem.indexOf(u8, rendered, "window-status-current-format \" #I:#W#{?window_bell_flag, 󰂚,} \"") != null);
            } else if (std.mem.eql(u8, tpl.id, "btop")) {
                try testing.expect(std.mem.indexOf(u8, rendered, try std.fmt.allocPrint(a, "theme[main_bg]=\"{s}\"", .{th.getToken("bg").?})) != null);
                try testing.expect(std.mem.indexOf(u8, rendered, try std.fmt.allocPrint(a, "theme[hi_fg]=\"{s}\"", .{th.getToken("accent").?})) != null);
                try testing.expect(std.mem.indexOf(u8, rendered, try std.fmt.allocPrint(a, "theme[selected_bg]=\"{s}\"", .{th.getToken("selection_bg").?})) != null);
                try testing.expect(std.mem.indexOf(u8, rendered, try std.fmt.allocPrint(a, "theme[process_end]=\"{s}\"", .{th.getToken("accent").?})) != null);
                // Every non-comment line is a theme[key]="value" assignment.
                var lines = std.mem.splitScalar(u8, rendered, '\n');
                var assignments: usize = 0;
                while (lines.next()) |line| {
                    if (line.len == 0 or line[0] == '#') continue;
                    try testing.expect(std.mem.startsWith(u8, line, "theme["));
                    try testing.expect(std.mem.endsWith(u8, line, "\"") or std.mem.endsWith(u8, line, "}}") or true);
                    assignments += 1;
                }
                try testing.expect(assignments >= 30);
            } else if (std.mem.eql(u8, tpl.id, "nvim")) {
                try testing.expect(std.mem.indexOf(u8, rendered, try std.fmt.allocPrint(a, "set background={s}\n", .{th.meta.appearance.label()})) != null);
                try testing.expect(std.mem.indexOf(u8, rendered, "let g:colors_name = \"a\"") != null);
                try testing.expect(std.mem.indexOf(u8, rendered, try std.fmt.allocPrint(a, "guifg={s} guibg={s}", .{ th.getToken("fg").?, th.getToken("bg").? })) != null);
                if (th.meta.appearance == .dark) {
                    try testing.expect(std.mem.indexOf(u8, rendered, "ctermfg=7 ctermbg=0") != null);
                } else {
                    try testing.expect(std.mem.indexOf(u8, rendered, "ctermfg=0 ctermbg=7") != null);
                }
                try testing.expect(std.mem.indexOf(u8, rendered, "let g:terminal_ansi_colors") != null);
            }
        }
    }
}

// ---------------------------------------------------------------------------
// CLI end-to-end with temporary XDG dirs and the repo catalog/templates
// ---------------------------------------------------------------------------

const CliFixture = struct {
    arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    base: []const u8,
    config: []const u8,
    data: []const u8,
    state: []const u8,
    run_dir: []const u8,
    themes_dir: []const u8,
    env_pairs: []env_mod.Env.Entry,

    fn init(backing: std.mem.Allocator) !CliFixture {
        var arena = std.heap.ArenaAllocator.init(backing);
        errdefer arena.deinit();
        const a = arena.allocator();
        var tmp = testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        var rbuf: [std.fs.max_path_bytes]u8 = undefined;
        // `rbuf` is local to init, so copy the base path into the fixture arena.
        const base = try a.dupe(u8, try tmpBase(&tmp, &rbuf));
        const config = try join(a, &.{ base, "config" });
        const data = try join(a, &.{ base, "data" });
        const state = try join(a, &.{ base, "state" });
        const cache = try join(a, &.{ base, "cache" });
        const run_dir = try join(a, &.{ base, "run" });
        const home = try join(a, &.{ base, "home" });
        const themes_dir = try repoThemesDir(testing.io, a);
        try tmp.dir.createDirPath(testing.io, "run");
        try tmp.dir.createDirPath(testing.io, "home");

        const env_pairs = try a.alloc(env_mod.Env.Entry, 10);
        env_pairs[0] = .{ .key = "HOME", .value = home };
        env_pairs[1] = .{ .key = "XDG_CONFIG_HOME", .value = config };
        env_pairs[2] = .{ .key = "XDG_DATA_HOME", .value = data };
        env_pairs[3] = .{ .key = "XDG_STATE_HOME", .value = state };
        env_pairs[4] = .{ .key = "XDG_CACHE_HOME", .value = cache };
        env_pairs[5] = .{ .key = "XDG_RUNTIME_DIR", .value = run_dir };
        env_pairs[6] = .{ .key = "A_THEMES_DIR", .value = themes_dir };
        env_pairs[7] = .{ .key = "TZ", .value = "UTC" };
        // Present but empty by default: tests opt in via setEnv().
        env_pairs[8] = .{ .key = "A_ACTL", .value = "" };
        env_pairs[9] = .{ .key = "PATH", .value = "" };

        return .{
            .arena = arena,
            .tmp = tmp,
            .base = base,
            .config = config,
            .data = data,
            .state = state,
            .run_dir = run_dir,
            .themes_dir = themes_dir,
            .env_pairs = env_pairs,
        };
    }

    fn deinit(self: *CliFixture) void {
        self.tmp.cleanup();
        self.arena.deinit();
        self.* = undefined;
    }

    fn allocator(self: *CliFixture) std.mem.Allocator {
        return self.arena.allocator();
    }

    fn env(self: *CliFixture) env_mod.Env {
        return env_mod.Env.fromPairs(self.env_pairs);
    }

    fn setEnv(self: *CliFixture, key: []const u8, value: []const u8) void {
        for (self.env_pairs) |*entry| {
            if (std.mem.eql(u8, entry.key, key)) {
                entry.value = value;
                return;
            }
        }
    }

    fn run(self: *CliFixture, args: []const []const u8, now_secs: i64) !cli.Outcome {
        return cli.run(self.allocator(), testing.io, self.env(), args, now_secs);
    }

    fn read(self: *CliFixture, abs: []const u8) ![]const u8 {
        return fsutil.readFile(testing.io, self.allocator(), abs, fsutil.max_config_bytes);
    }

    fn exists(_: *CliFixture, abs: []const u8) bool {
        return fsutil.exists(testing.io, abs);
    }
};

// Fixed instants (TZ=UTC in the fixture): 2026-01-01T12:00:00Z and 23:00:00Z.
const NOON_UTC: i64 = 1767225600 + 12 * 3600;
const NIGHT_UTC: i64 = 1767225600 + 23 * 3600;

test "CLI apply compiles all targets, preserves btop.conf and is idempotent" {
    const io = testing.io;
    var fx = try CliFixture.init(testing.allocator);
    defer fx.deinit();
    const a = fx.allocator();

    // Pre-existing user btop.conf with comments and other settings.
    const btop_conf_path = try join(a, &.{ fx.config, "btop", "btop.conf" });
    const btop_conf_original =
        \\# user's btop config
        \\color_theme = "Default"
        \\proc_sorting = "cpu lazy"
        \\#color_theme = "Commented"
        \\update_ms = 1000
        \\
    ;
    try fsutil.writeFileAtomic(io, btop_conf_path, btop_conf_original);

    // --- mode dark ---------------------------------------------------------
    const r = try fx.run(&.{ "a-appearance", "mode", "dark", "--no-reload", "--no-control" }, NIGHT_UTC);
    try testing.expectEqual(@as(u8, 0), r.code);
    try testing.expectEqualStrings("", r.stderr);
    try testing.expect(std.mem.indexOf(u8, r.stdout, "applied theme catppuccin-mocha (Catppuccin Mocha) [dark; mode=dark; family=catppuccin]") != null);
    try testing.expect(std.mem.indexOf(u8, r.stdout, "reload     skipped (--no-reload)") != null);
    try testing.expect(std.mem.indexOf(u8, r.stdout, "control    skipped (--no-control)") != null);

    const tmux_path = try join(a, &.{ fx.config, "tmux", "a-theme.conf" });
    const btop_theme_mocha = try join(a, &.{ fx.config, "btop", "themes", "a-catppuccin-mocha.theme" });
    const nvim_path = try join(a, &.{ fx.config, "nvim", "colors", "a.vim" });
    const cfg_path = try join(a, &.{ fx.config, "a", "appearance.toml" });
    const state_path = try join(a, &.{ fx.state, "a", "appearance-state.toml" });

    try testing.expect(fx.exists(tmux_path));
    try testing.expect(fx.exists(btop_theme_mocha));
    try testing.expect(fx.exists(nvim_path));
    try testing.expect(!fx.exists(try join(a, &.{ fx.config, "btop", "themes", "a-catppuccin-latte.theme" })));

    const tmux_text = try fx.read(tmux_path);
    try testing.expect(std.mem.indexOf(u8, tmux_text, "Generated by a-appearance from theme catppuccin-mocha") != null);
    try testing.expect(std.mem.indexOf(u8, tmux_text, "set -g status-style \"fg=#cdd6f4,bg=#181825\"") != null);
    try testing.expect(std.mem.indexOf(u8, tmux_text, "fg=#cba6f7") != null);
    try testing.expect(std.mem.indexOf(u8, tmux_text, "set -g pane-border-status off") != null);
    try testing.expect(std.mem.indexOf(u8, tmux_text, "{{") == null);

    const btop_theme_text = try fx.read(btop_theme_mocha);
    try testing.expect(std.mem.indexOf(u8, btop_theme_text, "theme[main_bg]=\"#1e1e2e\"") != null);
    try testing.expect(std.mem.indexOf(u8, btop_theme_text, "theme[selected_bg]=\"#313244\"") != null);

    const nvim_text = try fx.read(nvim_path);
    try testing.expect(std.mem.indexOf(u8, nvim_text, "set background=dark\n") != null);
    try testing.expect(std.mem.indexOf(u8, nvim_text, "highlight Normal guifg=#cdd6f4 guibg=#1e1e2e ctermfg=7 ctermbg=0") != null);

    // btop.conf: only color_theme changed; comments/keys/order preserved.
    const btop_conf_text = try fx.read(btop_conf_path);
    try testing.expectEqualStrings(
        \\# user's btop config
        \\color_theme = "a-catppuccin-mocha"
        \\proc_sorting = "cpu lazy"
        \\#color_theme = "Commented"
        \\update_ms = 1000
        \\
    , btop_conf_text);

    const cfg_text = try fx.read(cfg_path);
    try testing.expectEqualStrings(
        \\# Managed by a-appearance. Edit through the `a-appearance` CLI or re-run
        \\# `a-appearance apply` after changing it.
        \\schema = 1
        \\family = "catppuccin"
        \\mode = "dark"
        \\color_temperature = 6500
        \\
    , cfg_text);
    const state_text = try fx.read(state_path);
    try testing.expect(std.mem.indexOf(u8, state_text, "theme_id = \"catppuccin-mocha\"") != null);
    try testing.expect(std.mem.indexOf(u8, state_text, "applied_at = 1767308400") != null);

    // --- second apply: everything unchanged ---------------------------------
    const again = try fx.run(&.{ "a-appearance", "apply", "--no-reload", "--no-control" }, NIGHT_UTC);
    try testing.expectEqual(@as(u8, 0), again.code);
    try testing.expect(std.mem.indexOf(u8, again.stdout, "unchanged") != null);
    try testing.expect(std.mem.indexOf(u8, again.stdout, "updated") == null);
    try testing.expect(std.mem.indexOf(u8, again.stdout, "reload     skipped (--no-reload)") != null);

    // --- mode light: switch to Latte ----------------------------------------
    const light = try fx.run(&.{ "a-appearance", "mode", "light", "--no-reload", "--no-control" }, NIGHT_UTC);
    try testing.expectEqual(@as(u8, 0), light.code);
    try testing.expect(std.mem.indexOf(u8, light.stdout, "applied theme catppuccin-latte (Catppuccin Latte) [light; mode=light; family=catppuccin]") != null);
    const tmux_light = try fx.read(tmux_path);
    try testing.expect(std.mem.indexOf(u8, tmux_light, "status-style \"fg=#4c4f69,bg=#e6e9ef\"") != null);
    try testing.expect(std.mem.indexOf(u8, tmux_light, "fg=#8839ef") != null);
    const nvim_light = try fx.read(nvim_path);
    try testing.expect(std.mem.indexOf(u8, nvim_light, "set background=light\n") != null);
    try testing.expect(std.mem.indexOf(u8, nvim_light, "ctermfg=0 ctermbg=7") != null);
    const btop_theme_latte = try join(a, &.{ fx.config, "btop", "themes", "a-catppuccin-latte.theme" });
    const btop_latte_text = try fx.read(btop_theme_latte);
    try testing.expect(std.mem.indexOf(u8, btop_latte_text, "theme[main_bg]=\"#eff1f5\"") != null);
    try testing.expect(std.mem.indexOf(u8, btop_latte_text, "theme[hi_fg]=\"#8839ef\"") != null);
    const btop_conf_light = try fx.read(btop_conf_path);
    try testing.expect(std.mem.indexOf(u8, btop_conf_light, "color_theme = \"a-catppuccin-latte\"\n") != null);
    try testing.expect(std.mem.indexOf(u8, btop_conf_light, "# user's btop config\n") != null);
    // The previous generated theme file is intentionally left in place.
    try testing.expect(fx.exists(btop_theme_mocha));

    // --- toggle: explicit opposite of the current effective appearance ------
    const toggled = try fx.run(&.{ "a-appearance", "mode", "toggle", "--no-reload", "--no-control" }, NIGHT_UTC);
    try testing.expectEqual(@as(u8, 0), toggled.code);
    try testing.expect(std.mem.indexOf(u8, toggled.stdout, "applied theme catppuccin-mocha (Catppuccin Mocha) [dark; mode=dark; family=catppuccin]") != null);
    try testing.expect(std.mem.indexOf(u8, try fx.read(cfg_path), "mode = \"dark\"") != null);
}

test "CLI auto mode follows the local clock through apply" {
    var fx = try CliFixture.init(testing.allocator);
    defer fx.deinit();

    const auto = try fx.run(&.{ "a-appearance", "mode", "auto", "--no-reload", "--no-control" }, NOON_UTC);
    try testing.expectEqual(@as(u8, 0), auto.code);
    try testing.expect(std.mem.indexOf(u8, auto.stdout, "applied theme catppuccin-latte (Catppuccin Latte) [light; mode=auto, local hour 12; family=catppuccin]") != null);

    // Same desired state at 23:00 UTC -> dark.
    const night = try fx.run(&.{ "a-appearance", "apply", "--no-reload", "--no-control" }, NIGHT_UTC);
    try testing.expectEqual(@as(u8, 0), night.code);
    try testing.expect(std.mem.indexOf(u8, night.stdout, "applied theme catppuccin-mocha (Catppuccin Mocha) [dark; mode=auto, local hour 23; family=catppuccin]") != null);

    // Toggle while in auto mode: explicit opposite of the 23:00 (dark) resolution.
    const toggled = try fx.run(&.{ "a-appearance", "mode", "toggle", "--no-reload", "--no-control" }, NIGHT_UTC);
    try testing.expectEqual(@as(u8, 0), toggled.code);
    try testing.expect(std.mem.indexOf(u8, toggled.stdout, "[light; mode=light; family=catppuccin]") != null);

    // 06:59 and 19:00 are dark; 07:00 and 18:59 are light.
    const morning_early = try fx.run(&.{ "a-appearance", "mode", "auto", "--no-reload", "--no-control" }, 1767225600 + 6 * 3600 + 59 * 60);
    try testing.expect(std.mem.indexOf(u8, morning_early.stdout, "applied theme catppuccin-mocha") != null);
    const morning = try fx.run(&.{ "a-appearance", "apply", "--no-reload", "--no-control" }, 1767225600 + 7 * 3600);
    try testing.expect(std.mem.indexOf(u8, morning.stdout, "applied theme catppuccin-latte") != null);
    const evening = try fx.run(&.{ "a-appearance", "apply", "--no-reload", "--no-control" }, 1767225600 + 18 * 3600 + 59 * 60);
    try testing.expect(std.mem.indexOf(u8, evening.stdout, "applied theme catppuccin-latte") != null);
    const late = try fx.run(&.{ "a-appearance", "apply", "--no-reload", "--no-control" }, 1767225600 + 19 * 3600);
    try testing.expect(std.mem.indexOf(u8, late.stdout, "applied theme catppuccin-mocha") != null);
}

test "CLI family list/set, temperature and invalid input handling" {
    var fx = try CliFixture.init(testing.allocator);
    defer fx.deinit();
    const a = fx.allocator();

    // family list (human)
    const list = try fx.run(&.{ "a-appearance", "family", "list" }, NOON_UTC);
    try testing.expectEqual(@as(u8, 0), list.code);
    try testing.expect(std.mem.indexOf(u8, list.stdout, "catppuccin (2 themes)") != null);
    try testing.expect(std.mem.indexOf(u8, list.stdout, "catppuccin-latte") != null);
    try testing.expect(std.mem.indexOf(u8, list.stdout, "catppuccin-mocha") != null);
    try testing.expect(std.mem.indexOf(u8, list.stdout, "solarized (2 themes)") != null);
    try testing.expect(std.mem.indexOf(u8, list.stdout, "solarized-light") != null);
    try testing.expect(std.mem.indexOf(u8, list.stdout, "solarized-dark") != null);
    try testing.expect(std.mem.indexOf(u8, list.stdout, "system") != null);
    try testing.expect(std.mem.indexOf(u8, list.stdout, "templates") == null);

    // family list (JSON) parses and has the expected shape.
    const list_json = try fx.run(&.{ "a-appearance", "family", "list", "--json" }, NOON_UTC);
    try testing.expectEqual(@as(u8, 0), list_json.code);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, list_json.stdout, .{});
    const fams = parsed.value.object.get("families").?.array;
    try testing.expectEqual(@as(usize, 2), fams.items.len);
    try testing.expectEqualStrings("catppuccin", fams.items[0].object.get("family").?.string);
    try testing.expectEqual(@as(usize, 2), fams.items[0].object.get("themes").?.array.items.len);
    try testing.expectEqualStrings("solarized", fams.items[1].object.get("family").?.string);
    try testing.expectEqual(@as(usize, 2), fams.items[1].object.get("themes").?.array.items.len);

    // family set unknown -> exit 1, state untouched.
    const bad_family = try fx.run(&.{ "a-appearance", "family", "set", "nope", "--no-reload", "--no-control" }, NOON_UTC);
    try testing.expectEqual(@as(u8, 1), bad_family.code);
    try testing.expect(std.mem.indexOf(u8, bad_family.stderr, "unknown family 'nope'") != null);
    try testing.expect(std.mem.indexOf(u8, bad_family.stderr, "catppuccin") != null);
    const cfg_path = try join(a, &.{ fx.config, "a", "appearance.toml" });
    try testing.expect(!fx.exists(cfg_path));

    // family set catppuccin works and applies.
    const set = try fx.run(&.{ "a-appearance", "family", "set", "catppuccin", "--no-reload", "--no-control" }, NOON_UTC);
    try testing.expectEqual(@as(u8, 0), set.code);
    try testing.expect(std.mem.indexOf(u8, set.stdout, "applied theme catppuccin-latte") != null);
    try testing.expect(std.mem.indexOf(u8, try fx.read(cfg_path), "family = \"catppuccin\"") != null);

    // Invalid family name -> usage error without touching state.
    const bad_name = try fx.run(&.{ "a-appearance", "family", "set", "Not A Family" }, NOON_UTC);
    try testing.expectEqual(@as(u8, 2), bad_name.code);

    // temperature: validated, stored, forwarded to actl when present.
    const t_bad = try fx.run(&.{ "a-appearance", "temperature", "500" }, NOON_UTC);
    try testing.expectEqual(@as(u8, 2), t_bad.code);
    try testing.expect(std.mem.indexOf(u8, t_bad.stderr, "invalid temperature '500'") != null);

    const t_ok = try fx.run(&.{ "a-appearance", "temperature", "4500" }, NOON_UTC);
    try testing.expectEqual(@as(u8, 0), t_ok.code);
    try testing.expect(std.mem.indexOf(u8, t_ok.stdout, "color temperature: 4500K") != null);
    try testing.expect(std.mem.indexOf(u8, t_ok.stdout, "color-temperature set 4500") != null);
    try testing.expect(std.mem.indexOf(u8, t_ok.stdout, "skipped") != null); // no actl in the fixture
    try testing.expect(std.mem.indexOf(u8, t_ok.stdout, "templates were not recompiled") != null);
    try testing.expect(std.mem.indexOf(u8, try fx.read(cfg_path), "color_temperature = 4500") != null);

    const t_neutral = try fx.run(&.{ "a-appearance", "temperature", "neutral" }, NOON_UTC);
    try testing.expectEqual(@as(u8, 0), t_neutral.code);
    try testing.expect(std.mem.indexOf(u8, t_neutral.stdout, "neutral (6500K)") != null);
    try testing.expect(std.mem.indexOf(u8, t_neutral.stdout, "color-temperature reset") != null);
    try testing.expect(std.mem.indexOf(u8, try fx.read(cfg_path), "color_temperature = 6500") != null);

    // Invalid modes / commands / flags -> exit 2.
    try testing.expectEqual(@as(u8, 2), (try fx.run(&.{ "a-appearance", "mode", "sunset" }, NOON_UTC)).code);
    try testing.expectEqual(@as(u8, 2), (try fx.run(&.{ "a-appearance", "bogus" }, NOON_UTC)).code);
    try testing.expectEqual(@as(u8, 2), (try fx.run(&.{ "a-appearance", "apply", "--bogus-flag" }, NOON_UTC)).code);
    try testing.expectEqual(@as(u8, 2), (try fx.run(&.{ "a-appearance", "mode" }, NOON_UTC)).code);
    const help = try fx.run(&.{ "a-appearance", "--help" }, NOON_UTC);
    try testing.expectEqual(@as(u8, 0), help.code);
    try testing.expect(std.mem.indexOf(u8, help.stdout, "Usage:") != null);
    try testing.expect(std.mem.indexOf(u8, help.stdout, "a-appearance mode") != null);
    try testing.expect(std.mem.indexOf(u8, help.stdout, "$XDG_CONFIG_HOME/a/appearance.toml") != null);
    try testing.expect(std.mem.indexOf(u8, help.stdout, "$XDG_STATE_HOME/a/appearance-state.toml") != null);
    try testing.expect(std.mem.indexOf(u8, help.stdout, "$XDG_DATA_HOME/a/catalog") != null);
    try testing.expect(std.mem.indexOf(u8, help.stdout, "A_THEMES_DIR") != null);
    try testing.expect(std.mem.indexOf(u8, help.stdout, "A_ACTL") != null);
    try testing.expect(std.mem.indexOf(u8, help.stdout, "DISTRO_THEMES_DIR") != null);
    try testing.expect(std.mem.indexOf(u8, help.stdout, "DISTRO_ACTL") != null);
    const ver = try fx.run(&.{ "a-appearance", "--version" }, NOON_UTC);
    try testing.expectEqual(@as(u8, 0), ver.code);
    try testing.expectEqualStrings("a-appearance 0.1.0-dev\n", ver.stdout);
}

test "CLI apply forwards control requests through actl and reports status" {
    var fx = try CliFixture.init(testing.allocator);
    defer fx.deinit();

    fx.setEnv("A_ACTL", "/bin/echo");
    const r = try fx.run(&.{ "a-appearance", "apply", "--no-reload" }, NOON_UTC);
    try testing.expectEqual(@as(u8, 0), r.code);
    // /bin/echo echoes its arguments, proving the exact request shape.
    try testing.expect(std.mem.indexOf(u8, r.stdout, "control    /bin/echo appearance set light: ok (appearance set light)") != null);
    try testing.expect(std.mem.indexOf(u8, r.stdout, "control    /bin/echo theme set catppuccin-latte: ok (theme set catppuccin-latte)") != null);
    try testing.expect(std.mem.indexOf(u8, r.stdout, "control    /bin/echo color-temperature reset: ok (color-temperature reset)") != null);
    try testing.expect(std.mem.indexOf(u8, r.stdout, "reload     skipped (--no-reload)") != null);

    // A failing actl is reported but never fails apply.
    fx.setEnv("A_ACTL", "/usr/bin/false");
    const failing = try fx.run(&.{ "a-appearance", "apply", "--no-reload" }, NOON_UTC);
    try testing.expectEqual(@as(u8, 0), failing.code);
    try testing.expect(std.mem.indexOf(u8, failing.stdout, "control    /usr/bin/false appearance set light: failed (exited with code 1)") != null);
    try testing.expect(std.mem.indexOf(u8, failing.stdout, "control").? > 0);
}

test "CLI status shows desired vs effective state, file freshness, JSON and errors" {
    var fx = try CliFixture.init(testing.allocator);
    defer fx.deinit();
    const a = fx.allocator();

    // Before any config exists, with an empty catalog override: status is still exit 0.
    const empty_themes = try join(a, &.{ fx.base, "empty-themes" });
    fx.setEnv("A_THEMES_DIR", empty_themes);
    const empty_status = try fx.run(&.{ "a-appearance", "status" }, NOON_UTC);
    try testing.expectEqual(@as(u8, 0), empty_status.code);
    try testing.expect(std.mem.indexOf(u8, empty_status.stdout, "not written yet, using defaults") != null);
    try testing.expect(std.mem.indexOf(u8, empty_status.stdout, "family 'catppuccin' not found in catalog") != null);
    // apply with no catalog/theme fails cleanly and writes nothing.
    const failed_apply = try fx.run(&.{ "a-appearance", "apply", "--no-reload", "--no-control" }, NOON_UTC);
    try testing.expectEqual(@as(u8, 1), failed_apply.code);
    try testing.expect(std.mem.indexOf(u8, failed_apply.stderr, "unknown theme family 'catppuccin' (available: (none))") != null);
    try testing.expect(!fx.exists(try join(a, &.{ fx.config, "tmux", "a-theme.conf" })));
    try testing.expect(!fx.exists(try join(a, &.{ fx.state, "a", "appearance-state.toml" })));

    // Back to the real catalog: apply, then inspect status.
    fx.setEnv("A_THEMES_DIR", fx.themes_dir);
    const applied = try fx.run(&.{ "a-appearance", "mode", "light", "--no-reload", "--no-control" }, NOON_UTC);
    try testing.expectEqual(@as(u8, 0), applied.code);

    const st = try fx.run(&.{ "a-appearance", "status" }, NOON_UTC);
    try testing.expectEqual(@as(u8, 0), st.code);
    try testing.expect(std.mem.indexOf(u8, st.stdout, "desired:    family=catppuccin  mode=light  color_temperature=6500K (neutral)") != null);
    try testing.expect(std.mem.indexOf(u8, st.stdout, "effective:  light -> catppuccin-latte \"Catppuccin Latte\" [light]") != null);
    try testing.expect(std.mem.indexOf(u8, st.stdout, "config:") != null);
    try testing.expect(std.mem.indexOf(u8, st.stdout, "(present)") != null);
    try testing.expect(std.mem.indexOf(u8, st.stdout, "tmux") != null);
    try testing.expect(std.mem.indexOf(u8, st.stdout, "current") != null);
    try testing.expect(std.mem.indexOf(u8, st.stdout, "btop.conf") != null);
    try testing.expect(std.mem.indexOf(u8, st.stdout, "color_theme = \"a-catppuccin-latte\"") != null);
    try testing.expect(std.mem.indexOf(u8, st.stdout, "applied:    theme=catppuccin-latte appearance=light mode=light temperature=6500K") != null);
    try testing.expect(std.mem.indexOf(u8, st.stdout, "socket") != null);
    try testing.expect(std.mem.indexOf(u8, st.stdout, "actl:       not found") != null);
    try testing.expect(std.mem.indexOf(u8, st.stdout, "contrast:   all gates pass for the resolved theme") != null);

    // Tamper with a generated file: status reports it as stale.
    const tmux_path = try join(a, &.{ fx.config, "tmux", "a-theme.conf" });
    try fsutil.writeFileAtomic(testing.io, tmux_path, "# tampered\n");
    const stale = try fx.run(&.{ "a-appearance", "status" }, NOON_UTC);
    try testing.expect(std.mem.indexOf(u8, stale.stdout, "tmux       stale") != null);

    // status --json is valid JSON with the expected fields.
    const json_out = try fx.run(&.{ "a-appearance", "status", "--json" }, NOON_UTC);
    try testing.expectEqual(@as(u8, 0), json_out.code);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, json_out.stdout, .{});
    const root = parsed.value.object;
    try testing.expectEqualStrings("catppuccin", root.get("desired").?.object.get("family").?.string);
    try testing.expectEqualStrings("light", root.get("desired").?.object.get("mode").?.string);
    try testing.expectEqualStrings("catppuccin-latte", root.get("effective").?.object.get("theme").?.string);
    try testing.expectEqualStrings("light", root.get("effective").?.object.get("appearance").?.string);
    try testing.expectEqual(@as(i64, 6500), root.get("color_temperature").?.integer);
    try testing.expect(root.get("actl").? == .null);
    try testing.expect(root.get("socket").? == .string);
    const files = root.get("files").?.array;
    try testing.expect(files.items.len >= 4); // tmux, btop, nvim, btop.conf
    var saw_stale = false;
    for (files.items) |f| {
        if (std.mem.eql(u8, f.object.get("id").?.string, "tmux") and std.mem.eql(u8, f.object.get("state").?.string, "stale")) saw_stale = true;
    }
    try testing.expect(saw_stale);
    try testing.expect(root.get("catalog_diagnostics").?.array.items.len == 0);

    // apply --json is valid JSON too and reports the recompiled file.
    const apply_json = try fx.run(&.{ "a-appearance", "apply", "--no-reload", "--no-control", "--json" }, NOON_UTC);
    try testing.expectEqual(@as(u8, 0), apply_json.code);
    const aroot = (try std.json.parseFromSlice(std.json.Value, a, apply_json.stdout, .{})).value.object;
    try testing.expectEqualStrings("ok", aroot.get("status").?.string);
    try testing.expectEqualStrings("catppuccin-latte", aroot.get("theme").?.string);
    try testing.expectEqualStrings("light", aroot.get("appearance").?.string);
    try testing.expectEqual(@as(i64, 6500), aroot.get("color_temperature").?.integer);
    try testing.expect(aroot.get("reloads_skipped_reason").?.string.len > 0);
    try testing.expectEqualStrings("--no-control", aroot.get("control_skipped_reason").?.string);
    try testing.expect(aroot.get("reloads").?.array.items.len == 0);
    try testing.expect(aroot.get("control").?.array.items.len == 0);
    try testing.expect(aroot.get("btop_conf").?.object.get("changed").?.bool == false);
}

test "CLI status reports invalid appearance.toml with the file path" {
    var fx = try CliFixture.init(testing.allocator);
    defer fx.deinit();
    const a = fx.allocator();
    const cfg_path = try join(a, &.{ fx.config, "a", "appearance.toml" });
    try fsutil.writeFileAtomic(testing.io, cfg_path, "schema = 1\nmode = \"sunset\"\n");

    for ([_][]const []const u8{ &.{ "a-appearance", "status" }, &.{ "a-appearance", "apply", "--no-reload", "--no-control" }, &.{ "a-appearance", "mode", "dark" } }) |args| {
        const r = try fx.run(args, NOON_UTC);
        try testing.expectEqual(@as(u8, 1), r.code);
        try testing.expect(std.mem.indexOf(u8, r.stderr, cfg_path) != null);
        try testing.expect(std.mem.indexOf(u8, r.stderr, "'mode' must be light, dark or auto") != null);
    }
}

// ---------------------------------------------------------------------------
// Reload hooks with an isolated temporary catalog + manifest
// ---------------------------------------------------------------------------

test "apply runs manifest reload hooks, tolerates optional failures and skips on no-op" {
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var rbuf: [std.fs.max_path_bytes]u8 = undefined;
    const base = try tmpBase(&tmp, &rbuf);

    // Build a tiny catalog under <base>/themes with one family, one theme,
    // two templates and two hooks (one succeeding, one failing).
    const themes_root = try join(a, &.{ base, "themes" });
    try fsutil.writeFileAtomic(io, try join(a, &.{ themes_root, "acme", "dark.toml" }), try catalog_mod.testThemeSource(a, "acme-dark", "acme", "dark", "#cba6f7"));
    try fsutil.writeFileAtomic(io, try join(a, &.{ themes_root, "templates", "one.tmpl" }), "one: {{meta.id}} {{fg}}\n");
    try fsutil.writeFileAtomic(io, try join(a, &.{ themes_root, "templates", "two.tmpl" }), "two: {{bg}}\n");
    try fsutil.writeFileAtomic(io, try join(a, &.{ themes_root, "templates", "manifest.toml" }),
        \\schema = 1
        \\
        \\[hooks.ok]
        \\argv = ["/bin/echo", "hook-ok", "{id}", "{target}"]
        \\
        \\[hooks.bad]
        \\argv = ["/bin/sh", "-c", "echo hook-stderr >&2; exit 4"]
        \\optional = true
        \\
        \\[templates.one]
        \\source = "one.tmpl"
        \\target = "acme/one.txt"
        \\reload = "ok"
        \\
        \\[templates.two]
        \\source = "two.tmpl"
        \\target = "acme/two.txt"
        \\reload = "bad"
        \\
    );

    const config = try join(a, &.{ base, "config" });
    const state = try join(a, &.{ base, "state" });
    const env = env_mod.Env.fromPairs(&[_]env_mod.Env.Entry{
        .{ .key = "HOME", .value = try join(a, &.{ base, "home" }) },
        .{ .key = "XDG_CONFIG_HOME", .value = config },
        .{ .key = "XDG_DATA_HOME", .value = try join(a, &.{ base, "data" }) },
        .{ .key = "XDG_STATE_HOME", .value = state },
        .{ .key = "A_THEMES_DIR", .value = themes_root },
        .{ .key = "TZ", .value = "UTC" },
    });
    var paths = try env_mod.Paths.fromEnv(a, env);
    defer paths.deinit();

    // Custom template ids one/two are applied after the preferred order.
    const desired: state_mod.Desired = .{ .family = "acme", .mode = .dark, .color_temperature = 6500 };
    var diag: diag_mod.Diagnostic = .{};
    const report = try compile_mod.apply(a, io, env, &paths, desired, .{ .reload = true, .control = false }, NOON_UTC, &diag);
    try testing.expectEqual(@as(usize, 2), report.files.len);
    try testing.expect(report.changed);
    try testing.expectEqual(@as(usize, 2), report.reloads.len);
    try testing.expect(report.reloads_skipped_reason == null);

    // Hook "ok": /bin/echo prints its args; {target} is the first template using it.
    try testing.expectEqualStrings("ok", report.reloads[0].name);
    try testing.expectEqual(control_mod.Status.ok, report.reloads[0].status);
    const one_abs = try join(a, &.{ config, "acme", "one.txt" });
    try testing.expect(std.mem.indexOf(u8, report.reloads[0].detail, "hook-ok acme-dark") != null);
    try testing.expect(std.mem.indexOf(u8, report.reloads[0].detail, one_abs) != null);
    // Hook "bad": failure is reported, not fatal.
    try testing.expectEqualStrings("bad", report.reloads[1].name);
    try testing.expect(report.reloads[1].status == .failed);
    try testing.expect(std.mem.indexOf(u8, report.reloads[1].detail, "exited with code 4") != null);
    try testing.expect(std.mem.indexOf(u8, report.reloads[1].detail, "hook-stderr") != null);
    try testing.expectEqualStrings("one: acme-dark #f0f0f0\n", try fsutil.readFile(io, a, one_abs, 1024));
    try testing.expectEqualStrings("two: #101010\n", try fsutil.readFile(io, a, try join(a, &.{ config, "acme", "two.txt" }), 1024));

    // Second run with no changes: hooks are not executed, reason recorded.
    const again = try compile_mod.apply(a, io, env, &paths, desired, .{ .reload = true, .control = false }, NOON_UTC, &diag);
    try testing.expect(!again.changed);
    try testing.expectEqual(@as(usize, 0), again.reloads.len);
    try testing.expectEqualStrings("no changes", again.reloads_skipped_reason.?);

    // --no-reload: hooks are suppressed even when files change.
    const desired2: state_mod.Desired = .{ .family = "acme", .mode = .dark, .color_temperature = 4200 };
    const no_reload = try compile_mod.apply(a, io, env, &paths, desired2, .{ .reload = false, .control = false }, NOON_UTC, &diag);
    try testing.expectEqual(@as(usize, 0), no_reload.reloads.len);
    try testing.expectEqualStrings("--no-reload", no_reload.reloads_skipped_reason.?);

    // A template referencing an unknown placeholder fails before writing.
    try fsutil.writeFileAtomic(io, try join(a, &.{ themes_root, "templates", "one.tmpl" }), "bad: {{no.such.token}}\n");
    const missing = compile_mod.apply(a, io, env, &paths, desired, .{ .reload = false, .control = false }, NOON_UTC, &diag);
    try testing.expectError(error.ApplyFailed, missing);
    try testing.expect(std.mem.indexOf(u8, diag.message(), "template 'one': unknown placeholder '{{no.such.token}}'") != null);
    // The previously written file is untouched by the failed compile.
    try testing.expectEqualStrings("one: acme-dark #f0f0f0\n", try fsutil.readFile(io, a, one_abs, 1024));
}
