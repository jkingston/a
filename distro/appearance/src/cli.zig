//! Command line front end for `a-appearance`.
//!
//! `run` is pure with respect to process globals: it receives the environment
//! and the current time, returns captured stdout/stderr and an exit code, and
//! is unit-tested against temporary XDG directories.

const std = @import("std");
const Io = std.Io;
const version_mod = @import("version.zig");
const diag_mod = @import("diag.zig");
const env_mod = @import("env.zig");
const state_mod = @import("state.zig");
const theme_mod = @import("theme.zig");
const catalog_mod = @import("catalog.zig");
const template_mod = @import("template.zig");
const manifest_mod = @import("manifest.zig");
const btop_conf = @import("btop_conf.zig");
const clock = @import("clock.zig");
const control = @import("control.zig");
const compile_mod = @import("compile.zig");
const fsutil = @import("fsutil.zig");
const splash_mod = @import("splash.zig");

pub const version = version_mod.string;
pub const Diagnostic = diag_mod.Diagnostic;

pub const usage =
    \\a-appearance — theme, appearance and colour-temperature helper for `a`
    \\
    \\Usage:
    \\  a-appearance mode light|dark|auto|toggle [--no-reload] [--no-control] [--json]
    \\  a-appearance family list [--json]
    \\  a-appearance family set <family> [--no-reload] [--no-control] [--json]
    \\  a-appearance temperature <K|neutral>
    \\  a-appearance status [--json]
    \\  a-appearance apply [--no-reload] [--no-control] [--json]
    \\  a-appearance splash list
    \\  a-appearance splash render <out-dir>
    \\  a-appearance --help | --version
    \\
    \\State:
    \\  desired   $XDG_CONFIG_HOME/a/appearance.toml
    \\  applied   $XDG_STATE_HOME/a/appearance-state.toml
    \\  themes    $XDG_DATA_HOME/a/catalog, then $XDG_DATA_DIRS/*/a/catalog
    \\
    \\Commands:
    \\  mode        Set the appearance mode. `auto` follows the local clock
    \\              (light 07:00-19:00). `toggle` flips the currently effective
    \\              appearance explicitly.
    \\  family list List catalog families and themes (user overrides shadow
    \\              system themes with the same meta.id).
    \\  family set  Select a family and apply. Fails if the family is unknown.
    \\  temperature Set gamma colour temperature in Kelvin (1000-10000, "neutral"
    \\              = 6500 K). Stored and forwarded to the shell via `actl`; gamma
    \\              itself is applied by `a`. Templates are not recompiled.
    \\  status      Show desired vs effective state, generated files, control
    \\              socket and availability of `actl`.
    \\  apply       Compile templates and btop.conf for the desired state, write
    \\              applied state, reload running apps and notify the shell.
    \\  splash list List terminal-style Plymouth splash styles (prompt, bootlog, banner, minimal).
    \\  splash render OUT
    \\              Generate Plymouth script themes for every catalog theme and
    \\              style under OUT (themes/, a/ and catalog.tsv).
    \\
    \\Flags:
    \\  --no-reload   Do not run template reload hooks (tmux source-file, btop SIGUSR2).
    \\  --no-control  Do not send appearance/theme/color-temperature to the shell via actl.
    \\  --json        Machine-readable output (apply, status, family list).
    \\
    \\Environment:
    \\  XDG_CONFIG_HOME, XDG_DATA_HOME, XDG_DATA_DIRS, XDG_STATE_HOME, XDG_RUNTIME_DIR
    \\  A_THEMES_DIR        dev override for the theme catalog + templates directory
    \\  A_ACTL              path to the actl binary (default: search PATH)
    \\
;

pub const Outcome = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,
};

const Flags = struct {
    reload: bool = true,
    control: bool = true,
    json: bool = false,
};

const ParsedArgs = struct {
    flags: Flags = .{},
    positionals: []const []const u8 = &.{},
    error_message: ?[]const u8 = null,
};

fn parseArgs(a: std.mem.Allocator, args: []const []const u8) !ParsedArgs {
    var parsed: ParsedArgs = .{};
    var positionals: std.ArrayList([]const u8) = .empty;
    var i: usize = 1; // args[0] is the program name
    var flags_done = false;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!flags_done and std.mem.eql(u8, arg, "--")) {
            flags_done = true;
        } else if (!flags_done and std.mem.startsWith(u8, arg, "--")) {
            if (std.mem.eql(u8, arg, "--no-reload")) {
                parsed.flags.reload = false;
            } else if (std.mem.eql(u8, arg, "--no-control")) {
                parsed.flags.control = false;
            } else if (std.mem.eql(u8, arg, "--json")) {
                parsed.flags.json = true;
            } else if (std.mem.eql(u8, arg, "--help")) {
                try positionals.append(a, "--help-marker");
            } else if (std.mem.eql(u8, arg, "--version")) {
                try positionals.append(a, "--version-marker");
            } else {
                parsed.error_message = try std.fmt.allocPrint(a, "unknown option '{s}'", .{arg});
                return parsed;
            }
        } else if (!flags_done and arg.len > 1 and arg[0] == '-' and arg[1] != '-') {
            if (std.mem.eql(u8, arg, "-h")) {
                try positionals.append(a, "--help-marker");
            } else {
                parsed.error_message = try std.fmt.allocPrint(a, "unknown option '{s}'", .{arg});
                return parsed;
            }
        } else {
            try positionals.append(a, arg);
        }
    }
    parsed.positionals = try positionals.toOwnedSlice(a);
    return parsed;
}

fn finish(code: u8, out: *Io.Writer.Allocating, err: *Io.Writer.Allocating) !Outcome {
    return .{
        .code = code,
        .stdout = try out.toOwnedSlice(),
        .stderr = try err.toOwnedSlice(),
    };
}

const LoadedDesired = struct {
    desired: state_mod.Desired,
    existed: bool,
};

const LoadError = error{ StateLoad, OutOfMemory };

fn loadDesired(a: std.mem.Allocator, io: Io, paths: *const env_mod.Paths, diag: *Diagnostic) LoadError!LoadedDesired {
    const cfg_path = try paths.configFile(a);
    const text = fsutil.readFileIfExists(io, a, cfg_path, fsutil.max_config_bytes) catch |err| {
        diag.set(0, "cannot read {s}: {s}", .{ cfg_path, @errorName(err) });
        return error.StateLoad;
    };
    const raw = text orelse return .{ .desired = state_mod.defaultDesired(), .existed = false };
    var local: Diagnostic = .{};
    const desired = state_mod.parseDesired(a, raw, &local) catch |err| switch (err) {
        error.InvalidState => {
            if (local.line > 0) {
                diag.set(0, "{s}:{d}: {s}", .{ cfg_path, local.line, local.message() });
            } else {
                diag.set(0, "{s}: {s}", .{ cfg_path, local.message() });
            }
            return error.StateLoad;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    return .{ .desired = desired, .existed = true };
}

fn saveDesired(a: std.mem.Allocator, io: Io, paths: *const env_mod.Paths, desired: state_mod.Desired, out: *Io.Writer.Allocating, err_out: *Io.Writer.Allocating) !bool {
    const cfg_path = try paths.configFile(a);
    const text = try state_mod.renderDesired(a, desired);
    fsutil.writeFileAtomic(io, cfg_path, text) catch |err| {
        err_out.writer.print("a-appearance: cannot write {s}: {s}\n", .{ cfg_path, @errorName(err) }) catch {};
        return false;
    };
    _ = out;
    return true;
}

/// Entry point. `args` includes the program name at index 0.
pub fn run(
    allocator: std.mem.Allocator,
    io: Io,
    env: env_mod.Env,
    args: []const []const u8,
    now_secs: i64,
) !Outcome {
    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var err: Io.Writer.Allocating = .init(allocator);
    defer err.deinit();
    const a = allocator;

    const parsed = try parseArgs(a, args);
    if (parsed.error_message) |msg| {
        try err.writer.print("a-appearance: {s}\n\n{s}", .{ msg, usage });
        return finish(2, &out, &err);
    }

    // --help / --version anywhere, or no arguments at all.
    var want_help = false;
    var want_version = false;
    var pos_list: std.ArrayList([]const u8) = .empty;
    for (parsed.positionals) |p| {
        if (std.mem.eql(u8, p, "--help-marker")) {
            want_help = true;
        } else if (std.mem.eql(u8, p, "--version-marker")) {
            want_version = true;
        } else {
            try pos_list.append(a, p);
        }
    }
    if (want_help) {
        try out.writer.writeAll(usage);
        return finish(0, &out, &err);
    }
    if (want_version) {
        try out.writer.print("a-appearance {s}\n", .{version});
        return finish(0, &out, &err);
    }
    if (pos_list.items.len == 0) {
        try err.writer.writeAll(usage);
        return finish(2, &out, &err);
    }
    const pos = pos_list.items;

    const paths_result = env_mod.Paths.fromEnv(a, env);
    var paths = paths_result catch |e| switch (e) {
        error.MissingHome => {
            try err.writer.writeAll("a-appearance: HOME is unset and the XDG base directories are not all set\n");
            return finish(1, &out, &err);
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer paths.deinit();

    const cmd = pos[0];
    if (std.mem.eql(u8, cmd, "mode")) {
        if (pos.len != 2) return usageError(&out, &err);
        const arg = pos[1];
        var diag: Diagnostic = .{};
        const loaded = loadDesired(a, io, &paths, &diag) catch |e| switch (e) {
            error.StateLoad => return reportDiag(&out, &err, &diag),
            error.OutOfMemory => return error.OutOfMemory,
        };
        var desired = loaded.desired;
        if (std.mem.eql(u8, arg, "toggle")) {
            const hour = clock.localHour(io, a, now_secs, env.get("TZ"));
            const current_effective: theme_mod.Appearance = switch (desired.mode) {
                .light => .light,
                .dark => .dark,
                .auto => clock.autoAppearance(hour),
            };
            desired.mode = state_mod.Mode.toggledEffective(current_effective);
        } else {
            desired.mode = state_mod.Mode.parse(arg) orelse {
                try err.writer.print("a-appearance: invalid mode '{s}' (expected light, dark, auto or toggle)\n", .{arg});
                return finish(2, &out, &err);
            };
        }
        if (!try saveDesired(a, io, &paths, desired, &out, &err)) return finish(1, &out, &err);
        return applyAndPrint(a, io, env, &paths, desired, parsed.flags, now_secs, &out, &err);
    }

    if (std.mem.eql(u8, cmd, "family")) {
        if (pos.len < 2) return usageError(&out, &err);
        const sub = pos[1];
        if (std.mem.eql(u8, sub, "list")) {
            if (pos.len != 2) return usageError(&out, &err);
            return familyList(a, io, env, &paths, parsed.flags, &out, &err);
        }
        if (std.mem.eql(u8, sub, "set")) {
            if (pos.len != 3) return usageError(&out, &err);
            return familySet(a, io, env, &paths, pos[2], parsed.flags, now_secs, &out, &err);
        }
        return usageError(&out, &err);
    }

    if (std.mem.eql(u8, cmd, "temperature")) {
        if (pos.len != 2) return usageError(&out, &err);
        return setTemperature(a, io, env, &paths, pos[1], &out, &err);
    }

    if (std.mem.eql(u8, cmd, "status")) {
        if (pos.len != 1) return usageError(&out, &err);
        return status(a, io, env, &paths, parsed.flags, now_secs, &out, &err);
    }

    if (std.mem.eql(u8, cmd, "apply")) {
        if (pos.len != 1) return usageError(&out, &err);
        var diag: Diagnostic = .{};
        const loaded = loadDesired(a, io, &paths, &diag) catch |e| switch (e) {
            error.StateLoad => return reportDiag(&out, &err, &diag),
            error.OutOfMemory => return error.OutOfMemory,
        };
        return applyAndPrint(a, io, env, &paths, loaded.desired, parsed.flags, now_secs, &out, &err);
    }

    if (std.mem.eql(u8, cmd, "splash")) {
        if (pos.len == 2 and std.mem.eql(u8, pos[1], "list")) {
            try out.writer.writeAll("styles:");
            for (splash_mod.styles) |style| try out.writer.print(" {s}", .{style});
            try out.writer.print("\ndefault: {s} ({s}, {s})\n", .{ splash_mod.default_theme, splash_mod.default_source_id, splash_mod.default_style });
            return finish(0, &out, &err);
        }
        if (pos.len == 3 and std.mem.eql(u8, pos[1], "render")) {
            const result = splash_mod.renderAll(a, io, &paths, pos[2]) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.MissingColor => {
                    try err.writer.writeAll("a-appearance: a catalog theme is missing a required colour token\n");
                    return finish(1, &out, &err);
                },
                else => {
                    try err.writer.print("a-appearance: splash render failed: {s}\n", .{@errorName(e)});
                    return finish(1, &out, &err);
                },
            };
            try out.writer.print("generated {d} splash themes ({d} files) in {s}\n", .{ result.themes, result.files, pos[2] });
            return finish(0, &out, &err);
        }
        return usageError(&out, &err);
    }

    try err.writer.print("a-appearance: unknown command '{s}'\n\n{s}", .{ cmd, usage });
    return finish(2, &out, &err);
}

fn usageError(out: *Io.Writer.Allocating, err: *Io.Writer.Allocating) !Outcome {
    try err.writer.print("a-appearance: invalid arguments\n\n{s}", .{usage});
    return finish(2, out, err);
}

fn reportDiag(out: *Io.Writer.Allocating, err: *Io.Writer.Allocating, diag: *const Diagnostic) !Outcome {
    try err.writer.print("a-appearance: {s}\n", .{diag.message()});
    return finish(1, out, err);
}

// ---------------------------------------------------------------------------
// apply (+ mode / family set)
// ---------------------------------------------------------------------------

fn applyAndPrint(
    a: std.mem.Allocator,
    io: Io,
    env: env_mod.Env,
    paths: *const env_mod.Paths,
    desired: state_mod.Desired,
    flags: Flags,
    now_secs: i64,
    out: *Io.Writer.Allocating,
    err: *Io.Writer.Allocating,
) !Outcome {
    var diag: Diagnostic = .{};
    const report = compile_mod.apply(a, io, env, paths, desired, .{
        .reload = flags.reload,
        .control = flags.control,
    }, now_secs, &diag) catch |e| switch (e) {
        error.ApplyFailed => return reportDiag(out, err, &diag),
        error.OutOfMemory => return error.OutOfMemory,
    };
    if (flags.json) {
        try writeApplyJson(&out.writer, &report);
    } else {
        try writeApplyHuman(&out.writer, &report);
    }
    return finish(0, out, err);
}

fn actionLabel(changed: bool, bytes: usize) []const u8 {
    _ = bytes;
    return if (changed) "updated" else "unchanged";
}

fn writeApplyHuman(w: *Io.Writer, r: *const compile_mod.ApplyReport) !void {
    const how = if (r.auto_resolved) "auto" else r.mode.label();
    try w.print("applied theme {s} ({s}) [{s}; mode={s}", .{ r.theme_id, r.theme_name, r.effective.label(), how });
    if (r.auto_resolved) try w.print(", local hour {d}", .{r.local_hour});
    try w.print("; family={s}]\n", .{r.family});
    try w.print("  source     {s}\n", .{r.theme_path});
    for (r.files) |f| {
        try w.print("  {s:<10} {s} {s} ({d} bytes)\n", .{ f.id, f.abs_path, actionLabel(f.changed, f.bytes), f.bytes });
    }
    if (r.btop_conf) |b| {
        try w.print("  {s:<10} {s} {s} (color_theme = \"a-{s}\")\n", .{ "btop.conf", b.abs_path, actionLabel(b.changed, b.bytes), r.theme_id });
    }
    if (r.shell_theme) |f| {
        try w.print("  {s:<10} {s} {s} ({d} bytes)\n", .{ f.id, f.abs_path, actionLabel(f.changed, f.bytes), f.bytes });
    }
    for (r.reloads) |h| {
        try w.print("  reload     ", .{});
        for (h.argv, 0..) |arg, i| {
            if (i > 0) try w.writeByte(' ');
            try w.print("{s}", .{arg});
        }
        try w.print(": {s} ({s}){s}\n", .{ h.status.label(), h.detail, if (h.optional) "" else " [required]" });
    }
    if (r.reloads_skipped_reason) |reason| {
        try w.print("  reload     skipped ({s})\n", .{reason});
    }
    for (r.control) |c| {
        try w.print("  control    ", .{});
        for (c.argv, 0..) |arg, i| {
            if (i > 0) try w.writeByte(' ');
            try w.print("{s}", .{arg});
        }
        try w.print(": {s} ({s})\n", .{ c.status.label(), c.detail });
    }
    if (r.control_skipped_reason) |reason| {
        try w.print("  control    skipped ({s})\n", .{reason});
    }
    try w.print("  state      {s}\n", .{r.state_file});
    if (r.catalog_diagnostics.len > 0) {
        try w.print("  warnings   {d} catalog diagnostic(s):\n", .{r.catalog_diagnostics.len});
        for (r.catalog_diagnostics) |d| try w.print("             {s}\n", .{d});
    }
    if (r.contrast_issues.len > 0) {
        try w.print("  warnings   {d} contrast issue(s):\n", .{r.contrast_issues.len});
        for (r.contrast_issues) |issue| try w.print("             {s}\n", .{issue});
    }
}

fn writeArgvJson(w: *Io.Writer, argv: []const []const u8) !void {
    try w.writeByte('[');
    for (argv, 0..) |arg, i| {
        if (i > 0) try w.writeAll(", ");
        try jsonString(w, arg);
    }
    try w.writeByte(']');
}

fn writeFileJson(w: *Io.Writer, f: compile_mod.FileReport) !void {
    try w.writeAll("{\"id\": ");
    try jsonString(w, f.id);
    try w.writeAll(", \"path\": ");
    try jsonString(w, f.abs_path);
    try w.print(", \"bytes\": {d}, \"changed\": {s}}}", .{ f.bytes, if (f.changed) "true" else "false" });
}

fn writeApplyJson(w: *Io.Writer, r: *const compile_mod.ApplyReport) !void {
    try w.writeAll("{\n  \"status\": \"ok\",\n  \"family\": ");
    try jsonString(w, r.family);
    try w.writeAll(",\n  \"theme\": ");
    try jsonString(w, r.theme_id);
    try w.writeAll(",\n  \"theme_name\": ");
    try jsonString(w, r.theme_name);
    try w.writeAll(",\n  \"theme_path\": ");
    try jsonString(w, r.theme_path);
    try w.writeAll(",\n  \"mode\": ");
    try jsonString(w, r.mode.label());
    try w.writeAll(",\n  \"appearance\": ");
    try jsonString(w, r.effective.label());
    try w.print(",\n  \"auto_resolved\": {s}", .{if (r.auto_resolved) "true" else "false"});
    try w.print(",\n  \"local_hour\": {d}", .{r.local_hour});
    try w.print(",\n  \"color_temperature\": {d}", .{r.color_temperature});
    try w.print(",\n  \"changed\": {s}", .{if (r.changed) "true" else "false"});
    try w.print(",\n  \"applied_at\": {d}", .{r.applied_at});
    try w.writeAll(",\n  \"state_file\": ");
    try jsonString(w, r.state_file);

    try w.writeAll(",\n  \"files\": [");
    for (r.files, 0..) |f, i| {
        if (i > 0) try w.writeAll(", ");
        try writeFileJson(w, f);
    }
    try w.writeAll("],\n  \"btop_conf\": ");
    if (r.btop_conf) |b| try writeFileJson(w, b) else try w.writeAll("null");
    try w.writeAll(",\n  \"shell_theme\": ");
    if (r.shell_theme) |s| try writeFileJson(w, s) else try w.writeAll("null");

    try w.writeAll(",\n  \"reloads\": [");
    for (r.reloads, 0..) |h, i| {
        if (i > 0) try w.writeAll(", ");
        try w.writeAll("{\"name\": ");
        try jsonString(w, h.name);
        try w.writeAll(", \"argv\": ");
        try writeArgvJson(w, h.argv);
        try w.writeAll(", \"status\": ");
        try jsonString(w, h.status.label());
        try w.writeAll(", \"detail\": ");
        try jsonString(w, h.detail);
        try w.print(", \"optional\": {s}}}", .{if (h.optional) "true" else "false"});
    }
    try w.writeAll("],\n  \"reloads_skipped_reason\": ");
    if (r.reloads_skipped_reason) |s| try jsonString(w, s) else try w.writeAll("null");

    try w.writeAll(",\n  \"control\": [");
    for (r.control, 0..) |c, i| {
        if (i > 0) try w.writeAll(", ");
        try w.writeAll("{\"argv\": ");
        try writeArgvJson(w, c.argv);
        try w.writeAll(", \"status\": ");
        try jsonString(w, c.status.label());
        try w.writeAll(", \"detail\": ");
        try jsonString(w, c.detail);
        try w.writeByte('}');
    }
    try w.writeAll("],\n  \"control_skipped_reason\": ");
    if (r.control_skipped_reason) |s| try jsonString(w, s) else try w.writeAll("null");

    try w.writeAll(",\n  \"contrast_issues\": ");
    try jsonStringArray(w, r.contrast_issues);
    try w.writeAll(",\n  \"catalog_diagnostics\": ");
    try jsonStringArray(w, r.catalog_diagnostics);
    try w.writeAll("\n}\n");
}

// ---------------------------------------------------------------------------
// family list / family set
// ---------------------------------------------------------------------------

fn printCatalogDiagnostics(w: *Io.Writer, diagnostics: []const []const u8) !void {
    for (diagnostics) |d| try w.print("a-appearance: warning: {s}\n", .{d});
}

fn familyList(
    a: std.mem.Allocator,
    io: Io,
    env: env_mod.Env,
    paths: *const env_mod.Paths,
    flags: Flags,
    out: *Io.Writer.Allocating,
    err: *Io.Writer.Allocating,
) !Outcome {
    _ = env;
    var catalog = catalog_mod.Catalog.load(a, io, paths) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try err.writer.print("a-appearance: cannot load theme catalog: {s}\n", .{@errorName(e)});
            return finish(1, out, err);
        },
    };
    defer catalog.deinit();
    try printCatalogDiagnostics(&err.writer, catalog.diagnostics);

    if (flags.json) {
        try out.writer.writeAll("{\n  \"families\": [");
        if (catalog.families.len > 0) try out.writer.writeByte('\n');
        for (catalog.families, 0..) |family, fi| {
            if (fi > 0) try out.writer.writeAll(",\n");
            try out.writer.writeAll("    {\"family\": ");
            try jsonString(&out.writer, family);
            try out.writer.writeAll(", \"themes\": [");
            var first = true;
            for (catalog.entries) |entry| {
                if (!std.mem.eql(u8, entry.theme.meta.family, family)) continue;
                if (!first) try out.writer.writeAll(", ");
                first = false;
                try out.writer.writeAll("{\"id\": ");
                try jsonString(&out.writer, entry.theme.meta.id);
                try out.writer.writeAll(", \"name\": ");
                try jsonString(&out.writer, entry.theme.meta.name);
                try out.writer.writeAll(", \"appearance\": ");
                try jsonString(&out.writer, entry.theme.meta.appearance.label());
                try out.writer.writeAll(", \"origin\": ");
                try jsonString(&out.writer, entry.origin.label());
                try out.writer.writeAll("}");
            }
            try out.writer.writeAll("]}");
        }
        try out.writer.writeAll("\n  ]\n}\n");
        return finish(0, out, err);
    }

    if (catalog.families.len == 0) {
        try out.writer.writeAll("no themes found\n");
        try out.writer.print("searched: ", .{});
        const roots = try paths.catalogRoots(a);
        for (roots, 0..) |root, i| {
            if (i > 0) try out.writer.writeAll(", ");
            try out.writer.writeAll(root);
        }
        try out.writer.writeByte('\n');
        return finish(0, out, err);
    }
    for (catalog.families) |family| {
        var count: usize = 0;
        for (catalog.entries) |entry| {
            if (std.mem.eql(u8, entry.theme.meta.family, family)) count += 1;
        }
        try out.writer.print("{s} ({d} theme{s})\n", .{ family, count, if (count == 1) "" else "s" });
        for (catalog.entries) |entry| {
            if (!std.mem.eql(u8, entry.theme.meta.family, family)) continue;
            try out.writer.print("  {s:<24} {s:<6} {s:<24} {s}\n", .{
                entry.theme.meta.id,
                entry.theme.meta.appearance.label(),
                entry.theme.meta.name,
                entry.origin.label(),
            });
        }
    }
    return finish(0, out, err);
}

fn familySet(
    a: std.mem.Allocator,
    io: Io,
    env: env_mod.Env,
    paths: *const env_mod.Paths,
    family: []const u8,
    flags: Flags,
    now_secs: i64,
    out: *Io.Writer.Allocating,
    err: *Io.Writer.Allocating,
) !Outcome {
    if (!theme_mod.isSlug(family)) {
        try err.writer.print("a-appearance: invalid family name '{s}'\n", .{family});
        return finish(2, out, err);
    }
    var diag: Diagnostic = .{};
    const loaded = loadDesired(a, io, paths, &diag) catch |e| switch (e) {
        error.StateLoad => return reportDiag(out, err, &diag),
        error.OutOfMemory => return error.OutOfMemory,
    };

    var catalog = catalog_mod.Catalog.load(a, io, paths) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try err.writer.print("a-appearance: cannot load theme catalog: {s}\n", .{@errorName(e)});
            return finish(1, out, err);
        },
    };
    defer catalog.deinit();
    try printCatalogDiagnostics(&err.writer, catalog.diagnostics);
    if (!catalog.hasFamily(family)) {
        try err.writer.print("a-appearance: unknown family '{s}' (available:", .{family});
        if (catalog.families.len == 0) {
            try err.writer.writeAll(" none");
        } else {
            for (catalog.families) |f| try err.writer.print(" {s}", .{f});
        }
        try err.writer.writeAll(")\n");
        return finish(1, out, err);
    }

    var desired = loaded.desired;
    desired.family = try a.dupe(u8, family);
    if (!try saveDesired(a, io, paths, desired, out, err)) return finish(1, out, err);
    return applyAndPrint(a, io, env, paths, desired, flags, now_secs, out, err);
}

// ---------------------------------------------------------------------------
// temperature
// ---------------------------------------------------------------------------

fn setTemperature(
    a: std.mem.Allocator,
    io: Io,
    env: env_mod.Env,
    paths: *const env_mod.Paths,
    arg: []const u8,
    out: *Io.Writer.Allocating,
    err: *Io.Writer.Allocating,
) !Outcome {
    const kelvin = state_mod.parseTemperature(arg) orelse {
        try err.writer.print("a-appearance: invalid temperature '{s}' (expected 1000-10000, optional K suffix, or 'neutral')\n", .{arg});
        return finish(2, out, err);
    };
    var diag: Diagnostic = .{};
    const loaded = loadDesired(a, io, paths, &diag) catch |e| switch (e) {
        error.StateLoad => return reportDiag(out, err, &diag),
        error.OutOfMemory => return error.OutOfMemory,
    };
    var desired = loaded.desired;
    desired.color_temperature = kelvin;
    if (!try saveDesired(a, io, paths, desired, out, err)) return finish(1, out, err);

    const kelvin_text = try std.fmt.allocPrint(a, "{d}", .{kelvin});
    const req_args: []const []const u8 = if (kelvin == state_mod.NEUTRAL_KELVIN)
        &.{ "color-temperature", "reset" }
    else
        &.{ "color-temperature", "set", kelvin_text };
    const res = control.send(a, io, env, req_args);

    if (std.mem.eql(u8, arg, "neutral") or kelvin == state_mod.NEUTRAL_KELVIN) {
        try out.writer.print("color temperature: neutral ({d}K)\n", .{kelvin});
    } else {
        try out.writer.print("color temperature: {d}K\n", .{kelvin});
    }
    if (kelvin == state_mod.NEUTRAL_KELVIN) {
        try out.writer.print("  control: actl color-temperature reset: {s} ({s})\n", .{ res.status.label(), res.detail });
    } else {
        try out.writer.print("  control: actl color-temperature set {d}: {s} ({s})\n", .{ kelvin, res.status.label(), res.detail });
    }
    try out.writer.writeAll("  gamma LUT is applied by the shell; templates were not recompiled\n");
    return finish(0, out, err);
}

// ---------------------------------------------------------------------------
// status
// ---------------------------------------------------------------------------

const CheckState = enum {
    current,
    stale,
    missing,
    unavailable,

    fn label(self: CheckState) []const u8 {
        return switch (self) {
            .current => "current",
            .stale => "stale",
            .missing => "missing",
            .unavailable => "unavailable",
        };
    }
};

const FileCheck = struct {
    id: []const u8,
    path: []const u8,
    state: CheckState,
};

fn status(
    a: std.mem.Allocator,
    io: Io,
    env: env_mod.Env,
    paths: *const env_mod.Paths,
    flags: Flags,
    now_secs: i64,
    out: *Io.Writer.Allocating,
    err: *Io.Writer.Allocating,
) !Outcome {
    const cfg_path = try paths.configFile(a);
    const state_path = try paths.stateFile(a);
    var diag: Diagnostic = .{};
    const loaded = loadDesired(a, io, paths, &diag) catch |e| switch (e) {
        error.StateLoad => return reportDiag(out, err, &diag),
        error.OutOfMemory => return error.OutOfMemory,
    };
    const desired = loaded.desired;

    var catalog = catalog_mod.Catalog.load(a, io, paths) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try err.writer.print("a-appearance: cannot load theme catalog: {s}\n", .{@errorName(e)});
            return finish(1, out, err);
        },
    };
    defer catalog.deinit();
    try printCatalogDiagnostics(&err.writer, catalog.diagnostics);

    const hour = clock.localHour(io, a, now_secs, env.get("TZ"));
    const effective: theme_mod.Appearance = switch (desired.mode) {
        .light => .light,
        .dark => .dark,
        .auto => clock.autoAppearance(hour),
    };
    const entry = catalog.resolve(desired.family, effective);

    // Applied-state record (optional).
    const applied_text = fsutil.readFileIfExists(io, a, state_path, fsutil.max_config_bytes) catch null;
    var applied: ?state_mod.Applied = null;
    if (applied_text) |t| {
        var adiag: Diagnostic = .{};
        applied = state_mod.parseApplied(a, t, &adiag) catch null;
    }

    // Template freshness (best effort; requires a resolved theme + manifest).
    var checks: std.ArrayList(FileCheck) = .empty;
    var btop_value: ?[]const u8 = null;
    if (entry) |th_entry| {
        const th = &th_entry.theme;
        if (paths.templatesRoot(io, a) catch null) |templates_root| {
            var local: Diagnostic = .{};
            const manifest_path = try std.fs.path.join(a, &.{ templates_root, "manifest.toml" });
            const manifest_text = fsutil.readFileIfExists(io, a, manifest_path, fsutil.max_config_bytes) catch null;
            if (manifest_text) |mt| {
                if (manifest_mod.Manifest.parse(a, mt, &local)) |mval| {
                    var manifest = mval;
                    const base_vars = [_]manifest_mod.Var{
                        .{ .name = "config", .value = paths.config_home },
                        .{ .name = "data_home", .value = paths.data_home },
                        .{ .name = "state_home", .value = paths.state_home },
                        .{ .name = "id", .value = th.meta.id },
                    };
                    for (manifest.templates) |tpl| {
                        if (!tpl.enabled) continue;
                        var ed: manifest_mod.ExpandDiagnostic = .{};
                        const rel = manifest_mod.expand(a, tpl.target, &base_vars, &ed) catch {
                            try checks.append(a, .{ .id = tpl.id, .path = tpl.target, .state = .unavailable });
                            continue;
                        };
                        const abs = try std.fs.path.join(a, &.{ paths.config_home, rel });
                        const expected = blk: {
                            const src_path = std.fs.path.join(a, &.{ templates_root, tpl.source }) catch break :blk null;
                            const src = fsutil.readFile(io, a, src_path, fsutil.max_template_bytes) catch break :blk null;
                            var rdiag: template_mod.Diagnostic = .{};
                            break :blk template_mod.render(a, src, &th.tokens, &rdiag) catch null;
                        };
                        const existing = fsutil.readFileIfExists(io, a, abs, fsutil.max_config_bytes) catch null;
                        const state: CheckState = if (expected == null)
                            .unavailable
                        else if (existing) |old|
                            (if (std.mem.eql(u8, old, expected.?)) .current else .stale)
                        else
                            .missing;
                        try checks.append(a, .{ .id = tpl.id, .path = abs, .state = state });
                    }
                    if (manifest.template("btop")) |btp| {
                        if (btp.enabled) {
                            var ed1: manifest_mod.ExpandDiagnostic = .{};
                            if (manifest_mod.expand(a, manifest.btop.conf, &base_vars, &ed1)) |rel_conf| {
                                var ed2: manifest_mod.ExpandDiagnostic = .{};
                                if (manifest_mod.expand(a, manifest.btop.color_theme, &base_vars, &ed2)) |value| {
                                    btop_value = value;
                                    const abs_conf = try std.fs.path.join(a, &.{ paths.config_home, rel_conf });
                                    const existing = fsutil.readFileIfExists(io, a, abs_conf, fsutil.max_config_bytes) catch null;
                                    const state: CheckState = blk: {
                                        if (existing == null) break :blk .missing;
                                        const upd = btop_conf.setColorTheme(a, existing, value) catch break :blk .unavailable;
                                        break :blk if (upd.changed) .stale else .current;
                                    };
                                    try checks.append(a, .{ .id = "btop.conf", .path = abs_conf, .state = state });
                                } else |_| {}
                            } else |_| {}
                        }
                    }
                } else |_| {
                    try err.writer.print("a-appearance: warning: template manifest {s}: {s}\n", .{ manifest_path, local.message() });
                }
            }
        }
    }

    const sock = try paths.socketPath(a);
    const socket_present = if (sock) |s| blk: {
        const k = fsutil.kind(io, s) orelse break :blk false;
        break :blk k == .unix_domain_socket or k == .named_pipe or k == .file or k == .sym_link;
    } else false;
    const actl = control.locateActl(a, io, env);

    // Contrast + manifest diagnostics for the resolved theme.
    var issue_strings: std.ArrayList([]const u8) = .empty;
    if (entry) |th_entry| {
        var issues: std.ArrayList(theme_mod.ContrastIssue) = .empty;
        th_entry.theme.checkContrast(a, &issues) catch {};
        for (issues.items) |issue| {
            var buf: [200]u8 = undefined;
            try issue_strings.append(a, try a.dupe(u8, issue.describe(&buf)));
        }
    }

    if (flags.json) {
        try out.writer.writeAll("{\n  \"config_path\": ");
        try jsonString(&out.writer, cfg_path);
        try out.writer.print(",\n  \"configured\": {s}", .{if (loaded.existed) "true" else "false"});
        try out.writer.writeAll(",\n  \"desired\": {\"family\": ");
        try jsonString(&out.writer, desired.family);
        try out.writer.writeAll(", \"mode\": ");
        try jsonString(&out.writer, desired.mode.label());
        try out.writer.print(", \"color_temperature\": {d}}}", .{desired.color_temperature});
        try out.writer.writeAll(",\n  \"effective\": {\"appearance\": ");
        try jsonString(&out.writer, effective.label());
        try out.writer.print(", \"auto_resolved\": {s}, \"local_hour\": {d}, \"theme\": ", .{ if (desired.mode == .auto) "true" else "false", hour });
        if (entry) |e| try jsonString(&out.writer, e.theme.meta.id) else try out.writer.writeAll("null");
        try out.writer.writeAll(", \"theme_name\": ");
        if (entry) |e| try jsonString(&out.writer, e.theme.meta.name) else try out.writer.writeAll("null");
        try out.writer.writeAll(", \"theme_path\": ");
        if (entry) |e| try jsonString(&out.writer, e.path) else try out.writer.writeAll("null");
        try out.writer.writeByte('}');
        try out.writer.print(",\n  \"color_temperature\": {d}", .{desired.color_temperature});

        try out.writer.writeAll(",\n  \"applied\": ");
        if (applied) |ap| {
            try out.writer.writeAll("{\"theme\": ");
            try jsonString(&out.writer, ap.theme_id);
            try out.writer.writeAll(", \"appearance\": ");
            try jsonString(&out.writer, ap.appearance.label());
            try out.writer.print(", \"applied_at\": {d}}}", .{ap.applied_at});
        } else try out.writer.writeAll("null");

        try out.writer.writeAll(",\n  \"files\": [");
        for (checks.items, 0..) |c, i| {
            if (i > 0) try out.writer.writeAll(", ");
            try out.writer.writeAll("{\"id\": ");
            try jsonString(&out.writer, c.id);
            try out.writer.writeAll(", \"path\": ");
            try jsonString(&out.writer, c.path);
            try out.writer.writeAll(", \"state\": ");
            try jsonString(&out.writer, c.state.label());
            try out.writer.writeAll("}");
        }
        try out.writer.writeAll("],\n  \"state_path\": ");
        try jsonString(&out.writer, state_path);
        try out.writer.writeAll(",\n  \"socket\": ");
        if (sock) |s| try jsonString(&out.writer, s) else try out.writer.writeAll("null");
        try out.writer.print(",\n  \"socket_present\": {s}", .{if (socket_present) "true" else "false"});
        try out.writer.writeAll(",\n  \"actl\": ");
        if (actl) |p| try jsonString(&out.writer, p) else try out.writer.writeAll("null");
        try out.writer.writeAll(",\n  \"contrast_issues\": ");
        try jsonStringArray(&out.writer, issue_strings.items);
        try out.writer.writeAll(",\n  \"catalog_diagnostics\": ");
        try jsonStringArray(&out.writer, catalog.diagnostics);
        try out.writer.writeAll("\n}\n");
        return finish(0, out, err);
    }

    try out.writer.print("desired:    family={s}  mode={s}  color_temperature={d}K{s}\n", .{
        desired.family,
        desired.mode.label(),
        desired.color_temperature,
        if (desired.color_temperature == state_mod.NEUTRAL_KELVIN) " (neutral)" else "",
    });
    try out.writer.print("config:     {s} ({s})\n", .{ cfg_path, if (loaded.existed) "present" else "not written yet, using defaults" });
    if (entry) |e| {
        try out.writer.print("effective:  {s}", .{effective.label()});
        if (desired.mode == .auto) try out.writer.print(" (auto, local hour {d})", .{hour});
        try out.writer.print(" -> {s} \"{s}\" [{s}] from {s}\n", .{ e.theme.meta.id, e.theme.meta.name, e.theme.meta.appearance.label(), e.path });
    } else {
        if (!catalog.hasFamily(desired.family)) {
            try out.writer.print("effective:  {s}; family '{s}' not found in catalog\n", .{ effective.label(), desired.family });
        } else {
            try out.writer.print("effective:  {s}; family '{s}' has no theme with that appearance\n", .{ effective.label(), desired.family });
        }
    }
    if (checks.items.len > 0) {
        try out.writer.writeAll("files:\n");
        for (checks.items) |c| {
            try out.writer.print("  {s:<10} {s:<9} {s}", .{ c.id, c.state.label(), c.path });
            if (btop_value != null and std.mem.eql(u8, c.id, "btop.conf")) {
                try out.writer.print(" (color_theme = \"{s}\")", .{btop_value.?});
            }
            try out.writer.writeByte('\n');
        }
    }
    if (applied) |ap| {
        try out.writer.print("applied:    theme={s} appearance={s} mode={s} temperature={d}K at unix {d}\n", .{
            ap.theme_id, ap.appearance.label(), ap.mode.label(), ap.color_temperature, ap.applied_at,
        });
    } else {
        try out.writer.print("applied:    none ({s} absent or unreadable)\n", .{state_path});
    }
    if (sock) |s| {
        try out.writer.print("control:    socket {s} ({s})\n", .{ s, if (socket_present) "present" else "absent" });
    } else {
        try out.writer.writeAll("control:    socket unavailable (XDG_RUNTIME_DIR unset)\n");
    }
    try out.writer.print("actl:       {s}\n", .{actl orelse "not found (shell control requests will be skipped)"});
    if (issue_strings.items.len == 0) {
        try out.writer.writeAll("contrast:   all gates pass for the resolved theme\n");
    } else {
        try out.writer.print("contrast:   {d} issue(s):\n", .{issue_strings.items.len});
        for (issue_strings.items) |issue| try out.writer.print("            {s}\n", .{issue});
    }
    return finish(0, out, err);
}

// ---------------------------------------------------------------------------
// JSON helpers
// ---------------------------------------------------------------------------

fn jsonString(w: *Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => {
                if (c < 0x20) {
                    try w.print("\\u{x:0>4}", .{c});
                } else {
                    try w.writeByte(c);
                }
            },
        }
    }
    try w.writeByte('"');
}

fn jsonStringArray(w: *Io.Writer, items: []const []const u8) !void {
    try w.writeByte('[');
    for (items, 0..) |item, i| {
        if (i > 0) try w.writeAll(", ");
        try jsonString(w, item);
    }
    try w.writeByte(']');
}
