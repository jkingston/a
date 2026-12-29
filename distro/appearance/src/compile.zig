//! Theme compiler / applier: resolves the effective theme, renders the
//! manifest templates into native XDG config locations with atomic writes,
//! updates btop.conf surgically, writes applied state and emits reload and
//! shell-control requests. See distro/themes/schema.md sections 4-5.

const std = @import("std");
const Io = std.Io;
const diag_mod = @import("diag.zig");
const env_mod = @import("env.zig");
const theme_mod = @import("theme.zig");
const catalog_mod = @import("catalog.zig");
const template_mod = @import("template.zig");
const manifest_mod = @import("manifest.zig");
const state_mod = @import("state.zig");
const btop_conf = @import("btop_conf.zig");
const clock = @import("clock.zig");
const control = @import("control.zig");
const shell_theme = @import("shell_theme.zig");
const fsutil = @import("fsutil.zig");

pub const Diagnostic = diag_mod.Diagnostic;

pub const Options = struct {
    /// Run live-reload hooks (tmux source-file, btop SIGUSR2) when outputs changed.
    reload: bool = true,
    /// Send appearance/theme/color-temperature requests through `actl` when available.
    control: bool = true,
};

pub const Error = error{ ApplyFailed, OutOfMemory };

pub const FileReport = struct {
    id: []const u8,
    rel_path: []const u8,
    abs_path: []const u8,
    bytes: usize,
    changed: bool,
};

pub const ReloadReport = struct {
    name: []const u8,
    argv: []const []const u8,
    status: control.Status,
    detail: []const u8,
    optional: bool,
};

pub const ControlReport = struct {
    argv: []const []const u8,
    status: control.Status,
    detail: []const u8,
};

pub const ApplyReport = struct {
    family: []const u8,
    theme_id: []const u8,
    theme_name: []const u8,
    theme_path: []const u8,
    mode: state_mod.Mode,
    effective: theme_mod.Appearance,
    auto_resolved: bool,
    local_hour: u8,
    color_temperature: u16,
    files: []FileReport,
    btop_conf: ?FileReport,
    /// Shell-renderable theme written to `$XDG_DATA_HOME/a/themes/<id>.toml`.
    shell_theme: ?FileReport,
    reloads: []ReloadReport,
    /// Why reload hooks did not run (null when they ran or there were none).
    reloads_skipped_reason: ?[]const u8,
    control: []ControlReport,
    /// Why control requests were not attempted (null when attempted).
    control_skipped_reason: ?[]const u8,
    changed: bool,
    applied_at: i64,
    state_file: []const u8,
    catalog_diagnostics: []const []const u8,
    contrast_issues: []const []const u8,
};

fn fail(diag: *Diagnostic, comptime fmt: []const u8, args: anytype) Error {
    diag.set(0, fmt, args);
    return error.ApplyFailed;
}

/// Compiles and applies `desired`. All returned strings are allocated with
/// `allocator` (an arena in the CLI). On failure `diag` carries the reason and
/// no generated file is modified for the failing step (validation of catalog,
/// theme and manifest happens before any write).
pub fn apply(
    allocator: std.mem.Allocator,
    io: Io,
    env: env_mod.Env,
    paths: *const env_mod.Paths,
    desired: state_mod.Desired,
    options: Options,
    now_secs: i64,
    diag: *Diagnostic,
) Error!ApplyReport {
    diag.clear();
    const a = allocator;

    const hour = clock.localHour(io, a, now_secs, env.get("TZ"));
    const effective: theme_mod.Appearance = switch (desired.mode) {
        .light => .light,
        .dark => .dark,
        .auto => clock.autoAppearance(hour),
    };

    // --- catalog + theme ----------------------------------------------------
    var catalog = catalog_mod.Catalog.load(a, io, paths) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(diag, "cannot load theme catalog: {s}", .{@errorName(err)}),
    };
    defer catalog.deinit();

    const entry = catalog.resolve(desired.family, effective) orelse {
        if (!catalog.hasFamily(desired.family)) {
            return fail(diag, "unknown theme family '{s}' (available: {s})", .{ desired.family, familyList(a, &catalog) });
        }
        return fail(diag, "family '{s}' has no theme with appearance '{s}'", .{ desired.family, effective.label() });
    };
    const th = &entry.theme;

    // --- manifest -----------------------------------------------------------
    const templates_root = (paths.templatesRoot(io, a) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    }) orelse {
        return fail(diag, "no templates/manifest.toml found under the theme catalog roots", .{});
    };
    const manifest_path = try std.fs.path.join(a, &.{ templates_root, "manifest.toml" });
    const manifest_text = (fsutil.readFileIfExists(io, a, manifest_path, fsutil.max_config_bytes) catch |err| {
        return fail(diag, "cannot read template manifest {s}: {s}", .{ manifest_path, @errorName(err) });
    }) orelse {
        return fail(diag, "template manifest not found: {s}", .{manifest_path});
    };
    var manifest = manifest_mod.Manifest.parse(a, manifest_text, diag) catch |err| switch (err) {
        error.InvalidManifest => return error.ApplyFailed,
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer manifest.deinit();

    // --- informational contrast check ---------------------------------------
    var issues: std.ArrayList(theme_mod.ContrastIssue) = .empty;
    th.checkContrast(a, &issues) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MissingToken => return fail(diag, "internal error: theme '{s}' is missing a contrast-checked token", .{th.meta.id}),
    };
    var issue_strings: std.ArrayList([]const u8) = .empty;
    for (issues.items) |issue| {
        var buf: [200]u8 = undefined;
        try issue_strings.append(a, try a.dupe(u8, issue.describe(&buf)));
    }

    // Pattern variables shared by targets, btop settings and hook argv.
    const base_vars = [_]manifest_mod.Var{
        .{ .name = "config", .value = paths.config_home },
        .{ .name = "data_home", .value = paths.data_home },
        .{ .name = "state_home", .value = paths.state_home },
        .{ .name = "id", .value = th.meta.id },
    };

    // --- render and atomically write templates ------------------------------
    var files: std.ArrayList(FileReport) = .empty;
    for (manifest.templates) |tpl| {
        if (!tpl.enabled) continue;

        const source_path = try std.fs.path.join(a, &.{ templates_root, tpl.source });
        const source = fsutil.readFile(io, a, source_path, fsutil.max_template_bytes) catch |err| {
            return fail(diag, "template '{s}': cannot read {s}: {s}", .{ tpl.id, source_path, @errorName(err) });
        };

        var rdiag: template_mod.Diagnostic = .{};
        const rendered = template_mod.render(a, source, &th.tokens, &rdiag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnknownPlaceholder => return fail(diag, "template '{s}': unknown placeholder '{{{{" ++ "{s}" ++ "}}}}'", .{ tpl.id, rdiag.placeholder }),
            error.UnclosedPlaceholder => return fail(diag, "template '{s}': {s} at byte {d}", .{ tpl.id, rdiag.message, rdiag.offset }),
        };

        var label_buf: [96]u8 = undefined;
        const label = std.fmt.bufPrint(&label_buf, "template '{s}' target", .{tpl.id}) catch "template target";
        const rel = try expandOrFail(a, tpl.target, &base_vars, label, diag);
        if (!manifest_mod.isSafeRelative(rel)) {
            return fail(diag, "template '{s}': target '{s}' escapes $XDG_CONFIG_HOME", .{ tpl.id, rel });
        }
        const abs = try std.fs.path.join(a, &.{ paths.config_home, rel });

        const existing = fsutil.readFileIfExists(io, a, abs, fsutil.max_config_bytes) catch |err| {
            return fail(diag, "cannot read existing {s}: {s}", .{ abs, @errorName(err) });
        };
        const changed = if (existing) |old| !std.mem.eql(u8, old, rendered) else true;
        if (changed) {
            fsutil.writeFileAtomic(io, abs, rendered) catch |err| {
                return fail(diag, "cannot write {s}: {s}", .{ abs, @errorName(err) });
            };
        }
        try files.append(a, .{
            .id = tpl.id,
            .rel_path = try a.dupe(u8, rel),
            .abs_path = try a.dupe(u8, abs),
            .bytes = rendered.len,
            .changed = changed,
        });
    }

    // --- btop.conf: surgical color_theme update -----------------------------
    var btop_report: ?FileReport = null;
    if (manifest.template("btop")) |btp| {
        if (btp.enabled and manifest.btop.conf.len > 0) {
            const rel_conf = try expandOrFail(a, manifest.btop.conf, &base_vars, "btop.conf path", diag);
            if (!manifest_mod.isSafeRelative(rel_conf)) {
                return fail(diag, "btop.conf path '{s}' escapes $XDG_CONFIG_HOME", .{rel_conf});
            }
            const abs_conf = try std.fs.path.join(a, &.{ paths.config_home, rel_conf });
            const theme_value = try expandOrFail(a, manifest.btop.color_theme, &base_vars, "btop color_theme", diag);
            const existing = fsutil.readFileIfExists(io, a, abs_conf, fsutil.max_config_bytes) catch |err| {
                return fail(diag, "cannot read {s}: {s}", .{ abs_conf, @errorName(err) });
            };
            const upd = btop_conf.setColorTheme(a, existing, theme_value) catch |err| switch (err) {
                error.InvalidThemeName => return fail(diag, "btop color_theme '{s}' contains invalid characters", .{theme_value}),
                error.OutOfMemory => return error.OutOfMemory,
            };
            if (upd.changed) {
                fsutil.writeFileAtomic(io, abs_conf, upd.text) catch |err| {
                    return fail(diag, "cannot write {s}: {s}", .{ abs_conf, @errorName(err) });
                };
            }
            btop_report = .{
                .id = "btop.conf",
                .rel_path = try a.dupe(u8, rel_conf),
                .abs_path = try a.dupe(u8, abs_conf),
                .bytes = upd.text.len,
                .changed = upd.changed,
            };
        }
    }

    // --- shell theme bridge ------------------------------------------------
    // Project the semantic theme into the flat schema `a` loads from
    // `$XDG_DATA_HOME/a/themes/<id>.toml`, so `actl theme set <id>` resolves
    // to a renderable palette. Root-level files in that directory are ignored
    // by the semantic catalog scanner (it only reads family directories).
    var shell_report: ?FileReport = null;
    {
        const abs_theme = try paths.shellThemeFile(a, th.meta.id);
        const rendered = shell_theme.renderToml(a, th) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return fail(diag, "cannot render shell theme: {s}", .{@errorName(err)}),
        };
        const existing = fsutil.readFileIfExists(io, a, abs_theme, fsutil.max_theme_bytes) catch |err| {
            return fail(diag, "cannot read shell theme {s}: {s}", .{ abs_theme, @errorName(err) });
        };
        const changed = if (existing) |old| !std.mem.eql(u8, old, rendered) else true;
        if (changed) {
            fsutil.writeFileAtomic(io, abs_theme, rendered) catch |err| {
                return fail(diag, "cannot write shell theme {s}: {s}", .{ abs_theme, @errorName(err) });
            };
        }
        shell_report = .{
            .id = "a-theme",
            .rel_path = try std.fmt.allocPrint(a, "a/themes/{s}.toml", .{th.meta.id}),
            .abs_path = abs_theme,
            .bytes = rendered.len,
            .changed = changed,
        };
    }

    var any_changed = false;
    for (files.items) |f| {
        if (f.changed) any_changed = true;
    }
    if (btop_report) |b| {
        if (b.changed) any_changed = true;
    }
    if (shell_report) |s| {
        if (s.changed) any_changed = true;
    }

    // --- live reload hooks ---------------------------------------------------
    var reloads: std.ArrayList(ReloadReport) = .empty;
    var reloads_skipped_reason: ?[]const u8 = null;
    if (!options.reload) {
        reloads_skipped_reason = "--no-reload";
    } else if (!any_changed) {
        reloads_skipped_reason = "no changes";
    } else {
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (manifest.templates) |tpl| {
            if (!tpl.enabled or tpl.reload.len == 0) continue;
            if (seen.contains(tpl.reload)) continue;
            try seen.put(a, tpl.reload, {});
            const hook = manifest.hook(tpl.reload) orelse continue; // validated by Manifest.parse

            var target_abs: []const u8 = "";
            for (files.items) |f| {
                if (std.mem.eql(u8, f.id, tpl.id)) {
                    target_abs = f.abs_path;
                    break;
                }
            }
            var hvars: std.ArrayList(manifest_mod.Var) = .empty;
            try hvars.appendSlice(a, &base_vars);
            try hvars.append(a, .{ .name = "target", .value = target_abs });
            var argv: std.ArrayList([]const u8) = .empty;
            for (hook.argv, 0..) |pattern, i| {
                var label_buf: [96]u8 = undefined;
                const label = std.fmt.bufPrint(&label_buf, "hook '{s}' argv[{d}]", .{ hook.name, i }) catch "hook argv";
                try argv.append(a, try expandOrFail(a, pattern, hvars.items, label, diag));
            }
            const res = control.runCapture(a, io, argv.items);
            try reloads.append(a, .{
                .name = hook.name,
                .argv = try argv.toOwnedSlice(a),
                .status = res.status,
                .detail = res.detail,
                .optional = hook.optional,
            });
        }
        if (reloads.items.len == 0) reloads_skipped_reason = "no reload hooks for enabled templates";
    }

    // --- shell control requests (best effort via actl) ----------------------
    var controls: std.ArrayList(ControlReport) = .empty;
    var control_skipped_reason: ?[]const u8 = null;
    if (!options.control) {
        control_skipped_reason = "--no-control";
    } else {
        const kelvin_text = try std.fmt.allocPrint(a, "{d}", .{desired.color_temperature});
        const temp_args: []const []const u8 = if (desired.color_temperature == state_mod.NEUTRAL_KELVIN)
            &.{ "color-temperature", "reset" }
        else
            &.{ "color-temperature", "set", kelvin_text };
        const requests = [_][]const []const u8{
            &.{ "appearance", "set", effective.label() },
            &.{ "theme", "set", th.meta.id },
            temp_args,
        };
        const actl_display = control.locateActl(a, io, env) orelse "actl";
        for (requests) |req| {
            const res = control.send(a, io, env, req);
            var argv_list: std.ArrayList([]const u8) = .empty;
            try argv_list.append(a, actl_display);
            try argv_list.appendSlice(a, req);
            try controls.append(a, .{
                .argv = try argv_list.toOwnedSlice(a),
                .status = res.status,
                .detail = res.detail,
            });
        }
    }

    // --- applied state ------------------------------------------------------
    const applied: state_mod.Applied = .{
        .theme_id = th.meta.id,
        .family = th.meta.family,
        .appearance = effective,
        .mode = desired.mode,
        .color_temperature = desired.color_temperature,
        .applied_at = now_secs,
    };
    const applied_text = try state_mod.renderApplied(a, applied);
    const state_file = try paths.stateFile(a);
    fsutil.writeFileAtomic(io, state_file, applied_text) catch |err| {
        return fail(diag, "cannot write state file {s}: {s}", .{ state_file, @errorName(err) });
    };

    // --- report (catalog arena dies at return, so copy its strings) ---------
    var diag_copies: std.ArrayList([]const u8) = .empty;
    for (catalog.diagnostics) |d| try diag_copies.append(a, try a.dupe(u8, d));

    return .{
        .family = try a.dupe(u8, th.meta.family),
        .theme_id = try a.dupe(u8, th.meta.id),
        .theme_name = try a.dupe(u8, th.meta.name),
        .theme_path = try a.dupe(u8, entry.path),
        .mode = desired.mode,
        .effective = effective,
        .auto_resolved = desired.mode == .auto,
        .local_hour = hour,
        .color_temperature = desired.color_temperature,
        .files = try files.toOwnedSlice(a),
        .btop_conf = btop_report,
        .shell_theme = shell_report,
        .reloads = try reloads.toOwnedSlice(a),
        .reloads_skipped_reason = reloads_skipped_reason,
        .control = try controls.toOwnedSlice(a),
        .control_skipped_reason = control_skipped_reason,
        .changed = any_changed,
        .applied_at = now_secs,
        .state_file = try a.dupe(u8, state_file),
        .catalog_diagnostics = try diag_copies.toOwnedSlice(a),
        .contrast_issues = try issue_strings.toOwnedSlice(a),
    };
}

fn expandOrFail(
    a: std.mem.Allocator,
    pattern: []const u8,
    vars: []const manifest_mod.Var,
    label: []const u8,
    diag: *Diagnostic,
) Error![]u8 {
    var ed: manifest_mod.ExpandDiagnostic = .{};
    return manifest_mod.expand(a, pattern, vars, &ed) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnknownVariable, error.UnclosedVariable => return fail(diag, "{s}: {s} '{s}' in '{s}'", .{ label, ed.message, ed.name, pattern }),
    };
}

fn familyList(a: std.mem.Allocator, catalog: *const catalog_mod.Catalog) []const u8 {
    if (catalog.families.len == 0) return "(none)";
    var out: std.ArrayList(u8) = .empty;
    for (catalog.families, 0..) |family, i| {
        if (i > 0) out.appendSlice(a, ", ") catch return "(unavailable)";
        out.appendSlice(a, family) catch return "(unavailable)";
    }
    return out.toOwnedSlice(a) catch "(unavailable)";
}
