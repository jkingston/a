//! Application orchestration for `a`: CLI dispatch, the headless one-frame
//! render path (libghostty-vt + CPU renderer), and — on Linux — the DRM/KMS
//! console loop in `drm_app.zig`.
//!
//! This file also owns the glue shared by the headless path and the console
//! app:
//!   * core theme -> renderer theme / VT default colours + 256-colour palette;
//!   * `vt.Terminal` options derived from config + theme + font metrics;
//!   * the libghostty-vt `Snapshot` -> `render.grid.Snapshot` adapter
//!     (`RenderScratch`): explicit per-cell field copy, resolved RGB colours,
//!     style flags, grapheme-cluster overlay, selection range and cursor.
//!
//! No `core/terminal.zig` (the old hand-rolled VT) is used on the live path.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core/config.zig");
const cli_mod = @import("cli.zig");
const Cli = cli_mod.Cli;
const core_theme = @import("core/theme.zig");
const pty_mod = @import("core/pty.zig");
const vt = @import("vt/root.zig");
const render = @import("render/render.zig");
const grid = render.grid;
const font_mod = @import("render/font.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const posix = std.posix;

/// Linux-only DRM console app. The comptime conditional import keeps
/// `drm_app.zig` (and its `c`, `c_deps`, `c_gles` imports) out of non-Linux
/// builds entirely.
const drm_app = if (builtin.os.tag == .linux) @import("drm_app.zig") else struct {};

pub const version = "0.1.0-dev";

/// Terminal identity advertised to programs (`TERM`, XTGETTCAP "TN").
pub const term_name = "xterm-a";

// ---------------------------------------------------------------------------
// Theme / colour adapters
// ---------------------------------------------------------------------------

fn toRgb(c: core_theme.Rgb) render.color.Rgb {
    return .{ .r = c.r, .g = c.g, .b = c.b };
}

fn toVtRgb(c: core_theme.Rgb) vt.Rgb {
    return .{ .r = c.r, .g = c.g, .b = c.b };
}

/// Build the renderer theme from a core theme. Palette indices 0..15 come from
/// `ansi`, 16..255 from the optional `palette256` (xterm defaults otherwise);
/// selection background is opaque, matching the core theme model.
pub fn renderTheme(th: *const core_theme.Theme) grid.Theme {
    var pal = render.color.Palette.default();
    for (0..16) |i| pal.set(@intCast(i), toRgb(th.ansi[i]));
    if (th.palette256) |p| {
        for (0..256) |i| pal.set(@intCast(i), toRgb(p[i]));
    }
    return .{
        .palette = pal,
        .foreground = toRgb(th.foreground),
        .background = toRgb(th.background),
        .cursor = toRgb(th.cursor),
        .selection_bg = .{
            .r = th.selection_background.r,
            .g = th.selection_background.g,
            .b = th.selection_background.b,
            .a = 160,
        },
        .selection_fg = toRgb(th.selection_foreground),
    };
}

/// Full 256-colour palette for libghostty-vt, using the same base as
/// `renderTheme` so VT-resolved cell colours and the renderer agree.
pub fn vtPalette(th: *const core_theme.Theme) [256]vt.Rgb {
    var pal = render.color.Palette.default();
    for (0..16) |i| pal.set(@intCast(i), toRgb(th.ansi[i]));
    if (th.palette256) |p| {
        for (0..256) |i| pal.set(@intCast(i), toRgb(p[i]));
    }
    var out: [256]vt.Rgb = undefined;
    for (0..256) |i| {
        const c = pal.get(@intCast(i));
        out[i] = .{ .r = c.r, .g = c.g, .b = c.b };
    }
    return out;
}

/// Load a theme by name. A missing file falls back to the matching built-in
/// theme (`a-dark`/`a-light`) or, for other names, the built-in theme for
/// `appearance`. Parse errors propagate.
pub fn loadTheme(
    io: Io,
    gpa: Allocator,
    environ: std.process.Environ,
    name: []const u8,
    appearance: core_theme.Appearance,
) !core_theme.Theme {
    return core_theme.load(io, gpa, environ, name) catch |err| switch (err) {
        error.ThemeNotFound => {
            if (std.mem.eql(u8, name, core_theme.default_dark_name)) return core_theme.builtin(gpa, .dark);
            if (std.mem.eql(u8, name, core_theme.default_light_name)) return core_theme.builtin(gpa, .light);
            return core_theme.builtin(gpa, appearance);
        },
        else => return err,
    };
}

// ---------------------------------------------------------------------------
// Terminal construction
// ---------------------------------------------------------------------------

pub fn terminalOptions(
    cols: u16,
    rows: u16,
    cell_w_px: u32,
    cell_h_px: u32,
    cfg: *const core.Config,
    th: *const core_theme.Theme,
    appearance: core_theme.Appearance,
    palette: *const [256]vt.Rgb,
) vt.Options {
    return .{
        .cols = cols,
        .rows = rows,
        .cell_width_px = cell_w_px,
        .cell_height_px = cell_h_px,
        .scrollback_limit = cfg.scrollback.limit,
        .foreground = toVtRgb(th.foreground),
        .background = toVtRgb(th.background),
        .cursor = toVtRgb(th.cursor),
        .palette = palette,
        .color_scheme = toVtScheme(appearance),
        .terminfo_name = term_name,
        .grapheme_clustering = true,
    };
}

pub fn toVtScheme(appearance: core_theme.Appearance) vt.ColorScheme {
    return switch (appearance) {
        .dark => .dark,
        .light => .light,
    };
}

/// Push the current theme colours/palette/appearance into a live terminal
/// (host defaults only; program OSC overrides stay in effect). The next
/// `updateRenderState` re-resolves cells without re-parsing.
pub fn applyTerminalTheme(
    term: *vt.Terminal,
    th: *const core_theme.Theme,
    palette: *const [256]vt.Rgb,
    appearance: core_theme.Appearance,
) !void {
    try term.setDefaultColors(.{
        .foreground = toVtRgb(th.foreground),
        .background = toVtRgb(th.background),
        .cursor = toVtRgb(th.cursor),
    });
    try term.setPalette(palette);
    // May queue an unsolicited `CSI ? 997` report when mode 2031 is on; the
    // caller drains responses to the PTY.
    try term.setColorScheme(toVtScheme(appearance));
}

/// Font configuration for the current CLI overrides + config. `size_override`
/// lets the console app apply interactive font zoom on top of the config.
pub fn loadConfiguredFont(gpa: Allocator, cli: *const Cli, cfg: *const core.Config, size_override: ?f32) !font_mod.Font {
    const font_cfg: font_mod.Config = .{
        .family = cli.font_family orelse cfg.font.family,
        .size_px = size_override orelse cli.font_size orelse cfg.font.size,
        .weight = cfg.font.weight,
        .use_system_fonts = cli.use_system_fonts,
    };
    return font_mod.Font.init(gpa, font_cfg);
}

// ---------------------------------------------------------------------------
// VT snapshot -> renderer snapshot
// ---------------------------------------------------------------------------

/// Result of one `RenderScratch.build` call. Slices borrow the scratch buffers
/// and the VT snapshot; they stay valid until the next build or capture.
pub const BuiltFrame = struct {
    snapshot: grid.Snapshot,
    selection: ?grid.Selection = null,
    cursor: ?grid.Cursor = null,
};

/// Reusable scratch space that converts a libghostty-vt `Snapshot` into the
/// renderer's `grid.Snapshot`.
pub const RenderScratch = struct {
    cells: std.ArrayList(grid.Cell) = .empty,
    overlay: std.ArrayList(?[]const u8) = .empty,

    pub fn deinit(self: *RenderScratch, gpa: Allocator) void {
        self.cells.deinit(gpa);
        self.overlay.deinit(gpa);
        self.* = .{};
    }

    /// Convert `snap` into renderer cells.
    ///
    /// VT cells already carry resolved RGB foreground/background (palette
    /// indices flattened, defaults filled in), so every renderer cell uses
    /// `.rgb`; theme changes re-resolve on the VT side and simply require a new
    /// capture. The renderer `Theme` still supplies the clear colour, selection
    /// tint and default cursor colour.
    ///
    /// `cursor_on` is the blink phase: a blinking cursor is hidden while false,
    /// a non-blinking cursor ignores it.
    ///
    /// Selection: VT marks selected cells; the renderer takes one linear
    /// `grid.Selection`, so the first/last selected cells (row-major) are used.
    pub fn build(self: *RenderScratch, gpa: Allocator, snap: *const vt.Snapshot, cursor_on: bool) !BuiltFrame {
        const cols: usize = snap.cols;
        const rows: usize = snap.rows;
        if (cols == 0 or rows == 0) {
            return .{ .snapshot = .{ .cells = &.{}, .cols = 0, .rows = 0 } };
        }
        const total = cols * rows;
        try self.cells.resize(gpa, total);
        try self.overlay.resize(gpa, total);

        var first_sel: ?usize = null;
        var last_sel: usize = 0;
        for (0..rows) |y| {
            for (0..cols) |x| {
                const idx = y * cols + x;
                const src = snap.cellAt(@intCast(x), @intCast(y));
                const text = snap.text(src);

                var cp: u21 = ' ';
                var overlay: ?[]const u8 = null;
                if (text.len > 0) {
                    if (std.unicode.Utf8View.init(text)) |view| {
                        var it = view.iterator();
                        if (it.nextCodepoint()) |first| {
                            cp = first;
                            // Multi-codepoint clusters go through the overlay so
                            // the font shapes the complete cluster; single
                            // codepoints use the fast `cell.codepoint` path.
                            if (it.nextCodepoint() != null) overlay = text;
                        }
                    } else |_| {
                        cp = 0xFFFD;
                    }
                }

                const width: u2 = switch (src.wide) {
                    .narrow => 1,
                    .wide => 2,
                    .spacer_tail, .spacer_head => 0,
                };
                if (width == 0) cp = 0;

                self.cells.items[idx] = .{
                    .codepoint = cp,
                    .width = width,
                    .fg = .{ .rgb = .{ .r = src.fg.r, .g = src.fg.g, .b = src.fg.b } },
                    .bg = .{ .rgb = .{ .r = src.bg.r, .g = src.bg.g, .b = src.bg.b } },
                    .attrs = .{
                        .bold = src.flags.bold,
                        .italic = src.flags.italic,
                        .underline = src.underline != .none,
                        .strike = src.flags.strikethrough,
                        .dim = src.flags.faint,
                        .inverse = src.flags.inverse,
                        .blink = src.flags.blink,
                        .hidden = src.flags.invisible,
                    },
                };
                self.overlay.items[idx] = overlay;

                if (src.selected) {
                    if (first_sel == null) first_sel = idx;
                    last_sel = idx;
                }
            }
        }

        const selection: ?grid.Selection = if (first_sel) |first| blk: {
            const after = last_sel + 1;
            const end: grid.Position = if (after >= total)
                .{ .row = @intCast(rows), .col = 0 }
            else
                .{ .row = @intCast(after / cols), .col = @intCast(after % cols) };
            break :blk .{
                .start = .{ .row = @intCast(first / cols), .col = @intCast(first % cols) },
                .end = end,
            };
        } else null;

        const cur = snap.cursor;
        const cursor: ?grid.Cursor = if (cur.in_viewport and cur.visible) .{
            .row = cur.y,
            .col = cur.x,
            .style = switch (cur.style) {
                .bar => .bar,
                .underline => .underline,
                .block, .block_hollow => .block,
            },
            .visible = !cur.blinking or cursor_on,
            .color = if (snap.colors.cursor_explicit) .{ .rgb = .{
                .r = snap.colors.cursor.r,
                .g = snap.colors.cursor.g,
                .b = snap.colors.cursor.b,
            } } else null,
        } else null;

        return .{
            .snapshot = .{
                .cells = self.cells.items,
                .cols = @intCast(cols),
                .rows = @intCast(rows),
                .graphemes = self.overlay.items,
            },
            .selection = selection,
            .cursor = cursor,
        };
    }
};

// ---------------------------------------------------------------------------
// PTY I/O helpers
// ---------------------------------------------------------------------------
//
// NOTE: `core/pty.zig`'s `Pty.read` / `Pty.writeAll` decode raw Linux syscall
// results with `std.posix.errno`, which follows the libc `-1 + errno`
// convention whenever libc is linked (the DRM build links libc). On Linux that
// turns EAGAIN/EIO into a bogus success value and panics in `@intCast`.
// The app therefore performs PTY master reads/writes itself through libc,
// where `posix.read` and `std.c.write` + `posix.errno` agree. `Pty` is still
// used for spawn/resize/wait/signal.

/// Read from the PTY master. Returns 0 on EOF, `error.WouldBlock` when
/// nonblocking and empty, and `error.InputOutput` for Linux's EIO-on-close.
/// Write all bytes to the PTY master, waiting for POLLOUT on WouldBlock so
/// partial writes on a nonblocking master never drop input.

// ---------------------------------------------------------------------------
// Headless one-frame render
// ---------------------------------------------------------------------------

fn writePpm(io: Io, path: []const u8, frame: *const render.frame.Frame, scratch: Allocator) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(scratch);
    const header = try std.fmt.allocPrint(scratch, "P6\n{d} {d}\n255\n", .{ frame.width, frame.height });
    try out.appendSlice(scratch, header);
    try out.ensureUnusedCapacity(scratch, @as(usize, frame.width) * @as(usize, frame.height) * 3);
    for (frame.pixels) |px| {
        out.appendAssumeCapacity(@intCast((px >> 16) & 0xFF));
        out.appendAssumeCapacity(@intCast((px >> 8) & 0xFF));
        out.appendAssumeCapacity(@intCast(px & 0xFF));
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.items });
}

/// Headless mode: run the command in a PTY with no display, feed all output to
/// `vt.Terminal` (answering terminal queries on the PTY), wait for the child,
/// capture one snapshot and render it with the CPU renderer to a PPM file.
fn runHeadless(io: Io, gpa: Allocator, environ: std.process.Environ, cfg: *const core.Config, cli: *const Cli) !void {
    const dump_path = cli.dump_path orelse {
        try Io.File.stderr().writeStreamingAll(io, "a: --headless requires --dump <path.ppm>\n");
        std.process.exit(2);
    };
    const cols: u16 = @intCast(std.math.clamp(cli.cols, 1, 1000));
    const rows: u16 = @intCast(std.math.clamp(cli.rows, 1, 1000));

    var th = try loadTheme(io, gpa, environ, cli.theme_name orelse cfg.theme.dark, .dark);
    defer th.deinit();
    // Colour-scheme queries (`CSI ? 996 n`) follow the loaded theme.
    const appearance = th.appearance;
    var palette = vtPalette(&th);

    var font = try loadConfiguredFont(gpa, cli, cfg, null);
    defer font.deinit();
    const m = font.metrics;
    const cw_px: u32 = @max(1, @as(u32, @intFromFloat(@round(@max(m.cell_width, 1.0)))));
    const ch_px: u32 = @max(1, @as(u32, @intFromFloat(@round(@max(m.cell_height, 1.0)))));

    var term = try vt.Terminal.init(gpa, terminalOptions(cols, rows, cw_px, ch_px, cfg, &th, appearance, &palette));
    defer term.deinit();

    const default_argv = [_][]const u8{ "/bin/sh", "-c", "printf 'a\\n'" };
    const argv: []const []const u8 = if (cli.command.len > 0) cli.command else &default_argv;
    var pty = try pty_mod.spawn(gpa, environ, .{
        .argv = argv,
        .cols = cols,
        .rows = rows,
        .term = term_name,
    });
    defer pty.deinit();

    var buf: [8192]u8 = undefined;
    while (true) {
        const n = pty.read(&buf) catch |err| switch (err) {
            error.WouldBlock => break,
            else => return err,
        };
        if (n == 0) break;
        try term.feed(buf[0..n]);
        const responses = try term.takeResponses();
        defer gpa.free(responses);
        if (responses.len > 0) try pty.writeAll(responses);
    }
    _ = pty.wait() catch {};

    var vt_snap = vt.Snapshot.init(gpa);
    defer vt_snap.deinit();
    _ = try term.updateRenderState();
    try term.captureSnapshot(&vt_snap);

    var scratch: RenderScratch = .{};
    defer scratch.deinit(gpa);
    const built = try scratch.build(gpa, &vt_snap, true);

    const width: u32 = @intFromFloat(@ceil(@as(f32, @floatFromInt(cols)) * m.cell_width));
    const height: u32 = @intFromFloat(@ceil(@as(f32, @floatFromInt(rows)) * m.cell_height));
    var frame = try render.frame.Frame.init(gpa, width, height);
    defer frame.deinit(gpa);
    var atlas = try render.atlas.Atlas.initDefault(gpa);
    defer atlas.deinit();

    var rtheme = renderTheme(&th);
    frame.fill(rtheme.background);
    try grid.render(&frame, &built.snapshot, &font, &atlas, .{
        .theme = &rtheme,
        .cursor = built.cursor,
        .selection = built.selection,
    });
    try writePpm(io, dump_path, &frame, gpa);

    var out_buf: [256]u8 = undefined;
    const msg = try std.fmt.bufPrint(&out_buf, "a: rendered {d}x{d} cells ({d}x{d} px) to {s}\n", .{ cols, rows, width, height, dump_path });
    try Io.File.stdout().writeStreamingAll(io, msg);
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;

    var args: std.ArrayList([]const u8) = .empty;
    var it = init.minimal.args.iterate();
    _ = it.next();
    while (it.next()) |arg| try args.append(arena, arg);

    const cli = cli_mod.parseCli(args.items) catch {
        try Io.File.stderr().writeStreamingAll(io, "a: invalid arguments\n" ++ cli_mod.usage_text ++ "\n");
        std.process.exit(2);
    };
    if (cli.show_help) {
        try Io.File.stdout().writeStreamingAll(io, cli_mod.usage_text ++ "\n");
        return;
    }
    if (cli.show_version) {
        try Io.File.stdout().writeStreamingAll(io, "a " ++ version ++ "\n");
        return;
    }

    if (cli.dump_path != null or cli.backend == .headless) {
        var loaded = try core.load(io, arena, init.minimal.environ);
        defer loaded.deinit(arena);
        try runHeadless(io, arena, init.minimal.environ, &loaded.config, &cli);
        return;
    }

    if (builtin.os.tag == .linux) {
        // Linux-only module: imports the translated DRM/input/GLES bindings.
        // Not analyzed on other hosts.
        try drm_app.run(init, &cli);
        return;
    }
    try Io.File.stderr().writeStreamingAll(io, "a: DRM backend is only available on Linux (use --dump for headless)\n");
    std.process.exit(2);
}
