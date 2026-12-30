//! Keyboard input for `a`.
//!
//! Two layers in one file:
//!
//! 1. Pure Zig terminal key encoding (unit-testable everywhere): legacy xterm
//!    sequences for cursor keys (honouring DECCKM), Home/End, Insert/Delete,
//!    PgUp/PgDn, F1-F12, the xterm modifier parameter, and the numeric /
//!    application keypad (DECKPNM / DECKPAM).
//! 2. A thin libxkbcommon wrapper (`Keyboard`, Linux only) that owns the xkb
//!    context, keymap (XKB_DEFAULT_* environment or explicit RMLVO names such
//!    as "us"), state, modifier tracking and an optional Compose state.
//!
//! The xkb side produces a `KeyEvent` with the keysym, UTF-8 text, modifier
//! snapshot, and terminal bytes already encoded with the current encode
//! options. The event loop writes `event.bytesSlice()` to the PTY on press.

const std = @import("std");
const builtin = @import("builtin");

const is_linux = builtin.os.tag == .linux;

// ---------------------------------------------------------------------------
// Pure key encoding
// ---------------------------------------------------------------------------

/// Keyboard modifiers as seen by the terminal encoder.
pub const Modifiers = struct {
    shift: bool = false,
    /// Alt (xkb Mod1). Encoded as the xterm "Alt" bit (2).
    alt: bool = false,
    ctrl: bool = false,
    /// Super / Logo (xkb Mod4). Not representable in legacy xterm encoding.
    super: bool = false,
    caps_lock: bool = false,
    num_lock: bool = false,

    /// xterm modifier parameter value: `1 + shift + 2*alt + 4*ctrl`.
    /// A value of 1 means "no representable modifier"; `super` is ignored
    /// (legacy xterm encoding has no bit for it).
    pub fn xtermParam(self: Modifiers) u8 {
        var p: u8 = 1;
        if (self.shift) p += 1;
        if (self.alt) p += 2;
        if (self.ctrl) p += 4;
        return p;
    }
};

/// Terminal modes that affect legacy key encoding. The VT parser updates
/// these on DECSET/DECRST:
/// - `application_cursor`: DECCKM, `CSI ? 1 h` / `CSI ? 1 l`
/// - `application_keypad`: DECKPAM `ESC =` / DECKPNM `ESC >` (also DECNKM
///   `CSI ? 66 h/l` in xterm)
/// - `backspace_is_bs`: DECBKM `CSI ? 67 h` (backarrowKey sends BS instead of DEL)
pub const EncodeOptions = struct {
    application_cursor: bool = false,
    application_keypad: bool = false,
    backspace_is_bs: bool = false,

    pub const default: EncodeOptions = .{};
};

/// Keys with xterm-style escape sequences (DECCKM-dependent for the cursor
/// family; tilde/SS3 sequences otherwise).
pub const SpecialKey = enum {
    up,
    down,
    right,
    left,
    home,
    end,
    insert,
    delete,
    page_up,
    page_down,
    f1,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f10,
    f11,
    f12,
};

/// Encode a special key into `buf` and return the slice to send.
///
/// - Cursor keys, Home and End: `ESC [ A` (etc.) normally, `ESC O A` (etc.)
///   in application cursor mode (DECCKM). With any xterm modifier they always
///   use `CSI 1 ; mod <final>`, regardless of DECCKM.
/// - Insert/Delete/PgUp/PgDn: `CSI 2~`, `CSI 3~`, `CSI 5~`, `CSI 6~`; with
///   modifiers `CSI 2 ; mod ~` (etc.). DECCKM has no effect on these.
/// - F1-F4: `ESC O P/Q/R/S`; with modifiers `CSI 1 ; mod P/Q/R/S`.
/// - F5-F12: `CSI 15~`, `17~`, `18~`, `19~`, `20~`, `21~`, `23~`, `24~`;
///   with modifiers the `mod` parameter is inserted before `~`.
pub fn encodeSpecial(key: SpecialKey, mods: Modifiers, opts: EncodeOptions, buf: *[16]u8) []const u8 {
    const m = mods.xtermParam();
    const modified = m != 1;

    switch (key) {
        .up, .down, .right, .left => {
            const final: u8 = switch (key) {
                .up => 'A',
                .down => 'B',
                .right => 'C',
                .left => 'D',
                else => unreachable,
            };
            if (modified) return std.fmt.bufPrint(buf, "\x1b[1;{d}{c}", .{ m, final }) catch unreachable;
            if (opts.application_cursor) return std.fmt.bufPrint(buf, "\x1bO{c}", .{final}) catch unreachable;
            return std.fmt.bufPrint(buf, "\x1b[{c}", .{final}) catch unreachable;
        },
        .home, .end => {
            const final: u8 = if (key == .home) 'H' else 'F';
            if (modified) return std.fmt.bufPrint(buf, "\x1b[1;{d}{c}", .{ m, final }) catch unreachable;
            if (opts.application_cursor) return std.fmt.bufPrint(buf, "\x1bO{c}", .{final}) catch unreachable;
            return std.fmt.bufPrint(buf, "\x1b[{c}", .{final}) catch unreachable;
        },
        .insert, .delete, .page_up, .page_down => {
            const num: u8 = switch (key) {
                .insert => 2,
                .delete => 3,
                .page_up => 5,
                .page_down => 6,
                else => unreachable,
            };
            if (modified) return std.fmt.bufPrint(buf, "\x1b[{d};{d}~", .{ num, m }) catch unreachable;
            return std.fmt.bufPrint(buf, "\x1b[{d}~", .{num}) catch unreachable;
        },
        .f1, .f2, .f3, .f4 => {
            const final: u8 = switch (key) {
                .f1 => 'P',
                .f2 => 'Q',
                .f3 => 'R',
                .f4 => 'S',
                else => unreachable,
            };
            if (modified) return std.fmt.bufPrint(buf, "\x1b[1;{d}{c}", .{ m, final }) catch unreachable;
            return std.fmt.bufPrint(buf, "\x1bO{c}", .{final}) catch unreachable;
        },
        .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12 => {
            const num: u8 = switch (key) {
                .f5 => 15,
                .f6 => 17,
                .f7 => 18,
                .f8 => 19,
                .f9 => 20,
                .f10 => 21,
                .f11 => 23,
                .f12 => 24,
                else => unreachable,
            };
            if (modified) return std.fmt.bufPrint(buf, "\x1b[{d};{d}~", .{ num, m }) catch unreachable;
            return std.fmt.bufPrint(buf, "\x1b[{d}~", .{num}) catch unreachable;
        },
    }
}

/// Keypad keys understood by the VT100 keypad encoder.
pub const KeypadKey = enum {
    kp_0,
    kp_1,
    kp_2,
    kp_3,
    kp_4,
    kp_5,
    kp_6,
    kp_7,
    kp_8,
    kp_9,
    kp_decimal,
    kp_divide,
    kp_multiply,
    kp_subtract,
    kp_add,
    kp_enter,
    kp_equal,
    kp_separator,
};

/// Encode a keypad key.
///
/// Application keypad mode (DECKPAM, `ESC =`) sends the VT100 SS3 sequences
/// (`ESC O p`..`ESC O y` for KP_0..KP_9, `ESC O j/k/l/m/n/o` for
/// `* + , - . /`, `ESC O X` for `=`, `ESC O M` for Enter). Modifiers are not
/// represented in the application keypad encoding (classic xterm behaviour).
///
/// Numeric mode (DECKPNM, `ESC >`, the default) sends the key's character
/// (`0`..`9`, `.`, `/`, `*`, `-`, `+`, CR, `=`, `,`); Alt prefixes ESC like
/// for printable text. Ctrl is left to the text layer.
pub fn encodeKeypad(key: KeypadKey, mods: Modifiers, opts: EncodeOptions, buf: *[16]u8) []const u8 {
    if (opts.application_keypad) {
        const final: u8 = switch (key) {
            .kp_0 => 'p',
            .kp_1 => 'q',
            .kp_2 => 'r',
            .kp_3 => 's',
            .kp_4 => 't',
            .kp_5 => 'u',
            .kp_6 => 'v',
            .kp_7 => 'w',
            .kp_8 => 'x',
            .kp_9 => 'y',
            .kp_multiply => 'j',
            .kp_add => 'k',
            .kp_separator => 'l',
            .kp_subtract => 'm',
            .kp_decimal => 'n',
            .kp_divide => 'o',
            .kp_equal => 'X',
            .kp_enter => 'M',
        };
        return std.fmt.bufPrint(buf, "\x1bO{c}", .{final}) catch unreachable;
    }

    const ch: u8 = switch (key) {
        .kp_0 => '0',
        .kp_1 => '1',
        .kp_2 => '2',
        .kp_3 => '3',
        .kp_4 => '4',
        .kp_5 => '5',
        .kp_6 => '6',
        .kp_7 => '7',
        .kp_8 => '8',
        .kp_9 => '9',
        .kp_decimal => '.',
        .kp_divide => '/',
        .kp_multiply => '*',
        .kp_subtract => '-',
        .kp_add => '+',
        .kp_enter => '\r',
        .kp_equal => '=',
        .kp_separator => ',',
    };
    if (mods.alt) {
        buf[0] = 0x1b;
        buf[1] = ch;
        return buf[0..2];
    }
    buf[0] = ch;
    return buf[0..1];
}

// ---------------------------------------------------------------------------
// libxkbcommon wrapper (Linux only; lazily analyzed)
// ---------------------------------------------------------------------------

const c = @import("c_deps");

extern "c" fn getenv(name: [*:0]const u8) ?[*:0]u8;

/// Key map source.
pub const KeymapSource = union(enum) {
    /// XKB_DEFAULT_RULES / MODEL / LAYOUT / VARIANT / OPTIONS environment
    /// variables, with xkbcommon's built-in defaults ("us", "pc105", ...)
    /// when a variable is unset.
    environment,
    /// Explicit RMLVO names; null fields fall back to xkbcommon defaults.
    names: RuleNames,
};

pub const RuleNames = struct {
    rules: ?[:0]const u8 = null,
    model: ?[:0]const u8 = null,
    /// Explicit layout; defaults to "us" so deterministic configs don't
    /// depend on XKB_DEFAULT_LAYOUT.
    layout: ?[:0]const u8 = "us",
    variant: ?[:0]const u8 = null,
    options: ?[:0]const u8 = null,
};

pub const KeyState = enum {
    pressed,
    released,
};

/// Result of processing one evdev key event through xkb + compose + encoder.
pub const KeyEvent = struct {
    /// Keysym after compose (XKB_KEY_NoSymbol when none).
    keysym: u32 = 0,
    /// UTF-8 text of the key after xkb transformations (Shift/Ctrl) and
    /// compose. Empty for special keys and pure modifiers.
    text: [16]u8 = @splat(0),
    text_len: u8 = 0,
    /// Effective keyboard modifiers at the time of the event.
    mods: Modifiers = .{},
    /// Modifiers consumed by translating this key into its text/keysym (for
    /// example Shift for `Shift+;` -> `:`). Only meaningful when text is
    /// produced; used by Kitty keyboard encoders to distinguish text input
    /// from an explicit modified key chord.
    consumed_mods: Modifiers = .{},
    /// True when the key was swallowed by the compose state (still composing
    /// or cancelled).
    composing: bool = false,
    /// Terminal bytes to send to the PTY. Empty on release, for modifiers and
    /// while composing.
    bytes: [32]u8 = @splat(0),
    bytes_len: u8 = 0,

    pub fn textSlice(self: *const KeyEvent) []const u8 {
        return self.text[0..self.text_len];
    }

    pub fn bytesSlice(self: *const KeyEvent) []const u8 {
        return self.bytes[0..self.bytes_len];
    }
};

pub const Keyboard = struct {
    ctx: *c.xkb_context,
    keymap: *c.xkb_keymap,
    state: *c.xkb_state,
    compose_table: ?*c.xkb_compose_table = null,
    compose_state: ?*c.xkb_compose_state = null,

    idx_shift: c.xkb_mod_index_t,
    idx_ctrl: c.xkb_mod_index_t,
    idx_alt: c.xkb_mod_index_t,
    idx_super: c.xkb_mod_index_t,
    idx_caps: c.xkb_mod_index_t,
    idx_num: c.xkb_mod_index_t,

    /// Terminal modes consulted by the encoder (DECCKM/DECKPAM/DECBKM). The
    /// VT parser should update these as the application toggles them.
    encode_options: EncodeOptions = .{},

    pub const InitOptions = struct {
        keymap: KeymapSource = .environment,
        /// Locale for the compose table. Null reads LC_ALL, LC_CTYPE, LANG
        /// and finally falls back to "C".
        compose_locale: ?[:0]const u8 = null,
        /// Load the Compose table (requires /usr/share/X11/locale data).
        /// Failure to load compose data is not fatal; compose is just off.
        compose: bool = true,
        /// Enable xkbcommon diagnostic logging on stderr.
        log: bool = false,
    };

    pub const InitError = error{
        XkbContextFailed,
        XkbKeymapFailed,
    };

    /// Create an xkb context, compile the keymap, create the state and
    /// (optionally) load the compose table for the session locale.
    pub fn init(opts: InitOptions) InitError!Keyboard {
        const ctx = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS) orelse return error.XkbContextFailed;
        errdefer c.xkb_context_unref(ctx);

        if (opts.log) {
            c.xkb_context_set_log_level(ctx, c.XKB_LOG_LEVEL_DEBUG);
        } else {
            c.xkb_context_set_log_level(ctx, c.XKB_LOG_LEVEL_ERROR);
        }

        var rmlvo: c.struct_xkb_rule_names = undefined;
        var names_ptr: ?*const c.struct_xkb_rule_names = null;
        switch (opts.keymap) {
            .environment => {},
            .names => |n| {
                rmlvo = .{
                    .rules = cStr(n.rules),
                    .model = cStr(n.model),
                    .layout = cStr(n.layout),
                    .variant = cStr(n.variant),
                    .options = cStr(n.options),
                };
                names_ptr = &rmlvo;
            },
        }

        const keymap = c.xkb_keymap_new_from_names(ctx, names_ptr, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse
            return error.XkbKeymapFailed;
        errdefer c.xkb_keymap_unref(keymap);

        const state = c.xkb_state_new(keymap) orelse return error.XkbContextFailed;
        errdefer c.xkb_state_unref(state);

        var kbd: Keyboard = .{
            .ctx = ctx,
            .keymap = keymap,
            .state = state,
            .idx_shift = c.xkb_keymap_mod_get_index(keymap, "Shift"),
            .idx_ctrl = c.xkb_keymap_mod_get_index(keymap, "Control"),
            .idx_alt = c.xkb_keymap_mod_get_index(keymap, "Mod1"),
            .idx_super = c.xkb_keymap_mod_get_index(keymap, "Mod4"),
            .idx_caps = c.xkb_keymap_mod_get_index(keymap, "Lock"),
            .idx_num = c.xkb_keymap_mod_get_index(keymap, "Mod2"),
        };

        if (opts.compose) {
            const locale: [*:0]const u8 = resolveLocale(opts.compose_locale);
            if (c.xkb_compose_table_new_from_locale(ctx, locale, c.XKB_COMPOSE_COMPILE_NO_FLAGS)) |table| {
                kbd.compose_table = table;
                if (c.xkb_compose_state_new(table, c.XKB_COMPOSE_STATE_NO_FLAGS)) |cs| {
                    kbd.compose_state = cs;
                }
            }
        }

        return kbd;
    }

    pub fn deinit(self: *Keyboard) void {
        if (self.compose_state) |cs| c.xkb_compose_state_unref(cs);
        if (self.compose_table) |table| c.xkb_compose_table_unref(table);
        c.xkb_state_unref(self.state);
        c.xkb_keymap_unref(self.keymap);
        c.xkb_context_unref(self.ctx);
        self.* = undefined;
    }

    /// True when a Compose table and state were loaded.
    pub fn composeAvailable(self: *const Keyboard) bool {
        return self.compose_state != null;
    }

    /// Snapshot of the currently active modifiers.
    pub fn modifiers(self: *const Keyboard) Modifiers {
        const eff = c.XKB_STATE_MODS_EFFECTIVE;
        const locked = c.XKB_STATE_MODS_LOCKED;
        return .{
            .shift = modActive(self.state, self.idx_shift, eff),
            .ctrl = modActive(self.state, self.idx_ctrl, eff),
            .alt = modActive(self.state, self.idx_alt, eff),
            .super = modActive(self.state, self.idx_super, eff),
            .caps_lock = modActive(self.state, self.idx_caps, locked),
            .num_lock = modActive(self.state, self.idx_num, locked),
        };
    }

    fn modsFromMask(self: *const Keyboard, mask: c.xkb_mod_mask_t) Modifiers {
        return .{
            .shift = modMaskActive(mask, self.idx_shift),
            .ctrl = modMaskActive(mask, self.idx_ctrl),
            .alt = modMaskActive(mask, self.idx_alt),
            .super = modMaskActive(mask, self.idx_super),
            .caps_lock = modMaskActive(mask, self.idx_caps),
            .num_lock = modMaskActive(mask, self.idx_num),
        };
    }

    /// Update xkb/compose state with an evdev key event (evdev code + 8 = xkb
    /// keycode) and return the encoded result. Releases update the state and
    /// return an empty event carrying the new modifier snapshot.
    pub fn processKey(self: *Keyboard, evdev_code: u32, action: KeyState) KeyEvent {
        var ev: KeyEvent = .{};
        if (evdev_code == 0 or evdev_code > 0x2ff) {
            ev.mods = self.modifiers();
            return ev;
        }
        const keycode: c.xkb_keycode_t = evdev_code + 8;
        const direction: c.xkb_key_direction = if (action == .pressed) c.XKB_KEY_DOWN else c.XKB_KEY_UP;
        _ = c.xkb_state_update_key(self.state, keycode, direction);
        ev.mods = self.modifiers();
        if (action == .released) return ev;

        // Modifiers used to produce this key's text (Shift for shifted
        // punctuation/letters, etc.). Kitty/modifyOtherKeys encoders need this
        // to avoid turning `Shift+;` into a modified-key chord instead of `:`.
        // GTK mode matches Ghostty's own GTK frontend.
        const consumed = c.xkb_state_key_get_consumed_mods2(
            self.state,
            keycode,
            c.XKB_CONSUMED_MODE_GTK,
        );
        ev.consumed_mods = self.modsFromMask(consumed);

        var keysym: c.xkb_keysym_t = c.xkb_state_key_get_one_sym(self.state, keycode);
        ev.keysym = keysym;
        var composed = false;

        // Compose pipeline (only for presses). Keys ignored by compose (e.g.
        // modifiers) leave a NOTHING status and fall through.
        if (self.compose_state) |cs| {
            const feed = c.xkb_compose_state_feed(cs, keysym);
            _ = feed;
            const status = c.xkb_compose_state_get_status(cs);
            if (status == c.XKB_COMPOSE_COMPOSING) {
                ev.composing = true;
                return ev;
            }
            if (status == c.XKB_COMPOSE_CANCELLED) {
                c.xkb_compose_state_reset(cs);
                ev.composing = true;
                return ev;
            }
            if (status == c.XKB_COMPOSE_COMPOSED) {
                keysym = c.xkb_compose_state_get_one_sym(cs);
                c.xkb_compose_state_reset(cs);
                ev.keysym = keysym;
                composed = true;
            }
        }

        // UTF-8 text (control/shift transformations included by xkbcommon).
        if (composed) {
            // xkb_keysym_to_utf8 counts the terminating NUL in its return
            // value (unlike xkb_state_key_get_utf8); subtract it.
            const n = c.xkb_keysym_to_utf8(keysym, &ev.text, ev.text.len);
            setLen(&ev.text_len, if (n > 0) n - 1 else 0, ev.text.len);
        } else {
            const n = c.xkb_state_key_get_utf8(self.state, keycode, &ev.text, ev.text.len);
            setLen(&ev.text_len, n, ev.text.len);
        }

        self.encodeKeysym(&ev, keysym, composed);
        return ev;
    }

    /// Reset xkb state, compose state and transient modes (e.g. when the VT is
    /// reset or the device is re-opened).
    pub fn reset(self: *Keyboard) void {
        c.xkb_state_unref(self.state);
        self.state = c.xkb_state_new(self.keymap) orelse @panic("xkb_state_new failed after reset");
        if (self.compose_state) |cs| c.xkb_compose_state_reset(cs);
    }

    fn encodeKeysym(self: *Keyboard, ev: *KeyEvent, keysym: c.xkb_keysym_t, composed: bool) void {
        const mods = ev.mods;
        const opts = self.encode_options;

        if (!composed) {
            if (specialFromKeysym(keysym)) |sk| {
                var tmp: [16]u8 = undefined;
                setBytes(ev, encodeSpecial(sk, mods, opts, &tmp));
                return;
            }
            if (keypadFromKeysym(keysym)) |kk| {
                var tmp: [16]u8 = undefined;
                setBytes(ev, encodeKeypad(kk, mods, opts, &tmp));
                return;
            }
            if (keypadNavFromKeysym(keysym)) |sk| {
                // KP_Home/KP_Left/... (keypad with NumLock off): behave like
                // the corresponding cursor/editing key.
                var tmp: [16]u8 = undefined;
                setBytes(ev, encodeSpecial(sk, mods, opts, &tmp));
                return;
            }
            if (keysym == c.XKB_KEY_BackSpace) {
                const base: u8 = if (opts.backspace_is_bs) 0x08 else 0x7f;
                if (mods.alt) {
                    ev.bytes[0] = 0x1b;
                    ev.bytes[1] = base;
                    ev.bytes_len = 2;
                } else {
                    ev.bytes[0] = base;
                    ev.bytes_len = 1;
                }
                return;
            }
            if (keysym == c.XKB_KEY_Tab) {
                if (mods.shift and !mods.ctrl and !mods.alt) {
                    setBytes(ev, "\x1b[Z");
                } else if (mods.alt) {
                    setBytes(ev, "\x1b\t");
                } else {
                    setBytes(ev, "\t");
                }
                return;
            }
            if (keysym == c.XKB_KEY_ISO_Left_Tab) {
                if (mods.alt) {
                    setBytes(ev, "\x1b\x1b[Z");
                } else {
                    setBytes(ev, "\x1b[Z");
                }
                return;
            }
            if (keysym == c.XKB_KEY_Return) {
                if (mods.alt) setBytes(ev, "\x1b\r") else setBytes(ev, "\r");
                return;
            }
            if (keysym == c.XKB_KEY_Escape) {
                if (mods.alt) setBytes(ev, "\x1b\x1b") else setBytes(ev, "\x1b");
                return;
            }
        }

        // Plain text (or composed character).
        if (ev.text_len == 0) return;
        const text = ev.text[0..ev.text_len];
        if (mods.alt) {
            // Alt/Meta sends an ESC prefix (metaSendsEscape).
            const n = @min(text.len + 1, ev.bytes.len);
            ev.bytes[0] = 0x1b;
            @memcpy(ev.bytes[1..n], text[0 .. n - 1]);
            ev.bytes_len = @intCast(n);
        } else {
            setBytes(ev, text);
        }
    }
};

fn cStr(s: ?[:0]const u8) [*c]const u8 {
    return if (s) |v| v.ptr else null;
}

fn setLen(out: *u8, n: c_int, buf_len: usize) void {
    if (n <= 0) {
        out.* = 0;
        return;
    }
    const len: usize = @intCast(n);
    out.* = @intCast(@min(len, buf_len - 1));
}

fn setBytes(ev: *KeyEvent, src: []const u8) void {
    const n = @min(src.len, ev.bytes.len);
    @memcpy(ev.bytes[0..n], src[0..n]);
    ev.bytes_len = @intCast(n);
}

fn modActive(state: *c.xkb_state, idx: c.xkb_mod_index_t, which: c.xkb_state_component) bool {
    if (idx == c.XKB_MOD_INVALID) return false;
    return c.xkb_state_mod_index_is_active(state, idx, which) > 0;
}

fn modMaskActive(mask: c.xkb_mod_mask_t, idx: c.xkb_mod_index_t) bool {
    if (idx == c.XKB_MOD_INVALID or idx >= @bitSizeOf(c.xkb_mod_mask_t)) return false;
    const bit: c.xkb_mod_mask_t = @as(c.xkb_mod_mask_t, 1) << @intCast(idx);
    return (mask & bit) != 0;
}

fn resolveLocale(explicit: ?[:0]const u8) [*:0]const u8 {
    if (explicit) |l| return l.ptr;
    const names = [_][*:0]const u8{ "LC_ALL", "LC_CTYPE", "LANG" };
    for (names) |name| {
        if (getenv(name)) |value| {
            if (value[0] != 0) return value;
        }
    }
    return "C";
}

fn specialFromKeysym(keysym: c.xkb_keysym_t) ?SpecialKey {
    return switch (keysym) {
        c.XKB_KEY_Up => .up,
        c.XKB_KEY_Down => .down,
        c.XKB_KEY_Right => .right,
        c.XKB_KEY_Left => .left,
        c.XKB_KEY_Home => .home,
        c.XKB_KEY_End => .end,
        c.XKB_KEY_Insert => .insert,
        c.XKB_KEY_Delete => .delete,
        c.XKB_KEY_Page_Up => .page_up,
        c.XKB_KEY_Page_Down => .page_down,
        c.XKB_KEY_F1 => .f1,
        c.XKB_KEY_F2 => .f2,
        c.XKB_KEY_F3 => .f3,
        c.XKB_KEY_F4 => .f4,
        c.XKB_KEY_F5 => .f5,
        c.XKB_KEY_F6 => .f6,
        c.XKB_KEY_F7 => .f7,
        c.XKB_KEY_F8 => .f8,
        c.XKB_KEY_F9 => .f9,
        c.XKB_KEY_F10 => .f10,
        c.XKB_KEY_F11 => .f11,
        c.XKB_KEY_F12 => .f12,
        else => null,
    };
}

fn keypadFromKeysym(keysym: c.xkb_keysym_t) ?KeypadKey {
    return switch (keysym) {
        c.XKB_KEY_KP_0 => .kp_0,
        c.XKB_KEY_KP_1 => .kp_1,
        c.XKB_KEY_KP_2 => .kp_2,
        c.XKB_KEY_KP_3 => .kp_3,
        c.XKB_KEY_KP_4 => .kp_4,
        c.XKB_KEY_KP_5 => .kp_5,
        c.XKB_KEY_KP_6 => .kp_6,
        c.XKB_KEY_KP_7 => .kp_7,
        c.XKB_KEY_KP_8 => .kp_8,
        c.XKB_KEY_KP_9 => .kp_9,
        c.XKB_KEY_KP_Decimal => .kp_decimal,
        c.XKB_KEY_KP_Divide => .kp_divide,
        c.XKB_KEY_KP_Multiply => .kp_multiply,
        c.XKB_KEY_KP_Subtract => .kp_subtract,
        c.XKB_KEY_KP_Add => .kp_add,
        c.XKB_KEY_KP_Enter => .kp_enter,
        c.XKB_KEY_KP_Equal => .kp_equal,
        c.XKB_KEY_KP_Separator => .kp_separator,
        else => null,
    };
}

fn keypadNavFromKeysym(keysym: c.xkb_keysym_t) ?SpecialKey {
    return switch (keysym) {
        c.XKB_KEY_KP_Home => .home,
        c.XKB_KEY_KP_Left => .left,
        c.XKB_KEY_KP_Up => .up,
        c.XKB_KEY_KP_Right => .right,
        c.XKB_KEY_KP_Down => .down,
        c.XKB_KEY_KP_Prior => .page_up,
        c.XKB_KEY_KP_Next => .page_down,
        c.XKB_KEY_KP_End => .end,
        c.XKB_KEY_KP_Insert => .insert,
        c.XKB_KEY_KP_Delete => .delete,
        else => null,
    };
}

// ---------------------------------------------------------------------------
// Tests: pure encoders
// ---------------------------------------------------------------------------

const testing = std.testing;

fn enc(key: SpecialKey, mods: Modifiers, opts: EncodeOptions) []const u8 {
    const S = struct {
        var buf: [16]u8 = undefined;
    };
    return encodeSpecial(key, mods, opts, &S.buf);
}

fn encKp(key: KeypadKey, mods: Modifiers, opts: EncodeOptions) []const u8 {
    const S = struct {
        var buf: [16]u8 = undefined;
    };
    return encodeKeypad(key, mods, opts, &S.buf);
}

test "modifier parameter encoding" {
    try testing.expectEqual(@as(u8, 1), (Modifiers{}).xtermParam());
    try testing.expectEqual(@as(u8, 2), (Modifiers{ .shift = true }).xtermParam());
    try testing.expectEqual(@as(u8, 3), (Modifiers{ .alt = true }).xtermParam());
    try testing.expectEqual(@as(u8, 4), (Modifiers{ .shift = true, .alt = true }).xtermParam());
    try testing.expectEqual(@as(u8, 5), (Modifiers{ .ctrl = true }).xtermParam());
    try testing.expectEqual(@as(u8, 6), (Modifiers{ .shift = true, .ctrl = true }).xtermParam());
    try testing.expectEqual(@as(u8, 7), (Modifiers{ .alt = true, .ctrl = true }).xtermParam());
    try testing.expectEqual(@as(u8, 8), (Modifiers{ .shift = true, .alt = true, .ctrl = true }).xtermParam());
    // Super has no legacy xterm bit; caps/num lock do not contribute either.
    try testing.expectEqual(@as(u8, 1), (Modifiers{ .super = true }).xtermParam());
    try testing.expectEqual(@as(u8, 4), (Modifiers{ .super = true, .shift = true, .caps_lock = true, .num_lock = true, .alt = true }).xtermParam());
}

test "cursor keys normal and DECCKM application mode" {
    const normal: EncodeOptions = .{ .application_cursor = false };
    const app: EncodeOptions = .{ .application_cursor = true };

    try testing.expectEqualStrings("\x1b[A", enc(.up, .{}, normal));
    try testing.expectEqualStrings("\x1b[B", enc(.down, .{}, normal));
    try testing.expectEqualStrings("\x1b[C", enc(.right, .{}, normal));
    try testing.expectEqualStrings("\x1b[D", enc(.left, .{}, normal));

    try testing.expectEqualStrings("\x1bOA", enc(.up, .{}, app));
    try testing.expectEqualStrings("\x1bOB", enc(.down, .{}, app));
    try testing.expectEqualStrings("\x1bOC", enc(.right, .{}, app));
    try testing.expectEqualStrings("\x1bOD", enc(.left, .{}, app));
}

test "cursor keys with modifiers always use CSI 1 ; m regardless of DECCKM" {
    const normal: EncodeOptions = .{ .application_cursor = false };
    const app: EncodeOptions = .{ .application_cursor = true };
    const cases = [_]struct { key: SpecialKey, final: u8 }{
        .{ .key = .up, .final = 'A' },
        .{ .key = .down, .final = 'B' },
        .{ .key = .right, .final = 'C' },
        .{ .key = .left, .final = 'D' },
    };
    const mods_list = [_]struct { m: Modifiers, param: u8 }{
        .{ .m = .{ .shift = true }, .param = 2 },
        .{ .m = .{ .alt = true }, .param = 3 },
        .{ .m = .{ .shift = true, .alt = true }, .param = 4 },
        .{ .m = .{ .ctrl = true }, .param = 5 },
        .{ .m = .{ .shift = true, .ctrl = true }, .param = 6 },
        .{ .m = .{ .alt = true, .ctrl = true }, .param = 7 },
        .{ .m = .{ .shift = true, .alt = true, .ctrl = true }, .param = 8 },
    };
    for (cases) |case| {
        for (mods_list) |entry| {
            var want_buf: [16]u8 = undefined;
            const want = try std.fmt.bufPrint(&want_buf, "\x1b[1;{d}{c}", .{ entry.param, case.final });
            try testing.expectEqualStrings(want, enc(case.key, entry.m, normal));
            try testing.expectEqualStrings(want, enc(case.key, entry.m, app));
        }
    }
    // A super-only modifier is not representable: behaves like no modifier.
    try testing.expectEqualStrings("\x1bOA", enc(.up, .{ .super = true }, app));
    try testing.expectEqualStrings("\x1b[A", enc(.up, .{ .super = true }, normal));
}

test "Home and End honour DECCKM and modifiers" {
    const normal: EncodeOptions = .{};
    const app: EncodeOptions = .{ .application_cursor = true };
    try testing.expectEqualStrings("\x1b[H", enc(.home, .{}, normal));
    try testing.expectEqualStrings("\x1b[F", enc(.end, .{}, normal));
    try testing.expectEqualStrings("\x1bOH", enc(.home, .{}, app));
    try testing.expectEqualStrings("\x1bOF", enc(.end, .{}, app));

    try testing.expectEqualStrings("\x1b[1;2H", enc(.home, .{ .shift = true }, normal));
    try testing.expectEqualStrings("\x1b[1;2H", enc(.home, .{ .shift = true }, app));
    try testing.expectEqualStrings("\x1b[1;5F", enc(.end, .{ .ctrl = true }, normal));
    try testing.expectEqualStrings("\x1b[1;5F", enc(.end, .{ .ctrl = true }, app));
    try testing.expectEqualStrings("\x1b[1;3F", enc(.end, .{ .alt = true }, app));
}

test "Insert Delete PgUp PgDn tilde keys" {
    const normal: EncodeOptions = .{};
    const app: EncodeOptions = .{ .application_cursor = true, .application_keypad = true };

    try testing.expectEqualStrings("\x1b[2~", enc(.insert, .{}, normal));
    try testing.expectEqualStrings("\x1b[3~", enc(.delete, .{}, normal));
    try testing.expectEqualStrings("\x1b[5~", enc(.page_up, .{}, normal));
    try testing.expectEqualStrings("\x1b[6~", enc(.page_down, .{}, normal));

    // DECCKM/DECKPAM don't affect tilde keys.
    try testing.expectEqualStrings("\x1b[2~", enc(.insert, .{}, app));
    try testing.expectEqualStrings("\x1b[3~", enc(.delete, .{}, app));
    try testing.expectEqualStrings("\x1b[5~", enc(.page_up, .{}, app));
    try testing.expectEqualStrings("\x1b[6~", enc(.page_down, .{}, app));

    try testing.expectEqualStrings("\x1b[2;2~", enc(.insert, .{ .shift = true }, app));
    try testing.expectEqualStrings("\x1b[3;5~", enc(.delete, .{ .ctrl = true }, app));
    try testing.expectEqualStrings("\x1b[5;3~", enc(.page_up, .{ .alt = true }, normal));
    try testing.expectEqualStrings("\x1b[6;8~", enc(.page_down, .{ .shift = true, .alt = true, .ctrl = true }, normal));
}

test "F1 through F12" {
    const normal: EncodeOptions = .{};
    const app: EncodeOptions = .{ .application_cursor = true, .application_keypad = true };

    const unmodified = [_]struct { key: SpecialKey, seq: []const u8 }{
        .{ .key = .f1, .seq = "\x1bOP" },
        .{ .key = .f2, .seq = "\x1bOQ" },
        .{ .key = .f3, .seq = "\x1bOR" },
        .{ .key = .f4, .seq = "\x1bOS" },
        .{ .key = .f5, .seq = "\x1b[15~" },
        .{ .key = .f6, .seq = "\x1b[17~" },
        .{ .key = .f7, .seq = "\x1b[18~" },
        .{ .key = .f8, .seq = "\x1b[19~" },
        .{ .key = .f9, .seq = "\x1b[20~" },
        .{ .key = .f10, .seq = "\x1b[21~" },
        .{ .key = .f11, .seq = "\x1b[23~" },
        .{ .key = .f12, .seq = "\x1b[24~" },
    };
    for (unmodified) |entry| {
        try testing.expectEqualStrings(entry.seq, enc(entry.key, .{}, normal));
        try testing.expectEqualStrings(entry.seq, enc(entry.key, .{}, app));
        try testing.expectEqualStrings(entry.seq, enc(entry.key, .{ .super = true }, normal));
    }

    // F1-F4 with modifiers: CSI 1 ; m P/Q/R/S.
    try testing.expectEqualStrings("\x1b[1;2P", enc(.f1, .{ .shift = true }, normal));
    try testing.expectEqualStrings("\x1b[1;3Q", enc(.f2, .{ .alt = true }, normal));
    try testing.expectEqualStrings("\x1b[1;5R", enc(.f3, .{ .ctrl = true }, normal));
    try testing.expectEqualStrings("\x1b[1;8S", enc(.f4, .{ .shift = true, .alt = true, .ctrl = true }, app));

    // F5-F12 with modifiers: CSI n ; m ~.
    try testing.expectEqualStrings("\x1b[15;2~", enc(.f5, .{ .shift = true }, normal));
    try testing.expectEqualStrings("\x1b[17;3~", enc(.f6, .{ .alt = true }, normal));
    try testing.expectEqualStrings("\x1b[18;5~", enc(.f7, .{ .ctrl = true }, normal));
    try testing.expectEqualStrings("\x1b[19;2~", enc(.f8, .{ .shift = true }, normal));
    try testing.expectEqualStrings("\x1b[20;5~", enc(.f9, .{ .ctrl = true }, app));
    try testing.expectEqualStrings("\x1b[21;3~", enc(.f10, .{ .alt = true }, app));
    try testing.expectEqualStrings("\x1b[23;2~", enc(.f11, .{ .shift = true }, app));
    try testing.expectEqualStrings("\x1b[24;7~", enc(.f12, .{ .alt = true, .ctrl = true }, app));
    try testing.expectEqualStrings("\x1b[24;8~", enc(.f12, .{ .shift = true, .alt = true, .ctrl = true }, app));
}

test "keypad numeric mode sends characters" {
    const numeric: EncodeOptions = .{ .application_keypad = false };
    const digits = [_]struct { key: KeypadKey, ch: u8 }{
        .{ .key = .kp_0, .ch = '0' },
        .{ .key = .kp_1, .ch = '1' },
        .{ .key = .kp_2, .ch = '2' },
        .{ .key = .kp_3, .ch = '3' },
        .{ .key = .kp_4, .ch = '4' },
        .{ .key = .kp_5, .ch = '5' },
        .{ .key = .kp_6, .ch = '6' },
        .{ .key = .kp_7, .ch = '7' },
        .{ .key = .kp_8, .ch = '8' },
        .{ .key = .kp_9, .ch = '9' },
    };
    for (digits) |d| {
        const want = [_]u8{d.ch};
        try testing.expectEqualStrings(&want, encKp(d.key, .{}, numeric));
    }
    const ops = [_]struct { key: KeypadKey, want: []const u8 }{
        .{ .key = .kp_decimal, .want = "." },
        .{ .key = .kp_divide, .want = "/" },
        .{ .key = .kp_multiply, .want = "*" },
        .{ .key = .kp_subtract, .want = "-" },
        .{ .key = .kp_add, .want = "+" },
        .{ .key = .kp_enter, .want = "\r" },
        .{ .key = .kp_equal, .want = "=" },
        .{ .key = .kp_separator, .want = "," },
    };
    for (ops) |o| try testing.expectEqualStrings(o.want, encKp(o.key, .{}, numeric));

    // Alt prefixes ESC in numeric mode; other modifiers are not applied here.
    try testing.expectEqualStrings("\x1b5", encKp(.kp_5, .{ .alt = true }, numeric));
    try testing.expectEqualStrings("\x1b+", encKp(.kp_add, .{ .alt = true }, numeric));
    try testing.expectEqualStrings("7", encKp(.kp_7, .{ .ctrl = true, .shift = true }, numeric));
}

test "keypad application mode (DECKPAM) sends SS3 sequences" {
    const app: EncodeOptions = .{ .application_keypad = true };
    const table = [_]struct { key: KeypadKey, seq: []const u8 }{
        .{ .key = .kp_0, .seq = "\x1bOp" },
        .{ .key = .kp_1, .seq = "\x1bOq" },
        .{ .key = .kp_2, .seq = "\x1bOr" },
        .{ .key = .kp_3, .seq = "\x1bOs" },
        .{ .key = .kp_4, .seq = "\x1bOt" },
        .{ .key = .kp_5, .seq = "\x1bOu" },
        .{ .key = .kp_6, .seq = "\x1bOv" },
        .{ .key = .kp_7, .seq = "\x1bOw" },
        .{ .key = .kp_8, .seq = "\x1bOx" },
        .{ .key = .kp_9, .seq = "\x1bOy" },
        .{ .key = .kp_multiply, .seq = "\x1bOj" },
        .{ .key = .kp_add, .seq = "\x1bOk" },
        .{ .key = .kp_separator, .seq = "\x1bOl" },
        .{ .key = .kp_subtract, .seq = "\x1bOm" },
        .{ .key = .kp_decimal, .seq = "\x1bOn" },
        .{ .key = .kp_divide, .seq = "\x1bOo" },
        .{ .key = .kp_equal, .seq = "\x1bOX" },
        .{ .key = .kp_enter, .seq = "\x1bOM" },
    };
    for (table) |entry| {
        try testing.expectEqualStrings(entry.seq, encKp(entry.key, .{}, app));
        // Application keypad sequences ignore modifiers (classic xterm).
        try testing.expectEqualStrings(entry.seq, encKp(entry.key, .{ .shift = true, .alt = true, .ctrl = true }, app));
    }

    // DECCKM is independent of DECKPAM: DECKPAM alone leaves arrows in CSI mode.
    try testing.expectEqualStrings("\x1b[A", enc(.up, .{}, .{ .application_keypad = true }));
    try testing.expectEqualStrings("\x1bOA", enc(.up, .{}, .{ .application_keypad = true, .application_cursor = true }));
    try testing.expectEqualStrings("\x1bOq", encKp(.kp_1, .{}, .{ .application_cursor = true, .application_keypad = true }));
}

test "encode buffers stay within 16 bytes" {
    const worst = Modifiers{ .shift = true, .alt = true, .ctrl = true };
    var buf: [16]u8 = undefined;
    inline for (.{ SpecialKey.f12, SpecialKey.page_down, SpecialKey.delete, SpecialKey.left, SpecialKey.f4, SpecialKey.home }) |key| {
        const s = encodeSpecial(key, worst, .{ .application_cursor = true }, &buf);
        try testing.expect(s.len > 0 and s.len < buf.len);
    }
    inline for (.{ KeypadKey.kp_9, KeypadKey.kp_enter, KeypadKey.kp_divide }) |key| {
        const s = encodeKeypad(key, worst, .{ .application_keypad = true }, &buf);
        try testing.expect(s.len > 0 and s.len < buf.len);
    }
}

// ---------------------------------------------------------------------------
// Tests: libxkbcommon wrapper (Linux only; run via src/input/build.zig)
// ---------------------------------------------------------------------------

test "linux: xkb keymap from explicit us names and key processing" {
    if (!is_linux) return error.SkipZigTest;

    var kbd = try Keyboard.init(.{
        .keymap = .{ .names = .{} }, // layout "us"
        .compose = false,
    });
    defer kbd.deinit();

    // Plain key: a.
    {
        const ev = kbd.processKey(c.KEY_A, .pressed);
        try testing.expectEqualStrings("a", ev.textSlice());
        try testing.expectEqualStrings("a", ev.bytesSlice());
        try testing.expectEqual(@as(u32, @intCast(c.XKB_KEY_a)), ev.keysym);
        try testing.expect(!ev.mods.shift);
        const rel = kbd.processKey(c.KEY_A, .released);
        try testing.expectEqual(@as(usize, 0), rel.bytesSlice().len);
    }

    // Shift+a -> A (modifier press emits no bytes, release updates state).
    {
        const shift_down = kbd.processKey(c.KEY_LEFTSHIFT, .pressed);
        try testing.expectEqual(@as(usize, 0), shift_down.bytesSlice().len);
        try testing.expect(shift_down.mods.shift);
        const ev = kbd.processKey(c.KEY_A, .pressed);
        try testing.expectEqualStrings("A", ev.bytesSlice());
        try testing.expect(ev.mods.shift);
        try testing.expect(ev.consumed_mods.shift);

        // Shifted punctuation consumes Shift so Kitty/Neovim see text ':'.
        const semi = kbd.processKey(c.KEY_SEMICOLON, .pressed);
        try testing.expectEqualStrings(":", semi.textSlice());
        try testing.expectEqualStrings(":", semi.bytesSlice());
        try testing.expectEqual(@as(u32, ':'), semi.keysym);
        try testing.expect(semi.mods.shift);
        try testing.expect(semi.consumed_mods.shift);
        try testing.expect(!semi.consumed_mods.ctrl);
        // Shift+Space does not change the text, so Shift is not consumed.
        const space = kbd.processKey(c.KEY_SPACE, .pressed);
        try testing.expectEqualStrings(" ", space.textSlice());
        try testing.expect(space.mods.shift);
        try testing.expect(!space.consumed_mods.shift);

        // Modified arrow: CSI 1 ; 2 A.
        const up = kbd.processKey(c.KEY_UP, .pressed);
        try testing.expectEqualStrings("\x1b[1;2A", up.bytesSlice());
        // Shift+Tab -> CSI Z.
        const tab = kbd.processKey(c.KEY_TAB, .pressed);
        try testing.expectEqualStrings("\x1b[Z", tab.bytesSlice());
        _ = kbd.processKey(c.KEY_LEFTSHIFT, .released);
        try testing.expect(!kbd.modifiers().shift);
    }

    // Arrows follow DECCKM.
    {
        kbd.encode_options.application_cursor = false;
        try testing.expectEqualStrings("\x1b[A", kbd.processKey(c.KEY_UP, .pressed).bytesSlice());
        try testing.expectEqualStrings("\x1b[3~", kbd.processKey(c.KEY_DELETE, .pressed).bytesSlice());
        kbd.encode_options.application_cursor = true;
        try testing.expectEqualStrings("\x1bOA", kbd.processKey(c.KEY_UP, .pressed).bytesSlice());
        try testing.expectEqualStrings("\x1bOD", kbd.processKey(c.KEY_LEFT, .pressed).bytesSlice());
        try testing.expectEqualStrings("\x1bOH", kbd.processKey(c.KEY_HOME, .pressed).bytesSlice());
        try testing.expectEqualStrings("\x1b[3~", kbd.processKey(c.KEY_DELETE, .pressed).bytesSlice());
        kbd.encode_options.application_cursor = false;
    }

    // Ctrl+a -> 0x01; Alt+a -> ESC a; Ctrl+Alt+a -> ESC 0x01.
    {
        _ = kbd.processKey(c.KEY_LEFTCTRL, .pressed);
        const ctrl_a = kbd.processKey(c.KEY_A, .pressed);
        try testing.expectEqualStrings("\x01", ctrl_a.bytesSlice());
        try testing.expectEqualStrings("\x01", ctrl_a.textSlice());
        try testing.expect(ctrl_a.mods.ctrl);
        _ = kbd.processKey(c.KEY_LEFTCTRL, .released);

        _ = kbd.processKey(c.KEY_LEFTALT, .pressed);
        const alt_a = kbd.processKey(c.KEY_A, .pressed);
        try testing.expectEqualStrings("\x1ba", alt_a.bytesSlice());
        try testing.expect(alt_a.mods.alt);
        // Ctrl+Alt+a -> ESC followed by the control byte.
        _ = kbd.processKey(c.KEY_LEFTCTRL, .pressed);
        const ca_a = kbd.processKey(c.KEY_A, .pressed);
        try testing.expectEqualStrings("\x1b\x01", ca_a.bytesSlice());
        _ = kbd.processKey(c.KEY_LEFTCTRL, .released);
        _ = kbd.processKey(c.KEY_LEFTALT, .released);
    }

    // Backspace: DEL by default, BS with DECBKM; Alt prefixes ESC.
    {
        kbd.encode_options.backspace_is_bs = false;
        try testing.expectEqualStrings("\x7f", kbd.processKey(c.KEY_BACKSPACE, .pressed).bytesSlice());
        kbd.encode_options.backspace_is_bs = true;
        try testing.expectEqualStrings("\x08", kbd.processKey(c.KEY_BACKSPACE, .pressed).bytesSlice());
        kbd.encode_options.backspace_is_bs = false;
        _ = kbd.processKey(c.KEY_LEFTALT, .pressed);
        try testing.expectEqualStrings("\x1b\x7f", kbd.processKey(c.KEY_BACKSPACE, .pressed).bytesSlice());
        _ = kbd.processKey(c.KEY_LEFTALT, .released);
    }

    // Enter and punctuation.
    {
        try testing.expectEqualStrings("\r", kbd.processKey(c.KEY_ENTER, .pressed).bytesSlice());
        const comma = kbd.processKey(c.KEY_COMMA, .pressed);
        try testing.expectEqualStrings(",", comma.bytesSlice());
        _ = kbd.processKey(c.KEY_LEFTSHIFT, .pressed);
        const lt = kbd.processKey(c.KEY_COMMA, .pressed);
        try testing.expectEqualStrings("<", lt.bytesSlice());
        _ = kbd.processKey(c.KEY_LEFTSHIFT, .released);
    }

    // Keypad: with NumLock off the default xkb "us" keymap maps KP_1 to
    // KP_End (cursor/navigation behaviour), so it encodes like End.
    {
        kbd.encode_options.application_keypad = false;
        try testing.expect(!kbd.modifiers().num_lock);
        try testing.expectEqualStrings("\x1b[F", kbd.processKey(c.KEY_KP1, .pressed).bytesSlice());

        // Pressing NumLock locks the modifier: keypad keys become KP_1..KP_9.
        const nl_down = kbd.processKey(c.KEY_NUMLOCK, .pressed);
        try testing.expectEqual(@as(usize, 0), nl_down.bytesSlice().len);
        _ = kbd.processKey(c.KEY_NUMLOCK, .released);
        try testing.expect(kbd.modifiers().num_lock);

        // Numeric mode (DECKPNM): digits and operators.
        try testing.expectEqualStrings("1", kbd.processKey(c.KEY_KP1, .pressed).bytesSlice());
        try testing.expectEqualStrings("\r", kbd.processKey(c.KEY_KPENTER, .pressed).bytesSlice());
        // Application mode (DECKPAM): SS3 sequences.
        kbd.encode_options.application_keypad = true;
        try testing.expectEqualStrings("\x1bOq", kbd.processKey(c.KEY_KP1, .pressed).bytesSlice());
        try testing.expectEqualStrings("\x1bOM", kbd.processKey(c.KEY_KPENTER, .pressed).bytesSlice());
        kbd.encode_options.application_keypad = false;

        // Unlock NumLock again: KP_1 returns to KP_End.
        _ = kbd.processKey(c.KEY_NUMLOCK, .pressed);
        _ = kbd.processKey(c.KEY_NUMLOCK, .released);
        try testing.expect(!kbd.modifiers().num_lock);
        try testing.expectEqualStrings("\x1b[F", kbd.processKey(c.KEY_KP1, .pressed).bytesSlice());
    }

    // Function keys.
    {
        try testing.expectEqualStrings("\x1bOP", kbd.processKey(c.KEY_F1, .pressed).bytesSlice());
        try testing.expectEqualStrings("\x1b[24~", kbd.processKey(c.KEY_F12, .pressed).bytesSlice());
        _ = kbd.processKey(c.KEY_LEFTCTRL, .pressed);
        try testing.expectEqualStrings("\x1b[1;5P", kbd.processKey(c.KEY_F1, .pressed).bytesSlice());
        _ = kbd.processKey(c.KEY_LEFTCTRL, .released);
    }

    // Unknown/zero evdev code is ignored.
    try testing.expectEqual(@as(usize, 0), kbd.processKey(0, .pressed).bytesSlice().len);

    // Reset clears stuck/locked modifiers.
    _ = kbd.processKey(c.KEY_LEFTSHIFT, .pressed);
    try testing.expect(kbd.modifiers().shift);
    _ = kbd.processKey(c.KEY_NUMLOCK, .pressed);
    _ = kbd.processKey(c.KEY_NUMLOCK, .released);
    try testing.expect(kbd.modifiers().num_lock);
    kbd.reset();
    try testing.expect(!kbd.modifiers().shift);
    try testing.expect(!kbd.modifiers().num_lock);
}

test "linux: xkb keymap from XKB_DEFAULT_* environment" {
    if (!is_linux) return error.SkipZigTest;
    var kbd = Keyboard.init(.{ .keymap = .environment, .compose = false }) catch return error.SkipZigTest;
    defer kbd.deinit();
    // Whatever the environment layout is, pressing 'a' must produce non-empty
    // output and releasing must produce none.
    const ev = kbd.processKey(c.KEY_A, .pressed);
    try testing.expect(ev.bytesSlice().len > 0);
    try testing.expectEqual(@as(usize, 0), kbd.processKey(c.KEY_A, .released).bytesSlice().len);
}

test "linux: compose table loads when locale data is installed" {
    if (!is_linux) return error.SkipZigTest;
    // "compose:menu" maps the Menu/Compose key (evdev KEY_COMPOSE) to
    // XKB_KEY_Multi_key so the compose sequence can be driven via evdev codes.
    var kbd = try Keyboard.init(.{
        .keymap = .{ .names = .{ .layout = "us", .options = "compose:menu" } },
        .compose_locale = "en_US.UTF-8",
        .compose = true,
    });
    defer kbd.deinit();
    if (!kbd.composeAvailable()) return error.SkipZigTest;

    // Compose: Multi_key, apostrophe, e -> eacute.
    const s0 = kbd.processKey(c.KEY_COMPOSE, .pressed);
    _ = kbd.processKey(c.KEY_COMPOSE, .released);
    try testing.expectEqual(@as(u32, @intCast(c.XKB_KEY_Multi_key)), s0.keysym);
    try testing.expectEqual(@as(usize, 0), s0.bytesSlice().len);

    // First key of the sequence: still composing, nothing emitted.
    const s1 = kbd.processKey(c.KEY_APOSTROPHE, .pressed);
    _ = kbd.processKey(c.KEY_APOSTROPHE, .released);
    try testing.expect(s1.composing);
    try testing.expectEqual(@as(usize, 0), s1.bytesSlice().len);

    // Second key completes the sequence: é as UTF-8.
    const s2 = kbd.processKey(c.KEY_E, .pressed);
    _ = kbd.processKey(c.KEY_E, .released);
    try testing.expect(!s2.composing);
    try testing.expectEqualStrings("\xc3\xa9", s2.bytesSlice());
    try testing.expectEqual(@as(u32, @intCast(c.XKB_KEY_eacute)), s2.keysym);

    // An invalid sequence is cancelled and swallowed.
    _ = kbd.processKey(c.KEY_COMPOSE, .pressed);
    _ = kbd.processKey(c.KEY_COMPOSE, .released);
    const bad1 = kbd.processKey(c.KEY_Z, .pressed);
    _ = kbd.processKey(c.KEY_Z, .released);
    try testing.expect(bad1.composing);
    const bad2 = kbd.processKey(c.KEY_Z, .pressed);
    _ = kbd.processKey(c.KEY_Z, .released);
    try testing.expect(bad2.composing);
    try testing.expectEqual(@as(usize, 0), bad2.bytesSlice().len);

    // Compose state is reset after cancellation: next key types normally.
    const after = kbd.processKey(c.KEY_A, .pressed);
    _ = kbd.processKey(c.KEY_A, .released);
    try testing.expectEqualStrings("a", after.bytesSlice());
}
