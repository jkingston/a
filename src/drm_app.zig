//! Linux DRM/KMS console application loop for `a`.
//!
//! Imports the Linux-only platform/input modules (`c`, `c_deps`, `c_gles`), so
//! it is only referenced from `app.zig` behind a comptime Linux check and is
//! never analyzed on other hosts.
//!
//! Architecture
//! ------------
//!   * One heap-allocated `DrmApp` holds every resource; libseat, libinput and
//!     the control server callbacks receive a stable pointer to it.
//!   * Terminal state lives in `vt.Terminal` (libghostty-vt); a `vt.Snapshot`
//!     is converted each frame by `app.RenderScratch` into the shared
//!     renderer snapshot. Rendering is event-driven: PTY output, input,
//!     control requests, timers (cursor blink / key repeat / cursor hide /
//!     selection auto-scroll) mark the app dirty and one frame is presented.
//!   * Seat lifecycle (`session.Session` `.auto`): `onEnable` opens the first
//!     usable `/dev/dri/cardN`, modesets an `output.Output`, tries the GBM/EGL
//!     GLES3 presenter + `GlesRenderer` (primary) and falls back to the CPU
//!     `Frame` renderer + `Output.presentPixels` when EGL/GLES3 is unavailable.
//!     `onDisable` (VT switch) destroys the GL renderer, restores the CRTC via
//!     `output.deinit`, destroys the presenter and closes the seat device; the
//!     terminal, PTY, font, atlas and input contexts stay alive and are reused
//!     on the next enable.
//!   * Keyboard: libinput -> `input.keyboard.Keyboard` (xkb + compose) ->
//!     `vt.KeyEncoder` (Kitty keyboard / modifyOtherKeys / DECCKM aware), with
//!     a software autorepeat timer and config keybindings (copy/paste/font
//!     zoom). Mouse: `input.pointer.Pointer` routes reports (encoded by
//!     `vt.MouseEncoder`), local selection (mirrored into the VT selection),
//!     PRIMARY paste and local scrollback scrolling.
//!   * Control: `core.control.Server` is polled inline and serves one request
//!     per connection (`actl`). Gamma is a real CRTC LUT owned here and
//!     re-applied on every enable and colour-temperature change.

const std = @import("std");
const builtin = @import("builtin");
const app_mod = @import("app.zig");
const core = @import("core/config.zig");
const core_theme = @import("core/theme.zig");
const pty_mod = @import("core/pty.zig");
const ctl = @import("core/control.zig");
const vt = @import("vt/root.zig");
const render = @import("render/render.zig");
const grid = render.grid;
const render_list_mod = render.render_list;
const image_list_mod = render.image_list;
const font_mod = @import("render/font.zig");
const gles = @import("render/gles_renderer.zig");
const session = @import("platform/drm/session.zig");
const output = @import("platform/drm/output.zig");
const egl = @import("platform/drm/egl.zig");
const li = @import("input/libinput.zig");
const kb = @import("input/keyboard.zig");
const input_pointer = @import("input/pointer.zig");
const tp = @import("input/touchpad_config.zig");
const c_deps = @import("c_deps");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const posix = std.posix;
const Cli = @import("cli.zig").Cli;

comptime {
    if (builtin.os.tag != .linux) @compileError("drm_app.zig is Linux-only");
}

// ---------------------------------------------------------------------------
// Constants / small helpers
// ---------------------------------------------------------------------------

const blink_period_ms: u64 = 530;
const poll_interval_ms: i32 = 50;
const pointer_hide_after_ms: u32 = 1500;
const autoscroll_interval_ms: u64 = 50;
const image_cache_grace_frames: u64 = 30;

/// Set from the signal handler; checked by the event loop.
var g_stop = std.atomic.Value(bool).init(false);

fn onSignal(_: posix.SIG) callconv(.c) void {
    g_stop.store(true, .seq_cst);
}

fn installSignalHandlers() void {
    const act: posix.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(posix.SIG.TERM, &act, null);
    posix.sigaction(posix.SIG.INT, &act, null);
    posix.sigaction(posix.SIG.HUP, &act, null);
}

fn nowMs() u64 {
    var ts: posix.timespec = undefined;
    _ = posix.system.clock_gettime(posix.CLOCK.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

fn log(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("a: " ++ fmt ++ "\n", args);
}

/// Build the xkb keyboard from config; `null` means keyboard input is
/// unavailable (logged by the caller). Explicit config names fall back to
/// xkbcommon defaults when left empty.
fn initKeyboard(cfg: *const core.Config) ?kb.Keyboard {
    const kc = &cfg.keyboard;
    const use_names = kc.model.len > 0 or kc.layout.len > 0 or kc.variant.len > 0 or kc.options.len > 0;
    if (!use_names) {
        return kb.Keyboard.init(.{ .keymap = .environment, .compose = true }) catch |err| blk: {
            log("keyboard init failed ({s}); keyboard disabled", .{@errorName(err)});
            break :blk null;
        };
    }
    var model_buf: [160]u8 = undefined;
    var layout_buf: [160]u8 = undefined;
    var variant_buf: [160]u8 = undefined;
    var options_buf: [544]u8 = undefined;
    const model: ?[:0]const u8 = if (cfg.keyboard.model.len > 0)
        std.fmt.bufPrintSentinel(&model_buf, "{s}", .{cfg.keyboard.model}, 0) catch return null
    else
        null;
    const layout = std.fmt.bufPrintSentinel(
        &layout_buf,
        "{s}",
        .{if (kc.layout.len > 0) kc.layout else "us"},
        0,
    ) catch return null;
    const variant: ?[:0]const u8 = if (cfg.keyboard.variant.len > 0)
        std.fmt.bufPrintSentinel(&variant_buf, "{s}", .{cfg.keyboard.variant}, 0) catch return null
    else
        null;
    const options: ?[:0]const u8 = if (cfg.keyboard.options.len > 0)
        std.fmt.bufPrintSentinel(&options_buf, "{s}", .{cfg.keyboard.options}, 0) catch return null
    else
        null;
    return kb.Keyboard.init(.{
        .keymap = .{ .names = .{
            .model = model,
            .layout = layout,
            .variant = variant,
            .options = options,
        } },
        .compose = true,
    }) catch |err| blk: {
        log("keyboard init failed ({s}); keyboard disabled", .{@errorName(err)});
        break :blk null;
    };
}

fn clampKelvin(k: f64, g: *const core.GammaConfig) f64 {
    if (!std.math.isFinite(k)) return std.math.clamp(g.default, g.min, g.max);
    return std.math.clamp(k, g.min, g.max);
}

fn kelvinInt(k: f64) u32 {
    if (!std.math.isFinite(k) or k <= 0) return 0;
    return @intFromFloat(@round(k));
}

fn ghosttyKey(comptime name: []const u8) vt.Key {
    return @intCast(@field(vt.raw, "GHOSTTY_KEY_" ++ name));
}

fn isModifierKeysym(keysym: u32) bool {
    const k = c_deps;
    return switch (keysym) {
        k.XKB_KEY_Shift_L,
        k.XKB_KEY_Shift_R,
        k.XKB_KEY_Control_L,
        k.XKB_KEY_Control_R,
        k.XKB_KEY_Alt_L,
        k.XKB_KEY_Alt_R,
        k.XKB_KEY_Meta_L,
        k.XKB_KEY_Meta_R,
        k.XKB_KEY_Super_L,
        k.XKB_KEY_Super_R,
        k.XKB_KEY_Hyper_L,
        k.XKB_KEY_Hyper_R,
        k.XKB_KEY_Caps_Lock,
        k.XKB_KEY_Shift_Lock,
        k.XKB_KEY_Num_Lock,
        k.XKB_KEY_ISO_Level3_Shift,
        k.XKB_KEY_ISO_Level5_Shift,
        k.XKB_KEY_Mode_switch,
        => true,
        else => false,
    };
}

fn shiftedDigitKey(keysym: u32) vt.Key {
    const digit: vt.Key = switch (keysym) {
        '!' => 1,
        '@' => 2,
        '#' => 3,
        '$' => 4,
        '%' => 5,
        '^' => 6,
        '&' => 7,
        '*' => 8,
        '(' => 9,
        ')' => 0,
        else => 0,
    };
    return ghosttyKey("DIGIT_0") + digit;
}

/// Map an XKB keysym to libghostty-vt's logical key set. Shifted punctuation
/// maps to its base physical key (`!` -> DIGIT_1, `+` -> EQUAL, ...) so the VT
/// encoder can emit Kitty shifted alternates and legacy Ctrl sequences.
fn vtKeyFromKeysym(keysym: u32) vt.Key {
    const k = c_deps;
    if (keysym >= 'a' and keysym <= 'z') return ghosttyKey("A") + @as(vt.Key, @intCast(keysym - 'a'));
    if (keysym >= 'A' and keysym <= 'Z') return ghosttyKey("A") + @as(vt.Key, @intCast(keysym - 'A'));
    if (keysym >= '0' and keysym <= '9') return ghosttyKey("DIGIT_0") + @as(vt.Key, @intCast(keysym - '0'));
    if (keysym >= k.XKB_KEY_KP_0 and keysym <= k.XKB_KEY_KP_9) return ghosttyKey("NUMPAD_0") + @as(vt.Key, @intCast(keysym - k.XKB_KEY_KP_0));
    if (keysym >= k.XKB_KEY_F1 and keysym <= k.XKB_KEY_F24) return ghosttyKey("F1") + @as(vt.Key, @intCast(keysym - k.XKB_KEY_F1));

    return switch (keysym) {
        ' ' => ghosttyKey("SPACE"),
        '`', '~' => ghosttyKey("BACKQUOTE"),
        '\\', '|' => ghosttyKey("BACKSLASH"),
        '[', '{' => ghosttyKey("BRACKET_LEFT"),
        ']', '}' => ghosttyKey("BRACKET_RIGHT"),
        ',', '<' => ghosttyKey("COMMA"),
        '=', '+' => ghosttyKey("EQUAL"),
        '-', '_' => ghosttyKey("MINUS"),
        '.', '>' => ghosttyKey("PERIOD"),
        '\'', '"' => ghosttyKey("QUOTE"),
        ';', ':' => ghosttyKey("SEMICOLON"),
        '/', '?' => ghosttyKey("SLASH"),
        '!', '@', '#', '$', '%', '^', '&', '*', '(', ')' => shiftedDigitKey(keysym),

        k.XKB_KEY_BackSpace => ghosttyKey("BACKSPACE"),
        k.XKB_KEY_Tab, k.XKB_KEY_ISO_Left_Tab => ghosttyKey("TAB"),
        k.XKB_KEY_Return => ghosttyKey("ENTER"),
        k.XKB_KEY_Escape => ghosttyKey("ESCAPE"),
        k.XKB_KEY_Delete => ghosttyKey("DELETE"),
        k.XKB_KEY_Home => ghosttyKey("HOME"),
        k.XKB_KEY_End => ghosttyKey("END"),
        k.XKB_KEY_Insert => ghosttyKey("INSERT"),
        k.XKB_KEY_Page_Up => ghosttyKey("PAGE_UP"),
        k.XKB_KEY_Page_Down => ghosttyKey("PAGE_DOWN"),
        k.XKB_KEY_Left => ghosttyKey("ARROW_LEFT"),
        k.XKB_KEY_Right => ghosttyKey("ARROW_RIGHT"),
        k.XKB_KEY_Up => ghosttyKey("ARROW_UP"),
        k.XKB_KEY_Down => ghosttyKey("ARROW_DOWN"),
        k.XKB_KEY_Pause => ghosttyKey("PAUSE"),
        k.XKB_KEY_Scroll_Lock => ghosttyKey("SCROLL_LOCK"),
        k.XKB_KEY_Print, k.XKB_KEY_Sys_Req => ghosttyKey("PRINT_SCREEN"),
        k.XKB_KEY_Menu => ghosttyKey("CONTEXT_MENU"),
        k.XKB_KEY_Help => ghosttyKey("HELP"),
        k.XKB_KEY_Num_Lock => ghosttyKey("NUM_LOCK"),

        k.XKB_KEY_KP_Decimal => ghosttyKey("NUMPAD_DECIMAL"),
        k.XKB_KEY_KP_Divide => ghosttyKey("NUMPAD_DIVIDE"),
        k.XKB_KEY_KP_Multiply => ghosttyKey("NUMPAD_MULTIPLY"),
        k.XKB_KEY_KP_Subtract => ghosttyKey("NUMPAD_SUBTRACT"),
        k.XKB_KEY_KP_Add => ghosttyKey("NUMPAD_ADD"),
        k.XKB_KEY_KP_Enter => ghosttyKey("NUMPAD_ENTER"),
        k.XKB_KEY_KP_Equal => ghosttyKey("NUMPAD_EQUAL"),
        k.XKB_KEY_KP_Separator => ghosttyKey("NUMPAD_SEPARATOR"),
        // Keypad navigation keysyms (NumLock off) behave like cursor/edit keys.
        k.XKB_KEY_KP_Home => ghosttyKey("HOME"),
        k.XKB_KEY_KP_Left => ghosttyKey("ARROW_LEFT"),
        k.XKB_KEY_KP_Up => ghosttyKey("ARROW_UP"),
        k.XKB_KEY_KP_Right => ghosttyKey("ARROW_RIGHT"),
        k.XKB_KEY_KP_Down => ghosttyKey("ARROW_DOWN"),
        k.XKB_KEY_KP_Prior => ghosttyKey("PAGE_UP"),
        k.XKB_KEY_KP_Next => ghosttyKey("PAGE_DOWN"),
        k.XKB_KEY_KP_End => ghosttyKey("END"),
        k.XKB_KEY_KP_Insert => ghosttyKey("INSERT"),
        k.XKB_KEY_KP_Delete => ghosttyKey("DELETE"),

        k.XKB_KEY_Shift_L => ghosttyKey("SHIFT_LEFT"),
        k.XKB_KEY_Shift_R => ghosttyKey("SHIFT_RIGHT"),
        k.XKB_KEY_Control_L => ghosttyKey("CONTROL_LEFT"),
        k.XKB_KEY_Control_R => ghosttyKey("CONTROL_RIGHT"),
        k.XKB_KEY_Caps_Lock => ghosttyKey("CAPS_LOCK"),
        k.XKB_KEY_Alt_L => ghosttyKey("ALT_LEFT"),
        k.XKB_KEY_Alt_R, k.XKB_KEY_ISO_Level3_Shift => ghosttyKey("ALT_RIGHT"),
        k.XKB_KEY_Meta_L, k.XKB_KEY_Super_L, k.XKB_KEY_Hyper_L => ghosttyKey("META_LEFT"),
        k.XKB_KEY_Meta_R, k.XKB_KEY_Super_R, k.XKB_KEY_Hyper_R => ghosttyKey("META_RIGHT"),
        else => ghosttyKey("UNIDENTIFIED"),
    };
}

/// Text for the VT encoder, which applies modifiers itself. xkbcommon's
/// `xkb_state_key_get_utf8` applies the Control transformation (Ctrl+a -> 0x01),
/// so derive the unmodified text from the keysym instead and never pass C0
/// control bytes.
fn unmodifiedText(keysym: u32, xkb_text: []const u8, buf: *[16]u8) []const u8 {
    if (keysym != 0) {
        const n = c_deps.xkb_keysym_to_utf8(@intCast(keysym), buf, buf.len);
        if (n > 1) {
            const len: usize = @intCast(n - 1);
            if (len == 1 and (buf[0] < 0x20 or buf[0] == 0x7f)) return "";
            return buf[0..len];
        }
    }
    // Keysyms without a direct UTF-8 mapping: accept xkb's text only when it is
    // printable (no C0/DEL control bytes).
    if (xkb_text.len > 0 and xkb_text[0] >= 0x20 and xkb_text[0] != 0x7f) return xkb_text;
    return "";
}

/// Unshifted codepoint of the physical key (Kitty alternate/associated keys
/// and Caps Lock lowercasing in the VT encoder).
fn unshiftedCodepoint(keysym: u32, utf8: []const u8) u32 {
    const k = c_deps;
    if (keysym >= 'a' and keysym <= 'z') return keysym;
    if (keysym >= 'A' and keysym <= 'Z') return keysym + 32;
    if (keysym >= '0' and keysym <= '9') return keysym;
    switch (keysym) {
        '!' => return '1',
        '@' => return '2',
        '#' => return '3',
        '$' => return '4',
        '%' => return '5',
        '^' => return '6',
        '&' => return '7',
        '*' => return '8',
        '(' => return '9',
        ')' => return '0',
        '~' => return '`',
        '_' => return '-',
        '+' => return '=',
        '{' => return '[',
        '}' => return ']',
        '|' => return '\\',
        ':' => return ';',
        '"' => return '\'',
        '<' => return ',',
        '>' => return '.',
        '?' => return '/',
        else => {},
    }
    if (keysym >= k.XKB_KEY_KP_0 and keysym <= k.XKB_KEY_KP_9) return '0' + (keysym - k.XKB_KEY_KP_0);
    if (utf8.len > 0) {
        if (std.unicode.Utf8View.init(utf8)) |view| {
            var it = view.iterator();
            if (it.nextCodepoint()) |cp| {
                if (it.nextCodepoint() == null) return cp;
            }
        } else |_| {}
    }
    return 0;
}

fn toVtMods(m: kb.Modifiers) vt.Mods {
    return .{
        .shift = m.shift,
        .ctrl = m.ctrl,
        .alt = m.alt,
        .super = m.super,
        .caps_lock = m.caps_lock,
        .num_lock = m.num_lock,
    };
}

fn toPointerMods(m: kb.Modifiers) input_pointer.Modifiers {
    return .{ .shift = m.shift, .ctrl = m.ctrl, .alt = m.alt, .super = m.super };
}

fn reportMods(m: input_pointer.Modifiers) vt.Mods {
    return .{ .shift = m.shift, .ctrl = m.ctrl, .alt = m.alt, .super = m.super };
}

fn toTouchpadConfig(p: core.PointerConfig) tp.TouchpadConfig {
    return .{
        .enabled = p.enabled,
        .accel_profile = switch (p.accel_profile) {
            .adaptive => .adaptive,
            .flat => .flat,
        },
        .accel_speed = p.accel_speed,
        .tap_to_click = p.tap,
        .tap_drag = p.tap_drag,
        .natural_scroll = p.natural_scroll,
        .disable_while_typing = p.disable_while_typing,
        .click_method = switch (p.click_method) {
            .clickfinger => .clickfinger,
            .buttonareas => .buttonareas,
        },
        .scroll_method = switch (p.scroll_method) {
            .twofinger => .twofinger,
            .none => .none,
        },
        .scroll_multiplier = p.scroll_multiplier,
    };
}

fn toVtButton(b: input_pointer.Button) vt.MouseButton {
    return switch (b) {
        .left => .left,
        .middle => .middle,
        .right => .right,
        .side => .eight,
        .extra => .nine,
        .forward => .ten,
        .back => .eleven,
        .task => .unknown,
    };
}

// ---------------------------------------------------------------------------
// Keybinding chords
// ---------------------------------------------------------------------------

fn keyToken(keysym: u32, buf: []u8) ?[]const u8 {
    const k = c_deps;
    if (keysym >= 'a' and keysym <= 'z') return std.fmt.bufPrint(buf, "{c}", .{@as(u8, @intCast(keysym))}) catch null;
    if (keysym >= 'A' and keysym <= 'Z') return std.fmt.bufPrint(buf, "{c}", .{@as(u8, @intCast(keysym + 32))}) catch null;
    if (keysym >= '0' and keysym <= '9') return std.fmt.bufPrint(buf, "{c}", .{@as(u8, @intCast(keysym))}) catch null;
    const punct: ?[]const u8 = switch (keysym) {
        ' ' => "space",
        '`', '~' => "grave",
        '\\', '|' => "backslash",
        '[', '{' => "bracketleft",
        ']', '}' => "bracketright",
        ',', '<' => "comma",
        '=', '+' => "equal",
        '-', '_' => "minus",
        '.', '>' => "period",
        '\'', '"' => "quote",
        ';', ':' => "semicolon",
        '/', '?' => "slash",
        else => null,
    };
    if (punct) |p| return p;
    if (keysym >= k.XKB_KEY_F1 and keysym <= k.XKB_KEY_F12) {
        return std.fmt.bufPrint(buf, "f{d}", .{keysym - k.XKB_KEY_F1 + 1}) catch null;
    }
    return switch (keysym) {
        k.XKB_KEY_Tab, k.XKB_KEY_ISO_Left_Tab => "tab",
        k.XKB_KEY_Return => "enter",
        k.XKB_KEY_Escape => "escape",
        k.XKB_KEY_BackSpace => "backspace",
        k.XKB_KEY_Delete => "delete",
        k.XKB_KEY_Insert => "insert",
        k.XKB_KEY_Home => "home",
        k.XKB_KEY_End => "end",
        k.XKB_KEY_Page_Up => "pageup",
        k.XKB_KEY_Page_Down => "pagedown",
        k.XKB_KEY_Left => "left",
        k.XKB_KEY_Right => "right",
        k.XKB_KEY_Up => "up",
        k.XKB_KEY_Down => "down",
        else => null,
    };
}

/// Canonical chord text in the order `ctrl+shift+alt+super+<key>` (matching the
/// examples in `core/config.zig`: `ctrl+shift+c`, `ctrl+minus`, `ctrl+0`).
fn chordString(buf: []u8, mods: kb.Modifiers, keysym: u32) ?[]const u8 {
    var token_buf: [16]u8 = undefined;
    const token = keyToken(keysym, &token_buf) orelse return null;
    var len: usize = 0;
    const parts = [_]struct { on: bool, name: []const u8 }{
        .{ .on = mods.ctrl, .name = "ctrl" },
        .{ .on = mods.shift, .name = "shift" },
        .{ .on = mods.alt, .name = "alt" },
        .{ .on = mods.super, .name = "super" },
    };
    for (parts) |p| {
        if (!p.on) continue;
        if (len + p.name.len + 1 + token.len > buf.len) return null;
        @memcpy(buf[len..][0..p.name.len], p.name);
        len += p.name.len;
        buf[len] = '+';
        len += 1;
    }
    if (len + token.len > buf.len) return null;
    @memcpy(buf[len..][0..token.len], token);
    len += token.len;
    return buf[0..len];
}

// ---------------------------------------------------------------------------
// Software pointer overlay
// ---------------------------------------------------------------------------

fn appendPointerQuads(list: *render_list_mod.RenderList, pos: input_pointer.Point) void {
    if (!(pos.x >= 0 and pos.y >= 0) or !std.math.isFinite(pos.x) or !std.math.isFinite(pos.y)) return;
    const x: i32 = @intFromFloat(@round(pos.x));
    const y: i32 = @intFromFloat(@round(pos.y));
    const black = render.color.Rgb.black;
    const white = render.color.Rgb.white;
    // Dark outline, then a thin white crosshair.
    list.appendSolid(x - 7, y - 1, 15, 3, black);
    list.appendSolid(x - 1, y - 7, 3, 15, black);
    list.appendSolid(x - 6, y, 13, 1, white);
    list.appendSolid(x, y - 6, 1, 13, white);
}

fn drawPointerCpu(frame: *render.frame.Frame, pos: input_pointer.Point) void {
    if (!(pos.x >= 0 and pos.y >= 0) or !std.math.isFinite(pos.x) or !std.math.isFinite(pos.y)) return;
    const x: i32 = @intFromFloat(@round(pos.x));
    const y: i32 = @intFromFloat(@round(pos.y));
    const black = render.color.Rgb.black;
    const white = render.color.Rgb.white;
    frame.fillRect(x - 7, y - 1, 15, 3, black);
    frame.fillRect(x - 1, y - 7, 3, 15, black);
    frame.fillRect(x - 6, y, 13, 1, white);
    frame.fillRect(x, y - 6, 1, 13, white);
}

// ---------------------------------------------------------------------------
// App state
// ---------------------------------------------------------------------------

const Stats = struct {
    enables: u64 = 0,
    disables: u64 = 0,
    frames: u64 = 0,
    gpu_frames: u64 = 0,
    cpu_frames: u64 = 0,
    pty_bytes: u64 = 0,
    replies: u64 = 0,
    replies_bytes: u64 = 0,
    keys: u64 = 0,
    mouse_reports: u64 = 0,
    scrolls: u64 = 0,
    pastes: u64 = 0,
    control_requests: u64 = 0,
    /// Renderer counters for the most recent successfully rendered GPU frame.
    last_frame: ?gles.FrameStats = null,
};

const RepeatState = struct {
    code: u32,
    next_ms: u64,
    interval_ms: u64,
};

const ImageKey = struct {
    id: u32,
    generation: u64,
};

const CachedImage = struct {
    handle: u32,
    width: u32,
    height: u32,
    last_frame: u64,
};

/// Decoded straight-alpha RGBA pixels kept for the CPU fallback path. Stored
/// out-of-line so references in `cpu_image_refs` stay valid across hash-map
/// growth; entries are evicted together with their GPU counterparts.
const CachedCpuImage = struct {
    pixels: []u8,
    width: u32,
    height: u32,
    last_frame: u64,
};

const DrmApp = struct {
    gpa: Allocator,
    io: Io,
    environ: std.process.Environ,
    cli: *const Cli,

    // --- config / theme ---
    cfg: core.Config,
    cfg_path: ?[]u8,
    appearance: core_theme.Appearance,
    theme_name: []u8,
    core_theme: core_theme.Theme,
    rtheme: grid.Theme,
    vt_palette: [256]vt.Rgb,
    gamma_kelvin: f64,
    font_size_override: ?f32 = null,

    // --- terminal / PTY ---
    term: vt.Terminal,
    vt_snap: vt.Snapshot,
    pty: pty_mod.Pty,
    pty_eof: bool = false,
    child_exited: bool = false,
    exit_status: ?pty_mod.ExitStatus = null,

    // --- CPU-side render resources (survive VT switches) ---
    font: font_mod.Font,
    atlas: render.atlas.Atlas,
    scratch: app_mod.RenderScratch,
    render_list: render_list_mod.RenderList,
    image_list: image_list_mod.ImageList,
    image_cache: std.AutoHashMapUnmanaged(ImageKey, CachedImage) = .empty,
    /// CPU-fallback pixel cache keyed by `(image id, generation)`, plus the
    /// per-frame handle table (`texture` in the CPU `ImageList` is an index
    /// into this list).
    cpu_image_cache: std.AutoHashMapUnmanaged(ImageKey, *CachedCpuImage) = .empty,
    cpu_image_refs: std.ArrayListUnmanaged(image_list_mod.CpuImage) = .empty,
    image_frame: u64 = 0,
    cpu_frame: render.frame.Frame = undefined,
    cpu_frame_ready: bool = false,

    // --- GPU resources (per seat enable) ---
    presenter: egl.Presenter,
    gpu: ?gles.GlesRenderer = null,
    gpu_active: bool = false,

    // --- session / output (per seat enable) ---
    session: session.Session = undefined,
    session_ready: bool = false,
    device: session.DeviceHandle = .{},
    out: output.Output = undefined,
    out_ready: bool = false,
    active: bool = false,
    output_w: u32 = 0,
    output_h: u32 = 0,
    cols: u16 = 80,
    rows: u16 = 24,
    cell_w_px: u32 = 1,
    cell_h_px: u32 = 1,

    // --- input ---
    kbd: ?kb.Keyboard = null,
    input_ctx: ?li.Context = null,
    pointer: input_pointer.Pointer,
    pointer_mods: input_pointer.Modifiers = .{},
    key_enc: vt.KeyEncoder,
    mouse_enc: vt.MouseEncoder,
    consumed_keys: [512]bool = @splat(false),
    repeat_key: ?RepeatState = null,
    shown_pointer_cursor: bool = false,

    // --- timers / redraw ---
    dirty: bool = true,
    render_retry_ms: u64 = 0,
    held_dirty: bool = false,
    blink_on: bool = true,
    blink_next_ms: u64 = 0,
    autoscroll_next_ms: u64 = 0,
    last_autoscroll_ms: u64 = 0,

    // --- control ---
    server: ctl.Server = undefined,
    have_server: bool = false,
    stats: Stats = .{},

    // --- internal clipboard (Ctrl+Shift+C/V, PRIMARY) ---
    clipboard: std.ArrayList(u8) = .empty,
    primary: std.ArrayList(u8) = .empty,

    last_log_ms: u64 = 0,
    suppressed_logs: u64 = 0,

    // -----------------------------------------------------------------------
    // Construction / teardown
    // -----------------------------------------------------------------------

    fn create(
        gpa: Allocator,
        io: Io,
        environ: std.process.Environ,
        cli: *const Cli,
        loaded: core.Loaded,
    ) !*DrmApp {
        const app = try gpa.create(DrmApp);
        errdefer gpa.destroy(app);

        const appearance: core_theme.Appearance = .dark;
        const cfg = loaded.config;

        // Theme: CLI override, else the configured theme for the initial
        // appearance, else the built-in fallback.
        const wanted_theme = if (cli.theme_name) |n| n else switch (appearance) {
            .dark => cfg.theme.dark,
            .light => cfg.theme.light,
        };
        const theme_name = try gpa.dupe(u8, wanted_theme);
        errdefer gpa.free(theme_name);
        var core_th = try app_mod.loadTheme(io, gpa, environ, wanted_theme, appearance);
        errdefer core_th.deinit();

        var palette = app_mod.vtPalette(&core_th);
        const rtheme = app_mod.renderTheme(&core_th);

        var font = try app_mod.loadConfiguredFont(gpa, cli, &cfg, null);
        errdefer font.deinit();
        const fm = font.metrics;
        const cw_px: u32 = @max(1, @as(u32, @intFromFloat(@round(@max(fm.cell_width, 1.0)))));
        const ch_px: u32 = @max(1, @as(u32, @intFromFloat(@round(@max(fm.cell_height, 1.0)))));

        const cols0: u16 = 80;
        const rows0: u16 = 24;
        var term = try vt.Terminal.init(gpa, app_mod.terminalOptions(cols0, rows0, cw_px, ch_px, &cfg, &core_th, appearance, &palette));
        errdefer term.deinit();

        // `a -- command args...` overrides the configured shell; otherwise run
        // the configured shell (config.shell.command -> $SHELL -> /bin/sh).
        var owned_argv: ?[]const []const u8 = null;
        if (cli.command.len == 0) owned_argv = try cfg.shellArgv(gpa, environ);
        defer if (owned_argv) |a| core.Config.freeShellArgv(gpa, a);
        const argv: []const []const u8 = if (owned_argv) |a| a else cli.command;
        var pty = try pty_mod.spawn(gpa, environ, .{
            .argv = argv,
            .cols = cols0,
            .rows = rows0,
            .nonblocking = true,
            .term = app_mod.term_name,
        });
        errdefer pty.deinit();

        var atlas = try render.atlas.Atlas.initDefault(gpa);
        errdefer atlas.deinit();
        const render_list = render_list_mod.RenderList.init(gpa);
        var image_list = image_list_mod.ImageList.init(gpa);
        errdefer image_list.deinit();

        var kbd: ?kb.Keyboard = initKeyboard(&cfg);
        errdefer if (kbd) |*k| k.deinit();

        var input_ctx: ?li.Context = li.Context.init(.{
            .seat = "seat0",
            .touchpad = toTouchpadConfig(cfg.pointer),
            .apply_touchpad_config = cfg.pointer.enabled,
        }) catch |err| blk: {
            log("libinput init failed ({s}); pointer/keyboard input disabled", .{@errorName(err)});
            break :blk null;
        };
        errdefer if (input_ctx) |*ctx| ctx.deinit();

        var pointer = input_pointer.Pointer.init(.{
            .width = 1,
            .height = 1,
            .cell_width = @intCast(cw_px),
            .cell_height = @intCast(ch_px),
            .sensitivity = 1.0,
            .shift_override = true,
            .hide_on_typing_ms = pointer_hide_after_ms,
            .multi_click_ms = 500,
            .wheel = .{ .multiplier = 1.0, .detents_per_row = 1.0 },
            .autoscroll_zone_px = 16.0,
            .autoscroll_max_lines_per_sec = 20.0,
        });
        // The software pointer stays hidden until the first pointer motion.
        pointer.cursor.hide();

        var key_enc = try vt.KeyEncoder.init();
        errdefer key_enc.deinit();
        var mouse_enc = try vt.MouseEncoder.init();
        errdefer mouse_enc.deinit();

        var vt_snap = vt.Snapshot.init(gpa);
        errdefer vt_snap.deinit();

        var scratch: app_mod.RenderScratch = .{};
        errdefer scratch.deinit(gpa);

        const sock_path = try ctl.socketPath(gpa, environ);
        defer gpa.free(sock_path);
        var server_opt: ?ctl.Server = ctl.Server.start(io, gpa, sock_path, .{
            .ctx = app,
            .on_request = onRequest,
        }) catch |err| blk: {
            log("control socket unavailable ({s})", .{@errorName(err)});
            break :blk null;
        };
        errdefer if (server_opt) |*s| s.deinit();

        app.* = .{
            .gpa = gpa,
            .io = io,
            .environ = environ,
            .cli = cli,
            .cfg = cfg,
            .cfg_path = loaded.path,
            .appearance = appearance,
            .theme_name = theme_name,
            .core_theme = core_th,
            .rtheme = rtheme,
            .vt_palette = palette,
            .gamma_kelvin = clampKelvin(@floatCast(cfg.gamma.default), &cfg.gamma),
            .term = term,
            .vt_snap = vt_snap,
            .pty = pty,
            .font = font,
            .atlas = atlas,
            .scratch = scratch,
            .render_list = render_list,
            .image_list = image_list,
            .presenter = .{ .allocator = gpa },
            .input_ctx = input_ctx,
            .kbd = kbd,
            .pointer = pointer,
            .key_enc = key_enc,
            .mouse_enc = mouse_enc,
            .cols = cols0,
            .rows = rows0,
            .cell_w_px = cw_px,
            .cell_h_px = ch_px,
            .server = if (server_opt) |s| s else undefined,
            .have_server = server_opt != null,
        };
        return app;
    }

    fn destroy(self: *DrmApp) void {
        if (self.session_ready) {
            self.teardownSession();
            self.session.deinit();
            self.session_ready = false;
        }
        if (self.have_server) {
            self.server.deinit();
            self.have_server = false;
        }
        if (self.input_ctx) |*ctx| ctx.deinit();
        if (self.kbd) |*k| k.deinit();
        self.key_enc.deinit();
        self.mouse_enc.deinit();

        if (!self.child_exited) {
            self.pty.signal(posix.SIG.HUP);
            self.pty.signal(posix.SIG.TERM);
            _ = self.pty.tryWait() catch null;
        }
        self.pty.deinit();
        self.term.deinit();
        self.vt_snap.deinit();
        self.scratch.deinit(self.gpa);
        self.render_list.deinit();
        self.clearImageCache();
        self.image_list.deinit();
        self.image_cache.deinit(self.gpa);
        self.cpu_image_cache.deinit(self.gpa);
        self.cpu_image_refs.deinit(self.gpa);
        if (self.cpu_frame_ready) {
            self.cpu_frame.deinit(self.gpa);
            self.cpu_frame_ready = false;
        }
        self.font.deinit();
        self.atlas.deinit();
        self.clipboard.deinit(self.gpa);
        self.primary.deinit(self.gpa);
        self.core_theme.deinit();
        self.gpa.free(self.theme_name);
        if (self.cfg_path) |p| self.gpa.free(p);
        self.cfg.deinit();
        self.gpa.destroy(self);
    }

    // -----------------------------------------------------------------------
    // Logging
    // -----------------------------------------------------------------------

    fn logThrottled(self: *DrmApp, comptime fmt: []const u8, args: anytype) void {
        const now = nowMs();
        if (now -| self.last_log_ms < 1000) {
            self.suppressed_logs += 1;
            return;
        }
        self.last_log_ms = now;
        if (self.suppressed_logs > 0) {
            log(fmt ++ " ({d} similar suppressed)", args ++ .{self.suppressed_logs});
            self.suppressed_logs = 0;
        } else {
            log(fmt, args);
        }
    }

    // -----------------------------------------------------------------------
    // Seat / DRM lifecycle
    // -----------------------------------------------------------------------

    fn onEnable(ctx: ?*anyopaque) void {
        const self: *DrmApp = @ptrCast(@alignCast(ctx.?));
        self.enableSession();
    }

    fn onDisable(ctx: ?*anyopaque) void {
        const self: *DrmApp = @ptrCast(@alignCast(ctx.?));
        self.disableSession();
    }

    fn disableSession(self: *DrmApp) void {
        if (self.active or self.out_ready or self.device.valid()) {
            self.stats.disables += 1;
            log("seat disabled: releasing DRM output", .{});
        }
        self.teardownSession();
    }

    /// Tear down everything acquired by an enable, in the required order:
    /// GL renderer (while the EGL context is current), output (restore CRTC),
    /// presenter (EGL/GBM), then the seat device. Idempotent.
    fn teardownSession(self: *DrmApp) void {
        self.active = false;
        if (self.input_ctx) |*ctx| ctx.pause();
        self.clearImageCache();
        if (self.gpu) |*g| {
            g.deinit();
            self.gpu = null;
        }
        self.gpu_active = false;
        if (self.out_ready) {
            self.out.deinit();
            self.out_ready = false;
        }
        self.presenter.deinit();
        if (self.device.valid()) self.session.closeDevice(&self.device);
        self.repeat_key = null;
    }

    fn enableSession(self: *DrmApp) void {
        if (self.active) return;
        self.enableSessionInner() catch |err| {
            log("seat enable failed: {s}", .{@errorName(err)});
            self.teardownSession();
            return;
        };
        self.active = true;
        self.dirty = true;
        self.held_dirty = false;
        self.blink_on = true;
        self.blink_next_ms = nowMs() + blink_period_ms;
        self.syncPointerMode();
        if (self.input_ctx) |*ctx| {
            ctx.unpause() catch |err| log("libinput unpause failed: {s}", .{@errorName(err)});
        }
        self.renderFrame() catch |err| log("initial frame failed: {s}", .{@errorName(err)});
    }

    fn enableSessionInner(self: *DrmApp) !void {
        // 1. Open the first DRM card node that can be acquired through the
        //    seat and modeset an output (no hardcoded card number).
        var card: u32 = 0;
        while (card < 32) : (card += 1) {
            var path_buf: [32]u8 = undefined;
            const path = std.fmt.bufPrint(&path_buf, "/dev/dri/card{d}", .{card}) catch unreachable;
            self.session.openDevice(path, &self.device) catch continue;
            self.out.init(self.gpa, self.device.fd, .{
                .connector_id = null,
                .crtc_id = null,
                .prefer_atomic = true,
                .allow_legacy_fallback = true,
                .initial_fill = .solid,
            }) catch |err| {
                log("card{d}: output init failed: {s}", .{ card, @errorName(err) });
                self.session.closeDevice(&self.device);
                continue;
            };
            self.out_ready = true;
            break;
        }
        if (!self.out_ready) return error.NoUsableDrmDevice;
        errdefer self.teardownSession();

        self.output_w = self.out.width;
        self.output_h = self.out.height;
        self.stats.enables += 1;

        // 2. GPU path: GBM/EGL presenter + GLES3 renderer. Any failure degrades
        //    to the CPU frame renderer on the existing modeset.
        self.presenter.init(self.gpa, self.device.fd, self.out.width, self.out.height, 3) catch |err| {
            log("EGL/GBM presenter unavailable ({s}); using CPU renderer", .{@errorName(err)});
        };
        if (self.presenter.egl_initialized and self.presenter.gles_major >= 3) {
            self.gpu = gles.GlesRenderer.init(self.gpa) catch |err| blk: {
                log("GLES3 renderer init failed ({s}); using CPU renderer", .{@errorName(err)});
                break :blk null;
            };
            if (self.gpu == null) self.presenter.deinit();
        } else {
            if (self.presenter.egl_initialized) {
                log("EGL provided GLES{d} only; using CPU renderer", .{self.presenter.gles_major});
            }
            self.presenter.deinit();
        }
        self.gpu_active = self.gpu != null;
        if (self.gpu_active) {
            log("DRM output {d}x{d} ({s}, {s}); GLES3 via {s}", .{
                self.out.width,
                self.out.height,
                @tagName(self.out.backend),
                self.device.path(),
                self.presenter.glRenderer(),
            });
        } else {
            log("DRM output {d}x{d} ({s}, {s}); CPU fallback", .{
                self.out.width,
                self.out.height,
                @tagName(self.out.backend),
                self.device.path(),
            });
            try self.ensureCpuFrame();
        }

        // 3. Terminal/PTY geometry from output size and font metrics.
        try self.resizeToOutput();

        // 4. Gamma: the kernel resets the CRTC LUT on modeset/re-activation.
        self.applyGamma();

        // 5. Pointer geometry for the new viewport.
        self.pointer.setViewport(@intCast(self.output_w), @intCast(self.output_h));
        self.pointer.setCellSize(@intCast(self.cell_w_px), @intCast(self.cell_h_px));
    }

    fn ensureCpuFrame(self: *DrmApp) !void {
        if (self.cpu_frame_ready and self.cpu_frame.width == self.output_w and self.cpu_frame.height == self.output_h) return;
        if (self.cpu_frame_ready) {
            self.cpu_frame.deinit(self.gpa);
            self.cpu_frame_ready = false;
        }
        self.cpu_frame = try render.frame.Frame.init(self.gpa, self.output_w, self.output_h);
        self.cpu_frame_ready = true;
    }

    fn fallbackToCpu(self: *DrmApp) void {
        self.clearImageCache();
        if (self.gpu) |*g| {
            g.deinit();
            self.gpu = null;
        }
        self.presenter.deinit();
        self.gpu_active = false;
        self.ensureCpuFrame() catch |err| log("CPU frame allocation failed: {s}", .{@errorName(err)});
        self.dirty = true;
    }

    fn resizeToOutput(self: *DrmApp) !void {
        const m = self.font.metrics;
        const cw = @max(m.cell_width, 1.0);
        const ch = @max(m.cell_height, 1.0);
        const cw_px: u32 = @max(1, @as(u32, @intFromFloat(@round(cw))));
        const ch_px: u32 = @max(1, @as(u32, @intFromFloat(@round(ch))));
        const cols: u16 = @intFromFloat(std.math.clamp(@floor(@as(f32, @floatFromInt(self.output_w)) / cw), 1.0, 1000.0));
        const rows: u16 = @intFromFloat(std.math.clamp(@floor(@as(f32, @floatFromInt(self.output_h)) / ch), 1.0, 1000.0));

        if (cols != self.cols or rows != self.rows or cw_px != self.cell_w_px or ch_px != self.cell_h_px) {
            self.term.resize(cols, rows, cw_px, ch_px) catch |err| {
                log("terminal resize failed: {s}", .{@errorName(err)});
                return err;
            };
            self.flushReplies();
            self.pty.resize(cols, rows) catch |err| log("pty resize failed: {s}", .{@errorName(err)});
            self.cols = cols;
            self.rows = rows;
            self.cell_w_px = cw_px;
            self.cell_h_px = ch_px;
            self.dirty = true;
        }
        self.pointer.setViewport(@intCast(self.output_w), @intCast(self.output_h));
        self.pointer.setCellSize(@intCast(cw_px), @intCast(ch_px));
    }

    // -----------------------------------------------------------------------
    // Gamma
    // -----------------------------------------------------------------------

    fn applyGamma(self: *DrmApp) void {
        self.gamma_kelvin = clampKelvin(self.gamma_kelvin, &self.cfg.gamma);
        if (!self.out_ready or !self.out.modeset_done) return;
        _ = self.out.setGamma(self.gamma_kelvin, .auto) catch |err| {
            self.logThrottled("gamma apply failed ({d:.0}K): {s}", .{ self.gamma_kelvin, @errorName(err) });
        };
    }

    // -----------------------------------------------------------------------
    // Theme / font / config state changes
    // -----------------------------------------------------------------------

    fn applyThemeState(self: *DrmApp) !void {
        self.rtheme = app_mod.renderTheme(&self.core_theme);
        self.vt_palette = app_mod.vtPalette(&self.core_theme);
        try app_mod.applyTerminalTheme(&self.term, &self.core_theme, &self.vt_palette, self.appearance);
        self.flushReplies();
        self.dirty = true;
    }

    fn reloadFont(self: *DrmApp) !void {
        var new_font = try app_mod.loadConfiguredFont(self.gpa, self.cli, &self.cfg, self.font_size_override);
        errdefer new_font.deinit();
        self.font.deinit();
        self.font = new_font;
        // Glyph keys carry no font identity: drop every cached mask. `clear`
        // bumps the atlas generation, which the GPU renderer detects and
        // answers with a full page upload.
        self.atlas.clear();
        if (self.active) try self.resizeToOutput();
        self.dirty = true;
    }

    fn zoomFont(self: *DrmApp, delta: f32) void {
        const base = self.font_size_override orelse self.cli.font_size orelse self.cfg.font.size;
        const next = std.math.clamp(base + delta, 4.0, 200.0);
        if (self.font_size_override != null and self.font_size_override.? == next) return;
        self.font_size_override = next;
        self.reloadFont() catch |err| {
            self.font_size_override = null;
            log("font change failed: {s}", .{@errorName(err)});
        };
    }

    fn resetFontSize(self: *DrmApp) void {
        if (self.font_size_override == null) return;
        self.font_size_override = null;
        self.reloadFont() catch |err| log("font reset failed: {s}", .{@errorName(err)});
    }

    fn setThemeByName(self: *DrmApp, name: []const u8) !void {
        var th = try loadThemeForControl(self.io, self.gpa, self.environ, name);
        errdefer th.deinit();
        const owned = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(owned);
        self.core_theme.deinit();
        self.core_theme = th;
        self.gpa.free(self.theme_name);
        self.theme_name = owned;
        try self.applyThemeState();
    }

    fn setAppearance(self: *DrmApp, app: core_theme.Appearance) !void {
        const name = switch (app) {
            .dark => self.cfg.theme.dark,
            .light => self.cfg.theme.light,
        };
        var th = try app_mod.loadTheme(self.io, self.gpa, self.environ, name, app);
        errdefer th.deinit();
        const owned = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(owned);
        self.core_theme.deinit();
        self.core_theme = th;
        self.gpa.free(self.theme_name);
        self.theme_name = owned;
        self.appearance = app;
        try self.applyThemeState();
    }

    fn setGamma(self: *DrmApp, kelvin: u32) void {
        self.gamma_kelvin = clampKelvin(@floatFromInt(kelvin), &self.cfg.gamma);
        self.applyGamma();
    }

    fn reloadConfig(self: *DrmApp) !void {
        // Parse + validate into a fresh config first; on failure the running
        // state is untouched.
        var loaded = try core.load(self.io, self.gpa, self.environ);
        errdefer loaded.deinit(self.gpa);

        const new_cfg = loaded.config;
        const new_path = loaded.path;

        const wanted = if (self.cli.theme_name) |n| n else switch (self.appearance) {
            .dark => new_cfg.theme.dark,
            .light => new_cfg.theme.light,
        };
        var new_theme = try app_mod.loadTheme(self.io, self.gpa, self.environ, wanted, self.appearance);
        errdefer new_theme.deinit();
        const new_name = try self.gpa.dupe(u8, wanted);
        errdefer self.gpa.free(new_name);

        // Commit config + theme.
        self.cfg.deinit();
        self.cfg = new_cfg;
        if (self.cfg_path) |p| self.gpa.free(p);
        self.cfg_path = new_path;
        loaded.path = null; // ownership moved into self.cfg_path

        self.core_theme.deinit();
        self.core_theme = new_theme;
        self.gpa.free(self.theme_name);
        self.theme_name = new_name;

        self.applyThemeState() catch |err| log("theme apply failed: {s}", .{@errorName(err)});

        self.term.setScrollbackLimit(self.cfg.scrollback.limit) catch |err| log("scrollback limit: {s}", .{@errorName(err)});
        self.gamma_kelvin = clampKelvin(self.gamma_kelvin, &self.cfg.gamma);
        self.applyGamma();

        if (self.input_ctx) |*ctx| {
            ctx.setTouchpadConfig(toTouchpadConfig(self.cfg.pointer));
            _ = ctx.reapplyTouchpadConfig();
        }

        // Rebuild the xkb keyboard so [keyboard] RMLVO changes take effect;
        // modifier state and autoscroll/repeat state reset cleanly.
        if (self.kbd) |*k| k.deinit();
        self.kbd = initKeyboard(&self.cfg);
        self.pointer_mods = .{};
        self.repeat_key = null;

        self.reloadFont() catch |err| log("font reload failed: {s}", .{@errorName(err)});
        self.dirty = true;
    }

    // -----------------------------------------------------------------------
    // Event loop
    // -----------------------------------------------------------------------

    fn loop(self: *DrmApp) !void {
        log("seat {s} ({s}); control socket {s}", .{
            self.session.seatName(),
            @tagName(self.session.kind),
            if (self.have_server) self.server.path else "unavailable",
        });
        while (!g_stop.load(.seq_cst)) {
            if (!self.pty_eof) self.drainPty();
            if (self.child_exited) break;

            var fds: [8]posix.pollfd = undefined;
            var n: usize = 0;
            var pty_idx: ?usize = null;
            var sess_idx: ?usize = null;
            var input_idx: ?usize = null;
            var ctl_idx: ?usize = null;

            if (!self.pty_eof) {
                pty_idx = n;
                fds[n] = .{ .fd = self.pty.master, .events = posix.POLL.IN, .revents = 0 };
                n += 1;
            }
            const sfd = self.session.pollFd();
            if (sfd >= 0) {
                sess_idx = n;
                fds[n] = .{ .fd = sfd, .events = posix.POLL.IN, .revents = 0 };
                n += 1;
            }
            if (self.input_ctx) |*ctx| {
                const fd = ctx.fd();
                if (fd >= 0) {
                    input_idx = n;
                    fds[n] = .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 };
                    n += 1;
                }
            }
            if (self.have_server) {
                ctl_idx = n;
                fds[n] = .{ .fd = self.server.pollFd(), .events = posix.POLL.IN, .revents = 0 };
                n += 1;
            }

            const rc = posix.poll(fds[0..n], poll_interval_ms) catch |err| switch (err) {
                error.SystemResources => {
                    std.Io.sleep(self.io, .fromMilliseconds(10), .awake) catch {};
                    continue;
                },
                else => continue,
            };

            // Seat events first: enable/disable callbacks may change `active`.
            if (sess_idx) |i| {
                if (fds[i].revents != 0) {
                    self.session.dispatch(0) catch |err| log("seat dispatch failed: {s}", .{@errorName(err)});
                }
            }

            const now = nowMs();
            if (rc > 0) {
                if (pty_idx) |i| {
                    if ((fds[i].revents & (posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR)) != 0) self.drainPty();
                }
                if (ctl_idx) |i| {
                    if (fds[i].revents != 0) {
                        self.stats.control_requests += 1;
                        self.server.serveOne(self.gpa) catch |err| log("control request failed: {s}", .{@errorName(err)});
                    }
                }
                if (input_idx) |i| {
                    if (fds[i].revents != 0) self.pumpInput(now);
                }
            }

            self.runTimers(nowMs());

            if (self.active and self.dirty and nowMs() >= self.render_retry_ms) {
                self.renderFrame() catch |err| self.renderFailed("render failed", err);
            }
        }
        if (self.exit_status) |st| {
            if (st.exitCode()) |code| {
                log("shell exited with status {d}", .{code});
            } else if (st.signal()) |sig| {
                log("shell terminated by signal {d}", .{sig});
            }
        } else if (g_stop.load(.seq_cst)) {
            log("signal received; shutting down", .{});
        }
    }

    fn runTimers(self: *DrmApp, now: u64) void {
        // Cursor blink: toggle the phase; only redraw when the terminal's
        // cursor actually blinks.
        if (now >= self.blink_next_ms) {
            self.blink_next_ms = now + blink_period_ms;
            self.blink_on = !self.blink_on;
            if (self.vt_snap.cursor.blinking and self.vt_snap.cursor.visible) self.dirty = true;
        }

        // Software key autorepeat.
        if (self.repeat_key) |*r| {
            if (now >= r.next_ms) {
                var consumed = false;
                if (self.kbd) |*kbd| {
                    const kev = kbd.processKey(r.code, .pressed);
                    self.pointer_mods = toPointerMods(kev.mods);
                    if (!kev.composing and self.handleKeybinding(&kev)) {
                        consumed = true;
                    } else {
                        self.encodeKey(&kev, .repeat);
                        self.stats.keys += 1;
                    }
                }
                if (consumed) {
                    self.repeat_key = null;
                } else if (self.repeat_key) |*rr| {
                    rr.next_ms = now + rr.interval_ms;
                }
            }
        }

        // Pointer cursor hide-while-typing timer.
        if (self.pointer.tick(now)) self.dirty = true;
        if (self.shown_pointer_cursor != self.pointer.cursor.visible) {
            self.shown_pointer_cursor = self.pointer.cursor.visible;
            self.dirty = true;
        }

        // Selection auto-scroll while dragging near the viewport edge.
        if (self.active and self.pointer.autoScroll() != null) {
            if (now >= self.autoscroll_next_ms) {
                const dt_ms: u64 = if (self.last_autoscroll_ms == 0) autoscroll_interval_ms else @min(now - self.last_autoscroll_ms, 200);
                self.last_autoscroll_ms = now;
                self.autoScrollTick(dt_ms);
                self.autoscroll_next_ms = now + autoscroll_interval_ms;
            }
        } else {
            self.last_autoscroll_ms = 0;
        }

        // Synchronized output (mode 2026): keep the previous frame while held
        // and draw as soon as the hold ends (including implicit release).
        if (self.term.isRenderHeld()) {
            if (self.dirty) {
                self.held_dirty = true;
                self.dirty = false;
            }
        } else if (self.held_dirty) {
            self.held_dirty = false;
            self.dirty = true;
        }
    }

    fn autoScrollTick(self: *DrmApp, dt_ms: u64) void {
        const req = self.pointer.autoScroll() orelse return;
        if (self.vt_snap.cols == 0 or self.vt_snap.rows == 0) return;
        const lines_f = req.lines_per_second * @as(f32, @floatFromInt(dt_ms)) / 1000.0;
        const lines: usize = @max(1, @as(usize, @intFromFloat(@floor(lines_f))));
        const delta: isize = if (req.direction == .up) -@as(isize, @intCast(lines)) else @as(isize, @intCast(lines));
        self.term.scrollViewportDelta(delta) catch return;

        // Viewport scroll moves the content the other way: keep the selection
        // anchor on the same text row (clamped to the viewport).
        const rows_i: i32 = @intCast(self.vt_snap.rows);
        const cols_i: i32 = @intCast(self.vt_snap.cols);
        self.pointer.selection.anchor.row = std.math.clamp(self.pointer.selection.anchor.row - @as(i32, @intCast(delta)), 0, rows_i - 1);
        const cell = self.pointer.cell();
        self.pointer.selection.extend(.{
            .col = std.math.clamp(cell.col, 0, cols_i - 1),
            .row = std.math.clamp(cell.row, 0, rows_i - 1),
        });
        self.syncVtSelection();
        self.stats.scrolls += 1;
        self.dirty = true;
    }

    // -----------------------------------------------------------------------
    // PTY / terminal
    // -----------------------------------------------------------------------

    fn flushReplies(self: *DrmApp) void {
        const resp = self.term.takeResponses() catch |err| {
            self.logThrottled("takeResponses failed: {s}", .{@errorName(err)});
            return;
        };
        defer self.gpa.free(resp);
        if (resp.len == 0 or self.pty_eof) return;
        self.pty.writeAll(resp) catch |err| {
            self.logThrottled("pty write failed: {s}", .{@errorName(err)});
            return;
        };
        self.stats.replies += 1;
        self.stats.replies_bytes += resp.len;
    }

    fn writePty(self: *DrmApp, bytes: []const u8) void {
        if (bytes.len == 0 or self.pty_eof) return;
        self.pty.writeAll(bytes) catch |err| self.logThrottled("pty write failed: {s}", .{@errorName(err)});
    }

    fn syncPointerMode(self: *DrmApp) void {
        const m = self.term.modes();
        self.pointer.mouse_mode = if (m.mouse_any)
            .motion
        else if (m.mouse_button)
            .drag
        else if (m.mouse_normal or m.mouse_x10)
            .click
        else
            .none;
    }

    fn drainPty(self: *DrmApp) void {
        if (self.pty_eof) return;
        var buf: [16384]u8 = undefined;
        var chunks: usize = 0;
        while (chunks < 64) : (chunks += 1) {
            const n = self.pty.read(&buf) catch |err| switch (err) {
                error.WouldBlock => break,
                else => {
                    self.logThrottled("pty read failed: {s}", .{@errorName(err)});
                    self.pty_eof = true;
                    break;
                },
            };
            if (n == 0) {
                self.pty_eof = true;
                break;
            }
            self.stats.pty_bytes += n;
            self.term.feed(buf[0..n]) catch |err| self.logThrottled("vt feed failed: {s}", .{@errorName(err)});
            self.flushReplies();
            self.syncPointerMode();
            self.dirty = true;
            self.blink_on = true;
            self.blink_next_ms = nowMs() + blink_period_ms;
        }
        if (self.pty_eof) {
            self.exit_status = self.pty.tryWait() catch null;
            if (self.exit_status == null) self.exit_status = self.pty.wait() catch null;
            self.child_exited = true;
        }
    }

    // -----------------------------------------------------------------------
    // Rendering
    // -----------------------------------------------------------------------

    fn clearImageCache(self: *DrmApp) void {
        if (self.gpu) |*g| {
            var it = self.image_cache.iterator();
            while (it.next()) |entry| g.destroyImageTexture(entry.value_ptr.handle);
        }
        self.image_cache.clearRetainingCapacity();
        self.clearCpuImageCache();
        self.image_list.clear();
    }

    fn clearCpuImageCache(self: *DrmApp) void {
        var it = self.cpu_image_cache.iterator();
        while (it.next()) |entry| {
            const img = entry.value_ptr.*;
            self.gpa.free(img.pixels);
            self.gpa.destroy(img);
        }
        self.cpu_image_cache.clearRetainingCapacity();
        self.cpu_image_refs.clearRetainingCapacity();
    }

    /// Synchronise GPU image textures with the VT snapshot placements and
    /// build the ordered image list for this frame.
    fn buildGpuImageList(self: *DrmApp) !void {
        const gpu = if (self.gpu) |*g| g else return;
        self.image_list.clear();
        self.image_frame +%= 1;
        const frame_id = self.image_frame;
        const m = self.font.metrics;

        for (self.vt_snap.images.items) |placement| {
            const key: ImageKey = .{ .id = placement.image_id, .generation = placement.image_generation };
            var cached: CachedImage = undefined;
            if (self.image_cache.getPtr(key)) |ptr| {
                ptr.last_frame = frame_id;
                cached = ptr.*;
            } else {
                var img = self.term.fetchSnapshotImagePixels(self.gpa, placement) catch |err| {
                    self.logThrottled("image fetch failed: {s}", .{@errorName(err)});
                    continue;
                } orelse continue;
                defer img.deinit(self.gpa);
                const rgba = try app_mod.imageToRgba(self.gpa, img);
                defer self.gpa.free(rgba);
                const handle = gpu.createImageTexture(img.width, img.height, rgba) catch |err| {
                    self.logThrottled("image upload failed: {s}", .{@errorName(err)});
                    continue;
                };
                cached = .{ .handle = handle, .width = img.width, .height = img.height, .last_frame = frame_id };
                self.image_cache.put(self.gpa, key, cached) catch |err| {
                    gpu.destroyImageTexture(handle);
                    return err;
                };
            }
            if (image_list_mod.quadFromPlacement(placement, m.cell_width, m.cell_height, cached.handle, cached.width, cached.height)) |quad| {
                self.image_list.append(quad);
            }
        }

        // Keep recently-used textures for a short grace period so scrolling
        // or transient off-screen placements do not thrash uploads; the VT
        // storage limit bounds total pixel memory.
        var expired_keys: std.ArrayList(ImageKey) = .empty;
        defer expired_keys.deinit(self.gpa);
        var expired_oom = false;
        var it = self.image_cache.iterator();
        while (it.next()) |entry| {
            if (frame_id -| entry.value_ptr.last_frame > image_cache_grace_frames) {
                expired_keys.append(self.gpa, entry.key_ptr.*) catch {
                    expired_oom = true;
                    break;
                };
            }
        }
        if (expired_oom) {
            self.clearImageCache();
        } else {
            for (expired_keys.items) |key| {
                if (self.image_cache.fetchRemove(key)) |removed| {
                    gpu.destroyImageTexture(removed.value.handle);
                }
            }
        }
    }

    /// Build the ordered CPU image list from decoded RGBA pixels. Mirrors the
    /// GPU cache lifetime and placement geometry, so the CPU fallback renders
    /// Kitty graphics with the same layer ordering, cropping and scaling.
    fn buildCpuImageList(self: *DrmApp) !void {
        self.image_list.clear();
        self.cpu_image_refs.clearRetainingCapacity();
        self.image_frame +%= 1;
        const frame_id = self.image_frame;
        const m = self.font.metrics;

        for (self.vt_snap.images.items) |placement| {
            const key: ImageKey = .{ .id = placement.image_id, .generation = placement.image_generation };
            var cached: *CachedCpuImage = undefined;
            if (self.cpu_image_cache.get(key)) |ptr| {
                ptr.last_frame = frame_id;
                cached = ptr;
            } else {
                var img = self.term.fetchSnapshotImagePixels(self.gpa, placement) catch |err| {
                    self.logThrottled("image fetch failed: {s}", .{@errorName(err)});
                    continue;
                } orelse continue;
                defer img.deinit(self.gpa);
                const rgba = try app_mod.imageToRgba(self.gpa, img);
                errdefer self.gpa.free(rgba);
                const ptr = try self.gpa.create(CachedCpuImage);
                errdefer self.gpa.destroy(ptr);
                ptr.* = .{ .pixels = rgba, .width = img.width, .height = img.height, .last_frame = frame_id };
                self.cpu_image_cache.put(self.gpa, key, ptr) catch |err| return err;
                cached = ptr;
            }
            if (self.cpu_image_refs.items.len > std.math.maxInt(u32)) return error.OutOfMemory;
            const handle: u32 = @intCast(self.cpu_image_refs.items.len);
            try self.cpu_image_refs.append(self.gpa, .{
                .pixels = cached.pixels,
                .width = cached.width,
                .height = cached.height,
            });
            if (!self.image_list.oom) {
                if (image_list_mod.quadFromPlacement(placement, m.cell_width, m.cell_height, handle, cached.width, cached.height)) |quad| {
                    self.image_list.append(quad);
                }
            }
        }

        var expired_keys: std.ArrayList(ImageKey) = .empty;
        defer expired_keys.deinit(self.gpa);
        var expired_oom = false;
        var it = self.cpu_image_cache.iterator();
        while (it.next()) |entry| {
            if (frame_id -| entry.value_ptr.*.last_frame > image_cache_grace_frames) {
                expired_keys.append(self.gpa, entry.key_ptr.*) catch {
                    expired_oom = true;
                    break;
                };
            }
        }
        if (expired_oom) {
            self.clearCpuImageCache();
        } else {
            for (expired_keys.items) |key| {
                if (self.cpu_image_cache.fetchRemove(key)) |removed| {
                    const img = removed.value;
                    self.gpa.free(img.pixels);
                    self.gpa.destroy(img);
                }
            }
        }
    }

    /// Draw one image layer into the CPU frame using the list built by
    /// `buildCpuImageList`. Kept as a thin wrapper for the shared CPU
    /// compositor (which calls back at the paint-pass boundaries).
    fn drawCpuImages(self: *DrmApp, frame: *render.frame.Frame, layer: image_list_mod.ImageLayer) void {
        for (self.image_list.layerItems(layer)) |raw| {
            if (raw.texture >= self.cpu_image_refs.items.len) continue;
            image_list_mod.drawCpu(frame, raw, self.cpu_image_refs.items[raw.texture]);
        }
    }

    fn renderFailed(self: *DrmApp, comptime what: []const u8, err: anyerror) void {
        self.logThrottled(what ++ " ({s}); retrying", .{@errorName(err)});
        self.render_retry_ms = nowMs() + 200;
        self.dirty = true;
    }

    fn renderFrame(self: *DrmApp) !void {
        if (!self.active) {
            self.dirty = false;
            return;
        }
        _ = self.term.updateRenderState() catch |err| {
            self.renderFailed("updateRenderState failed", err);
            return;
        };
        self.term.captureSnapshot(&self.vt_snap) catch |err| {
            self.renderFailed("captureSnapshot failed", err);
            return;
        };
        const built = self.scratch.build(self.gpa, &self.vt_snap, self.blink_on) catch |err| {
            self.renderFailed("render snapshot build failed", err);
            return;
        };
        const opts: grid.RenderOptions = .{
            .theme = &self.rtheme,
            .cursor = built.cursor,
            .selection = built.selection,
        };
        self.stats.frames += 1;

        if (self.gpu_active) {
            if (self.gpu) |*gpu| {
                render_list_mod.build(&self.render_list, &built.snapshot, &self.font, &self.atlas, opts) catch |err| {
                    // e.g. GlyphAtlasOverflow: keep the previous frame on
                    // screen and retry after a short backoff.
                    self.renderFailed("render list build failed", err);
                    return;
                };
                if (self.pointer.cursor.visible) appendPointerQuads(&self.render_list, self.pointer.position);

                self.buildGpuImageList() catch |err| {
                    self.logThrottled("image list build failed: {s}", .{@errorName(err)});
                    self.image_list.clear();
                };
                if (self.image_list.oom) {
                    self.logThrottled("image list allocation failed; skipping images", .{});
                    self.image_list.clear();
                }
                self.presenter.beginFrame();
                gpu.renderFrame(.{
                    .list = &self.render_list,
                    .atlas = &self.atlas,
                    .clear_rgb = self.rtheme.background,
                    .viewport_w = self.presenter.width,
                    .viewport_h = self.presenter.height,
                    .images = &self.image_list,
                }) catch |err| {
                    log("GPU render failed ({s}); switching to CPU renderer", .{@errorName(err)});
                    self.fallbackToCpu();
                    return;
                };
                self.stats.last_frame = gpu.stats;
                self.presenter.present(&self.out) catch |err| {
                    self.renderFailed("present failed", err);
                    return;
                };
                self.stats.gpu_frames += 1;
                self.dirty = false;
                self.render_retry_ms = 0;
                return;
            }
        }

        // CPU fallback (EGL/GLES3 unavailable or lost).
        if (!self.cpu_frame_ready) {
            try self.ensureCpuFrame();
        }
        const frame = &self.cpu_frame;
        frame.fill(self.rtheme.background);
        self.buildCpuImageList() catch |err| {
            self.logThrottled("CPU image list build failed: {s}", .{@errorName(err)});
            self.image_list.clear();
        };
        if (self.image_list.oom) {
            self.logThrottled("CPU image list allocation failed; skipping images", .{});
            self.image_list.clear();
        }
        render.cpu_layers.paintLayered(
            frame,
            &built.snapshot,
            &self.font,
            &self.atlas,
            opts,
            &self.image_list,
            self.cpu_image_refs.items,
        ) catch |err| {
            self.renderFailed("CPU render failed", err);
            return;
        };
        if (self.pointer.cursor.visible) drawPointerCpu(frame, self.pointer.position);
        self.out.presentPixels(frame.pixels, frame.stride) catch |err| {
            self.renderFailed("presentPixels failed", err);
            return;
        };
        self.stats.cpu_frames += 1;
        self.dirty = false;
        self.render_retry_ms = 0;
    }

    // -----------------------------------------------------------------------
    // Input: pointer / selection / scroll / clipboard
    // -----------------------------------------------------------------------

    fn pumpInput(self: *DrmApp, now_ms: u64) void {
        const ctx = if (self.input_ctx) |*c| c else return;
        ctx.dispatch() catch |err| {
            self.logThrottled("libinput dispatch failed: {s}", .{@errorName(err)});
            return;
        };
        while (ctx.nextEvent()) |ev| {
            if (!self.active) continue;
            self.handleInputEvent(ev, now_ms);
        }
    }

    fn handleInputEvent(self: *DrmApp, ev: li.Event, now_ms: u64) void {
        switch (ev) {
            .device_added => |info| log("input: added {s} ({s})", .{ info.name(), @tagName(info.kind) }),
            .device_removed => |info| log("input: removed {s}", .{info.name()}),
            .key => |k| self.handleKey(k, now_ms),
            .motion => |m| {
                const act = self.pointer.moveBy(@floatCast(m.dx), @floatCast(m.dy), self.pointer_mods, now_ms);
                self.handlePointerAction(act);
                self.dirty = true;
            },
            .motion_absolute => |m| {
                if (self.output_w == 0 or self.output_h == 0) return;
                const max_x: f64 = @floatFromInt(self.output_w - 1);
                const max_y: f64 = @floatFromInt(self.output_h - 1);
                const act = self.pointer.moveTo(@floatCast(m.x * max_x), @floatCast(m.y * max_y), self.pointer_mods, now_ms);
                self.handlePointerAction(act);
                self.dirty = true;
            },
            .button => |b| {
                if (b.button) |btn| {
                    const act = self.pointer.button(btn, b.pressed, self.pointer_mods, now_ms);
                    self.handlePointerAction(act);
                    self.dirty = true;
                }
            },
            .scroll => |s| {
                const act = self.pointer.scroll(@floatCast(s.detents_x), @floatCast(s.detents_y), self.pointer_mods);
                self.handlePointerAction(act);
            },
            // Touchscreens (per-slot touch events) are not mapped to the
            // pointer model yet; touchpads arrive as pointer events.
            .touch, .touch_frame => {},
        }
    }

    fn handlePointerAction(self: *DrmApp, action: input_pointer.Action) void {
        switch (action) {
            .none => {},
            .report => |r| self.sendMouseReport(r),
            .selection => |change| self.handleSelection(change),
            .paste_primary => self.pastePrimary(),
            .scroll => |d| self.handleLocalScroll(d),
        }
    }

    fn mouseGeometry(self: *const DrmApp) vt.MouseGeometry {
        return .{
            .screen_width = self.output_w,
            .screen_height = self.output_h,
            .cell_width = @max(self.cell_w_px, 1),
            .cell_height = @max(self.cell_h_px, 1),
        };
    }

    fn sendMouseReport(self: *DrmApp, r: input_pointer.MouseReport) void {
        self.mouse_enc.sync(&self.term, self.mouseGeometry()) catch |err| {
            self.logThrottled("mouse encoder sync failed: {s}", .{@errorName(err)});
            return;
        };
        self.mouse_enc.setAnyButtonPressed(self.pointer.pressed_mask != 0) catch {};

        const action: vt.MouseAction = switch (r.kind) {
            .press => .press,
            .release => .release,
            .motion => .motion,
            .wheel => .press,
        };
        var button: ?vt.MouseButton = null;
        switch (r.kind) {
            .press, .release, .motion => if (r.button) |b| {
                button = toVtButton(b);
            },
            .wheel => if (r.wheel) |w| {
                button = switch (w) {
                    .up => .four,
                    .down => .five,
                    .left => .six,
                    .right => .seven,
                };
            },
        }
        const ev: vt.MouseEvent = .{
            .action = action,
            .button = button,
            .mods = reportMods(r.mods),
            .pos = .{ .x = r.pos.x, .y = r.pos.y },
        };
        var buf: [128]u8 = undefined;
        const bytes = self.mouse_enc.encode(ev, &buf) catch |err| {
            self.logThrottled("mouse encode failed: {s}", .{@errorName(err)});
            return;
        };
        if (bytes.len > 0) {
            self.writePty(bytes);
            self.stats.mouse_reports += 1;
        }
    }

    fn pointerGrid(self: *DrmApp) input_pointer.Grid {
        return .{
            .ctx = self,
            .cols = @intCast(self.vt_snap.cols),
            .rows = @intCast(self.vt_snap.rows),
            .codepoint_at = pointerCodepointAt,
        };
    }

    fn pointerCodepointAt(ctx: *const anyopaque, row: i32, col: i32) u21 {
        const self: *const DrmApp = @ptrCast(@alignCast(ctx));
        if (row < 0 or col < 0) return ' ';
        const r: usize = @intCast(row);
        const c: usize = @intCast(col);
        if (r >= self.vt_snap.rows or c >= self.vt_snap.cols) return ' ';
        const cell = self.vt_snap.cellAt(@intCast(c), @intCast(r));
        const txt = self.vt_snap.text(cell);
        if (txt.len == 0) return ' ';
        if (std.unicode.Utf8View.init(txt)) |view| {
            var it = view.iterator();
            return it.nextCodepoint() orelse ' ';
        } else |_| {
            return ' ';
        }
    }

    fn handleSelection(self: *DrmApp, change: input_pointer.SelectionChange) void {
        switch (change) {
            .started, .updated => self.syncVtSelection(),
            .finished => {
                self.syncVtSelection();
                self.copySelection();
            },
            .cleared => {
                self.term.clearSelection();
                self.dirty = true;
            },
        }
    }

    /// Mirror the pointer's resolved (possibly word/line-expanded) selection
    /// into libghostty-vt's selection so snapshots mark cells and
    /// `selectedText()` can extract the text.
    fn syncVtSelection(self: *DrmApp) void {
        if (self.vt_snap.cols == 0 or self.vt_snap.rows == 0) return;
        const span = self.pointer.selection.resolve(self.pointerGrid()) orelse {
            self.term.clearSelection();
            self.dirty = true;
            return;
        };
        const max_c: i32 = @as(i32, self.vt_snap.cols) - 1;
        const max_r: i32 = @as(i32, self.vt_snap.rows) - 1;
        const sx: u16 = @intCast(std.math.clamp(span.start.col, 0, max_c));
        const sy: u32 = @intCast(std.math.clamp(span.start.row, 0, max_r));
        const ex: u16 = @intCast(std.math.clamp(span.end.col, 0, max_c));
        const ey: u32 = @intCast(std.math.clamp(span.end.row, 0, max_r));
        self.term.setSelection(.{
            .start = vt.Point.viewport(sx, sy),
            .end = vt.Point.viewport(ex, ey),
        }) catch |err| self.logThrottled("setSelection failed: {s}", .{@errorName(err)});
        self.dirty = true;
    }

    fn copySelection(self: *DrmApp) void {
        const text = self.term.selectedText(self.gpa) catch |err| {
            self.logThrottled("selectedText failed: {s}", .{@errorName(err)});
            return;
        };
        const owned = text orelse return;
        defer self.gpa.free(owned);
        if (owned.len == 0) return;
        self.clipboard.clearRetainingCapacity();
        self.clipboard.appendSlice(self.gpa, owned) catch |err| {
            self.logThrottled("clipboard store failed: {s}", .{@errorName(err)});
            return;
        };
        self.primary.clearRetainingCapacity();
        self.primary.appendSlice(self.gpa, owned) catch {};
    }

    fn pastePrimary(self: *DrmApp) void {
        const src = if (self.primary.items.len > 0) self.primary.items else self.clipboard.items;
        self.pasteText(src);
    }

    fn pasteText(self: *DrmApp, text: []const u8) void {
        if (text.len == 0) return;
        _ = self.term.paste(text, false) catch |err| switch (err) {
            error.Rejected => {
                self.logThrottled("paste rejected: unsafe text while bracketed paste is off", .{});
                return;
            },
            else => {
                self.logThrottled("paste failed: {s}", .{@errorName(err)});
                return;
            },
        };
        // `Terminal.paste` puts the encoded (bracketed/sanitised) bytes in the
        // response buffer; drain them to the PTY.
        self.flushReplies();
        self.stats.pastes += 1;
        self.dirty = true;
    }

    fn handleLocalScroll(self: *DrmApp, d: input_pointer.ScrollDelta) void {
        if (d.y == 0) return;
        const m = self.term.modes();
        // Alternate scroll mode (1007): wheel on the alternate screen sends
        // cursor up/down keys instead of scrolling scrollback.
        if (m.isAltScreen() and m.mouse_alternate_scroll) {
            const key = if (d.y > 0) ghosttyKey("ARROW_UP") else ghosttyKey("ARROW_DOWN");
            const count: usize = @min(@as(usize, @intCast(@abs(d.y))), 16);
            for (0..count) |_| self.sendCursorKey(key);
            return;
        }
        // ScrollDelta.y > 0 means "scroll up into scrollback"; the VT viewport
        // delta is negative for up.
        self.term.scrollViewportDelta(-@as(isize, d.y)) catch |err| {
            self.logThrottled("scrollViewportDelta failed: {s}", .{@errorName(err)});
            return;
        };
        self.stats.scrolls += 1;
        self.dirty = true;
    }

    fn sendCursorKey(self: *DrmApp, key: vt.Key) void {
        self.key_enc.sync(&self.term) catch return;
        var buf: [64]u8 = undefined;
        const bytes = self.key_enc.encode(.{ .action = .press, .key = key }, &buf) catch return;
        if (bytes.len > 0) self.writePty(bytes);
    }

    // -----------------------------------------------------------------------
    // Input: keyboard
    // -----------------------------------------------------------------------

    fn handleKey(self: *DrmApp, ev: li.KeyEvent, now_ms: u64) void {
        const kbd = if (self.kbd) |*k| k else return;
        const kev = kbd.processKey(ev.key_code, if (ev.pressed) .pressed else .released);
        self.pointer_mods = toPointerMods(kev.mods);
        const slot = ev.key_code % self.consumed_keys.len;

        if (!ev.pressed) {
            if (self.consumed_keys[slot]) {
                self.consumed_keys[slot] = false;
            } else {
                self.encodeKey(&kev, .release);
            }
            if (self.repeat_key) |r| {
                if (r.code == ev.key_code) self.repeat_key = null;
            }
            return;
        }

        self.pointer.onKey(now_ms);
        self.blink_on = true;
        self.blink_next_ms = now_ms + blink_period_ms;

        // Config keybindings (copy/paste/font zoom) and built-in Ctrl+Shift+C/V.
        if (!kev.composing and self.handleKeybinding(&kev)) {
            self.consumed_keys[slot] = true;
            if (self.repeat_key) |r| {
                if (r.code == ev.key_code) self.repeat_key = null;
            }
            return;
        }

        self.encodeKey(&kev, .press);
        self.stats.keys += 1;

        // Arm software autorepeat for real (non-modifier, non-dead) keys.
        if (!kev.composing and kev.keysym != 0 and !isModifierKeysym(kev.keysym)) {
            self.repeat_key = .{
                .code = ev.key_code,
                .next_ms = now_ms + self.cfg.keyboard.repeat_delay_ms,
                .interval_ms = self.cfg.keyboard.repeat_interval_ms,
            };
        }
    }

    fn encodeKey(self: *DrmApp, kev: *const kb.KeyEvent, action: vt.KeyAction) void {
        self.key_enc.sync(&self.term) catch |err| {
            self.logThrottled("key encoder sync failed: {s}", .{@errorName(err)});
        };
        var text_buf: [16]u8 = undefined;
        const utf8 = if (kev.composing) "" else unmodifiedText(kev.keysym, kev.textSlice(), &text_buf);
        const event: vt.KeyEvent = .{
            .action = action,
            .key = vtKeyFromKeysym(kev.keysym),
            .mods = toVtMods(kev.mods),
            .utf8 = utf8,
            .unshifted_codepoint = unshiftedCodepoint(kev.keysym, utf8),
            .composing = kev.composing,
        };
        var buf: [128]u8 = undefined;
        const bytes = self.key_enc.encode(event, &buf) catch |err| {
            self.logThrottled("key encode failed: {s}", .{@errorName(err)});
            return;
        };
        if (bytes.len > 0) self.writePty(bytes);
    }

    fn handleKeybinding(self: *DrmApp, kev: *const kb.KeyEvent) bool {
        const m = kev.mods;
        if (!m.ctrl and !m.alt and !m.super) return false;
        var buf: [64]u8 = undefined;
        const chord = chordString(&buf, m, kev.keysym) orelse return false;
        const action = self.cfg.keybinding(chord) orelse blk: {
            // Built-in defaults when the config does not bind the chord.
            if (m.ctrl and m.shift and !m.alt and !m.super) {
                if (kev.keysym == 'c' or kev.keysym == 'C') break :blk "copy";
                if (kev.keysym == 'v' or kev.keysym == 'V') break :blk "paste";
            }
            return false;
        };
        if (std.mem.eql(u8, action, "copy")) {
            self.copySelection();
            return true;
        }
        if (std.mem.eql(u8, action, "paste")) {
            const src = if (self.clipboard.items.len > 0) self.clipboard.items else self.primary.items;
            self.pasteText(src);
            return true;
        }
        if (std.mem.eql(u8, action, "font-increase")) {
            self.zoomFont(1.0);
            return true;
        }
        if (std.mem.eql(u8, action, "font-decrease")) {
            self.zoomFont(-1.0);
            return true;
        }
        if (std.mem.eql(u8, action, "font-reset")) {
            self.resetFontSize();
            return true;
        }
        return false;
    }

    // -----------------------------------------------------------------------
    // Control socket
    // -----------------------------------------------------------------------

    fn onRequest(ctx: ?*anyopaque, arena: Allocator, req: ctl.Request) anyerror!ctl.Reply {
        const self: *DrmApp = @ptrCast(@alignCast(ctx.?));
        return switch (req) {
            .status => self.replyStatus(arena),
            .reload => {
                self.reloadConfig() catch |err| return .{ .err = @errorName(err) };
                return ctl.Reply.json(arena, .{ .reloaded = true });
            },
            .stats => self.replyStats(arena),
            .theme_list => self.replyThemeList(arena),
            .theme_get => |name| self.replyThemeGet(arena, name),
            .theme_set => |name| {
                self.setThemeByName(name) catch |err| return .{ .err = switch (err) {
                    error.ThemeNotFound => "theme not found",
                    error.ThemeNameMismatch => "theme name mismatch",
                    else => @errorName(err),
                } };
                return ctl.Reply.json(arena, .{ .theme = @as([]const u8, self.theme_name) });
            },
            .appearance_get => ctl.Reply.json(arena, .{ .appearance = self.appearance.name() }),
            .appearance_set => |app| {
                self.setAppearance(app) catch |err| return .{ .err = @errorName(err) };
                return ctl.Reply.json(arena, .{
                    .appearance = self.appearance.name(),
                    .theme = @as([]const u8, self.theme_name),
                });
            },
            .color_temperature_get => ctl.Reply.json(arena, .{
                .kelvin = kelvinInt(self.gamma_kelvin),
                .default = kelvinInt(@floatCast(self.cfg.gamma.default)),
                .min = kelvinInt(@floatCast(self.cfg.gamma.min)),
                .max = kelvinInt(@floatCast(self.cfg.gamma.max)),
            }),
            .color_temperature_set => |k| {
                self.setGamma(k);
                return ctl.Reply.json(arena, .{ .kelvin = kelvinInt(self.gamma_kelvin) });
            },
            .color_temperature_reset => {
                const neutral = clampKelvin(self.cfg.gamma.default, &self.cfg.gamma);
                self.setGamma(kelvinInt(neutral));
                return ctl.Reply.json(arena, .{ .kelvin = kelvinInt(self.gamma_kelvin) });
            },
        };
    }

    fn replyStatus(self: *DrmApp, arena: Allocator) !ctl.Reply {
        const renderer: []const u8 = if (!self.active) "inactive" else if (self.gpu_active) "gles3" else "cpu";
        return ctl.Reply.json(arena, .{
            .running = true,
            .version = app_mod.version,
            .backend = "drm",
            .renderer = renderer,
            .appearance = self.appearance.name(),
            .theme = @as([]const u8, self.theme_name),
            .color_temperature = kelvinInt(self.gamma_kelvin),
        });
    }

    fn replyStats(self: *DrmApp, arena: Allocator) !ctl.Reply {
        const renderer: []const u8 = if (!self.active) "inactive" else if (self.gpu_active) "gles3" else "cpu";
        return ctl.Reply.json(arena, .{
            .renderer = renderer,
            .active = self.active,
            .cols = self.cols,
            .rows = self.rows,
            .output_width = self.output_w,
            .output_height = self.output_h,
            .scrollback_rows = self.term.scrollbackRows(),
            .enables = self.stats.enables,
            .disables = self.stats.disables,
            .frames = self.stats.frames,
            .gpu_frames = self.stats.gpu_frames,
            .cpu_frames = self.stats.cpu_frames,
            .pty_bytes = self.stats.pty_bytes,
            .replies = self.stats.replies,
            .replies_bytes = self.stats.replies_bytes,
            .keys = self.stats.keys,
            .mouse_reports = self.stats.mouse_reports,
            .scrolls = self.stats.scrolls,
            .pastes = self.stats.pastes,
            .control_requests = self.stats.control_requests,
            .last_frame = self.stats.last_frame,
        });
    }

    fn replyThemeList(self: *DrmApp, arena: Allocator) !ctl.Reply {
        const Entry = struct { name: []const u8, appearance: []const u8 };
        var entries: std.ArrayList(Entry) = .empty;
        const builtin_entries = [_]Entry{
            .{ .name = core_theme.default_dark_name, .appearance = "dark" },
            .{ .name = core_theme.default_light_name, .appearance = "light" },
        };
        for (builtin_entries) |e| try entries.append(arena, e);

        const names = core_theme.list(self.io, arena, self.environ) catch |err| switch (err) {
            else => return .{ .err = @errorName(err) },
        };
        for (names) |name| {
            var duplicate = false;
            for (entries.items) |e| {
                if (std.mem.eql(u8, e.name, name)) {
                    duplicate = true;
                    break;
                }
            }
            if (duplicate) continue;
            var th = core_theme.load(self.io, arena, self.environ, name) catch continue;
            defer th.deinit();
            try entries.append(arena, .{ .name = @as([]const u8, name), .appearance = th.appearance.name() });
        }
        return ctl.Reply.json(arena, .{ .themes = entries.items });
    }

    fn replyThemeGet(self: *DrmApp, arena: Allocator, name: []const u8) !ctl.Reply {
        var th = loadThemeForControl(self.io, arena, self.environ, name) catch |err| return .{ .err = switch (err) {
            error.ThemeNotFound => "theme not found",
            error.ThemeNameMismatch => "theme name mismatch",
            else => @errorName(err),
        } };
        defer th.deinit();
        // The buffer lives in the request arena: `Reply.result_json` is
        // serialized by the control server after this handler returns.
        var tmp: std.Io.Writer.Allocating = .init(arena);
        try th.writeJson(&tmp.writer);
        return .{ .result_json = tmp.written() };
    }
};

/// Load a theme for control requests: theme files first, then the built-in
/// `a-dark`/`a-light` names (which have no file unless the user created one).
fn loadThemeForControl(io: Io, gpa: Allocator, environ: std.process.Environ, name: []const u8) !core_theme.Theme {
    return core_theme.load(io, gpa, environ, name) catch |err| switch (err) {
        error.ThemeNotFound => {
            if (std.mem.eql(u8, name, core_theme.default_dark_name)) return core_theme.builtin(gpa, .dark);
            if (std.mem.eql(u8, name, core_theme.default_light_name)) return core_theme.builtin(gpa, .light);
            return error.ThemeNotFound;
        },
        else => return err,
    };
}

// ---------------------------------------------------------------------------
// Entry point (called from app.main on Linux)
// ---------------------------------------------------------------------------

pub fn run(init: std.process.Init, cli: *const Cli) !void {
    const gpa = init.gpa;
    const io = init.io;
    const environ = init.minimal.environ;

    // Seed the default config on first run (never overwrites an existing file).
    if (core.seedDefault(io, gpa, environ)) |p| {
        gpa.free(p);
    } else |err| {
        log("config seed skipped: {s}", .{@errorName(err)});
    }

    const loaded = core.load(io, gpa, environ) catch |err| {
        log("config load failed: {s}", .{@errorName(err)});
        return err;
    };
    const app = DrmApp.create(gpa, io, environ, cli, loaded) catch |err| {
        var l = loaded;
        l.deinit(gpa);
        return err;
    };
    defer app.destroy();

    installSignalHandlers();

    // `Session.init` may invoke `onEnable` synchronously (already-active libseat
    // seat, or the direct-tty fallback), so `app` is fully constructed first.
    app.session.init(.auto, .{ .ctx = app, .on_enable = DrmApp.onEnable, .on_disable = DrmApp.onDisable }) catch |err| {
        log("seat session init failed: {s}", .{@errorName(err)});
        return err;
    };
    app.session_ready = true;

    try app.loop();
}
