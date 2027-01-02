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
const system_keys = @import("core/system_keys.zig");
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
const csys = @import("c_system");
const pam_auth = @import("pam_auth.zig");
const keyring_mod = @import("platform/linux/keyring.zig");
const login_match_mod = @import("platform/linux/login_match.zig");
const boot_guard = @import("platform/linux/boot_guard.zig");
const broker_mod = @import("platform/linux/broker.zig");
const broker_proto = @import("platform/linux/broker_proto.zig");
const notify_mod = @import("platform/linux/notify.zig");
const logind_mod = @import("platform/linux/logind.zig");
const issue_mod = @import("platform/linux/issue.zig");
const device_mod = @import("platform/drm/device.zig");

extern "c" fn mallopt(param: c_int, value: c_int) c_int;
extern "c" fn malloc_trim(pad: usize) c_int;
const M_ARENA_MAX: c_int = -8;
const M_TRIM_THRESHOLD: c_int = -1;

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
const pointer_hide_after_ms: u32 = 1500;
const autoscroll_interval_ms: u64 = 50;
const image_cache_grace_frames: u64 = 30;
/// Fallback idle thresholds if the config is unavailable.
const login_clear_env = [_][]const u8{
    "XDG_RUNTIME_DIR",
    "XDG_SESSION_ID",
    "XDG_SESSION_TYPE",
    "XDG_SESSION_CLASS",
    "XDG_SESSION_DESKTOP",
    "XDG_SEAT",
    "XDG_VTNR",
    "DBUS_SESSION_BUS_ADDRESS",
    "A_LOGIN_USER",
};

/// Set from the signal handler; checked by the event loop.
var g_stop = std.atomic.Value(bool).init(false);
/// Pending VT_PROCESS request: 0 none, 1 release (SIGUSR1), 2 acquire
/// (SIGUSR2). The kernel's handshake allows only one outstanding request.
var g_vt_pending = std.atomic.Value(u8).init(0);

fn onSignal(_: posix.SIG) callconv(.c) void {
    g_stop.store(true, .seq_cst);
}

fn onVtRelease(_: posix.SIG) callconv(.c) void {
    g_vt_pending.store(1, .seq_cst);
}

fn onVtAcquire(_: posix.SIG) callconv(.c) void {
    g_vt_pending.store(2, .seq_cst);
}

fn installSignalHandlers() void {
    _ = csys.signal(csys.SIGPIPE, csys.SIG_IGN);
    const act: posix.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(posix.SIG.TERM, &act, null);
    posix.sigaction(posix.SIG.INT, &act, null);
    posix.sigaction(posix.SIG.HUP, &act, null);
    const vt_rel: posix.Sigaction = .{
        .handler = .{ .handler = onVtRelease },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(posix.SIG.USR1, &vt_rel, null);
    const vt_acq: posix.Sigaction = .{
        .handler = .{ .handler = onVtAcquire },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(posix.SIG.USR2, &vt_acq, null);
}

/// Credentials and password for one asynchronous PAM unlock attempt.
const PamJob = struct {
    user: [login_match_mod.max_user_len + 1]u8 = @splat(0),
    pass: [512]u8 = @splat(0),
    /// Login gate: match the password against human accounts first, then PAM
    /// verify the matched account via a-login. Lock screen: authenticate the
    /// session owner via a-lock.
    login_gate: bool = false,
    /// Greeter renderer: send the password to the root broker and wait for
    /// its PAM verdict instead of authenticating in this process.
    greeter: bool = false,
    greeter_fd: c_int = -1,
};

const PamResult = struct {
    ok: u8 = 0,
    user_len: u8 = 0,
    user: [login_match_mod.max_user_len + 1]u8 = @splat(0),
};

fn pamWorker(job: *PamJob, write_fd: c_int) void {
    const user_c = std.mem.sliceTo(&job.user, 0);
    const pass_c = std.mem.sliceTo(&job.pass, 0);
    var result: PamResult = .{};
    if (job.greeter) {
        if (broker_proto.sendPassword(job.greeter_fd, pass_c)) {
            var user_buf: [broker_proto.max_user + 1]u8 = undefined;
            if (broker_proto.readAuthResult(job.greeter_fd, &user_buf)) |name| {
                result.ok = 1;
                result.user_len = @intCast(name.len);
                @memcpy(result.user[0..name.len], name);
            }
        }
    } else if (job.login_gate) {
        const preferred: ?[]const u8 = if (user_c.len > 0) user_c else null;
        if (login_match_mod.matchPassword(pass_c, preferred)) |matched| {
            const name = matched.slice();
            if (pam_auth.authenticateLogin(name, pass_c)) {
                result.ok = 1;
                result.user_len = @intCast(name.len);
                @memcpy(result.user[0..name.len], name);
            }
        }
    } else if (user_c.len > 0 and pam_auth.authenticateLock(user_c, pass_c)) {
        result.ok = 1;
        result.user_len = @intCast(user_c.len);
        @memcpy(result.user[0..user_c.len], user_c);
    }
    _ = csys.write(write_fd, @ptrCast(&result), @sizeOf(PamResult));
    secureZeroBytes(std.mem.asBytes(&result));
    secureZeroBytes(&job.user);
    secureZeroBytes(&job.pass);
    _ = csys.close(write_fd);
    csys.free(@ptrCast(job));
}

fn secureZeroBytes(buf: []u8) void {
    const volatile_buf: [*]volatile u8 = @ptrCast(buf.ptr);
    for (0..buf.len) |i| volatile_buf[i] = 0;
}

fn nowMs() u64 {
    var ts: posix.timespec = undefined;
    _ = posix.system.clock_gettime(posix.CLOCK.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

fn log(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "a: " ++ fmt ++ "\n", args) catch return;
    std.Io.File.stderr().writeStreamingAll(std.Options.debug_io, line) catch {};
}

fn validLoginUser(user: []const u8) bool {
    if (user.len == 0 or user.len > 32) return false;
    if (!(std.ascii.isLower(user[0]) or user[0] == '_')) return false;
    for (user[1..]) |ch| {
        if (!(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '_' or ch == '-')) return false;
    }
    return true;
}

fn configuredLoginUser(environ: std.process.Environ) ?[]const u8 {
    const raw = std.process.Environ.getPosix(environ, "A_LOGIN_USER") orelse return null;
    const user = std.mem.trim(u8, raw, " \t\r\n");
    if (!validLoginUser(user)) {
        log("ignoring invalid A_LOGIN_USER", .{});
        return null;
    }
    return user;
}

/// Consume the LUKS passphrase cached by systemd-cryptsetup, match it to a
/// human account's login password (preferring the installer owner), verify
/// that account through PAM, and copy the matched username into `out`. The
/// cached key is invalidated whether it matches or not.
fn bootHandoffUser(io: Io, gpa: Allocator, preferred: ?[]const u8, out: *[login_match_mod.max_user_len + 1]u8) ?[]const u8 {
    var pass = keyring_mod.readBootPassphrase() catch return null;
    defer pass.deinit();
    if (boot_guard.denyReason(io, gpa)) |reason| {
        log("boot handoff skipped: {s}", .{reason});
        return null;
    }
    const matched = login_match_mod.matchPassword(pass.slice(), preferred) orelse {
        log("cached boot passphrase did not match any login account", .{});
        return null;
    };
    const name = matched.slice();
    if (!pam_auth.authenticateLogin(name, pass.slice())) {
        log("cached boot passphrase rejected for {s}; showing login prompt", .{name});
        return null;
    }
    @memcpy(out[0..name.len], name);
    log("single-password boot login for {s}", .{name});
    return out[0..name.len];
}

const LoginSpawn = union(enum) {
    /// /bin/login -p (no configured single user)
    plain,
    /// /bin/login -p USER: hidden behind a's own password gate, or a manual
    /// username-prefilled fallback; login only prompts for the password.
    prompt: []const u8,
    /// /bin/login -p -f USER: PAM authentication already succeeded.
    trusted: []const u8,
};

/// Spawn `/bin/login` on a fresh PTY with a clean session environment.
/// XDG_SEAT/XDG_VTNR describe the console so pam_systemd registers the
/// authenticated user's session correctly.
fn spawnLoginPty(
    gpa: Allocator,
    environ: std.process.Environ,
    cols: u16,
    rows: u16,
    vt_name: []const u8,
    spawn: LoginSpawn,
) !pty_mod.Pty {
    var argv_buf: [5][]const u8 = undefined;
    var argc: usize = 0;
    argv_buf[argc] = "/bin/login";
    argc += 1;
    argv_buf[argc] = "-p";
    argc += 1;
    switch (spawn) {
        .plain => {},
        .prompt => |user| {
            argv_buf[argc] = user;
            argc += 1;
        },
        .trusted => |user| {
            argv_buf[argc] = "-f";
            argc += 1;
            argv_buf[argc] = user;
            argc += 1;
        },
    }
    var vtnr_buf: [32]u8 = undefined;
    var vtnr: ?[]const u8 = null;
    if (std.mem.startsWith(u8, vt_name, "tty")) {
        const digits = vt_name[3..];
        var all_digits = digits.len > 0;
        for (digits) |ch| if (!std.ascii.isDigit(ch)) {
            all_digits = false;
        };
        if (all_digits) {
            const n = std.fmt.parseInt(u32, digits, 10) catch 0;
            if (n >= 1 and n <= 63) {
                vtnr = std.fmt.bufPrint(&vtnr_buf, "XDG_VTNR={d}", .{n}) catch null;
            }
        }
    }
    var extra_storage: [2][]const u8 = undefined;
    var extra_count: usize = 0;
    extra_storage[extra_count] = "XDG_SEAT=seat0";
    extra_count += 1;
    if (vtnr) |e| {
        extra_storage[extra_count] = e;
        extra_count += 1;
    }
    return pty_mod.spawn(gpa, environ, .{
        .argv = argv_buf[0..argc],
        .cols = cols,
        .rows = rows,
        .nonblocking = true,
        .term = app_mod.term_name,
        .extra_env = extra_storage[0..extra_count],
        .clear_env = &login_clear_env,
    });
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
    locks: u64 = 0,
    unlocks: u64 = 0,
    dpms_cycles: u64 = 0,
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
    output_ppi: f32 = render.font_types.default_dpi,

    // --- terminal / PTY ---
    term: vt.Terminal,
    vt_snap: vt.Snapshot,
    pty: pty_mod.Pty,
    pty_eof: bool = false,
    child_exited: bool = false,
    exit_status: ?pty_mod.ExitStatus = null,
    login_mode: bool = false,
    /// Unprivileged login gate renderer spawned by the root broker.
    greeter_mode: bool = false,
    /// Unprivileged user console session renderer spawned by the broker.
    session_mode: bool = false,
    greeter_fd: c_int = -1,
    exit_requested: bool = false,
    /// True while a's own single-user password gate is shown before a
    /// `--login` child is allowed to run as the configured user.
    login_gate: bool = false,
    respawn_at_ms: u64 = 0,
    /// VT instance name (`tty1`, ...) when running on a named console.
    vt_name_buf: [32]u8 = undefined,
    vt_name_len: usize = 0,

    // --- console lock / idle / DPMS ---
    locked: bool = false,
    lock_input: [128]u8 = undefined,
    lock_len: usize = 0,
    lock_error: bool = false,
    /// User currently owning the console (logged-in user for `--login`).
    session_uid: ?u32 = null,
    lock_user_buf: [64]u8 = undefined,
    lock_user_len: usize = 0,
    lock_gid: u32 = 0,
    lock_home_buf: [256]u8 = undefined,
    lock_home_len: usize = 0,
    lock_cells: std.ArrayListUnmanaged(grid.Cell) = .empty,
    last_activity_ms: u64 = 0,
    dpms_off: bool = false,
    dpms_blank_attempted: bool = false,
    sleeping: bool = false,
    /// logind sleep delay-inhibitor fd (-1 when not held).
    sleep_inhibitor_fd: c_int = -1,
    inhibit_retry_ms: u64 = 0,
    logind_retry_ms: u64 = 0,
    /// Asynchronous PAM unlock attempt in a worker thread.
    pam_pipe_fd: posix.fd_t = -1,
    lock_checking: bool = false,
    locked_hint_pending: bool = false,
    locked_hint_value: bool = false,
    /// Login child lifetime for respawn backoff.
    login_started_ms: u64 = 0,
    respawn_delay_ms: u64 = 300,
    /// Active logind session object path for the login child (empty if none).
    session_path_buf: [256]u8 = undefined,
    session_path_len: usize = 0,
    logind: logind_mod.Logind = .{},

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
    notify_ready_sent: bool = false,
    malloc_trimmed: bool = false,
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
    /// Last `Terminal.clipboardChangeCount` mirrored into the buffers above.
    clipboard_sync: u64 = 0,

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

        // Initial PTY geometry uses the built-in bitmap metrics; the configured
        // font is loaded once after DRM reports the output's physical PPI.
        var font = try app_mod.loadFallbackFont(gpa);
        errdefer font.deinit();
        const fm = font.metrics;
        const cw_px: u32 = @max(1, @as(u32, @intFromFloat(@round(@max(fm.cell_width, 1.0)))));
        const ch_px: u32 = @max(1, @as(u32, @intFromFloat(@round(@max(fm.cell_height, 1.0)))));

        const cols0: u16 = 80;
        const rows0: u16 = 24;
        var term = try vt.Terminal.init(gpa, app_mod.terminalOptions(cols0, rows0, cw_px, ch_px, &cfg, &core_th, appearance, &palette));
        errdefer term.deinit();

        // Effective VT name for console services (`--vt=ttyN` or `--login`
        // deriving it from stdin's tty).
        var vt_scratch: [32]u8 = undefined;
        var vt_name: ?[]const u8 = cli.vt;
        if (cli.login and vt_name == null) {
            vt_name = ctl.stdinConsoleName(&vt_scratch) orelse return error.LoginRequiresVt;
        }

        // `a -- command args...` overrides everything. In `--login` mode (the
        // root getty replacement service) spawn `/bin/login -p`; otherwise
        // run the configured shell (config.shell.command -> $SHELL -> /bin/sh).
        const login_mode = cli.login;
        const greeter_mode = cli.greeter;
        const session_mode = cli.session;
        const login_user: ?[]const u8 = if (login_mode) configuredLoginUser(environ) else null;
        var login_gate_initial = false;
        var boot_user_buf: [login_match_mod.max_user_len + 1]u8 = undefined;
        var owned_argv: ?[]const []const u8 = null;
        if (cli.command.len == 0 and !login_mode and !greeter_mode) owned_argv = try cfg.shellArgv(gpa, environ);
        defer if (owned_argv) |a| core.Config.freeShellArgv(gpa, a);
        var pty = if (login_mode) blk: {
            if (bootHandoffUser(io, gpa, login_user, &boot_user_buf)) |matched| {
                break :blk try spawnLoginPty(gpa, environ, cols0, rows0, vt_name.?, .{ .trusted = matched });
            }
            if (login_user != null or login_match_mod.hasCandidateUsers()) {
                login_gate_initial = true;
                if (login_user) |user| {
                    break :blk try spawnLoginPty(gpa, environ, cols0, rows0, vt_name.?, .{ .prompt = user });
                }
                break :blk try spawnLoginPty(gpa, environ, cols0, rows0, vt_name.?, .plain);
            }
            break :blk try spawnLoginPty(gpa, environ, cols0, rows0, vt_name.?, .plain);
        } else if (greeter_mode) blk: {
            // The greeter has no real child output; keep a quiet placeholder
            // so the shared DrmApp event loop and PTY fields stay valid.
            const argv = [_][]const u8{ "/usr/bin/sleep", "2147483647" };
            break :blk try pty_mod.spawn(gpa, environ, .{
                .argv = argv[0..],
                .cols = cols0,
                .rows = rows0,
                .nonblocking = true,
                .term = app_mod.term_name,
            });
        } else blk: {
            const argv: []const []const u8 = if (cli.command.len > 0) cli.command else owned_argv.?;
            break :blk try pty_mod.spawn(gpa, environ, .{
                .argv = argv,
                .executable = if (cli.command.len == 0) cfg.shellCommand(environ) else null,
                .cols = cols0,
                .rows = rows0,
                .nonblocking = true,
                .term = app_mod.term_name,
            });
        };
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

        var console_runtime_ok = false;
        if (login_mode) {
            console_runtime_ok = if (ensureConsoleRuntimeDir()) |_| true else |err| blk: {
                log("console runtime dir /run/a unavailable or unsafe ({s}); control socket disabled", .{@errorName(err)});
                break :blk false;
            };
        }
        const sock_path = if (login_mode and console_runtime_ok)
            try ctl.consoleSocketPath(gpa, vt_name.?)
        else
            try ctl.socketPath(gpa, environ);
        defer gpa.free(sock_path);
        var server_opt: ?ctl.Server = if ((login_mode and !console_runtime_ok) or greeter_mode) null else ctl.Server.start(io, gpa, sock_path, .{
            .ctx = app,
            .on_request = onRequest,
            .authorize = if (login_mode) authorizePeer else null,
            .socket_mode = 0o600,
            .dir_mode = if (login_mode) 0o755 else 0o700,
        }) catch |err| blk: {
            log("control socket unavailable ({s})", .{@errorName(err)});
            break :blk null;
        };
        if (server_opt) |*srv| {
            if (login_mode) srv.timeout_ms = 500;
        }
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
            .login_mode = login_mode,
            .greeter_mode = greeter_mode,
            .session_mode = session_mode,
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
        if (vt_name) |n| app.setVtName(n);
        app.last_activity_ms = nowMs();
        app.login_started_ms = app.last_activity_ms;
        if (greeter_mode) {
            const fd = broker_proto.connectBroker() orelse {
                log("greeter cannot connect to the console broker at {s}", .{broker_proto.socket_path});
                return error.GreeterBrokerUnavailable;
            };
            app.greeter_fd = fd;
            app.session_uid = null;
            app.beginLoginGate(null);
        } else if (login_mode) {
            if (app.have_server) {
                app.publishControlPts();
            } else {
                app.removeControlPts();
            }
            if (login_gate_initial) app.beginLoginGate(login_user);
            app.feedIssue();
        } else {
            const uid = std.c.getuid();
            app.session_uid = uid;
            app.resolveLockUserFromUid(uid);
        }
        return app;
    }

    /// Create `/run/a` as a root-owned 0755 directory, refusing symlinks or
    /// directories writable by other users before the control socket is bound.
    fn ensureConsoleRuntimeDir() !void {
        _ = csys.mkdir("/run/a", 0o755);
        var st: csys.struct_stat = undefined;
        if (csys.lstat("/run/a", &st) != 0) return error.RuntimeDirUnavailable;
        const ifmt = st.st_mode & 0o170000;
        if (ifmt != 0o040000) return error.RuntimeDirUnsafe;
        if (st.st_uid != 0) return error.RuntimeDirUnsafe;
        if ((st.st_mode & 0o022) != 0) return error.RuntimeDirUnsafe;
        if (csys.chmod("/run/a", 0o755) != 0) return error.RuntimeDirUnavailable;
    }

    /// Transfer ownership of the root console control socket to the logged-in
    /// user while a session is active (root retains access by privilege).
    fn setSocketOwner(self: *DrmApp, uid: u32) void {
        if (!self.login_mode or !self.have_server) return;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = self.server.path;
        if (path.len >= buf.len) return;
        @memcpy(buf[0..path.len], path);
        buf[path.len] = 0;
        const z: [*:0]const u8 = @ptrCast(&buf);
        const gid: u32 = 0xFFFF_FFFF; // leave group unchanged
        if (std.os.linux.chown(z, uid, gid) != 0) {
            log("control socket chown failed (uid {d})", .{uid});
        }
    }

    /// Publish the PTY slave path of the current login session so `actl` run
    /// inside the console shell can find `/run/a/<vt>.sock` (stdin there is a
    /// pts, not the VT device).
    fn publishControlPts(self: *DrmApp) void {
        if (!self.login_mode or !self.have_server or self.pty.pts_number < 0) return;
        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "/run/a/{s}.pts", .{self.vtName()}) catch return;
        var content_buf: [32]u8 = undefined;
        const content = std.fmt.bufPrint(&content_buf, "/dev/pts/{d}\n", .{self.pty.pts_number}) catch return;
        std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = content }) catch |err| {
            log("failed to publish console pts mapping ({s})", .{@errorName(err)});
        };
    }

    fn removeControlPts(self: *DrmApp) void {
        if (!self.login_mode or self.vt_name_len == 0) return;
        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "/run/a/{s}.pts", .{self.vtName()}) catch return;
        std.Io.Dir.cwd().deleteFile(self.io, path) catch {};
    }

    fn setVtName(self: *DrmApp, name: []const u8) void {
        const n = @min(name.len, self.vt_name_buf.len);
        @memcpy(self.vt_name_buf[0..n], name[0..n]);
        self.vt_name_len = n;
    }

    fn vtName(self: *const DrmApp) []const u8 {
        return self.vt_name_buf[0..self.vt_name_len];
    }

    fn feedIssue(self: *DrmApp) void {
        if (!self.login_mode) return;
        const text = issue_mod.build(self.io, self.gpa, self.vtName()) catch |err| blk: {
            log("issue load failed: {s}", .{@errorName(err)});
            break :blk null;
        };
        if (text) |t| {
            defer self.gpa.free(t);
            self.term.feed(t) catch {};
        }
    }

    /// Application control-socket policy for the root getty service: root and
    /// the user currently logged in on this console may control it.
    fn authorizePeer(ctx: ?*anyopaque, peer: ctl.Peer) bool {
        const self: *DrmApp = @ptrCast(@alignCast(ctx orelse return false));
        if (peer.uid == 0) return true;
        const uid = self.session_uid orelse return false;
        return peer.uid == uid;
    }

    fn destroy(self: *DrmApp) void {
        if (self.greeter_fd >= 0) {
            _ = csys.close(self.greeter_fd);
            self.greeter_fd = -1;
        }
        self.removeControlPts();
        self.releaseSleepInhibitor();
        if (self.pam_pipe_fd >= 0) {
            _ = csys.close(self.pam_pipe_fd);
            self.pam_pipe_fd = -1;
        }
        self.logind.deinit();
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
        self.lock_cells.deinit(self.gpa);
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
        // Switching away from the VT locks an active login session.
        if ((self.login_mode or self.session_mode) and self.cfg.console.lock_on_vt_switch and self.canLock()) self.lockScreen();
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
        if (self.input_ctx) |*ctx| {
            ctx.pause();
            // Key releases that happen while the VT is away are not
            // delivered; clear modifier/button state so input does not stay
            // stuck (e.g. Alt held after Alt+F1).
            if (self.kbd) |*k| k.reset();
            self.pointer.resetTransient();
            self.pointer_mods = .{};
        }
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
        _ = malloc_trim(0);
        self.repeat_key = null;
        self.dpms_off = false;
        self.dpms_blank_attempted = false;
    }

    fn configuredGpuMode(self: *DrmApp) core.GpuMode {
        if (std.process.Environ.getPosix(self.environ, "A_RENDERER")) |raw| {
            if (raw.len > 0) {
                if (std.mem.eql(u8, raw, "off") or std.mem.eql(u8, raw, "cpu")) return .off;
                if (std.mem.eql(u8, raw, "on") or std.mem.eql(u8, raw, "gpu")) return .on;
                if (std.mem.eql(u8, raw, "auto")) return .auto;
            }
        }
        return self.cfg.render.gpu;
    }

    fn hasRenderNode(self: *DrmApp) bool {
        var i: u32 = 128;
        while (i < 192) : (i += 1) {
            var buf: [40]u8 = undefined;
            const path = std.fmt.bufPrint(&buf, "/dev/dri/renderD{d}", .{i}) catch continue;
            _ = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch continue;
            return true;
        }
        return false;
    }

    fn enableSession(self: *DrmApp) void {
        if (self.active) return;
        self.enableSessionInner() catch |err| {
            log("seat enable failed: {s}", .{@errorName(err)});
            self.teardownSession();
            return;
        };
        self.active = true;
        self.dpms_off = false;
        self.dpms_blank_attempted = false;
        self.last_activity_ms = nowMs();
        self.dirty = true;
        self.held_dirty = false;
        self.blink_on = true;
        self.blink_next_ms = nowMs() + blink_period_ms;
        self.syncPointerMode();
        if (self.input_ctx) |*ctx| {
            ctx.unpause() catch |err| log("libinput unpause failed: {s}", .{@errorName(err)});
            // libinput_resume() queues device-added events internally; pump
            // them now instead of waiting for the fd to become readable.
            self.pumpInput(nowMs());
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
                .initial_color = (@as(u32, self.rtheme.background.r) << 16) |
                    (@as(u32, self.rtheme.background.g) << 8) |
                    @as(u32, self.rtheme.background.b),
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
        self.output_ppi = render.font_types.ppiFromPhysical(
            self.out.width,
            self.out.height,
            self.out.target.mm_width,
            self.out.target.mm_height,
        ) orelse render.font_types.default_dpi;
        // Font metrics depend on panel DPI: reload the current point size for
        // this output before deriving terminal geometry below.
        try self.reloadFont();
        self.stats.enables += 1;

        // 2. GPU path: GBM/EGL presenter + GLES3 renderer. Any failure degrades
        //    to the CPU frame renderer on the existing modeset.
        //
        //    In `auto` mode, skip Mesa/llvmpipe entirely when the DRM device
        //    is software-only (no render node, or a known virtual/software
        //    driver) or when LIBGL_ALWAYS_SOFTWARE is requested. The CPU
        //    path is fast for console text and avoids ~95 MiB of llvmpipe /
        //    LLVM memory. `[render] gpu = "on"` / A_RENDERER=gpu forces the
        //    GL attempt; "off"/cpu always uses the CPU path.
        const gpu_mode = self.configuredGpuMode();
        var try_gpu = gpu_mode != .off;
        var skip_reason: []const u8 = "";
        if (gpu_mode == .off) {
            skip_reason = "disabled by [render] gpu/A_RENDERER";
        } else if (gpu_mode == .auto) {
            if (std.process.Environ.getPosix(self.environ, "LIBGL_ALWAYS_SOFTWARE")) |sw| {
                if (sw.len > 0 and !std.mem.eql(u8, sw, "0")) {
                    try_gpu = false;
                    skip_reason = "LIBGL_ALWAYS_SOFTWARE";
                }
            }
            if (try_gpu) {
                var vbuf: [192]u8 = undefined;
                const ver = device_mod.versionInfo(self.device.fd, &vbuf);
                if (isSoftwareDrmDriver(ver.name)) {
                    try_gpu = false;
                    skip_reason = "software DRM driver";
                }
            }
            if (try_gpu and !self.hasRenderNode()) {
                try_gpu = false;
                skip_reason = "no DRM render node";
            }
        }
        if (try_gpu) {
            self.presenter.init(self.gpa, self.device.fd, self.out.width, self.out.height, 3) catch |err| {
                log("EGL/GBM presenter unavailable ({s}); using CPU renderer", .{@errorName(err)});
            };
        } else {
            log("GPU renderer skipped ({s}); using CPU renderer", .{skip_reason});
        }
        if (self.presenter.egl_initialized and self.presenter.gles_major >= 3 and
            gpu_mode == .auto and isSoftwareGlRenderer(self.presenter.glRenderer()))
        {
            log("software GL renderer ({s}); using CPU renderer", .{self.presenter.glRenderer()});
            self.presenter.deinit();
        } else if (self.presenter.egl_initialized and self.presenter.gles_major >= 3) {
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
            log("DRM output {d}x{d} @ {d:.0} PPI ({s}, {s}); GLES3 via {s}", .{
                self.out.width,
                self.out.height,
                self.output_ppi,
                @tagName(self.out.backend),
                self.device.path(),
                self.presenter.glRenderer(),
            });
        } else {
            log("DRM output {d}x{d} @ {d:.0} PPI ({s}, {s}); CPU fallback", .{
                self.out.width,
                self.out.height,
                self.output_ppi,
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
        self.out.ensureDumbBuffers() catch |err| {
            log("CPU fallback dumb buffers unavailable: {s}", .{@errorName(err)});
        };
        self.ensureCpuFrame() catch |err| log("CPU frame allocation failed: {s}", .{@errorName(err)});
        _ = mallopt(M_TRIM_THRESHOLD, 64 * 1024);
        _ = malloc_trim(0);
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
        var new_font = try app_mod.loadConfiguredFont(self.gpa, self.cli, &self.cfg, self.font_size_override, self.output_ppi);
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
        var loaded = try core.loadForConsole(self.io, self.gpa, self.environ);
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

    fn processVtPending(self: *DrmApp) void {
        switch (g_vt_pending.swap(0, .seq_cst)) {
            1 => self.session.vtRelease(),
            2 => self.session.vtAcquire(),
            else => {},
        }
    }

    fn earlierDeadline(current: ?u64, candidate: u64) ?u64 {
        if (candidate == 0) return current;
        return if (current) |c| @min(c, candidate) else candidate;
    }

    fn cursorBlinkActive(self: *const DrmApp) bool {
        return self.active and !self.locked and !self.dpms_off and !self.sleeping and
            self.vt_snap.cursor.blinking and self.vt_snap.cursor.visible;
    }

    /// Next timer deadline in the monotonic millisecond clock, or null when
    /// the loop may sleep until an fd/signal event arrives. This lets the
    /// idle console stay fully asleep between events (no 20 Hz polling).
    fn nextWakeMs(self: *DrmApp, now: u64) ?u64 {
        var next: ?u64 = null;
        if (self.child_exited and self.login_mode and self.respawn_at_ms != 0) {
            next = earlierDeadline(next, self.respawn_at_ms);
        }
        if (self.pty_eof and !self.child_exited) next = earlierDeadline(next, now +| 50);
        if (self.repeat_key) |r| next = earlierDeadline(next, r.next_ms);
        if (self.dirty and self.active and !self.dpms_off and !self.sleeping) {
            // A frame queued by startup, PTY output, input or a VT switch must
            // be drawn before sleeping; otherwise the initial login screen (or
            // the last key echo) could stay unpainted until the next event.
            if (self.render_retry_ms <= now) return now;
            next = earlierDeadline(next, self.render_retry_ms);
        }
        if (self.active and self.pointer.autoScroll() != null and self.autoscroll_next_ms != 0) {
            next = earlierDeadline(next, self.autoscroll_next_ms);
        }
        if (self.pointer.cursor.nextDeadlineMs()) |deadline| next = earlierDeadline(next, deadline);
        if (self.cursorBlinkActive()) {
            next = earlierDeadline(next, if (self.blink_next_ms != 0) self.blink_next_ms else now +| blink_period_ms);
        }
        if (self.last_activity_ms != 0 and !self.sleeping) {
            const ccfg = &self.cfg.console;
            if ((self.login_mode or self.session_mode) and ccfg.lock_timeout > 0 and !self.locked and self.canLock()) {
                next = earlierDeadline(next, self.last_activity_ms +| @as(u64, ccfg.lock_timeout) * 1000);
            }
            if (ccfg.dpms_timeout > 0 and !self.dpms_off and !self.dpms_blank_attempted) {
                next = earlierDeadline(next, self.last_activity_ms +| @as(u64, ccfg.dpms_timeout) * 1000);
            }
        }
        if (!self.logind.isActive() and self.logind_retry_ms != 0) {
            next = earlierDeadline(next, self.logind_retry_ms);
        }
        if (self.logind.isActive() and self.sleep_inhibitor_fd < 0 and !self.sleeping and self.inhibit_retry_ms != 0) {
            next = earlierDeadline(next, self.inhibit_retry_ms);
        }
        return next;
    }

    fn pollTimeoutMs(self: *DrmApp, now: u64) i32 {
        const deadline = self.nextWakeMs(now) orelse return -1;
        if (deadline <= now) return 0;
        const delta = @min(deadline - now, 86_400_000);
        return @intCast(delta);
    }

    fn loop(self: *DrmApp) !void {
        log("seat {s} ({s}); control socket {s}", .{
            self.session.seatName(),
            @tagName(self.session.kind),
            if (self.have_server) self.server.path else "unavailable",
        });
        while (!g_stop.load(.seq_cst) and !self.exit_requested) {
            self.processVtPending();
            if (!self.pty_eof) self.drainPty();
            if (self.pty_eof and !self.child_exited) self.reapChild();
            if (self.child_exited) {
                if (!self.login_mode) break;
                if (nowMs() >= self.respawn_at_ms) self.restartLoginSession();
            }
            self.flushLockedHint();

            var fds: [16]posix.pollfd = undefined;
            var n: usize = 0;
            var pty_idx: ?usize = null;
            var sess_idx: ?usize = null;
            var input_idx: ?usize = null;
            var ctl_idx: ?usize = null;
            var logind_idx: ?usize = null;
            var pam_idx: ?usize = null;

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
            if (self.logind.isActive()) {
                const lfd = self.logind.fd();
                if (lfd >= 0) {
                    logind_idx = n;
                    fds[n] = .{ .fd = lfd, .events = self.logind.events(), .revents = 0 };
                    n += 1;
                }
            }
            if (self.pam_pipe_fd >= 0) {
                pam_idx = n;
                fds[n] = .{ .fd = self.pam_pipe_fd, .events = posix.POLL.IN, .revents = 0 };
                n += 1;
            }

            const timeout_ms = self.pollTimeoutMs(nowMs());
            var ts: posix.timespec = undefined;
            var timeout_ptr: ?*const posix.timespec = null;
            if (timeout_ms >= 0) {
                const ms: i64 = timeout_ms;
                ts = .{
                    .sec = @intCast(@divTrunc(ms, 1000)),
                    .nsec = @intCast(@mod(ms, 1000) * std.time.ns_per_ms),
                };
                timeout_ptr = &ts;
            }
            var rc: usize = 0;
            if (posix.ppoll(fds[0..n], timeout_ptr, null)) |ready| {
                rc = ready;
            } else |err| switch (err) {
                error.SignalInterrupt => {},
                error.SystemResources => {
                    std.Io.sleep(self.io, .fromMilliseconds(10), .awake) catch {};
                    continue;
                },
                else => continue,
            }

            // Seat events first: enable/disable callbacks may change `active`.
            if (sess_idx) |i| {
                if (fds[i].revents != 0) {
                    self.session.dispatch(0) catch |err| log("seat dispatch failed: {s}", .{@errorName(err)});
                }
            }

            const now = nowMs();
            if (rc > 0) {
                if (logind_idx) |i| {
                    if (fds[i].revents != 0) {
                        self.logind.process();
                        while (self.logind.nextEvent()) |ev| self.handleLogindEvent(ev);
                        if (!self.logind.isActive()) {
                            log("logind D-Bus connection lost; will reconnect", .{});
                            self.logind_retry_ms = now + 2000;
                        }
                    }
                }
                if (pam_idx) |i| {
                    if (fds[i].revents != 0) {
                        self.finishPamCheck(now, (fds[i].revents & (posix.POLL.HUP | posix.POLL.ERR)) != 0);
                    }
                }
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
            self.processVtPending();

            self.runTimers(nowMs());
            self.flushLockedHint();

            if (self.active and !self.dpms_off and !self.sleeping and self.dirty and nowMs() >= self.render_retry_ms) {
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
        // Reconnect logind after a bus failure and keep a sleep delay
        // inhibitor armed while awake.
        if (!self.logind.isActive() and now >= self.logind_retry_ms) {
            self.logind_retry_ms = now + 2000;
            self.logind.init() catch {};
            if (self.logind.isActive()) {
                log("logind D-Bus connected", .{});
                self.adoptLogindSession();
                self.acquireSleepInhibitor();
            }
        }
        if (self.logind.isActive() and self.sleep_inhibitor_fd < 0 and !self.sleeping and now >= self.inhibit_retry_ms) {
            self.inhibit_retry_ms = now + 5000;
            self.acquireSleepInhibitor();
        }
        if (self.last_activity_ms != 0 and !self.sleeping) {
            const idle = now -| self.last_activity_ms;
            const ccfg = &self.cfg.console;
            if ((self.login_mode or self.session_mode) and ccfg.lock_timeout > 0 and !self.locked and self.canLock() and
                idle >= @as(u64, ccfg.lock_timeout) * 1000)
            {
                self.lockScreen();
            }
            if (ccfg.dpms_timeout > 0 and idle >= @as(u64, ccfg.dpms_timeout) * 1000) {
                self.blankDisplay();
            }
        }
        // Cursor blink: only run the blink timer while a blinking cursor is
        // actually visible (never locked, DPMS-off or suspended), so an idle
        // screen can sleep between events.
        if (self.cursorBlinkActive()) {
            if (self.blink_next_ms == 0) self.blink_next_ms = now + blink_period_ms;
            if (now >= self.blink_next_ms) {
                self.blink_next_ms = now + blink_period_ms;
                self.blink_on = !self.blink_on;
                self.dirty = true;
            }
        } else {
            self.blink_next_ms = 0;
            self.blink_on = true;
        }

        // Software key autorepeat (normal keys and repeatable hardware keys).
        if (self.repeat_key) |*r| {
            if (now >= r.next_ms) {
                if (system_keys.actionForEvdev(r.code)) |action| {
                    self.performSystemAction(action);
                    r.next_ms = now + r.interval_ms;
                } else {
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
            self.syncClipboard();
            self.flushReplies();
            self.syncPointerMode();
            self.dirty = true;
            self.blink_on = true;
            self.blink_next_ms = nowMs() + blink_period_ms;
        }
        if (self.pty_eof) self.reapChild();
    }

    /// Reap the PTY child without blocking the event loop. Called after PTY
    /// EOF and polled each loop iteration until the process is gone.
    fn reapChild(self: *DrmApp) void {
        if (self.child_exited) return;
        const st = (self.pty.tryWait() catch null) orelse return;
        self.exit_status = st;
        self.child_exited = true;
        self.repeat_key = null;
        if (self.login_mode) {
            const lived = nowMs() -| self.login_started_ms;
            if (lived < 2000) {
                self.respawn_delay_ms = @min(self.respawn_delay_ms * 2, 5000);
            } else {
                self.respawn_delay_ms = 300;
            }
            self.respawn_at_ms = nowMs() + self.respawn_delay_ms;
        }
    }

    fn restartLoginSession(self: *DrmApp) void {
        var new_term = vt.Terminal.init(self.gpa, app_mod.terminalOptions(
            self.cols,
            self.rows,
            self.cell_w_px,
            self.cell_h_px,
            &self.cfg,
            &self.core_theme,
            self.appearance,
            &self.vt_palette,
        )) catch |err| {
            log("login respawn terminal init failed: {s}", .{@errorName(err)});
            self.respawn_at_ms = nowMs() + 1000;
            return;
        };
        const login_user: ?[]const u8 = configuredLoginUser(self.environ);
        const spawn: LoginSpawn = if (login_user) |user| .{ .prompt = user } else .plain;
        const new_pty = spawnLoginPty(self.gpa, self.environ, self.cols, self.rows, self.vtName(), spawn) catch |err| {
            new_term.deinit();
            log("login respawn failed: {s}", .{@errorName(err)});
            self.respawn_at_ms = nowMs() + 1000;
            return;
        };
        var old_term = self.term;
        var old_pty = self.pty;
        self.term = new_term;
        self.pty = new_pty;
        // Publish the new PTY mapping before closing the old PTY (whose pts
        // number the kernel may immediately reuse for another process).
        self.publishControlPts();
        old_term.deinit();
        old_pty.deinit();

        // The previous login session is gone: clear its identity and any
        // lock state before showing the fresh login prompt.
        if (self.session_path_len != 0 and self.logind.isActive()) {
            self.logind.setLockedHint(self.sessionPath(), false);
        }
        self.clearSessionPath();
        self.session_uid = null;
        self.lock_user_len = 0;
        self.setSocketOwner(0);
        self.locked_hint_pending = false;
        self.clearLockState();

        self.login_started_ms = nowMs();
        self.pty_eof = false;
        self.child_exited = false;
        self.exit_status = null;
        self.repeat_key = null;
        self.pointer_mods = .{};
        self.consumed_keys = @splat(false);
        if (login_user != null or login_match_mod.hasCandidateUsers()) {
            self.beginLoginGate(login_user);
        } else {
            self.feedIssue();
        }
        self.blink_on = true;
        self.blink_next_ms = nowMs() + blink_period_ms;
        self.last_activity_ms = nowMs();
        self.dirty = true;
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
        var lock_snapshot: grid.Snapshot = undefined;
        var view_snapshot: *const grid.Snapshot = &built.snapshot;
        if (self.locked) {
            const lc = built.snapshot.cols;
            const lr = built.snapshot.rows;
            self.lock_cells.resize(self.gpa, @as(usize, lc) * @as(usize, lr)) catch |err| {
                self.renderFailed("lock screen allocation failed", err);
                return;
            };
            self.fillLockScreen(self.lock_cells.items, lc, lr);
            lock_snapshot = .{ .cells = self.lock_cells.items, .cols = lc, .rows = lr };
            view_snapshot = &lock_snapshot;
        }
        const opts: grid.RenderOptions = .{
            .theme = &self.rtheme,
            .cursor = if (self.locked) null else built.cursor,
            .selection = if (self.locked) null else built.selection,
            .blending = app_mod.renderBlending(self.cfg.render.alpha_blending),
        };
        self.stats.frames += 1;

        if (self.gpu_active) {
            if (self.gpu) |*gpu| {
                render_list_mod.build(&self.render_list, view_snapshot, &self.font, &self.atlas, opts) catch |err| {
                    // e.g. GlyphAtlasOverflow: keep the previous frame on
                    // screen and retry after a short backoff.
                    self.renderFailed("render list build failed", err);
                    return;
                };
                if (!self.locked and self.pointer.cursor.visible) appendPointerQuads(&self.render_list, self.pointer.position);

                if (self.locked) {
                    self.image_list.clear();
                } else {
                    self.buildGpuImageList() catch |err| {
                        self.logThrottled("image list build failed: {s}", .{@errorName(err)});
                        self.image_list.clear();
                    };
                }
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
                    .blending = app_mod.renderBlending(self.cfg.render.alpha_blending),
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
                if (self.out.fb_count > 0) self.out.releaseDumbBuffers();
                if (!self.malloc_trimmed) {
                    _ = malloc_trim(0);
                    self.malloc_trimmed = true;
                }
                self.notifyReady();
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
        if (self.locked) {
            self.image_list.clear();
        } else {
            self.buildCpuImageList() catch |err| {
                self.logThrottled("CPU image list build failed: {s}", .{@errorName(err)});
                self.image_list.clear();
            };
        }
        if (self.image_list.oom) {
            self.logThrottled("CPU image list allocation failed; skipping images", .{});
            self.image_list.clear();
        }
        render.cpu_layers.paintLayered(
            frame,
            view_snapshot,
            &self.font,
            &self.atlas,
            opts,
            &self.image_list,
            self.cpu_image_refs.items,
        ) catch |err| {
            self.renderFailed("CPU render failed", err);
            return;
        };
        if (!self.locked and self.pointer.cursor.visible) drawPointerCpu(frame, self.pointer.position);
        self.out.presentPixels(frame.pixels, frame.stride) catch |err| {
            self.renderFailed("presentPixels failed", err);
            return;
        };
        self.stats.cpu_frames += 1;
        if (!self.malloc_trimmed) {
            _ = malloc_trim(0);
            self.malloc_trimmed = true;
        }
        self.notifyReady();
        self.dirty = false;
        self.render_retry_ms = 0;
    }

    fn notifyReady(self: *DrmApp) void {
        if (self.notify_ready_sent) return;
        if (self.greeter_mode) {
            if (self.greeter_fd >= 0 and broker_proto.sendReady(self.greeter_fd)) {
                self.notify_ready_sent = true;
            }
            return;
        }
        self.notify_ready_sent = true;
        notify_mod.ready(self.environ);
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

    fn noteActivity(self: *DrmApp, now_ms: u64) void {
        self.last_activity_ms = now_ms;
        self.dpms_blank_attempted = false;
        self.wakeDisplay();
    }

    /// Paint the lock/login gate before a display is turned back on. The
    /// panel resumes on the last scanned-out buffer; without this the old tmux
    /// frame can flash before the event loop draws the lock screen.
    fn renderLockedFrameNow(self: *DrmApp) void {
        if (!self.active or !self.locked) return;
        self.renderFrame() catch |err| {
            self.logThrottled("pre-wake lock render failed: {s}", .{@errorName(err)});
        };
    }

    fn wakeDisplay(self: *DrmApp) void {
        if (!self.dpms_off) return;
        self.renderLockedFrameNow();
        if (!self.out.setDpms(true)) log("DPMS on failed", .{});
        self.dpms_off = false;
        self.dpms_blank_attempted = false;
        self.applyGamma();
        self.last_activity_ms = nowMs();
        self.stats.dpms_cycles += 1;
        log("DPMS on (input)", .{});
        self.dirty = true;
    }

    fn blankDisplay(self: *DrmApp) void {
        if (self.dpms_off or !self.active or self.sleeping or self.dpms_blank_attempted) return;
        self.dpms_blank_attempted = true;
        self.renderLockedFrameNow();
        if (self.out.setDpms(false)) {
            self.dpms_off = true;
            self.stats.dpms_cycles += 1;
            log("DPMS off (idle)", .{});
        } else {
            self.logThrottled("DPMS off unsupported on this connector", .{});
        }
    }

    // -----------------------------------------------------------------------
    // Logind session, lock screen and suspend handling
    // -----------------------------------------------------------------------

    fn sessionPath(self: *const DrmApp) []const u8 {
        return self.session_path_buf[0..self.session_path_len];
    }

    fn setSessionPath(self: *DrmApp, path: []const u8) bool {
        if (path.len > self.session_path_buf.len) return false;
        @memcpy(self.session_path_buf[0..path.len], path);
        self.session_path_len = path.len;
        return true;
    }

    fn clearSessionPath(self: *DrmApp) void {
        self.session_path_len = 0;
    }

    /// Queue a logind `LockedHint` update. The actual synchronous D-Bus call
    /// is made by `flushLockedHint()` in the main loop, never inside a
    /// VT-release callback or a sd-bus match handler.
    fn syncLockedHint(self: *DrmApp) void {
        self.locked_hint_value = self.locked;
        self.locked_hint_pending = true;
    }

    fn flushLockedHint(self: *DrmApp) void {
        if (!self.locked_hint_pending) return;
        self.locked_hint_pending = false;
        if (self.session_path_len != 0 and self.logind.isActive()) {
            self.logind.setLockedHint(self.sessionPath(), self.locked_hint_value);
        }
    }

    /// True when there is a logged-in user that can be locked and unlocked.
    fn canLock(self: *const DrmApp) bool {
        if (self.session_uid == null) return false;
        if (self.login_mode and self.session_uid.? == 0) return false;
        return self.lock_user_len != 0;
    }

    /// Resolve a uid to a login name through NSS (`getpwuid_r`). On failure
    /// the name is cleared so the lock screen refuses to lock instead of
    /// falling back to an unrelated account.
    fn resolveLockUserFromUid(self: *DrmApp, uid: u32) void {
        self.lock_user_len = 0;
        self.lock_gid = 0;
        self.lock_home_len = 0;
        var pwd: csys.struct_passwd = undefined;
        var result: ?*csys.struct_passwd = null;
        var buf: [4096]u8 = undefined;
        if (csys.getpwuid_r(uid, &pwd, &buf, buf.len, &result) != 0 or result == null) return;
        const name_ptr = pwd.pw_name orelse return;
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(name_ptr)));
        if (name.len == 0 or name.len > self.lock_user_buf.len) return;
        @memcpy(self.lock_user_buf[0..name.len], name);
        self.lock_user_len = name.len;
        self.lock_gid = pwd.pw_gid;
        if (pwd.pw_dir) |dir_ptr| {
            const home = std.mem.span(@as([*:0]const u8, @ptrCast(dir_ptr)));
            if (home.len > 0 and home.len <= self.lock_home_buf.len) {
                @memcpy(self.lock_home_buf[0..home.len], home);
                self.lock_home_len = home.len;
            }
        }
    }

    fn copyLockUserName(self: *DrmApp, name: []const u8) void {
        if (name.len == 0 or name.len > self.lock_user_buf.len) {
            self.lock_user_len = 0;
            return;
        }
        @memcpy(self.lock_user_buf[0..name.len], name);
        self.lock_user_len = name.len;
    }

    /// Adopt a logind session for the current login child. Returns true when
    /// the session path fits and was committed.
    fn adoptSessionInfo(self: *DrmApp, info: logind_mod.SessionInfo) bool {
        if (!self.setSessionPath(info.path.slice())) {
            log("logind session path too long; session tracking disabled", .{});
            return false;
        }
        self.session_uid = info.uid;
        self.resolveLockUserFromUid(info.uid);
        if (self.lock_user_len == 0 and info.name.slice().len != 0) {
            self.copyLockUserName(info.name.slice());
        }
        self.setSocketOwner(info.uid);
        self.syncLockedHint();
        log("login session {s} for {s} (uid {d})", .{ self.sessionPath(), self.lock_user_buf[0..self.lock_user_len], info.uid });
        return true;
    }

    /// Adopt an already-existing logind session for the current login child
    /// (normally sessions are announced via `SessionNew`).
    fn adoptLogindSession(self: *DrmApp) void {
        if ((!self.login_mode and !self.session_mode) or !self.logind.isActive() or self.session_path_len != 0) return;
        const pid: u32 = if (self.login_mode) @intCast(self.pty.child) else @intCast(std.c.getpid());
        const info = self.logind.findSessionByLeader(pid) orelse return;
        _ = self.adoptSessionInfo(info);
    }

    fn sessionPathEql(self: *const DrmApp, path: []const u8) bool {
        return self.session_path_len != 0 and std.mem.eql(u8, path, self.sessionPath());
    }

    fn clearLockState(self: *DrmApp) void {
        self.cancelPamCheck();
        self.locked = false;
        self.login_gate = false;
        self.lock_checking = false;
        self.lock_len = 0;
        self.lock_error = false;
        secureZeroBytes(&self.lock_input);
    }

    /// Show a's own minimal password-only login gate. The hidden `/bin/login`
    /// child behind it only becomes the session after PAM accepts a password;
    /// `user` is the preferred installer owner (may be null for multi-user).
    fn beginLoginGate(self: *DrmApp, user: ?[]const u8) void {
        if (user) |u| {
            self.copyLockUserName(u);
        } else {
            self.lock_user_len = 0;
            self.lock_gid = 0;
            self.lock_home_len = 0;
        }
        self.session_uid = null;
        self.cancelPamCheck();
        self.login_gate = true;
        self.locked = true;
        self.lock_checking = false;
        self.lock_len = 0;
        self.lock_error = false;
        secureZeroBytes(&self.lock_input);
        self.repeat_key = null;
        self.last_activity_ms = nowMs();
        self.dirty = true;
    }

    /// PAM accepted the gate password: replace the hidden login child with a
    /// pre-authenticated `/bin/login -f USER -p` session on a fresh VT grid.
    fn completeLoginGate(self: *DrmApp) void {
        if (self.lock_user_len == 0) {
            self.lock_error = true;
            self.dirty = true;
            return;
        }
        var new_term = vt.Terminal.init(self.gpa, app_mod.terminalOptions(
            self.cols,
            self.rows,
            self.cell_w_px,
            self.cell_h_px,
            &self.cfg,
            &self.core_theme,
            self.appearance,
            &self.vt_palette,
        )) catch |err| {
            log("login terminal init failed: {s}", .{@errorName(err)});
            self.lock_error = true;
            self.dirty = true;
            return;
        };
        const new_pty = spawnLoginPty(self.gpa, self.environ, self.cols, self.rows, self.vtName(), .{
            .trusted = self.lock_user_buf[0..self.lock_user_len],
        }) catch |err| {
            new_term.deinit();
            log("login spawn failed: {s}", .{@errorName(err)});
            self.lock_error = true;
            self.dirty = true;
            return;
        };
        var old_term = self.term;
        var old_pty = self.pty;
        self.term = new_term;
        self.pty = new_pty;
        self.publishControlPts();
        old_pty.signal(posix.SIG.HUP);
        old_term.deinit();
        old_pty.deinit();
        // Reap the hidden login waiting behind the gate so it cannot linger
        // as a zombie for the lifetime of the console service.
        _ = old_pty.wait() catch {};

        self.login_gate = false;
        self.locked = false;
        self.lock_checking = false;
        self.lock_len = 0;
        self.lock_error = false;
        secureZeroBytes(&self.lock_input);
        self.login_started_ms = nowMs();
        self.respawn_at_ms = 0;
        self.respawn_delay_ms = 300;
        self.pty_eof = false;
        self.child_exited = false;
        self.exit_status = null;
        self.repeat_key = null;
        self.pointer_mods = .{};
        self.consumed_keys = @splat(false);
        self.blink_on = true;
        self.blink_next_ms = nowMs() + blink_period_ms;
        self.last_activity_ms = nowMs();
        self.dirty = true;
        log("console login for {s}", .{self.lock_user_buf[0..self.lock_user_len]});
    }

    fn handleLogindEvent(self: *DrmApp, ev: logind_mod.Event) void {
        switch (ev) {
            .session_new => |path| {
                if ((!self.login_mode and !self.session_mode) or !self.logind.isActive()) return;
                const leader = self.logind.sessionLeader(path.slice()) orelse return;
                const expect: u32 = if (self.login_mode) @intCast(self.pty.child) else @intCast(std.c.getpid());
                if (leader != expect) return;
                const info = self.logind.lookupSession(path.slice()) orelse return;
                _ = self.adoptSessionInfo(info);
            },
            .session_removed => |path| {
                if (!self.sessionPathEql(path.slice())) return;
                log("login session ended: {s}", .{path.slice()});
                self.clearSessionPath();
                self.session_uid = null;
                self.lock_user_len = 0;
                self.setSocketOwner(0);
                const was_locked = self.locked;
                self.clearLockState();
                if (was_locked) self.dirty = true;
            },
            .lock => |path| {
                if (self.sessionPathEql(path.slice())) self.lockScreen();
            },
            .prepare_sleep => |sleeping| self.handlePrepareForSleep(sleeping),
        }
    }

    fn releaseSleepInhibitor(self: *DrmApp) void {
        if (self.sleep_inhibitor_fd >= 0) {
            _ = csys.close(self.sleep_inhibitor_fd);
            self.sleep_inhibitor_fd = -1;
        }
    }

    fn acquireSleepInhibitor(self: *DrmApp) void {
        if (self.sleep_inhibitor_fd >= 0 or !self.logind.isActive()) return;
        if (self.logind.acquireSleepInhibitor()) |fd| {
            self.sleep_inhibitor_fd = fd;
            log("logind sleep delay inhibitor acquired", .{});
        } else {
            log("logind sleep delay inhibitor unavailable", .{});
        }
    }

    fn handlePrepareForSleep(self: *DrmApp, sleeping: bool) void {
        if (self.sleeping == sleeping) return;
        if (sleeping) {
            log("system suspend: locking console", .{});
            if (self.canLock()) self.lockScreen();
            // Ensure the framebuffer holds the lock screen before the DRM
            // master is dropped, so resume cannot flash the last tmux frame.
            self.renderLockedFrameNow();
            self.sleeping = true;
            // Drop DRM/EGL/input before the kernel suspends; resumed devices
            // are re-acquired and re-modeset from scratch. Closing the delay
            // inhibitor lets logind continue with suspend afterwards.
            if (self.active) self.disableSession();
            self.flushLockedHint();
            self.releaseSleepInhibitor();
        } else {
            log("system resume: re-initializing console", .{});
            self.sleeping = false;
            self.dpms_off = false;
            self.dpms_blank_attempted = false;
            if (!self.active and self.session_ready and self.session.isActive()) {
                self.enableSession();
            } else if (self.active) {
                self.applyGamma();
                self.dirty = true;
            }
            self.acquireSleepInhibitor();
        }
    }

    fn lockScreen(self: *DrmApp) void {
        if (self.locked or !self.canLock()) return;
        self.locked = true;
        self.cancelPamCheck();
        self.lock_checking = false;
        self.lock_len = 0;
        secureZeroBytes(&self.lock_input);
        self.lock_error = false;
        self.repeat_key = null;
        self.stats.locks += 1;
        self.syncLockedHint();
        log("screen locked ({s})", .{self.lock_user_buf[0..self.lock_user_len]});
        self.dirty = true;
    }

    fn unlockScreen(self: *DrmApp) void {
        if (!self.locked) return;
        self.locked = false;
        self.cancelPamCheck();
        self.lock_checking = false;
        secureZeroBytes(&self.lock_input);
        self.lock_len = 0;
        self.lock_error = false;
        self.last_activity_ms = nowMs();
        self.stats.unlocks += 1;
        self.syncLockedHint();
        self.wakeDisplay();
        log("screen unlocked", .{});
        self.dirty = true;
    }

    fn cancelPamCheck(self: *DrmApp) void {
        if (self.pam_pipe_fd >= 0) {
            _ = csys.close(self.pam_pipe_fd);
            self.pam_pipe_fd = -1;
        }
        self.lock_checking = false;
    }

    /// Start PAM authentication on a detached worker thread so the DRM/VT/
    /// input loop keeps running during slow PAM modules (faillock, LDAP, ...).
    fn startPamCheck(self: *DrmApp, now_ms: u64) void {
        if (self.lock_checking or self.pam_pipe_fd >= 0) return;
        if (self.lock_len == 0) return;
        if (!self.login_gate and self.lock_user_len == 0) return;
        var fds: [2]c_int = undefined;
        if (csys.pipe(&fds) != 0) {
            self.lock_error = true;
            self.dirty = true;
            return;
        }
        _ = csys.fcntl(fds[0], csys.F_SETFD, csys.FD_CLOEXEC);
        _ = csys.fcntl(fds[1], csys.F_SETFD, csys.FD_CLOEXEC);
        _ = csys.fcntl(fds[0], csys.F_SETFL, csys.O_NONBLOCK);
        const job_raw = csys.calloc(1, @sizeOf(PamJob)) orelse {
            _ = csys.close(fds[0]);
            _ = csys.close(fds[1]);
            self.lock_error = true;
            self.dirty = true;
            return;
        };
        const job: *PamJob = @ptrCast(@alignCast(job_raw));
        job.login_gate = self.login_gate;
        job.greeter = self.greeter_mode;
        job.greeter_fd = self.greeter_fd;
        if (self.lock_user_len > 0) {
            @memcpy(job.user[0..self.lock_user_len], self.lock_user_buf[0..self.lock_user_len]);
        }
        @memcpy(job.pass[0..self.lock_len], self.lock_input[0..self.lock_len]);
        const thread = std.Thread.spawn(.{}, pamWorker, .{ job, fds[1] }) catch {
            secureZeroBytes(std.mem.asBytes(job));
            csys.free(job_raw);
            _ = csys.close(fds[0]);
            _ = csys.close(fds[1]);
            self.lock_error = true;
            self.dirty = true;
            return;
        };
        thread.detach();
        // The writer fd stays open in the worker thread (threads share the fd
        // table) and is closed by pamWorker when it exits.
        self.pam_pipe_fd = fds[0];
        secureZeroBytes(&self.lock_input);
        self.lock_len = 0;
        self.lock_checking = true;
        self.lock_error = false;
        self.last_activity_ms = now_ms;
        self.dirty = true;
    }

    fn finishPamCheck(self: *DrmApp, now_ms: u64, hup: bool) void {
        const fd = self.pam_pipe_fd;
        if (fd < 0) return;
        var res: PamResult = .{};
        const n = csys.read(fd, @ptrCast(&res), @sizeOf(PamResult));
        if (n < 0) {
            const e = std.c._errno().*;
            if (!hup and (e == @backingInt(std.posix.E.AGAIN) or e == @backingInt(std.posix.E.INTR))) return;
        }
        _ = csys.close(fd);
        self.pam_pipe_fd = -1;
        self.lock_checking = false;
        if (n == @sizeOf(PamResult) and res.ok == 1) {
            if (self.greeter_mode) {
                if (res.user_len > 0) self.copyLockUserName(res.user[0..res.user_len]);
                log("greeter accepted {s}", .{self.lock_user_buf[0..self.lock_user_len]});
                self.exit_requested = true;
            } else if (self.login_gate) {
                if (res.user_len > 0 and res.user_len <= self.lock_user_buf.len) {
                    self.copyLockUserName(res.user[0..res.user_len]);
                }
                self.completeLoginGate();
            } else {
                self.unlockScreen();
            }
        } else {
            self.lock_error = true;
            self.last_activity_ms = now_ms;
            self.dirty = true;
        }
    }

    fn handleLockKey(self: *DrmApp, ev: li.KeyEvent, kev: *const kb.KeyEvent, now_ms: u64) void {
        if (!ev.pressed) return;
        if (self.lock_checking) return;
        // evdev key codes: ESC=1, BACKSPACE=14, ENTER=28, KPENTER=96.
        if (ev.key_code == 14) {
            if (self.lock_len > 0) {
                self.lock_len -= 1;
                self.lock_input[self.lock_len] = 0;
            }
            self.dirty = true;
            return;
        }
        if (ev.key_code == 1) {
            secureZeroBytes(&self.lock_input);
            self.lock_len = 0;
            self.dirty = true;
            return;
        }
        if (ev.key_code == 28 or ev.key_code == 96) {
            // Empty input is not submitted to PAM (avoids faillock counting
            // accidental Enter presses).
            if (self.lock_len == 0) return;
            self.startPamCheck(now_ms);
            return;
        }
        if (kev.mods.ctrl or kev.mods.alt or kev.mods.super) return;
        const text = kev.textSlice();
        if (text.len == 0 or self.lock_len + text.len > self.lock_input.len) return;
        @memcpy(self.lock_input[self.lock_len .. self.lock_len + text.len], text);
        self.lock_len += text.len;
        self.dirty = true;
    }

    /// System hostname (`uname -n`) used as the login/lock screen machine name.
    fn machineName(self: *const DrmApp, buf: []u8) []const u8 {
        _ = self;
        var uts: csys.struct_utsname = undefined;
        if (csys.uname(&uts) != 0) return "";
        const ptr: [*]const u8 = @ptrCast(&uts.nodename);
        const name = std.mem.sliceTo(ptr, 0);
        const n = @min(name.len, buf.len);
        @memcpy(buf[0..n], name[0..n]);
        return buf[0..n];
    }

    fn lockCenterX(cols: u32, text: []const u8) u32 {
        var w: u32 = 0;
        var view = std.unicode.Utf8View.init(text) catch return 0;
        var it = view.iterator();
        while (it.nextCodepoint()) |cp| w += grid.codepointWidth(cp);
        return if (cols > w) (cols - w) / 2 else 0;
    }

    /// Minimal unlock prompt shared in wording and layout with the Plymouth
    /// disk-unlock dialog: same password, same "Enter password" label, bullets
    /// instead of echo. No host/session chatter.
    fn fillLockScreen(self: *DrmApp, cells: []grid.Cell, cols: u32, rows: u32) void {
        const dim = grid.Cell{ .codepoint = ' ', .fg = .fromPalette(7), .bg = .fromPalette(0) };
        @memset(cells, dim);
        const prompt_style = grid.Cell{ .fg = .fromPalette(15), .bg = .fromPalette(0), .attrs = .{ .bold = true } };
        const normal = grid.Cell{ .fg = .fromPalette(7), .bg = .fromPalette(0) };
        const err_style = grid.Cell{ .fg = .fromHex(0xFF5555), .bg = .fromPalette(0) };
        const y: u32 = if (rows > 6) rows / 3 else 0;
        const prompt = "Enter password";
        grid.putText(cells, cols, rows, lockCenterX(cols, prompt), y, prompt, prompt_style);
        if (self.lock_checking) {
            const checking = "Checking password...";
            grid.putText(cells, cols, rows, lockCenterX(cols, checking), y + 2, checking, normal);
        } else {
            const mask = "●";
            var bullets_buf: [512]u8 = undefined;
            const n: usize = @min(self.lock_len, bullets_buf.len / mask.len);
            var blen: usize = 0;
            for (0..n) |_| {
                @memcpy(bullets_buf[blen..][0..mask.len], mask);
                blen += mask.len;
            }
            if (blen > 0) {
                grid.putText(cells, cols, rows, lockCenterX(cols, bullets_buf[0..blen]), y + 2, bullets_buf[0..blen], normal);
            }
            if (self.lock_error) {
                const err = "Authentication failed. Try again.";
                grid.putText(cells, cols, rows, lockCenterX(cols, err), y + 4, err, err_style);
            }
        }
    }

    fn handleInputEvent(self: *DrmApp, ev: li.Event, now_ms: u64) void {
        if (ev == .key or ev == .motion or ev == .motion_absolute or ev == .button or ev == .scroll) {
            self.noteActivity(now_ms);
        }
        if (self.locked) {
            switch (ev) {
                .key => |k| self.handleKey(k, now_ms),
                else => {},
            }
            return;
        }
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

    /// Mirror accepted OSC 52 / OSC 1337 Copy / Kitty clipboard writes (stored
    /// inside the VT adapter) into the front-end's Ctrl+Shift+V and PRIMARY
    /// buffers. Terminal writes replace both, matching copySelection().
    fn syncClipboard(self: *DrmApp) void {
        const generation = self.term.clipboardChangeCount();
        if (generation == self.clipboard_sync) return;
        const data = self.term.clipboardContents();
        self.clipboard.clearRetainingCapacity();
        self.primary.clearRetainingCapacity();
        self.clipboard.appendSlice(self.gpa, data) catch |err| {
            self.logThrottled("clipboard store failed: {s}", .{@errorName(err)});
            return;
        };
        self.primary.appendSlice(self.gpa, data) catch {};
        self.clipboard_sync = generation;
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

    fn performSystemAction(self: *DrmApp, action: system_keys.Action) void {
        const inv = system_keys.invocation(action);
        self.runSystemHelper(inv.program, inv.args);
    }

    /// Run an a-* hardware helper in the logged-in user's session context.
    /// In `--login` mode the daemon is root, so use `setpriv` to drop to the
    /// authenticated user (with their supplementary groups) and provide the
    /// session environment needed by logind/PipeWire/MPRIS.
    fn runSystemHelper(self: *DrmApp, program: []const u8, args: []const []const u8) void {
        if (args.len > 6) return;
        var argv_buf: [16][]const u8 = undefined;
        var argc: usize = 0;
        var env = std.process.Environ.Map.init(self.gpa);
        defer env.deinit();
        var env_ptr: ?*const std.process.Environ.Map = null;

        if (self.login_mode) {
            const uid = self.session_uid orelse {
                self.logThrottled("system key ignored: no active login session", .{});
                return;
            };
            if (self.lock_user_len == 0) {
                self.logThrottled("system key ignored: cannot resolve session user", .{});
                return;
            }
            var uid_buf: [16]u8 = undefined;
            var gid_buf: [16]u8 = undefined;
            var runtime_buf: [64]u8 = undefined;
            var bus_buf: [128]u8 = undefined;
            const uid_s = std.fmt.bufPrint(&uid_buf, "{d}", .{uid}) catch return;
            const gid_s = std.fmt.bufPrint(&gid_buf, "{d}", .{self.lock_gid}) catch return;
            const runtime = std.fmt.bufPrint(&runtime_buf, "/run/user/{d}", .{uid}) catch return;
            const bus = std.fmt.bufPrint(&bus_buf, "unix:path=/run/user/{d}/bus", .{uid}) catch return;
            const user = self.lock_user_buf[0..self.lock_user_len];

            env.put("PATH", "/usr/local/sbin:/usr/local/bin:/usr/bin:/bin") catch return;
            env.put("USER", user) catch return;
            env.put("LOGNAME", user) catch return;
            if (self.lock_home_len > 0) env.put("HOME", self.lock_home_buf[0..self.lock_home_len]) catch return;
            env.put("XDG_RUNTIME_DIR", runtime) catch return;
            env.put("DBUS_SESSION_BUS_ADDRESS", bus) catch return;
            if (self.session_path_len > 0) env.put("A_SESSION_PATH", self.sessionPath()) catch return;
            env_ptr = &env;

            argv_buf[argc] = "/usr/bin/setpriv";
            argc += 1;
            argv_buf[argc] = "--reuid";
            argc += 1;
            argv_buf[argc] = uid_s;
            argc += 1;
            argv_buf[argc] = "--regid";
            argc += 1;
            argv_buf[argc] = gid_s;
            argc += 1;
            argv_buf[argc] = "--init-groups";
            argc += 1;
            argv_buf[argc] = "--";
            argc += 1;
        }
        argv_buf[argc] = program;
        argc += 1;
        for (args) |arg| {
            argv_buf[argc] = arg;
            argc += 1;
        }

        const result = std.process.run(self.gpa, self.io, .{
            .argv = argv_buf[0..argc],
            .environ_map = env_ptr,
            .stdout_limit = .limited(4096),
            .stderr_limit = .limited(4096),
            .timeout = .{ .duration = .{ .raw = .fromMilliseconds(1500), .clock = .awake } },
        }) catch |err| {
            self.logThrottled("system helper {s} failed to run ({s})", .{ program, @errorName(err) });
            return;
        };
        defer {
            self.gpa.free(result.stdout);
            self.gpa.free(result.stderr);
        }
        if (!result.term.success()) {
            const detail = std.mem.trim(u8, result.stderr, " \t\r\n");
            if (detail.len > 0) {
                self.logThrottled("system helper {s} failed: {s}", .{ program, detail[0..@min(detail.len, 160)] });
            } else {
                self.logThrottled("system helper {s} failed ({t})", .{ program, result.term });
            }
        }
    }

    fn handleKey(self: *DrmApp, ev: li.KeyEvent, now_ms: u64) void {
        const kbd = if (self.kbd) |*k| k else return;
        const kev = kbd.processKey(ev.key_code, if (ev.pressed) .pressed else .released);
        self.pointer_mods = toPointerMods(kev.mods);
        const slot = ev.key_code % self.consumed_keys.len;

        // Console VT switching works even while the screen is locked:
        // Alt+F1..F12 / Ctrl+Alt+F1..F12 and the XF86Switch_VT_1..12 keysyms
        // delivered by some keyboard layouts.
        if (ev.pressed) {
            var target_vt: ?i32 = null;
            if (kev.keysym >= 0x1008fe01 and kev.keysym <= 0x1008fe0c) {
                target_vt = @intCast(kev.keysym - 0x1008fe01 + 1);
            } else if (kev.mods.alt and kev.keysym >= 0xffbe and kev.keysym <= 0xffc9) {
                target_vt = @intCast(kev.keysym - 0xffbe + 1);
            }
            if (target_vt) |n| {
                self.session.switchSession(n) catch |err| {
                    if (err != error.NotSupported) log("VT switch to {d} failed: {s}", .{ n, @errorName(err) });
                };
                self.consumed_keys[slot] = true;
                return;
            }
        }

        // Hardware/system keys (brightness, keyboard backlight, volume,
        // microphone mute, media transport) are handled by a itself and never
        // forwarded to the PTY. They work on the lock screen too.
        if (system_keys.actionForEvdev(ev.key_code)) |action| {
            if (ev.pressed) {
                self.performSystemAction(action);
                const inv = system_keys.invocation(action);
                if (inv.repeatable) {
                    self.repeat_key = .{
                        .code = ev.key_code,
                        .next_ms = now_ms + self.cfg.keyboard.repeat_delay_ms,
                        .interval_ms = self.cfg.keyboard.repeat_interval_ms,
                    };
                } else if (self.repeat_key) |r| {
                    if (r.code == ev.key_code) self.repeat_key = null;
                }
            } else if (self.repeat_key) |r| {
                if (r.code == ev.key_code) self.repeat_key = null;
            }
            return;
        }

        if (self.locked) {
            self.consumed_keys[slot] = true;
            self.handleLockKey(ev, &kev, now_ms);
            return;
        }

        // Lock shortcut: Super+L or Ctrl+Alt+L.
        if (ev.pressed and (kev.keysym == 'l' or kev.keysym == 'L') and
            (kev.mods.super or (kev.mods.ctrl and kev.mods.alt)))
        {
            self.consumed_keys[slot] = true;
            if (self.canLock()) self.lockScreen();
            return;
        }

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
            .consumed_mods = toVtMods(kev.consumed_mods),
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
            // kmscon-style font zoom: Ctrl+Plus, Ctrl+Minus, Ctrl+0 reset.
            // Layouts differ ( Ctrl+= vs Ctrl+Shift+= ), so match both the
            // shifted and unshifted keysyms and the numeric keypad.
            if (m.ctrl and !m.alt and !m.super) {
                switch (kev.keysym) {
                    '-', '_', c_deps.XKB_KEY_KP_Subtract => break :blk "font-decrease",
                    '+', '=', c_deps.XKB_KEY_KP_Add => break :blk "font-increase",
                    '0', c_deps.XKB_KEY_KP_0 => if (!m.shift) break :blk "font-reset",
                    else => {},
                }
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
        if (std.mem.eql(u8, action, "lock")) {
            if (self.canLock()) self.lockScreen();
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
            .lock => {
                if (!self.canLock()) return .{ .err = "no active login session" };
                self.lockScreen();
                return ctl.Reply.json(arena, .{ .locked = self.locked });
            },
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
            .locked = self.locked,
            .vt = self.vtName(),
            .user = self.lock_user_buf[0..self.lock_user_len],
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
            .locks = self.stats.locks,
            .unlocks = self.stats.unlocks,
            .locked = self.locked,
            .dpms_off = self.dpms_off,
            .dpms_cycles = self.stats.dpms_cycles,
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

fn isSoftwareDrmDriver(name: []const u8) bool {
    const exact = [_][]const u8{
        "vkms", "vgem", "simpledrm", "bochs", "qxl", "cirrus", "mgag200",
    };
    for (exact) |d| {
        if (std.mem.eql(u8, name, d)) return true;
    }
    // Some kernel versions expose a hyphenated bochs name.
    return std.mem.startsWith(u8, name, "bochs-");
}

fn isSoftwareGlRenderer(renderer: []const u8) bool {
    return std.mem.indexOf(u8, renderer, "llvmpipe") != null or
        std.mem.indexOf(u8, renderer, "softpipe") != null or
        std.mem.indexOf(u8, renderer, "swrast") != null;
}

pub fn run(init: std.process.Init, cli: *const Cli) !void {
    const gpa = init.gpa;
    const io = init.io;
    const environ = init.minimal.environ;

    if (cli.broker) return broker_mod.run(init, cli);
    if (cli.greeter and std.c.geteuid() == 0) {
        log("--greeter must run as an unprivileged user", .{});
        return error.PermissionDenied;
    }
    if (cli.session and std.c.geteuid() == 0) {
        log("--session must run as an unprivileged user", .{});
        return error.PermissionDenied;
    }
    if (cli.login and std.c.geteuid() != 0) {
        log("--login requires root (run it from a system service or as root)", .{});
        return error.PermissionDenied;
    }
    // Cap glibc malloc arenas before any Mesa/worker threads start; llvmpipe
    // otherwise reserves one 64 MiB PROT_NONE arena per rasterizer thread.
    _ = mallopt(M_ARENA_MAX, 2);
    _ = mallopt(M_TRIM_THRESHOLD, 128 * 1024);

    // Seed the default config on first run (never overwrites an existing file).
    // The root getty service has no user HOME and must not write /root config.
    if (!cli.login and !cli.greeter) {
        if (core.seedDefault(io, gpa, environ)) |p| {
            gpa.free(p);
        } else |err| {
            if (err != error.HomeNotSet) log("config seed skipped: {s}", .{@errorName(err)});
        }
    }

    var loaded = (if (cli.login or cli.greeter)
        core.loadConsoleDefaults(io, gpa)
    else
        core.loadForConsole(io, gpa, environ)) catch |err| {
        log("config load failed: {s}", .{@errorName(err)});
        return err;
    };
    if (cli.session) loaded.config.shell.login = true;
    const app = DrmApp.create(gpa, io, environ, cli, loaded) catch |err| {
        var l = loaded;
        l.deinit(gpa);
        return err;
    };
    defer app.destroy();

    // logind provides session Lock/Unlock and PrepareForSleep signals. Failure
    // to reach the system bus is non-fatal: manual lock, idle lock and DPMS
    // still work.
    app.logind.init() catch |err| {
        log("logind D-Bus unavailable ({s}); logind lock and suspend hooks disabled", .{@errorName(err)});
    };
    app.adoptLogindSession();
    app.acquireSleepInhibitor();

    installSignalHandlers();

    const vt_opt: ?[]const u8 = if (app.vt_name_len > 0) app.vtName() else null;
    // `Session.init` may invoke `onEnable` synchronously (already-active libseat
    // seat, or the direct-tty fallback), so `app` is fully constructed first.
    app.session.initWithOptions(.auto, .{ .ctx = app, .on_enable = DrmApp.onEnable, .on_disable = DrmApp.onDisable }, .{ .vt_device = vt_opt }) catch |err| {
        log("seat session init failed: {s}", .{@errorName(err)});
        return err;
    };
    app.session_ready = true;

    try app.loop();
}
