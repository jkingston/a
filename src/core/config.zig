//! Configuration discovery, TOML parsing, validation and defaults for `a`.
//!
//! Location: `$XDG_CONFIG_HOME/a/config.toml` (or
//! `$HOME/.config/a/config.toml`) for a user-started `a`; the root console
//! greeter renderer reads `/etc/a/config.toml` if present, then
//! `/usr/share/a/config.toml`, then built-in defaults. Unknown keys and invalid
//! values are hard errors so that typos and bad reloads are reported instead
//! of silently ignored.
//!
//! Default configuration (also emitted verbatim by `seedDefault`):
//!
//! ```toml
//! backend = "drm"                     # "drm" | "headless"
//!
//! [render]
//! gpu = "auto"                        # "auto" | "on" | "off"
//! alpha_blending = "linear_corrected" # "native" | "linear" | "linear_corrected"
//!
//! [font]
//! family = "CaskaydiaCove NFM"
//! size = 12.0                         # points, 4.0 .. 200.0
//! weight = 400                        # 100 .. 900
//!
//! [theme]
//! light = "solarized-light"
//! dark = "solarized-dark"
//!
//! [scrollback]
//! limit = 100000                      # lines, 0 disables scrollback (lazy)
//!
//! [graphics]
//! kitty_storage_limit_mb = 32         # decoded RGBA MiB; fits one 4K image
//! kitty_file_media = true             # allow Kitty t=f local-path images
//!
//! [gamma]
//! default = 6500.0                    # Kelvin, inside [min, max]
//! min = 2500.0                        # >= 1000.0
//! max = 10000.0                       # <= 20000.0
//!
//! [pointer]
//! enabled = true
//! accel_profile = "adaptive"          # "adaptive" | "flat"
//! accel_speed = 0.0                   # -1.0 .. 1.0
//! tap = true
//! natural_scroll = true
//! disable_while_typing = true
//! scroll_multiplier = 1.0             # 0.25 .. 4.0
//!
//! [keyboard]
//! layout = ""                         # "" = XKB_DEFAULT_LAYOUT / us
//! variant = ""                        # XKB variant
//! model = ""                          # "" = xkbcommon default
//! options = ""                        # XKB options, comma-separated
//! repeat_delay_ms = 500               # 100 .. 5000
//! repeat_interval_ms = 33             # 5 .. 1000 (~30 keys/s)
//!
//! [shell]
//! command = ""                        # "" = $SHELL, then /bin/sh
//! login = true                        # true = argv[0] is "-<basename>"
//!
//! [console]                           # root login-service / getty replacement
//! lock_timeout = 600                  # seconds idle before locking; 0 disables
//! dpms_timeout = 300                  # seconds idle before DPMS off; 0 disables
//! lock_on_vt_switch = true            # lock when switching to another VT
//!
//! [keys]                              # optional chord -> action map
//! # "ctrl+shift+c" = "copy"
//! ```

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const toml = @import("toml.zig");
const theme = @import("theme.zig");

pub const Backend = enum {
    drm,
    headless,

    pub fn name(self: Backend) []const u8 {
        return switch (self) {
            .drm => "drm",
            .headless => "headless",
        };
    }
};

pub const GpuMode = enum {
    auto,
    on,
    off,

    pub fn name(self: GpuMode) []const u8 {
        return switch (self) {
            .auto => "auto",
            .on => "on",
            .off => "off",
        };
    }
};

pub const AccelProfile = enum {
    adaptive,
    flat,

    pub fn name(self: AccelProfile) []const u8 {
        return switch (self) {
            .adaptive => "adaptive",
            .flat => "flat",
        };
    }
};

pub const ClickMethod = enum {
    clickfinger,
    buttonareas,

    pub fn name(self: ClickMethod) []const u8 {
        return switch (self) {
            .clickfinger => "clickfinger",
            .buttonareas => "buttonareas",
        };
    }
};

pub const ScrollMethod = enum {
    twofinger,
    none,

    pub fn name(self: ScrollMethod) []const u8 {
        return switch (self) {
            .twofinger => "twofinger",
            .none => "none",
        };
    }
};

pub const AlphaBlending = enum {
    native,
    linear,
    linear_corrected,

    pub fn name(self: AlphaBlending) []const u8 {
        return switch (self) {
            .native => "native",
            .linear => "linear",
            .linear_corrected => "linear_corrected",
        };
    }

    pub fn fromName(s: []const u8) ?AlphaBlending {
        if (std.mem.eql(u8, s, "native")) return .native;
        if (std.mem.eql(u8, s, "linear")) return .linear;
        if (std.mem.eql(u8, s, "linear_corrected")) return .linear_corrected;
        return null;
    }
};

pub const FontConfig = struct {
    family: []const u8 = "CaskaydiaCove NFM",
    /// Font size in points (1 pt = 1/72 inch; rendered using the output's
    /// physical PPI, falling back to 96 DPI when unknown).
    size: f32 = 12.0,
    /// CSS-style weight (100..900).
    weight: u16 = 400,
};

pub const ThemeConfig = struct {
    light: []const u8 = "solarized-light",
    dark: []const u8 = "solarized-dark",
};

pub const RenderConfig = struct {
    /// GPU renderer selection: `auto` uses GLES3 when a real GPU/render node
    /// is available and falls back to the CPU renderer on software DRM/GL;
    /// `on` forces an attempt; `off` always uses the CPU renderer.
    gpu: GpuMode = .auto,
    /// Colour space for glyph alpha blending. `native` is sRGB-space blending;
    /// `linear` blends in linear light; `linear_corrected` additionally keeps
    /// the apparent stroke weight of native blending.
    alpha_blending: AlphaBlending = .linear_corrected,
};

pub const ScrollbackConfig = struct {
    /// Lines retained in scrollback. Allocation is lazy, so a large limit does
    /// not add to the clean-boot footprint; 0 disables scrollback.
    limit: usize = 100_000,
};

pub const GraphicsConfig = struct {
    /// Kitty graphics protocol in-memory storage limit, in MiB, counted as
    /// decoded RGBA (4 bytes per pixel). 32 MiB fits one 4K frame (~31.6 MiB);
    /// memory is used only while images are loaded. 0 disables image storage.
    kitty_storage_limit_mb: u64 = 32,
    /// Allow Kitty graphics file transmission (`t=f`): programs can ask the
    /// terminal to load and display an image from a local path. Needed by
    /// glow and similar image tools. Disable when untrusted remote/SSH
    /// programs should not be able to make the terminal read local files.
    kitty_file_media: bool = true,
};

pub const GammaConfig = struct {
    /// Default color temperature in Kelvin.
    default: f32 = 6500.0,
    min: f32 = 2500.0,
    max: f32 = 10000.0,
};

pub const PointerConfig = struct {
    enabled: bool = true,
    accel_profile: AccelProfile = .adaptive,
    /// libinput accel speed, -1.0 (slowest) .. 1.0 (fastest).
    accel_speed: f32 = 0.0,
    tap: bool = true,
    tap_drag: bool = true,
    natural_scroll: bool = true,
    disable_while_typing: bool = true,
    click_method: ClickMethod = .clickfinger,
    scroll_method: ScrollMethod = .twofinger,
    scroll_multiplier: f32 = 1.0,
};

pub const KeyboardConfig = struct {
    model: []const u8 = "",
    layout: []const u8 = "",
    variant: []const u8 = "",
    options: []const u8 = "",
    repeat_delay_ms: u32 = 500,
    repeat_interval_ms: u32 = 33,
};

pub const ShellConfig = struct {
    /// Empty means: `$SHELL`, then `/bin/sh`.
    command: []const u8 = "",
    /// Login shell convention: argv[0] is `-<basename>`. Default on so a
    /// console session sources /etc/profile and the tmux loop hook; set false
    /// for a non-login shell.
    login: bool = true,
};

pub const ConsoleConfig = struct {
    /// Idle seconds before the console locks (0 disables auto-lock).
    lock_timeout: u32 = 600,
    /// Idle seconds before DPMS turns the output off (0 disables).
    dpms_timeout: u32 = 300,
    /// Lock the logged-in session when switching away to another VT.
    lock_on_vt_switch: bool = true,
};

pub const ParseError = toml.Error || error{
    InvalidOptionType,
    UnknownOption,
    InvalidBackend,
    InvalidGpuMode,
    InvalidAlphaBlending,
    InvalidGraphicsLimit,
    InvalidAccelProfile,
    InvalidClickMethod,
    InvalidScrollMethod,
    InvalidKeyboardOption,
    InvalidFontFamily,
    InvalidFontSize,
    InvalidFontWeight,
    InvalidThemeName,
    InvalidScrollback,
    InvalidGamma,
    InvalidAccelSpeed,
    InvalidScrollMultiplier,
    InvalidShellCommand,
    InvalidKeybinding,
    InvalidConsoleTimeout,
};

pub const ValidationError = error{
    InvalidFontFamily,
    InvalidFontSize,
    InvalidFontWeight,
    InvalidThemeName,
    InvalidScrollback,
    InvalidGamma,
    InvalidAccelSpeed,
    InvalidScrollMultiplier,
    InvalidClickMethod,
    InvalidScrollMethod,
    InvalidKeyboardOption,
    InvalidShellCommand,
    InvalidKeybinding,
    InvalidConsoleTimeout,
};

pub const Config = struct {
    /// Owns all strings and the keybinding map. `deinit` frees everything.
    arena: std.heap.ArenaAllocator,
    backend: Backend = .drm,
    render: RenderConfig = .{},
    font: FontConfig = .{},
    theme: ThemeConfig = .{},
    scrollback: ScrollbackConfig = .{},
    graphics: GraphicsConfig = .{},
    gamma: GammaConfig = .{},
    pointer: PointerConfig = .{},
    keyboard: KeyboardConfig = .{},
    shell: ShellConfig = .{},
    console: ConsoleConfig = .{},
    /// `[keys]` table: chord (e.g. "ctrl+shift+c") -> action name (e.g. "copy").
    keybindings: std.StringArrayHashMapUnmanaged([]const u8) = .empty,

    pub fn deinit(self: *Config) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Built-in defaults with an initialized arena.
    pub fn defaults(gpa: Allocator) Config {
        return .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    }

    /// Parse TOML on top of the built-in defaults and validate the result.
    pub fn parse(gpa: Allocator, source: []const u8) ParseError!Config {
        var doc = try toml.parse(gpa, source);
        errdefer doc.deinit();

        var cfg: Config = .{ .arena = doc.arena };
        try applyRoot(&cfg, doc.root);
        try cfg.validate();

        // Ownership of the arena moves to `cfg`.
        return cfg;
    }

    /// Add or replace a keybinding (strings are copied into the arena).
    pub fn putKeybinding(self: *Config, chord: []const u8, action: []const u8) !void {
        const a = self.arena.allocator();
        const k = try a.dupe(u8, chord);
        const v = try a.dupe(u8, action);
        try self.keybindings.put(a, k, v);
    }

    pub fn keybinding(self: *const Config, chord: []const u8) ?[]const u8 {
        return self.keybindings.get(chord);
    }

    /// Validate `[keys]` entries and value ranges.
    pub fn validate(self: *const Config) ValidationError!void {
        // Font
        if (self.font.family.len == 0 or self.font.family.len > 256) return error.InvalidFontFamily;
        for (self.font.family) |c| {
            if (c < 0x20 or c == 0x7f) return error.InvalidFontFamily;
        }
        if (!(self.font.size >= 4.0 and self.font.size <= 200.0)) return error.InvalidFontSize;
        if (self.font.weight < 100 or self.font.weight > 900) return error.InvalidFontWeight;

        // Themes
        if (!theme.isValidName(self.theme.light)) return error.InvalidThemeName;
        if (!theme.isValidName(self.theme.dark)) return error.InvalidThemeName;

        // Scrollback
        if (self.scrollback.limit > 1_000_000) return error.InvalidScrollback;

        // Gamma
        if (!(self.gamma.min >= 1000.0 and self.gamma.max <= 20000.0)) return error.InvalidGamma;
        if (!(self.gamma.min < self.gamma.max)) return error.InvalidGamma;
        if (!(self.gamma.default >= self.gamma.min and self.gamma.default <= self.gamma.max)) return error.InvalidGamma;

        // Pointer
        if (!(self.pointer.accel_speed >= -1.0 and self.pointer.accel_speed <= 1.0)) return error.InvalidAccelSpeed;
        if (!(self.pointer.scroll_multiplier >= 0.25 and self.pointer.scroll_multiplier <= 4.0)) return error.InvalidScrollMultiplier;
        if (!validKeyName(self.keyboard.model) or !validKeyName(self.keyboard.layout) or
            !validKeyName(self.keyboard.variant) or !validKeyOptions(self.keyboard.options))
            return error.InvalidKeyboardOption;
        if (self.keyboard.repeat_delay_ms < 100 or self.keyboard.repeat_delay_ms > 5000) return error.InvalidKeyboardOption;
        if (self.keyboard.repeat_interval_ms < 5 or self.keyboard.repeat_interval_ms > 1000) return error.InvalidKeyboardOption;

        // Shell
        if (self.shell.command.len > 4096) return error.InvalidShellCommand;
        for (self.shell.command) |c| {
            if (c == 0) return error.InvalidShellCommand;
        }

        // Console idle policy (seconds; cap at one year).
        const max_timeout: u32 = 365 * 24 * 60 * 60;
        if (self.console.lock_timeout > max_timeout or self.console.dpms_timeout > max_timeout) return error.InvalidConsoleTimeout;

        // Keybindings
        var it = self.keybindings.iterator();
        while (it.next()) |entry| {
            if (!validKeybindingPart(entry.key_ptr.*, 64) or !validKeybindingPart(entry.value_ptr.*, 64)) {
                return error.InvalidKeybinding;
            }
        }
    }

    /// Command to execute for the shell: configured command, `$SHELL`, or
    /// `/bin/sh`. Returned slice is either owned by the config or the
    /// environment (never newly allocated).
    pub fn shellCommand(self: *const Config, environ: std.process.Environ) []const u8 {
        if (self.shell.command.len != 0) return self.shell.command;
        if (std.process.Environ.getPosix(environ, "SHELL")) |sh| {
            if (sh.len != 0) return sh;
        }
        return "/bin/sh";
    }

    /// argv for spawning the shell (no extra arguments). Caller owns the
    /// returned slice and its strings; free with `freeShellArgv`.
    pub fn shellArgv(self: *const Config, gpa: Allocator, environ: std.process.Environ) Allocator.Error![]const []const u8 {
        const cmd = self.shellCommand(environ);
        const argv = try gpa.alloc([]const u8, 1);
        errdefer gpa.free(argv);
        if (self.shell.login) {
            const base = std.fs.path.basename(cmd);
            argv[0] = try std.fmt.allocPrint(gpa, "-{s}", .{base});
        } else {
            argv[0] = try gpa.dupe(u8, cmd);
        }
        return argv;
    }

    pub fn freeShellArgv(gpa: Allocator, argv: []const []const u8) void {
        for (argv) |arg| gpa.free(arg);
        gpa.free(argv);
    }
};

fn validKeybindingPart(s: []const u8, max_len: usize) bool {
    if (s.len == 0 or s.len > max_len) return false;
    for (s) |c| {
        if (c < 0x20 or c >= 0x7f) return false;
        if (std.ascii.isWhitespace(c)) return false;
    }
    return true;
}

fn expectString(v: toml.Value) ParseError![]const u8 {
    return switch (v) {
        .string => |s| s,
        else => error.InvalidOptionType,
    };
}

fn expectBool(v: toml.Value) ParseError!bool {
    return switch (v) {
        .boolean => |b| b,
        else => error.InvalidOptionType,
    };
}

fn expectTable(v: toml.Value) ParseError!*toml.Table {
    return switch (v) {
        .table => |t| t,
        else => error.InvalidOptionType,
    };
}

fn expectFloat(v: toml.Value) ParseError!f64 {
    const d: f64 = switch (v) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => return error.InvalidOptionType,
    };
    if (!std.math.isFinite(d) or @abs(d) > 1.0e9) return error.InvalidOptionType;
    return d;
}

fn expectInt(v: toml.Value) ParseError!i64 {
    return switch (v) {
        .integer => |i| i,
        else => error.InvalidOptionType,
    };
}

fn applyRoot(cfg: *Config, root: *const toml.Table) ParseError!void {
    var it = root.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const val = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "backend")) {
            const s = try expectString(val);
            cfg.backend = if (std.mem.eql(u8, s, "drm"))
                .drm
            else if (std.mem.eql(u8, s, "headless"))
                .headless
            else
                return error.InvalidBackend;
        } else if (std.mem.eql(u8, key, "render")) {
            try applyRender(cfg, try expectTable(val));
        } else if (std.mem.eql(u8, key, "font")) {
            try applyFont(cfg, try expectTable(val));
        } else if (std.mem.eql(u8, key, "theme")) {
            try applyTheme(cfg, try expectTable(val));
        } else if (std.mem.eql(u8, key, "scrollback")) {
            try applyScrollback(cfg, try expectTable(val));
        } else if (std.mem.eql(u8, key, "graphics")) {
            try applyGraphics(cfg, try expectTable(val));
        } else if (std.mem.eql(u8, key, "gamma")) {
            try applyGamma(cfg, try expectTable(val));
        } else if (std.mem.eql(u8, key, "pointer")) {
            try applyPointer(cfg, try expectTable(val));
        } else if (std.mem.eql(u8, key, "keyboard")) {
            try applyKeyboard(cfg, try expectTable(val));
        } else if (std.mem.eql(u8, key, "shell")) {
            try applyShell(cfg, try expectTable(val));
        } else if (std.mem.eql(u8, key, "console")) {
            try applyConsole(cfg, try expectTable(val));
        } else if (std.mem.eql(u8, key, "keys")) {
            try applyKeys(cfg, try expectTable(val));
        } else {
            return error.UnknownOption;
        }
    }
}

fn applyRender(cfg: *Config, table: *const toml.Table) ParseError!void {
    var it = table.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const val = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "gpu")) {
            const s = try expectString(val);
            cfg.render.gpu = if (std.mem.eql(u8, s, "auto"))
                .auto
            else if (std.mem.eql(u8, s, "on"))
                .on
            else if (std.mem.eql(u8, s, "off"))
                .off
            else
                return error.InvalidGpuMode;
        } else if (std.mem.eql(u8, key, "alpha_blending")) {
            const s = try expectString(val);
            cfg.render.alpha_blending = AlphaBlending.fromName(s) orelse return error.InvalidAlphaBlending;
        } else {
            return error.UnknownOption;
        }
    }
}

fn applyGraphics(cfg: *Config, table: *const toml.Table) ParseError!void {
    var it = table.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const val = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "kitty_storage_limit_mb")) {
            const i = try expectInt(val);
            if (i < 0 or i > 1024) return error.InvalidGraphicsLimit;
            cfg.graphics.kitty_storage_limit_mb = @intCast(i);
        } else if (std.mem.eql(u8, key, "kitty_file_media")) {
            cfg.graphics.kitty_file_media = try expectBool(val);
        } else {
            return error.UnknownOption;
        }
    }
}

fn applyFont(cfg: *Config, table: *const toml.Table) ParseError!void {
    var it = table.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const val = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "family")) {
            cfg.font.family = try expectString(val);
        } else if (std.mem.eql(u8, key, "size")) {
            const d = try expectFloat(val);
            if (!(d >= 4.0 and d <= 200.0)) return error.InvalidFontSize;
            cfg.font.size = @floatCast(d);
        } else if (std.mem.eql(u8, key, "weight")) {
            const i = try expectInt(val);
            if (i < 100 or i > 900) return error.InvalidFontWeight;
            cfg.font.weight = @intCast(i);
        } else {
            return error.UnknownOption;
        }
    }
}

fn applyTheme(cfg: *Config, table: *const toml.Table) ParseError!void {
    var it = table.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const val = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "light")) {
            const s = try expectString(val);
            if (!theme.isValidName(s)) return error.InvalidThemeName;
            cfg.theme.light = s;
        } else if (std.mem.eql(u8, key, "dark")) {
            const s = try expectString(val);
            if (!theme.isValidName(s)) return error.InvalidThemeName;
            cfg.theme.dark = s;
        } else {
            return error.UnknownOption;
        }
    }
}

fn applyScrollback(cfg: *Config, table: *const toml.Table) ParseError!void {
    var it = table.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const val = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "limit")) {
            const i = try expectInt(val);
            if (i < 0 or i > 1_000_000) return error.InvalidScrollback;
            cfg.scrollback.limit = @intCast(i);
        } else {
            return error.UnknownOption;
        }
    }
}

fn applyGamma(cfg: *Config, table: *const toml.Table) ParseError!void {
    var it = table.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const val = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "default")) {
            const d = try expectFloat(val);
            if (!(d >= 0.0 and d <= 1_000_000.0)) return error.InvalidGamma;
            cfg.gamma.default = @floatCast(d);
        } else if (std.mem.eql(u8, key, "min")) {
            const d = try expectFloat(val);
            if (!(d >= 0.0 and d <= 1_000_000.0)) return error.InvalidGamma;
            cfg.gamma.min = @floatCast(d);
        } else if (std.mem.eql(u8, key, "max")) {
            const d = try expectFloat(val);
            if (!(d >= 0.0 and d <= 1_000_000.0)) return error.InvalidGamma;
            cfg.gamma.max = @floatCast(d);
        } else {
            return error.UnknownOption;
        }
    }
}

fn validKeyName(s: []const u8) bool {
    if (s.len > 128) return false;
    for (s) |ch| {
        if (ch < 0x20 or ch >= 0x7f) return false;
    }
    return true;
}

fn validKeyOptions(s: []const u8) bool {
    if (s.len > 512) return false;
    for (s) |ch| {
        if (ch < 0x20 or ch >= 0x7f) return false;
    }
    return true;
}

fn applyKeyboard(cfg: *Config, table: *const toml.Table) ParseError!void {
    var it = table.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const val = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "model")) {
            const s = try expectString(val);
            if (!validKeyName(s)) return error.InvalidKeyboardOption;
            cfg.keyboard.model = try cfg.arena.allocator().dupe(u8, s);
        } else if (std.mem.eql(u8, key, "layout")) {
            const s = try expectString(val);
            if (!validKeyName(s)) return error.InvalidKeyboardOption;
            cfg.keyboard.layout = try cfg.arena.allocator().dupe(u8, s);
        } else if (std.mem.eql(u8, key, "variant")) {
            const s = try expectString(val);
            if (!validKeyName(s)) return error.InvalidKeyboardOption;
            cfg.keyboard.variant = try cfg.arena.allocator().dupe(u8, s);
        } else if (std.mem.eql(u8, key, "options")) {
            const s = try expectString(val);
            if (!validKeyOptions(s)) return error.InvalidKeyboardOption;
            cfg.keyboard.options = try cfg.arena.allocator().dupe(u8, s);
        } else if (std.mem.eql(u8, key, "repeat_delay_ms")) {
            const v = try expectInt(val);
            if (v < 100 or v > 5000) return error.InvalidKeyboardOption;
            cfg.keyboard.repeat_delay_ms = @intCast(v);
        } else if (std.mem.eql(u8, key, "repeat_interval_ms")) {
            const v = try expectInt(val);
            if (v < 5 or v > 1000) return error.InvalidKeyboardOption;
            cfg.keyboard.repeat_interval_ms = @intCast(v);
        } else {
            return error.UnknownOption;
        }
    }
}

fn applyPointer(cfg: *Config, table: *const toml.Table) ParseError!void {
    var it = table.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const val = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "enabled")) {
            cfg.pointer.enabled = try expectBool(val);
        } else if (std.mem.eql(u8, key, "accel_profile")) {
            const s = try expectString(val);
            cfg.pointer.accel_profile = if (std.mem.eql(u8, s, "adaptive"))
                .adaptive
            else if (std.mem.eql(u8, s, "flat"))
                .flat
            else
                return error.InvalidAccelProfile;
        } else if (std.mem.eql(u8, key, "accel_speed")) {
            const d = try expectFloat(val);
            if (!(d >= -1.0 and d <= 1.0)) return error.InvalidAccelSpeed;
            cfg.pointer.accel_speed = @floatCast(d);
        } else if (std.mem.eql(u8, key, "tap")) {
            cfg.pointer.tap = try expectBool(val);
        } else if (std.mem.eql(u8, key, "tap_drag")) {
            cfg.pointer.tap_drag = try expectBool(val);
        } else if (std.mem.eql(u8, key, "click_method")) {
            const s = try expectString(val);
            cfg.pointer.click_method = if (std.mem.eql(u8, s, "clickfinger"))
                .clickfinger
            else if (std.mem.eql(u8, s, "buttonareas"))
                .buttonareas
            else
                return error.InvalidClickMethod;
        } else if (std.mem.eql(u8, key, "scroll_method")) {
            const s = try expectString(val);
            cfg.pointer.scroll_method = if (std.mem.eql(u8, s, "twofinger"))
                .twofinger
            else if (std.mem.eql(u8, s, "none"))
                .none
            else
                return error.InvalidScrollMethod;
        } else if (std.mem.eql(u8, key, "natural_scroll")) {
            cfg.pointer.natural_scroll = try expectBool(val);
        } else if (std.mem.eql(u8, key, "disable_while_typing")) {
            cfg.pointer.disable_while_typing = try expectBool(val);
        } else if (std.mem.eql(u8, key, "scroll_multiplier")) {
            const d = try expectFloat(val);
            if (!(d >= 0.25 and d <= 4.0)) return error.InvalidScrollMultiplier;
            cfg.pointer.scroll_multiplier = @floatCast(d);
        } else {
            return error.UnknownOption;
        }
    }
}

fn applyShell(cfg: *Config, table: *const toml.Table) ParseError!void {
    var it = table.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const val = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "command")) {
            const s = try expectString(val);
            if (s.len > 4096) return error.InvalidShellCommand;
            for (s) |c| {
                if (c == 0) return error.InvalidShellCommand;
            }
            cfg.shell.command = s;
        } else if (std.mem.eql(u8, key, "login")) {
            cfg.shell.login = try expectBool(val);
        } else {
            return error.UnknownOption;
        }
    }
}

fn applyConsole(cfg: *Config, table: *const toml.Table) ParseError!void {
    const max_timeout: i64 = 365 * 24 * 60 * 60;
    var it = table.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const val = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "lock_timeout")) {
            const i = try expectInt(val);
            if (i < 0 or i > max_timeout) return error.InvalidConsoleTimeout;
            cfg.console.lock_timeout = @intCast(i);
        } else if (std.mem.eql(u8, key, "dpms_timeout")) {
            const i = try expectInt(val);
            if (i < 0 or i > max_timeout) return error.InvalidConsoleTimeout;
            cfg.console.dpms_timeout = @intCast(i);
        } else if (std.mem.eql(u8, key, "lock_on_vt_switch")) {
            cfg.console.lock_on_vt_switch = try expectBool(val);
        } else {
            return error.UnknownOption;
        }
    }
}

fn applyKeys(cfg: *Config, table: *const toml.Table) ParseError!void {
    const arena = cfg.arena.allocator();
    var it = table.iterator();
    while (it.next()) |entry| {
        const chord = entry.key_ptr.*;
        const action = try expectString(entry.value_ptr.*);
        if (!validKeybindingPart(chord, 64) or !validKeybindingPart(action, 64)) return error.InvalidKeybinding;
        const k = try arena.dupe(u8, chord);
        const v = try arena.dupe(u8, action);
        try cfg.keybindings.put(arena, k, v);
    }
}

/// XDG config directory for `a`: `$XDG_CONFIG_HOME/a` or `$HOME/.config/a`.
pub fn configDir(gpa: Allocator, environ: std.process.Environ) ![]u8 {
    if (std.process.Environ.getPosix(environ, "XDG_CONFIG_HOME")) |xdg| {
        if (xdg.len > 0 and std.fs.path.isAbsolute(xdg)) {
            return std.fs.path.join(gpa, &.{ xdg, "a" });
        }
    }
    const home = std.process.Environ.getPosix(environ, "HOME") orelse return error.HomeNotSet;
    if (home.len == 0) return error.HomeNotSet;
    return std.fs.path.join(gpa, &.{ home, ".config", "a" });
}

/// Full config file path: `<configDir>/config.toml`. Caller owns it.
pub fn configPath(gpa: Allocator, environ: std.process.Environ) ![]u8 {
    const dir = try configDir(gpa, environ);
    defer gpa.free(dir);
    return std.fs.path.join(gpa, &.{ dir, "config.toml" });
}

pub const Loaded = struct {
    config: Config,
    /// Path the config was read from, or null if defaults were used.
    path: ?[]u8,

    pub fn deinit(self: *Loaded, gpa: Allocator) void {
        self.config.deinit();
        if (self.path) |p| gpa.free(p);
        self.* = undefined;
    }
};

pub const max_config_bytes: usize = 1 << 20;

/// Load the config from the XDG location. A missing file yields defaults
/// (`path == null`); parse/validation errors are returned to the caller.
pub fn load(io: Io, gpa: Allocator, environ: std.process.Environ) !Loaded {
    const path = try configPath(gpa, environ);
    errdefer gpa.free(path);

    const text = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_config_bytes)) catch |err| switch (err) {
        error.FileNotFound => {
            gpa.free(path);
            return .{ .config = Config.defaults(gpa), .path = null };
        },
        else => return err,
    };
    defer gpa.free(text);

    const config = try Config.parse(gpa, text);
    return .{ .config = config, .path = path };
}

/// Load configuration for a system console service. Such a process may have
/// no HOME (no user is logged in yet); in that case the root-owned distro
/// defaults at `/usr/share/a/config.toml` are used when present, otherwise
/// built-in defaults. Parse errors are still reported, never ignored.
pub fn loadForConsole(io: Io, gpa: Allocator, environ: std.process.Environ) !Loaded {
    return load(io, gpa, environ) catch |err| switch (err) {
        error.HomeNotSet => loadSystemConfigOrDefaults(io, gpa),
        else => return err,
    };
}

/// Load the system console config (/etc/a/config.toml, then
/// /usr/share/a/config.toml) regardless of HOME. Used by the root greeter
/// renderer so it matches the boot splash theme.
pub fn loadConsoleDefaults(io: Io, gpa: Allocator) !Loaded {
    return loadSystemConfigOrDefaults(io, gpa);
}

fn loadSystemConfigOrDefaults(io: Io, gpa: Allocator) !Loaded {
    // Admin override first, then the distro default shipped by the a package.
    const paths = [_][]const u8{ "/etc/a/config.toml", "/usr/share/a/config.toml" };
    for (paths) |path| {
        const text = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_config_bytes)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer gpa.free(text);
        const cfg = try Config.parse(gpa, text);
        return .{ .config = cfg, .path = null };
    }
    return .{ .config = Config.defaults(gpa), .path = null };
}

/// Write the seeded default config to the XDG location if it does not exist
/// yet. Returns the config path (caller owns it).
pub fn seedDefault(io: Io, gpa: Allocator, environ: std.process.Environ) ![]u8 {
    const path = try configPath(gpa, environ);
    errdefer gpa.free(path);
    if (std.fs.path.dirname(path)) |dir| {
        try std.Io.Dir.cwd().createDirPath(io, dir);
    }
    std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = path,
        .data = default_text,
        .flags = .{ .exclusive = true },
    }) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    return path;
}

/// Default configuration file contents. `Config.parse` of this text must
/// equal `Config.defaults` (covered by a test).
pub const default_text =
    \\# a configuration — see `man a` / docs for the full reference.
    \\# Unknown keys or out-of-range values are reported as errors on startup/reload.
    \\
    \\backend = "drm"                 # "drm" | "headless"
    \\
    \\[render]
    \\gpu = "auto"                    # "auto" | "on" | "off"
    \\alpha_blending = "linear_corrected" # "native" | "linear" | "linear_corrected"
    \\
    \\[font]
    \\family = "CaskaydiaCove NFM"
    \\size = 12.0                      # points, 4.0 .. 200.0
    \\weight = 400                     # 100 .. 900
    \\
    \\[theme]
    \\light = "solarized-light"
    \\dark = "solarized-dark"
    \\
    \\[scrollback]
    \\limit = 100000                  # lines, 0 disables scrollback (lazy)
    \\
    \\[graphics]
    \\kitty_storage_limit_mb = 32      # decoded RGBA MiB; fits one 4K image (0 disables)
    \\kitty_file_media = true          # allow Kitty t=f local-path images
    \\
    \\[gamma]
    \\default = 6500.0                 # Kelvin, within [min, max]
    \\min = 2500.0                     # >= 1000.0
    \\max = 10000.0                    # <= 20000.0
    \\
    \\[pointer]
    \\enabled = true
    \\accel_profile = "adaptive"       # "adaptive" | "flat"
    \\accel_speed = 0.0                # -1.0 .. 1.0
    \\tap = true
    \\natural_scroll = true
    \\disable_while_typing = true
    \\scroll_multiplier = 1.0          # 0.25 .. 4.0
    \\
    \\[keyboard]
    \\layout = ""
    \\variant = ""
    \\model = ""
    \\options = ""
    \\repeat_delay_ms = 500
    \\repeat_interval_ms = 33
    \\
    \\[shell]
    \\command = ""                     # "" = $SHELL, then /bin/sh
    \\login = true                     # true = argv[0] is "-<basename>"
    \\
    \\[console]
    \\lock_timeout = 600               # seconds idle before locking; 0 disables
    \\dpms_timeout = 300               # seconds idle before DPMS off; 0 disables
    \\lock_on_vt_switch = true         # lock when switching away to another VT
    \\
    \\[keys]
    \\# Built-in defaults when unbound: Ctrl+Plus/Minus zoom the font, Ctrl+0
    \\# resets it; Ctrl+Shift+C/V copy and paste.
    \\# "ctrl+shift+c" = "copy"
    \\# "ctrl+shift+v" = "paste"
    \\# "ctrl+shift+equal" = "font-increase"
    \\# "ctrl+minus" = "font-decrease"
    \\# "ctrl+0" = "font-reset"
;

const testing = std.testing;

const TestEnv = struct {
    map: std.process.Environ.Map,
    block: std.process.Environ.PosixBlock,

    fn init(pairs: []const [2][]const u8) !TestEnv {
        var map: std.process.Environ.Map = .init(testing.allocator);
        errdefer map.deinit();
        for (pairs) |kv| try map.put(kv[0], kv[1]);
        const block = try map.createPosixBlock(testing.allocator, .{});
        return .{ .map = map, .block = block };
    }

    fn environ(self: *const TestEnv) std.process.Environ {
        return .{ .block = self.block };
    }

    fn deinit(self: *TestEnv) void {
        self.block.deinit(testing.allocator);
        self.map.deinit();
    }
};

test "default_text parses to the built-in defaults" {
    var from_text = try Config.parse(testing.allocator, default_text);
    defer from_text.deinit();
    var defaults = Config.defaults(testing.allocator);
    defer defaults.deinit();

    try testing.expectEqual(defaults.backend, from_text.backend);
    try testing.expectEqual(Backend.drm, from_text.backend);
    try testing.expectEqualStrings(defaults.font.family, from_text.font.family);
    try testing.expectEqual(@as(f32, 12.0), from_text.font.size);
    try testing.expectEqual(@as(u16, 400), from_text.font.weight);
    try testing.expectEqualStrings("solarized-light", from_text.theme.light);
    try testing.expectEqualStrings("solarized-dark", from_text.theme.dark);
    try testing.expectEqual(@as(usize, 100_000), from_text.scrollback.limit);
    try testing.expectEqual(GpuMode.auto, from_text.render.gpu);
    try testing.expectEqual(AlphaBlending.linear_corrected, from_text.render.alpha_blending);
    try testing.expectEqual(@as(u64, 32), from_text.graphics.kitty_storage_limit_mb);
    try testing.expect(from_text.graphics.kitty_file_media);
    try testing.expectEqual(@as(f32, 6500.0), from_text.gamma.default);
    try testing.expectEqual(@as(f32, 2500.0), from_text.gamma.min);
    try testing.expectEqual(@as(f32, 10000.0), from_text.gamma.max);
    try testing.expect(from_text.pointer.enabled);
    try testing.expectEqual(AccelProfile.adaptive, from_text.pointer.accel_profile);
    try testing.expectEqual(@as(f32, 0.0), from_text.pointer.accel_speed);
    try testing.expect(from_text.pointer.tap);
    try testing.expect(from_text.pointer.natural_scroll);
    try testing.expect(from_text.pointer.disable_while_typing);
    try testing.expectEqual(@as(f32, 1.0), from_text.pointer.scroll_multiplier);
    try testing.expectEqualStrings("", from_text.shell.command);
    try testing.expect(from_text.shell.login);
    try testing.expectEqual(@as(usize, 0), from_text.keybindings.count());
    try testing.expectEqualStrings("", from_text.keyboard.model);
    try testing.expectEqualStrings("", from_text.keyboard.layout);
    try testing.expectEqualStrings("", from_text.keyboard.variant);
    try testing.expectEqualStrings("", from_text.keyboard.options);
    try testing.expectEqual(@as(u32, 500), from_text.keyboard.repeat_delay_ms);
    try testing.expectEqual(@as(u32, 33), from_text.keyboard.repeat_interval_ms);
    try testing.expectEqual(@as(u32, 600), from_text.console.lock_timeout);
    try testing.expectEqual(@as(u32, 300), from_text.console.dpms_timeout);
    try testing.expect(from_text.console.lock_on_vt_switch);
}

test "parse overrides defaults and keeps unspecified values" {
    const src =
        \\backend = "headless"
        \\[render]
        \\gpu = "off"
        \\alpha_blending = "linear"
        \\[font]
        \\family = "JetBrainsMono Nerd Font"
        \\size = 15
        \\weight = 600
        \\[theme]
        \\dark = "my-dark"
        \\[scrollback]
        \\limit = 0
        \\[gamma]
        \\default = 4200
        \\min = 3000
        \\max = 8000
        \\[pointer]
        \\enabled = false
        \\accel_profile = "flat"
        \\accel_speed = -0.25
        \\tap = false
        \\natural_scroll = false
        \\disable_while_typing = false
        \\scroll_multiplier = 1.75
        \\[shell]
        \\command = "/usr/bin/fish"
        \\login = true
        \\[console]
        \\lock_timeout = 0
        \\dpms_timeout = 120
        \\lock_on_vt_switch = false
        \\[keys]
        \\"ctrl+shift+c" = "copy"
        \\"ctrl+shift+v" = "paste"
    ;
    var cfg = try Config.parse(testing.allocator, src);
    defer cfg.deinit();

    try testing.expectEqual(Backend.headless, cfg.backend);
    try testing.expectEqual(GpuMode.off, cfg.render.gpu);
    try testing.expectEqual(AlphaBlending.linear, cfg.render.alpha_blending);
    try testing.expectEqualStrings("JetBrainsMono Nerd Font", cfg.font.family);
    try testing.expectEqual(@as(f32, 15.0), cfg.font.size);
    try testing.expectEqual(@as(u16, 600), cfg.font.weight);
    try testing.expectEqualStrings("solarized-light", cfg.theme.light); // default kept
    try testing.expectEqualStrings("my-dark", cfg.theme.dark);
    try testing.expectEqual(@as(usize, 0), cfg.scrollback.limit);
    try testing.expectEqual(@as(f32, 4200.0), cfg.gamma.default);
    try testing.expectEqual(@as(f32, 3000.0), cfg.gamma.min);
    try testing.expectEqual(@as(f32, 8000.0), cfg.gamma.max);
    try testing.expect(!cfg.pointer.enabled);
    try testing.expectEqual(AccelProfile.flat, cfg.pointer.accel_profile);
    try testing.expectEqual(@as(f32, -0.25), cfg.pointer.accel_speed);
    try testing.expect(!cfg.pointer.tap);
    try testing.expect(!cfg.pointer.natural_scroll);
    try testing.expect(!cfg.pointer.disable_while_typing);
    try testing.expectEqual(@as(f32, 1.75), cfg.pointer.scroll_multiplier);
    try testing.expectEqualStrings("/usr/bin/fish", cfg.shell.command);
    try testing.expect(cfg.shell.login);
    try testing.expectEqualStrings("copy", cfg.keybinding("ctrl+shift+c").?);
    try testing.expectEqualStrings("paste", cfg.keybinding("ctrl+shift+v").?);
    try testing.expect(cfg.keybinding("ctrl+c") == null);
    try testing.expectEqual(@as(u32, 0), cfg.console.lock_timeout);
    try testing.expectEqual(@as(u32, 120), cfg.console.dpms_timeout);
    try testing.expect(!cfg.console.lock_on_vt_switch);
}

test "validation rejects bad values" {
    const cases = .{
        .{ "backend = \"framebuffer\"\n", error.InvalidBackend },
        .{ "[render]\ngpu = \"gpu\"\n", error.InvalidGpuMode },
        .{ "[render]\nalpha_blending = \"linear-corrected\"\n", error.InvalidAlphaBlending },
        .{ "keybindings = {}\n", error.UnknownOption },
        .{ "backend = 1\n", error.InvalidOptionType },
        .{ "unknown = true\n", error.UnknownOption },
        .{ "[font]\nsize = 1.0\n", error.InvalidFontSize },
        .{ "[font]\nsize = 500\n", error.InvalidFontSize },
        .{ "[font]\nsize = \"big\"\n", error.InvalidOptionType },
        .{ "[font]\nweight = 50\n", error.InvalidFontWeight },
        .{ "[font]\nfamily = \"\"\n", error.InvalidFontFamily },
        .{ "[font]\nother = 1\n", error.UnknownOption },
        .{ "[theme]\ndark = \"../evil\"\n", error.InvalidThemeName },
        .{ "[graphics]\nkitty_file_media = \"yes\"\n", error.InvalidOptionType },
        .{ "[graphics]\nkitty_file_media = 1\n", error.InvalidOptionType },
        .{ "[scrollback]\nlimit = -1\n", error.InvalidScrollback },
        .{ "[scrollback]\nlimit = 2000000\n", error.InvalidScrollback },
        .{ "[gamma]\nmin = 500\n", error.InvalidGamma },
        .{ "[gamma]\nmax = 30000\n", error.InvalidGamma },
        .{ "[gamma]\nmin = 8000\nmax = 7000\n", error.InvalidGamma },
        .{ "[gamma]\ndefault = 9000\nmax = 8000\n", error.InvalidGamma },
        .{ "[pointer]\naccel_profile = \"curve\"\n", error.InvalidAccelProfile },
        .{ "[pointer]\naccel_speed = 1.5\n", error.InvalidAccelSpeed },
        .{ "[pointer]\nscroll_multiplier = 0.01\n", error.InvalidScrollMultiplier },
        .{ "[pointer]\ntap = \"yes\"\n", error.InvalidOptionType },
        .{ "[shell]\ncommand = \"\"\nlogin = 1\n", error.InvalidOptionType },
        .{ "schema = 1\n", error.UnknownOption },
        .{ "schema = 2\n", error.UnknownOption },
        .{ "[console]\nlock_timeout = -1\n", error.InvalidConsoleTimeout },
        .{ "[console]\ndpms_timeout = 99999999\n", error.InvalidConsoleTimeout },
        .{ "[console]\nlock_on_vt_switch = \"yes\"\n", error.InvalidOptionType },
        .{ "[console]\nunknown = 1\n", error.UnknownOption },
        .{ "[keys]\n\"bad chord\" = \"copy\"\n", error.InvalidKeybinding },
        .{ "[keys]\n\"ctrl+c\" = \"\"\n", error.InvalidKeybinding },
        .{ "backend = \"drm\"\nbackend = \"drm\"\n", error.InvalidToml },
    };
    inline for (cases) |case| {
        const res = Config.parse(testing.allocator, case[0]);
        try testing.expectError(case[1], res);
    }
}

test "XDG config discovery and fallback" {
    var env1 = try TestEnv.init(&.{
        .{ "XDG_CONFIG_HOME", "/tmp/xdg-config" },
        .{ "HOME", "/home/tester" },
    });
    defer env1.deinit();
    const p1 = try configPath(testing.allocator, env1.environ());
    defer testing.allocator.free(p1);
    try testing.expectEqualStrings("/tmp/xdg-config/a/config.toml", p1);

    var env2 = try TestEnv.init(&.{.{ "HOME", "/home/tester" }});
    defer env2.deinit();
    const p2 = try configPath(testing.allocator, env2.environ());
    defer testing.allocator.free(p2);
    try testing.expectEqualStrings("/home/tester/.config/a/config.toml", p2);

    // Relative XDG_CONFIG_HOME is invalid per XDG spec and must be ignored.
    var env3 = try TestEnv.init(&.{
        .{ "XDG_CONFIG_HOME", "relative/path" },
        .{ "HOME", "/home/tester" },
    });
    defer env3.deinit();
    const p3 = try configPath(testing.allocator, env3.environ());
    defer testing.allocator.free(p3);
    try testing.expectEqualStrings("/home/tester/.config/a/config.toml", p3);

    var env4 = try TestEnv.init(&.{});
    defer env4.deinit();
    try testing.expectError(error.HomeNotSet, configPath(testing.allocator, env4.environ()));
}

test "loadForConsole tolerates an unset HOME but reports parse errors" {
    const io = testing.io;
    var env = try TestEnv.init(&.{});
    defer env.deinit();
    var loaded = try loadForConsole(io, testing.allocator, env.environ());
    defer loaded.deinit(testing.allocator);
    try testing.expect(loaded.path == null);
    try testing.expectEqual(Backend.drm, loaded.config.backend);
    try testing.expectError(error.HomeNotSet, load(io, testing.allocator, env.environ()));
}

test "graphics kitty_file_media override" {
    var cfg = try Config.parse(testing.allocator,
        \\[graphics]
        \\kitty_file_media = false
    );
    defer cfg.deinit();
    try testing.expect(!cfg.graphics.kitty_file_media);
    try testing.expectEqual(@as(u64, 32), cfg.graphics.kitty_storage_limit_mb);
}

test "shipped distro config parses and validates" {
    const io = testing.io;
    const text = std.Io.Dir.cwd().readFileAlloc(io, "distro/packages/a/config.toml", testing.allocator, .limited(max_config_bytes)) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer testing.allocator.free(text);
    var cfg = try Config.parse(testing.allocator, text);
    defer cfg.deinit();
    try cfg.validate();
    try testing.expectEqualStrings("", cfg.keyboard.layout);
    try testing.expect(cfg.graphics.kitty_file_media);
}

test "load, seedDefault and reload roundtrip" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const config_home = buf[0..n];

    var env = try TestEnv.init(&.{
        .{ "XDG_CONFIG_HOME", config_home },
        .{ "HOME", config_home },
    });
    defer env.deinit();

    // Missing file -> defaults, no path.
    var loaded = try load(io, testing.allocator, env.environ());
    defer loaded.deinit(testing.allocator);
    try testing.expect(loaded.path == null);
    try testing.expectEqual(Backend.drm, loaded.config.backend);

    // Seeding creates the file with the default text.
    const seeded_path = try seedDefault(io, testing.allocator, env.environ());
    defer testing.allocator.free(seeded_path);
    const text = try std.Io.Dir.cwd().readFileAlloc(io, seeded_path, testing.allocator, .limited(max_config_bytes));
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(default_text, text);

    // Seeding again must not overwrite user edits.
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = seeded_path,
        .data = "backend = \"headless\"\n[font]\nsize = 18\n",
    });
    const again = try seedDefault(io, testing.allocator, env.environ());
    defer testing.allocator.free(again);
    const text2 = try std.Io.Dir.cwd().readFileAlloc(io, again, testing.allocator, .limited(max_config_bytes));
    defer testing.allocator.free(text2);
    try testing.expectEqualStrings("backend = \"headless\"\n[font]\nsize = 18\n", text2);

    var loaded2 = try load(io, testing.allocator, env.environ());
    defer loaded2.deinit(testing.allocator);
    try testing.expect(loaded2.path != null);
    try testing.expectEqualStrings(seeded_path, loaded2.path.?);
    try testing.expectEqual(Backend.headless, loaded2.config.backend);
    try testing.expectEqual(@as(f32, 18.0), loaded2.config.font.size);

    // Invalid config file surfaces the parse error.
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = seeded_path, .data = "backend = \"nope\"\n" });
    try testing.expectError(error.InvalidBackend, load(io, testing.allocator, env.environ()));
}

test "shell resolution and argv" {
    var env = try TestEnv.init(&.{.{ "SHELL", "/bin/zsh" }});
    defer env.deinit();

    var cfg = Config.defaults(testing.allocator);
    defer cfg.deinit();
    try testing.expectEqualStrings("/bin/zsh", cfg.shellCommand(env.environ()));
    const argv = try cfg.shellArgv(testing.allocator, env.environ());
    defer Config.freeShellArgv(testing.allocator, argv);
    try testing.expectEqual(@as(usize, 1), argv.len);
    try testing.expectEqualStrings("-zsh", argv[0]);

    var env_no_shell = try TestEnv.init(&.{});
    defer env_no_shell.deinit();
    try testing.expectEqualStrings("/bin/sh", cfg.shellCommand(env_no_shell.environ()));

    var cfg2 = try Config.parse(testing.allocator,
        \\[shell]
        \\command = "/usr/bin/fish"
        \\login = true
    );
    defer cfg2.deinit();
    try testing.expectEqualStrings("/usr/bin/fish", cfg2.shellCommand(env.environ()));
    const argv2 = try cfg2.shellArgv(testing.allocator, env.environ());
    defer Config.freeShellArgv(testing.allocator, argv2);
    try testing.expectEqualStrings("-fish", argv2[0]);

    var cfg3 = try Config.parse(testing.allocator,
        \\[shell]
        \\login = false
    );
    defer cfg3.deinit();
    const argv3 = try cfg3.shellArgv(testing.allocator, env.environ());
    defer Config.freeShellArgv(testing.allocator, argv3);
    try testing.expectEqualStrings("/bin/zsh", argv3[0]);
}

test "putKeybinding copies strings into the config arena" {
    var cfg = Config.defaults(testing.allocator);
    defer cfg.deinit();
    var chord = [_]u8{ 'c', 't', 'r', 'l', '+', 'l' };
    try cfg.putKeybinding(&chord, "clear");
    chord[0] = 'X';
    try testing.expectEqualStrings("clear", cfg.keybinding("ctrl+l").?);
    try cfg.validate();
}

test "unknown gamma keys report UnknownOption regardless of value type" {
    try testing.expectError(error.UnknownOption, Config.parse(testing.allocator, "[gamma]\nbogus = \"x\"\n"));
    try testing.expectError(error.UnknownOption, Config.parse(testing.allocator, "[gamma]\nbogus = 1\n"));
}
