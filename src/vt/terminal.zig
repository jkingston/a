//! `Terminal`: the production adapter around libghostty-vt 1.1.0.
//!
//! One `Terminal` owns one libghostty-vt terminal plus its render state and
//! reusable iterators. The Zig wrapper itself only holds a pointer to a
//! heap-allocated implementation, so moving a `Terminal` value (returning it
//! from `init`, storing it in an array, ...) is always safe: the C callbacks
//! installed with `OPT_USERDATA` point at the stable implementation, never at
//! the wrapper.
//!
//! # Threading
//!
//! libghostty-vt is not thread-safe. Every method on `Terminal`, and every
//! encoder that reads a terminal (`KeyEncoder.sync`, `MouseEncoder.sync`), must
//! be serialized by the caller. Callbacks run synchronously inside `feed`,
//! `resize`, `reset` and `paste`; they only append to the response buffer,
//! copy clipboard writes into the terminal-owned buffer and bump counters, so
//! they never re-enter libghostty-vt.
//!
//! # Typical frame loop
//!
//! ```zig
//! while (true) {
//!     const bytes = pty.read();
//!     try term.feed(bytes);
//!     try writePty(pty, try term.takeResponses());
//!
//!     if (term.isRenderHeld()) continue; // mode 2026 active
//!     _ = try term.updateRenderState();
//!     try term.captureSnapshot(&snapshot); // copies + cleans render state
//!     if (snapshot.dirty != .none) renderer.draw(&snapshot);
//! }
//! ```
//!
//! `updateRenderState` → `captureSnapshot` is a matched pair: the snapshot
//! owns a full copy of the frame, so capturing consumes (cleans) the dirty
//! state. Any terminal mutation after the update invalidates it, and
//! `captureSnapshot` then returns `error.NotUpdated` until the next update.

const std = @import("std");
const c = @import("ghostty_vt_c");
const types = @import("types.zig");
const snapshot_mod = @import("snapshot.zig");

const Allocator = std.mem.Allocator;
const Error = types.Error;
const Rgb = types.Rgb;
const Dirty = types.Dirty;
const Screen = types.Screen;
const CursorStyle = types.CursorStyle;
const ColorScheme = types.ColorScheme;
const Scrollbar = types.Scrollbar;
const Point = types.Point;
const Selection = types.Selection;

/// Maximum decoded text stored from one clipboard write (OSC 52, iTerm2
/// Copy or a text/plain representation of the Kitty clipboard protocol).
/// Larger payloads and payloads containing NUL are rejected.
pub const max_clipboard_bytes: usize = 1024 * 1024;

pub const Snapshot = snapshot_mod.Snapshot;
pub const ImagePixels = snapshot_mod.ImagePixels;
pub const ImageFormat = snapshot_mod.ImageFormat;
pub const ImagePlacement = snapshot_mod.ImagePlacement;

fn opt(comptime v: c_int) c.GhosttyTerminalOption {
    return @intCast(v);
}
fn tdata(comptime v: c_int) c.GhosttyTerminalData {
    return @intCast(v);
}
fn scrollTag(comptime v: c_int) c.GhosttyTerminalScrollViewportTag {
    return @intCast(v);
}
fn fmtOpt(comptime v: c_int) c.GhosttyFormatterOption {
    return @intCast(v);
}
fn gfxData(comptime v: c_int) c.GhosttyKittyGraphicsData {
    return @intCast(v);
}
fn imgData(comptime v: c_int) c.GhosttyKittyGraphicsImageData {
    return @intCast(v);
}

/// Construction options for `Terminal.init`. All defaults describe an 80x24
/// terminal with 8x16 px cells, 100 000 lines of scrollback, no host colour
/// overrides (libghostty-vt's built-in colours and xterm palette stay in
/// effect) and dark colour-scheme reporting.
pub const Options = struct {
    /// Initial grid size in cells. Must be non-zero.
    cols: u16 = 80,
    rows: u16 = 24,
    /// Cell size used for pixel-size reports (XTWINOPS, mode 2048, mouse
    /// SGR-Pixels) and image placement geometry.
    cell_width_px: u32 = 8,
    cell_height_px: u32 = 16,
    /// Maximum lines retained in scrollback (primary screen only). Memory is
    /// allocated lazily as history is produced.
    scrollback_limit: usize = 100_000,
    /// Maximum scrollback allocation in bytes. The line limit is the product
    /// control; keep the byte limit effectively unlimited by default so a
    /// large line limit is honoured instead of the library's 10 kB default.
    scrollback_max_bytes: usize = std.math.maxInt(usize),
    /// Kitty graphics image storage limit in bytes. `null` keeps the library
    /// default (10 MB); 0 disables the Kitty graphics protocol entirely.
    kitty_storage_limit: ?u64 = null,
    /// Allow Kitty graphics file transmission (`t=f`), which lets programs
    /// load an image from a local filesystem path. Off by default to match
    /// libghostty-vt's direct-only default; hosts opt in explicitly.
    kitty_file_media: bool = false,
    /// Host default colours (OSC 10/11/12 may still override them per
    /// program). `null` leaves the library default unset/black/white.
    foreground: ?Rgb = null,
    background: ?Rgb = null,
    cursor: ?Rgb = null,
    /// Host default 256-colour palette (indices 0..255). `null` keeps the
    /// library default palette.
    palette: ?*const [256]Rgb = null,
    /// Appearance reported for CSI ? 996 n and mode 2031 reports.
    color_scheme: ColorScheme = .dark,
    /// Terminfo entry name reported for XTGETTCAP "TN" (e.g. "xterm-ghostty").
    /// Must be at most 128 bytes. `null` reports nothing.
    terminfo_name: ?[]const u8 = null,
    /// Version string reported for XTVERSION (CSI > q), e.g. "a 0.1.0".
    /// Must be at most 64 bytes. `null` keeps libghostty-vt's default.
    xtversion: ?[]const u8 = null,
    /// Default cursor shape for DECSCUSR reset (CSI 0 q). `null` keeps the
    /// library default (block).
    default_cursor_style: ?CursorStyle = null,
    /// Default cursor blink for DECSCUSR reset. `null` keeps the library
    /// default.
    default_cursor_blink: ?bool = null,
    /// Enable Unicode grapheme clustering (mode 2027) by default so ZWJ emoji,
    /// flags and multi-codepoint clusters occupy one cell. libghostty-vt's own
    /// default is off. The mode is also installed as the reset default, so
    /// RIS/DECSTR return to this value; programs can still toggle mode 2027.
    grapheme_clustering: bool = true,
};

/// Snapshot of terminal modes needed by input handling and the renderer.
/// Obtained from `Terminal.modes()`; plain value, safe to store.
pub const Modes = struct {
    /// Active screen buffer.
    screen: Screen = .primary,
    /// Cursor visible (DECTCEM, mode 25).
    cursor_visible: bool = true,
    /// Cursor is waiting at the right margin for a deferred wrap.
    cursor_pending_wrap: bool = false,
    /// Application cursor keys (DECCKM, mode 1) — arrows send `ESC O A` etc.
    app_cursor_keys: bool = false,
    /// Application keypad (DECPAM, mode 66).
    app_keypad: bool = false,
    /// Bracketed paste (mode 2004).
    bracketed_paste: bool = false,
    /// X10 mouse reporting (mode 9): press only.
    mouse_x10: bool = false,
    /// Normal mouse tracking (mode 1000): press/release.
    mouse_normal: bool = false,
    /// Button-event tracking (mode 1002): press/release + drag.
    mouse_button: bool = false,
    /// Any-event tracking (mode 1003): press/release + all motion.
    mouse_any: bool = false,
    /// SGR mouse format (mode 1006).
    mouse_sgr: bool = false,
    /// UTF-8 mouse format (mode 1005).
    mouse_utf8: bool = false,
    /// URXVT mouse format (mode 1015).
    mouse_urxvt: bool = false,
    /// SGR-Pixels mouse format (mode 1016).
    mouse_sgr_pixels: bool = false,
    /// Alternate scroll mode (mode 1007): wheel sends cursor keys on the
    /// alternate screen.
    mouse_alternate_scroll: bool = false,
    /// Aggregate mouse-tracking flag (`DATA_MOUSE_TRACKING`): true when any
    /// of X10/1000/1002/1003 is active.
    mouse_tracking: bool = false,
    /// Focus in/out events (mode 1004).
    focus_events: bool = false,
    /// Report colour scheme (mode 2031).
    report_color_scheme: bool = false,
    /// Kitty clipboard protocol paste events (mode 5522).
    kitty_paste_events: bool = false,
    /// Kitty keyboard protocol flags (current stack top; 0 = legacy).
    kitty_keyboard_flags: u8 = 0,
    /// Synchronized output (mode 2026): terminal asks the renderer to hold.
    synchronized_output: bool = false,
    /// Reverse video (DECSCNM, mode 5).
    reverse_video: bool = false,

    pub fn isAltScreen(self: Modes) bool {
        return self.screen == .alternate;
    }

    /// True when the program asked for mouse reporting in any form.
    pub fn mouseReporting(self: Modes) bool {
        return self.mouse_tracking or self.mouse_x10 or self.mouse_normal or
            self.mouse_button or self.mouse_any;
    }
};

/// Host default colours (ignoring OSC overrides) as configured through
/// `Options` / `setDefaultColors`. A `null` field means no default is set.
pub const DefaultColors = struct {
    foreground: ?Rgb = null,
    background: ?Rgb = null,
    cursor: ?Rgb = null,
};

/// Heap-allocated implementation. `USERDATA` and all C callbacks point here,
/// so this address must never change while the terminal is alive.
const Impl = struct {
    gpa: Allocator,
    handle: c.GhosttyTerminal = null,
    render_state: c.GhosttyRenderState = null,
    rows_iter: c.GhosttyRenderStateRowIterator = null,
    cells_iter: c.GhosttyRenderStateRowCells = null,
    images_iter: c.GhosttyRenderStateImageIterator = null,

    responses: std.ArrayList(u8) = .empty,
    response_oom: bool = false,

    /// Last accepted clipboard write. Terminal-owned so the write callback is
    /// allocation-safe and stays independent of the front-end's own copy.
    clipboard: std.ArrayList(u8) = .empty,
    clipboard_generation: u64 = 0,
    clipboard_rejects: u64 = 0,

    /// XTVERSION reply, copied from Options so the callback can return a
    /// GhosttyString borrowed for the duration of the callback.
    xtversion_buf: [64]u8 = undefined,
    xtversion_len: usize = 0,

    color_scheme: ColorScheme = .dark,
    render_held: bool = false,
    title_changes: u64 = 0,
    pwd_changes: u64 = 0,
    hold_changes: u64 = 0,
    /// True between a successful `updateRenderState` and the next mutation or
    /// `captureSnapshot`.
    updated: bool = false,

    fn pushResponse(self: *Impl, bytes: []const u8) void {
        self.responses.appendSlice(self.gpa, bytes) catch {
            self.response_oom = true;
        };
    }

    fn setOpt(self: *Impl, comptime o: c_int, value: ?*const anyopaque) Error!void {
        try types.check(c.ghostty_terminal_set(self.handle, opt(o), value));
    }

    fn queryData(self: *const Impl, comptime d: c_int, out: *anyopaque) bool {
        return c.ghostty_terminal_get(self.handle, tdata(d), out) == c.GHOSTTY_SUCCESS;
    }

    fn queryString(self: *const Impl, comptime d: c_int) ?[]const u8 {
        var s: c.GhosttyString = .{ .ptr = null, .len = 0 };
        if (!self.queryData(d, @ptrCast(&s))) return null;
        if (s.ptr == null or s.len == 0) return "";
        return s.ptr[0..s.len];
    }

    fn queryRgb(self: *const Impl, comptime d: c_int) ?Rgb {
        var v: Rgb = .{};
        if (!self.queryData(d, @ptrCast(&v))) return null;
        return v;
    }

    fn queryBool(self: *const Impl, comptime d: c_int) ?bool {
        var v: bool = false;
        if (!self.queryData(d, @ptrCast(&v))) return null;
        return v;
    }

    fn queryMode(self: *const Impl, m: c.GhosttyMode) ?bool {
        var cfg: c.GhosttyTerminalModeConfig = .{ .mode = m, .value = false };
        if (!self.queryData(c.GHOSTTY_TERMINAL_DATA_MODE, @ptrCast(&cfg))) return null;
        return cfg.value;
    }

    fn mode(self: *const Impl, m: c.GhosttyMode) bool {
        return self.queryMode(m) orelse false;
    }

    /// Borrowed Kitty graphics storage handle for the active screen, or null
    /// when the library has none. `error.Unsupported` when libghostty-vt was
    /// built without Kitty graphics.
    fn kittyGraphics(self: *const Impl) Error!c.GhosttyKittyGraphics {
        var gfx: c.GhosttyKittyGraphics = null;
        const res = c.ghostty_terminal_get(self.handle, tdata(c.GHOSTTY_TERMINAL_DATA_KITTY_GRAPHICS), @ptrCast(&gfx));
        if (res == c.GHOSTTY_UNSUPPORTED) return error.Unsupported;
        try types.check(res);
        return gfx;
    }

    fn freeHandles(self: *Impl) void {
        if (self.images_iter != null) c.ghostty_render_state_image_iterator_free(self.images_iter);
        if (self.cells_iter != null) c.ghostty_render_state_row_cells_free(self.cells_iter);
        if (self.rows_iter != null) c.ghostty_render_state_row_iterator_free(self.rows_iter);
        if (self.render_state != null) c.ghostty_render_state_free(self.render_state);
        if (self.handle != null) c.ghostty_terminal_free(self.handle);
        self.images_iter = null;
        self.cells_iter = null;
        self.rows_iter = null;
        self.render_state = null;
        self.handle = null;
    }
};

// ---------------------------------------------------------------------------
// C callbacks. Each receives the `Impl` pointer installed as USERDATA.
// ---------------------------------------------------------------------------

fn onWritePty(_: c.GhosttyTerminal, userdata: ?*anyopaque, data: [*c]const u8, len: usize) callconv(.c) void {
    const impl: *Impl = @ptrCast(@alignCast(userdata.?));
    if (len == 0 or data == null) return;
    impl.pushResponse(data[0..len]);
}

fn stringSlice(value: c.GhosttyString) ?[]const u8 {
    if (value.len == 0) return "";
    if (value.ptr == null) return null;
    return value.ptr[0..value.len];
}

/// `text/plain` with optional parameters, case-insensitive. OSC 52 and
/// iTerm2 Copy always use `text/plain`; Kitty clipboard writes may also
/// carry image or HTML representations we do not store.
fn isPlainTextMime(mime: []const u8) bool {
    const semi = std.mem.indexOfScalar(u8, mime, ';') orelse mime.len;
    const base = std.mem.trim(u8, mime[0..semi], " \t");
    return std.ascii.eqlIgnoreCase(base, "text/plain");
}

/// Clipboard write callback for OSC 52, iTerm2 OSC 1337 Copy and Kitty
/// clipboard writes. Write-only: no read callback is installed, so reads
/// are denied by libghostty-vt and never return the stored contents.
fn onClipboardWrite(_: c.GhosttyTerminal, userdata: ?*anyopaque, write: [*c]const c.GhosttyClipboardWrite) callconv(.c) void {
    const impl: *Impl = @ptrCast(@alignCast(userdata.?));
    if (write == null) return;
    const req: *const c.GhosttyClipboardWrite = @ptrCast(write);
    var result: c.GhosttyClipboardWriteResult = c.GHOSTTY_CLIPBOARD_WRITE_RESULT_SUCCESS;

    if (req.contents_len == 0) {
        // Zero representations is the protocol's clear request.
        impl.clipboard.clearRetainingCapacity();
        impl.clipboard_generation +%= 1;
    } else write_blk: {
        if (req.contents == null) {
            result = c.GHOSTTY_CLIPBOARD_WRITE_RESULT_INVALID_DATA;
            break :write_blk;
        }
        var selected: ?[]const u8 = null;
        for (req.contents[0..req.contents_len]) |entry| {
            const mime = stringSlice(entry.mime) orelse continue;
            if (!isPlainTextMime(mime)) continue;
            if (stringSlice(entry.data)) |data| {
                selected = data;
                break;
            }
        }
        const data = selected orelse {
            result = c.GHOSTTY_CLIPBOARD_WRITE_RESULT_UNSUPPORTED;
            break :write_blk;
        };
        if (data.len > max_clipboard_bytes or std.mem.indexOfScalar(u8, data, 0) != null) {
            result = c.GHOSTTY_CLIPBOARD_WRITE_RESULT_INVALID_DATA;
            break :write_blk;
        }
        // Reserve before clearing so a failed allocation leaves the previous
        // clipboard contents intact.
        impl.clipboard.ensureUnusedCapacity(impl.gpa, data.len) catch {
            result = c.GHOSTTY_CLIPBOARD_WRITE_RESULT_IO_ERROR;
            break :write_blk;
        };
        impl.clipboard.clearRetainingCapacity();
        impl.clipboard.appendSliceAssumeCapacity(data);
        impl.clipboard_generation +%= 1;
    }

    if (result != c.GHOSTTY_CLIPBOARD_WRITE_RESULT_SUCCESS) impl.clipboard_rejects +%= 1;
    if (req.reply) |reply_fn| {
        var reply = c.GhosttyClipboardWriteReply{
            .size = @sizeOf(c.GhosttyClipboardWriteReply),
            .result = result,
            .remember = false,
        };
        reply_fn(req, &reply);
    }
}

fn onTitleChanged(_: c.GhosttyTerminal, userdata: ?*anyopaque) callconv(.c) void {
    const impl: *Impl = @ptrCast(@alignCast(userdata.?));
    impl.title_changes += 1;
}

fn onPwdChanged(_: c.GhosttyTerminal, userdata: ?*anyopaque) callconv(.c) void {
    const impl: *Impl = @ptrCast(@alignCast(userdata.?));
    impl.pwd_changes += 1;
}

fn onRenderHold(_: c.GhosttyTerminal, userdata: ?*anyopaque, held: bool) callconv(.c) void {
    const impl: *Impl = @ptrCast(@alignCast(userdata.?));
    impl.render_held = held;
    impl.hold_changes += 1;
}

fn onColorScheme(_: c.GhosttyTerminal, userdata: ?*anyopaque, out_scheme: [*c]c.GhosttyColorScheme) callconv(.c) bool {
    const impl: *Impl = @ptrCast(@alignCast(userdata.?));
    if (out_scheme == null) return false;
    out_scheme[0] = impl.color_scheme.toC();
    return true;
}

fn onXtversion(_: c.GhosttyTerminal, userdata: ?*anyopaque) callconv(.c) c.GhosttyString {
    const impl: *Impl = @ptrCast(@alignCast(userdata.?));
    if (impl.xtversion_len == 0) return .{};
    return .{ .ptr = impl.xtversion_buf[0..].ptr, .len = impl.xtversion_len };
}

// ---------------------------------------------------------------------------
// Terminal
// ---------------------------------------------------------------------------

pub const Terminal = struct {
    impl: *Impl,

    /// Create a terminal. On failure nothing is leaked.
    pub fn init(gpa: Allocator, options: Options) Error!Terminal {
        if (options.cols == 0 or options.rows == 0) return error.InvalidValue;
        if (options.terminfo_name) |name| {
            if (name.len > 128) return error.InvalidValue;
        }
        if (options.xtversion) |version| {
            if (version.len > 64) return error.InvalidValue;
        }

        const impl = try gpa.create(Impl);
        impl.* = .{ .gpa = gpa, .color_scheme = options.color_scheme };
        if (options.xtversion) |version| {
            @memcpy(impl.xtversion_buf[0..version.len], version);
            impl.xtversion_len = version.len;
        }
        errdefer {
            impl.freeHandles();
            impl.responses.deinit(gpa);
            impl.clipboard.deinit(gpa);
            gpa.destroy(impl);
        }

        try types.check(c.ghostty_terminal_new(null, &impl.handle, options.cols, options.rows));
        try types.check(c.ghostty_render_state_new(null, &impl.render_state));
        try types.check(c.ghostty_render_state_row_iterator_new(null, &impl.rows_iter));
        try types.check(c.ghostty_render_state_row_cells_new(null, &impl.cells_iter));
        try types.check(c.ghostty_render_state_image_iterator_new(null, &impl.images_iter));

        // Callbacks are passed as the function pointer value itself.
        try impl.setOpt(c.GHOSTTY_TERMINAL_OPT_USERDATA, @ptrCast(impl));
        try impl.setOpt(c.GHOSTTY_TERMINAL_OPT_WRITE_PTY, @ptrCast(&onWritePty));
        try impl.setOpt(c.GHOSTTY_TERMINAL_OPT_TITLE_CHANGED, @ptrCast(&onTitleChanged));
        try impl.setOpt(c.GHOSTTY_TERMINAL_OPT_PWD_CHANGED, @ptrCast(&onPwdChanged));
        // Text clipboard writes only. GHOSTTY_TERMINAL_OPT_CLIPBOARD_READ is
        // deliberately left unset: OSC 52 reads must not expose the clipboard.
        try impl.setOpt(c.GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE, @ptrCast(&onClipboardWrite));
        try impl.setOpt(c.GHOSTTY_TERMINAL_OPT_RENDER_HOLD, @ptrCast(&onRenderHold));
        try impl.setOpt(c.GHOSTTY_TERMINAL_OPT_COLOR_SCHEME, @ptrCast(&onColorScheme));
        try impl.setOpt(c.GHOSTTY_TERMINAL_OPT_XTVERSION, @ptrCast(&onXtversion));

        if (options.foreground) |v| try impl.setOpt(c.GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, @ptrCast(&v));
        if (options.background) |v| try impl.setOpt(c.GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, @ptrCast(&v));
        if (options.cursor) |v| try impl.setOpt(c.GHOSTTY_TERMINAL_OPT_COLOR_CURSOR, @ptrCast(&v));
        if (options.palette) |p| try impl.setOpt(c.GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, @ptrCast(p));
        if (options.kitty_storage_limit) |limit| {
            var v = limit;
            try impl.setOpt(c.GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT, @ptrCast(&v));
        }
        if (options.kitty_file_media) {
            var enabled = true;
            try impl.setOpt(c.GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_MEDIUM_FILE, @ptrCast(&enabled));
        }
        var scrollback = options.scrollback_limit;
        try impl.setOpt(c.GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES, @ptrCast(&scrollback));
        var scrollback_bytes = options.scrollback_max_bytes;
        try impl.setOpt(c.GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, @ptrCast(&scrollback_bytes));
        if (options.terminfo_name) |name| {
            var s = c.GhosttyString{ .ptr = if (name.len == 0) null else name.ptr, .len = name.len };
            try impl.setOpt(c.GHOSTTY_TERMINAL_OPT_TERMINFO_NAME, @ptrCast(&s));
        }
        if (options.default_cursor_style) |style| {
            var v = style.toC();
            try impl.setOpt(c.GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_STYLE, @ptrCast(&v));
        }
        if (options.default_cursor_blink) |blink| {
            var v = blink;
            try impl.setOpt(c.GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_BLINK, @ptrCast(&v));
        }

        // Unicode grapheme clustering (mode 2027): host default on, unlike
        // raw libghostty-vt. Both the reset default and the live value are
        // set so RIS/DECSTR restore it.
        var cluster: c.GhosttyTerminalModeConfig = .{
            .mode = c.GHOSTTY_MODE_GRAPHEME_CLUSTER,
            .value = options.grapheme_clustering,
        };
        try impl.setOpt(c.GHOSTTY_TERMINAL_OPT_MODE_DEFAULT, @ptrCast(&cluster));
        try impl.setOpt(c.GHOSTTY_TERMINAL_OPT_MODE, @ptrCast(&cluster));

        // Applies the pixel cell size. Resizing the freshly created terminal
        // is the documented way to set WIDTH_PX / HEIGHT_PX.
        try types.check(c.ghostty_terminal_resize(
            impl.handle,
            options.cols,
            options.rows,
            options.cell_width_px,
            options.cell_height_px,
        ));

        return .{ .impl = impl };
    }

    /// Destroy the terminal and free every owned buffer. Idempotent only in
    /// the sense that the value must not be used afterwards.
    pub fn deinit(self: *Terminal) void {
        const impl = self.impl;
        impl.freeHandles();
        impl.responses.deinit(impl.gpa);
        impl.clipboard.deinit(impl.gpa);
        impl.gpa.destroy(impl);
        self.impl = undefined;
    }

    /// The allocator this terminal was created with.
    pub fn allocator(self: *const Terminal) Allocator {
        return self.impl.gpa;
    }

    /// Raw libghostty-vt terminal handle for APIs the adapter does not wrap
    /// yet (for example Kitty image pixel lookup via
    /// `ghostty_terminal_get(DATA_KITTY_GRAPHICS)`). Borrowed; never free it.
    /// Accessing it bypasses the adapter's dirty/update bookkeeping.
    pub fn rawHandle(self: *const Terminal) c.GhosttyTerminal {
        return self.impl.handle;
    }

    // -- Input -----------------------------------------------------------------

    /// Feed VT/UTF-8 bytes from the PTY. Never fails on malformed input;
    /// returns `error.OutOfMemory` only if a synchronous reply could not be
    /// buffered (in that case the reply bytes are truncated, not the input).
    ///
    /// Replies (DA, DSR, DECRQM, XTVERSION, colour-scheme queries, in-band
    /// size reports, ...) collected during this call are appended to the
    /// response buffer: drain them with `takeResponses()` / `pendingResponses()`.
    pub fn feed(self: *Terminal, bytes: []const u8) Error!void {
        const impl = self.impl;
        impl.response_oom = false;
        c.ghostty_terminal_vt_write(impl.handle, bytes.ptr, bytes.len);
        impl.updated = false;
        if (impl.response_oom) return error.OutOfMemory;
    }

    /// Full reset (RIS): clears screen, scrollback, title, pwd, selection and
    /// modes, keeping dimensions. Ends an active render hold.
    pub fn reset(self: *Terminal) void {
        c.ghostty_terminal_reset(self.impl.handle);
        self.impl.updated = false;
    }

    /// Resize the grid and the pixel cell size. The primary screen reflows;
    /// the alternate screen does not. Any active synchronized-output hold is
    /// released by libghostty-vt. May append replies (mode 2048) to the
    /// response buffer.
    pub fn resize(self: *Terminal, cols: u16, rows: u16, cell_width_px: u32, cell_height_px: u32) Error!void {
        if (cols == 0 or rows == 0) return error.InvalidValue;
        const impl = self.impl;
        impl.response_oom = false;
        try types.check(c.ghostty_terminal_resize(impl.handle, cols, rows, cell_width_px, cell_height_px));
        impl.updated = false;
        if (impl.response_oom) return error.OutOfMemory;
    }

    // -- Replies ---------------------------------------------------------------

    /// Borrowed view of replies buffered since the last `takeResponses` /
    /// `clearResponses`. Valid until the next call that can buffer replies
    /// (`feed`, `resize`, `reset`, `paste`, `setColorScheme`).
    pub fn pendingResponses(self: *const Terminal) []const u8 {
        return self.impl.responses.items;
    }

    /// Take ownership of all buffered replies and clear the buffer. The
    /// caller frees the returned slice with `allocator()`.
    pub fn takeResponses(self: *Terminal) Error![]u8 {
        const impl = self.impl;
        const out = try impl.gpa.dupe(u8, impl.responses.items);
        impl.responses.clearRetainingCapacity();
        impl.response_oom = false;
        return out;
    }

    /// Drop buffered replies without returning them.
    pub fn clearResponses(self: *Terminal) void {
        self.impl.responses.clearRetainingCapacity();
        self.impl.response_oom = false;
    }

    // -- Title / pwd / render hold --------------------------------------------

    /// Current window title (OSC 0/2). Borrowed from the terminal; valid until
    /// the next feed, resize, reset or `setTitle`. Empty when unset.
    pub fn title(self: *const Terminal) []const u8 {
        return self.impl.queryString(c.GHOSTTY_TERMINAL_DATA_TITLE) orelse "";
    }

    /// Current working directory string reported by the shell (OSC 7 raw
    /// `file://` URI, or OSC 9 / OSC 1337 path). Borrowed; same lifetime as
    /// `title`. Empty when unset.
    pub fn pwd(self: *const Terminal) []const u8 {
        return self.impl.queryString(c.GHOSTTY_TERMINAL_DATA_PWD) orelse "";
    }

    /// Number of title-change callbacks observed since `init`. Compare with a
    /// cached value to detect changes without polling strings.
    pub fn titleChangeCount(self: *const Terminal) u64 {
        return self.impl.title_changes;
    }

    /// Number of pwd-change callbacks observed since `init`.
    pub fn pwdChangeCount(self: *const Terminal) u64 {
        return self.impl.pwd_changes;
    }

    /// Override the title from the host (copied by libghostty-vt).
    pub fn setTitle(self: *Terminal, text: []const u8) Error!void {
        var s = c.GhosttyString{ .ptr = if (text.len == 0) null else text.ptr, .len = text.len };
        try self.impl.setOpt(c.GHOSTTY_TERMINAL_OPT_TITLE, @ptrCast(&s));
    }

    /// True while the program holds updates with synchronized output (mode
    /// 2026). The renderer should keep showing the previous frame while held.
    pub fn isRenderHeld(self: *const Terminal) bool {
        return self.impl.render_held;
    }

    /// Incremented every time a render hold starts or ends (including holds
    /// ended implicitly by resize or reset). A change while `isRenderHeld`
    /// is false is the signal to draw immediately.
    pub fn renderHoldChangeCount(self: *const Terminal) u64 {
        return self.impl.hold_changes;
    }

    // -- Modes -----------------------------------------------------------------

    /// Query the mode snapshot live from libghostty-vt. Infallible: modes the
    /// library does not recognise read as off. Callers that need it per input
    /// event can call this cheaply (a handful of gets, no allocation).
    pub fn modes(self: *const Terminal) Modes {
        const impl = self.impl;
        var m: Modes = .{};

        var screen: c.GhosttyTerminalScreen = @intCast(c.GHOSTTY_TERMINAL_SCREEN_PRIMARY);
        if (impl.queryData(c.GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, @ptrCast(&screen))) {
            m.screen = if (screen == c.GHOSTTY_TERMINAL_SCREEN_ALTERNATE) .alternate else .primary;
        }
        m.cursor_visible = impl.queryBool(c.GHOSTTY_TERMINAL_DATA_CURSOR_VISIBLE) orelse true;
        m.cursor_pending_wrap = impl.queryBool(c.GHOSTTY_TERMINAL_DATA_CURSOR_PENDING_WRAP) orelse false;
        m.mouse_tracking = impl.queryBool(c.GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING) orelse false;

        var kitty_flags: u8 = 0;
        if (impl.queryData(c.GHOSTTY_TERMINAL_DATA_KITTY_KEYBOARD_FLAGS, @ptrCast(&kitty_flags))) {
            m.kitty_keyboard_flags = kitty_flags;
        }

        m.app_cursor_keys = impl.mode(c.GHOSTTY_MODE_CURSOR_KEYS);
        m.app_keypad = impl.mode(c.GHOSTTY_MODE_KEYPAD_KEYS);
        m.bracketed_paste = impl.mode(c.GHOSTTY_MODE_BRACKETED_PASTE);
        m.mouse_x10 = impl.mode(c.GHOSTTY_MODE_MOUSE_EVENT_X10);
        m.mouse_normal = impl.mode(c.GHOSTTY_MODE_MOUSE_EVENT_NORMAL);
        m.mouse_button = impl.mode(c.GHOSTTY_MODE_MOUSE_EVENT_BUTTON);
        m.mouse_any = impl.mode(c.GHOSTTY_MODE_MOUSE_EVENT_ANY);
        m.mouse_sgr = impl.mode(c.GHOSTTY_MODE_MOUSE_FORMAT_SGR);
        m.mouse_utf8 = impl.mode(c.GHOSTTY_MODE_MOUSE_FORMAT_UTF8);
        m.mouse_urxvt = impl.mode(c.GHOSTTY_MODE_MOUSE_FORMAT_URXVT);
        m.mouse_sgr_pixels = impl.mode(c.GHOSTTY_MODE_MOUSE_FORMAT_SGR_PIXELS);
        m.mouse_alternate_scroll = impl.mode(c.GHOSTTY_MODE_MOUSE_ALTERNATE_SCROLL);
        m.focus_events = impl.mode(c.GHOSTTY_MODE_FOCUS_EVENT);
        m.report_color_scheme = impl.mode(c.GHOSTTY_MODE_REPORT_COLOR_SCHEME);
        m.kitty_paste_events = impl.mode(c.GHOSTTY_MODE_KITTY_PASTE_EVENTS);
        m.synchronized_output = impl.mode(c.GHOSTTY_MODE_SYNCHRONIZED_OUTPUT);
        m.reverse_video = impl.mode(c.GHOSTTY_MODE_REVERSE_COLORS);

        return m;
    }

    // -- Scrollback / viewport -------------------------------------------------

    fn scrollTo(self: *Terminal, behavior: c.GhosttyTerminalScrollViewport) Error!void {
        try types.check(c.ghostty_terminal_scroll_viewport(self.impl.handle, behavior));
        self.impl.updated = false;
    }

    /// Scroll the viewport to the top of scrollback. The viewport stays pinned
    /// until the program produces output or the user scrolls back to bottom.
    pub fn scrollViewportTop(self: *Terminal) Error!void {
        try self.scrollTo(.{ .tag = scrollTag(c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_TOP), .value = .{ .delta = 0 } });
    }

    /// Scroll the viewport back to the active area (bottom).
    pub fn scrollViewportBottom(self: *Terminal) Error!void {
        try self.scrollTo(.{ .tag = scrollTag(c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM), .value = .{ .delta = 0 } });
    }

    /// Scroll by `delta` lines relative to the active area: negative scrolls
    /// up into scrollback, positive scrolls down. Clamped by libghostty-vt.
    pub fn scrollViewportDelta(self: *Terminal, delta: isize) Error!void {
        try self.scrollTo(.{ .tag = scrollTag(c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA), .value = .{ .delta = delta } });
    }

    /// Scroll to an absolute row offset (same row space as
    /// `Scrollbar.offset`), clamped so the viewport never leaves the active
    /// area. Use for scrollbar dragging.
    pub fn scrollViewportRow(self: *Terminal, row: usize) Error!void {
        try self.scrollTo(.{ .tag = scrollTag(c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_ROW), .value = .{ .row = row } });
    }

    /// Scroll by semantic prompt markers (OSC 133). Negative moves backward,
    /// positive forward; a no-op when the shell emitted no prompts.
    pub fn scrollViewportDeltaPrompt(self: *Terminal, delta: isize) Error!void {
        try self.scrollTo(.{ .tag = scrollTag(c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA_PROMPT), .value = .{ .delta_prompt = delta } });
    }

    /// Current scrollbar geometry (`total`, `offset`, `len` rows).
    pub fn scrollbarInfo(self: *const Terminal) Error!Scrollbar {
        var bar: c.GhosttyTerminalScrollbar = std.mem.zeroes(c.GhosttyTerminalScrollbar);
        try types.check(c.ghostty_terminal_get(self.impl.handle, tdata(c.GHOSTTY_TERMINAL_DATA_SCROLLBAR), @ptrCast(&bar)));
        return .{ .total = bar.total, .offset = bar.offset, .len = bar.len };
    }

    /// True when the viewport is at the active area (not scrolled back).
    pub fn viewportActive(self: *const Terminal) bool {
        return self.impl.queryBool(c.GHOSTTY_TERMINAL_DATA_VIEWPORT_ACTIVE) orelse true;
    }

    /// Number of retained scrollback rows (excluding the active area).
    pub fn scrollbackRows(self: *const Terminal) usize {
        var v: usize = 0;
        if (!self.impl.queryData(c.GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS, @ptrCast(&v))) return 0;
        return v;
    }

    /// Total rows: active area + scrollback.
    pub fn totalRows(self: *const Terminal) usize {
        var v: usize = 0;
        if (!self.impl.queryData(c.GHOSTTY_TERMINAL_DATA_TOTAL_ROWS, @ptrCast(&v))) return 0;
        return v;
    }

    /// Change the scrollback line limit at runtime. Existing lines beyond the
    /// new limit may be pruned by libghostty-vt.
    pub fn setScrollbackLimit(self: *Terminal, limit: usize) Error!void {
        var v = limit;
        try self.impl.setOpt(c.GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES, @ptrCast(&v));
        self.impl.updated = false;
    }

    /// Current scrollback line limit (may exceed the requested value slightly
    /// because libghostty-vt keeps scrollback in pages).
    pub fn scrollbackLimit(self: *const Terminal) usize {
        var v: usize = 0;
        if (!self.impl.queryData(c.GHOSTTY_TERMINAL_DATA_SCROLLBACK_MAX_LINES, @ptrCast(&v))) return 0;
        return v;
    }

    // -- Render state ----------------------------------------------------------

    /// Update the render state from the terminal and return what changed since
    /// the previous `captureSnapshot`.
    ///
    /// `.none` means there is nothing new to draw. `.partial` means only
    /// `Snapshot.dirty_rows` changed; `.full` means redraw everything.
    /// Must be followed by `captureSnapshot` before the next mutation.
    pub fn updateRenderState(self: *Terminal) Error!Dirty {
        const impl = self.impl;
        try types.check(c.ghostty_render_state_update(impl.render_state, impl.handle));
        impl.updated = true;
        var dirty: c.GhosttyRenderStateDirty = @intCast(c.GHOSTTY_RENDER_STATE_DIRTY_FALSE);
        try types.check(c.ghostty_render_state_get(impl.render_state, @intCast(c.GHOSTTY_RENDER_STATE_DATA_DIRTY), @ptrCast(&dirty)));
        return types.dirtyFromC(dirty);
    }

    /// Materialise the current render state into `out` and mark the render
    /// state clean. `out` must be initialised with `Snapshot.init(allocator)`
    /// and is fully owned by the caller.
    ///
    /// Returns `error.NotUpdated` if `updateRenderState` was not called since
    /// the last mutation or capture. If capture fails part-way, the render
    /// state is left dirty and may be captured again after another update.
    pub fn captureSnapshot(self: *Terminal, out: *Snapshot) Error!void {
        const impl = self.impl;
        if (!impl.updated) return error.NotUpdated;
        try out.capture(.{
            .state = impl.render_state,
            .rows_iter = impl.rows_iter,
            .cells_iter = impl.cells_iter,
            .images_iter = impl.images_iter,
        });
        // DECSCNM is host-rendered: libghostty-vt reports the mode but does
        // not apply it to the snapshot; the renderer handles the swap. Live
        // sessions repaint after every PTY feed, so a mode change is drawn
        // even when the VT render state itself is not dirty.
        out.reverse_video = impl.mode(c.GHOSTTY_MODE_REVERSE_COLORS);
        try types.check(c.ghostty_render_state_clean(impl.render_state));
        impl.updated = false;
    }

    /// True when the render state can currently be captured (an
    /// `updateRenderState` succeeded and nothing mutated the terminal since).
    pub fn renderStateReady(self: *const Terminal) bool {
        return self.impl.updated;
    }

    // -- Kitty graphics pixels -------------------------------------------------

    /// Storage-level change counter for the active screen's Kitty graphics
    /// (`GHOSTTY_KITTY_GRAPHICS_DATA_GENERATION`). It changes whenever a
    /// program sends, replaces, places or deletes an image, and is 0 before
    /// anything has changed the storage. Values are never reused (not across
    /// screens, resets or terminals). It does not change when scrolling or
    /// resizing only moves placements; use the render state for positions.
    ///
    /// Useful for retrying a fetch that returned null because the pixels were
    /// still arriving (that case does not bump the image's generation).
    pub fn kittyGraphicsGeneration(self: *const Terminal) Error!u64 {
        const gfx = try self.impl.kittyGraphics() orelse return 0;
        var gen: u64 = 0;
        try types.check(c.ghostty_kitty_graphics_get(gfx, gfxData(c.GHOSTTY_KITTY_GRAPHICS_DATA_GENERATION), @ptrCast(&gen)));
        return gen;
    }

    /// Current content generation of the Kitty image `image_id` on the
    /// active screen, or null when no such image is stored (never sent,
    /// evicted by the storage limit, deleted, disabled, or removed by reset).
    /// Nonzero for every stored image; compares equal to
    /// `ImagePlacement.image_generation` and `ImagePixels.generation`.
    pub fn kittyImageGeneration(self: *const Terminal, image_id: u32) Error!?u64 {
        const gfx = try self.impl.kittyGraphics() orelse return null;
        const img = c.ghostty_kitty_graphics_image(gfx, image_id) orelse return null;
        var gen: u64 = 0;
        try types.check(c.ghostty_kitty_graphics_image_get(img, imgData(c.GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_GENERATION), @ptrCast(&gen)));
        return gen;
    }

    /// Copy a Kitty graphics image's pixels out of libghostty-vt's storage.
    ///
    /// Looks up `image_id` on the active screen. Returns null (not an error)
    /// when the image does not exist (missing, deleted, evicted, graphics
    /// disabled), when `expected_generation` is non-null and no longer matches
    /// the image's current generation (the image was replaced or an animation
    /// advanced), or when the library reports that the pixels have not
    /// arrived yet. Pass `null` for `expected_generation` to fetch whatever is
    /// stored now. When fetching from a `Snapshot.images` placement, prefer
    /// `fetchSnapshotImagePixels`, which passes the placement's generation so
    /// a frame can never pair old geometry with new pixels.
    ///
    /// On success the pixels are copied into memory allocated from `gpa`
    /// before returning, so the result is independent of later terminal
    /// mutations and of the terminal's lifetime. Free it with
    /// `ImagePixels.deinit(gpa)` (or let an arena release it). The copy is
    /// always fully decoded and uncompressed, tightly packed row-major, with
    /// `format` `.rgb`/`.rgba`/`.gray`/`.gray_alpha`; PNG payloads only decode
    /// when the host installed `GHOSTTY_SYS_OPT_DECODE_PNG` via
    /// `ghostty_sys_set`, and otherwise PNG transfers are rejected by the
    /// terminal (see NOTES.md). Unknown/future formats, or pixel lengths that
    /// disagree with the reported dimensions, return `error.Unsupported` /
    /// `error.Unexpected`. Allocation failure returns `error.OutOfMemory`.
    pub fn fetchImagePixels(
        self: *const Terminal,
        gpa: Allocator,
        image_id: u32,
        expected_generation: ?u64,
    ) Error!?ImagePixels {
        const gfx = try self.impl.kittyGraphics() orelse return null;
        const img = c.ghostty_kitty_graphics_image(gfx, image_id) orelse return null;

        var gen: u64 = 0;
        try types.check(c.ghostty_kitty_graphics_image_get(img, imgData(c.GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_GENERATION), @ptrCast(&gen)));
        if (expected_generation) |want| {
            if (want != gen) return null;
        }

        var width: u32 = 0;
        var height: u32 = 0;
        var format_c: c.GhosttyKittyImageFormat = @intCast(c.GHOSTTY_KITTY_IMAGE_FORMAT_RGBA);
        try types.check(c.ghostty_kitty_graphics_image_get(img, imgData(c.GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_WIDTH), @ptrCast(&width)));
        try types.check(c.ghostty_kitty_graphics_image_get(img, imgData(c.GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_HEIGHT), @ptrCast(&height)));
        try types.check(c.ghostty_kitty_graphics_image_get(img, imgData(c.GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_FORMAT), @ptrCast(&format_c)));
        const format = try ImageFormat.fromC(format_c);

        const stride = std.math.mul(usize, @as(usize, width), format.bytesPerPixel()) catch return error.LimitExceeded;
        const expected_len = std.math.mul(usize, stride, @as(usize, height)) catch return error.LimitExceeded;
        var reported_len: usize = 0;
        try types.check(c.ghostty_kitty_graphics_image_get(img, imgData(c.GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_EXPECTED_LEN), @ptrCast(&reported_len)));
        if (reported_len != expected_len) return error.Unexpected;

        // PIXELS returns NO_VALUE while a chunked transmission is still in
        // flight (EXPECTED_LEN is already known then), and for images whose
        // pixels otherwise are not available.
        var px: c.GhosttyString = .{ .ptr = null, .len = 0 };
        const px_res = c.ghostty_kitty_graphics_image_get(img, imgData(c.GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_PIXELS), @ptrCast(&px));
        if (px_res == c.GHOSTTY_NO_VALUE) return null;
        try types.check(px_res);
        if (px.len != expected_len) return error.Unexpected;
        if (expected_len > 0 and px.ptr == null) return error.Unexpected;

        var out: ImagePixels = .{
            .width = width,
            .height = height,
            .format = format,
            .stride = stride,
            .expected_len = expected_len,
            .generation = gen,
        };
        if (expected_len > 0) {
            const buf = try gpa.alloc(u8, expected_len);
            errdefer gpa.free(buf);
            @memcpy(buf, px.ptr[0..expected_len]);
            out.pixels = buf;
        }
        return out;
    }

    /// Fetch the pixels for a placement from `Snapshot.images`. The
    /// placement's `image_generation` is checked: if the image was replaced or
    /// advanced since the snapshot was captured, returns null rather than
    /// mixing stale geometry with new pixels. Returns null when the image is
    /// gone (deleted/evicted/reset); otherwise the same ownership and format
    /// rules as `fetchImagePixels` apply. Does not mutate render state, so it
    /// is safe to call between `captureSnapshot` and the next
    /// `updateRenderState`.
    pub fn fetchSnapshotImagePixels(
        self: *const Terminal,
        gpa: Allocator,
        placement: ImagePlacement,
    ) Error!?ImagePixels {
        return self.fetchImagePixels(gpa, placement.image_id, placement.image_generation);
    }

    // -- Colours ---------------------------------------------------------------

    /// Host default colours currently configured (ignores OSC 10/11/12 and
    /// palette overrides from programs). `null` fields mean no default is set.
    pub fn defaultColors(self: *const Terminal) DefaultColors {
        return .{
            .foreground = self.impl.queryRgb(c.GHOSTTY_TERMINAL_DATA_COLOR_FOREGROUND_DEFAULT),
            .background = self.impl.queryRgb(c.GHOSTTY_TERMINAL_DATA_COLOR_BACKGROUND_DEFAULT),
            .cursor = self.impl.queryRgb(c.GHOSTTY_TERMINAL_DATA_COLOR_CURSOR_DEFAULT),
        };
    }

    /// Update host default colours live (theme change). `null` fields clear
    /// that default (libghostty-vt falls back to its built-in colour). Takes
    /// effect on the next `updateRenderState`; screen content is not
    /// re-parsed, so cells without explicit colours immediately resolve to the
    /// new defaults.
    pub fn setDefaultColors(self: *Terminal, colors: DefaultColors) Error!void {
        if (colors.foreground) |v| {
            try self.impl.setOpt(c.GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, @ptrCast(&v));
        } else {
            try self.impl.setOpt(c.GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, null);
        }
        if (colors.background) |v| {
            try self.impl.setOpt(c.GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, @ptrCast(&v));
        } else {
            try self.impl.setOpt(c.GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, null);
        }
        if (colors.cursor) |v| {
            try self.impl.setOpt(c.GHOSTTY_TERMINAL_OPT_COLOR_CURSOR, @ptrCast(&v));
        } else {
            try self.impl.setOpt(c.GHOSTTY_TERMINAL_OPT_COLOR_CURSOR, null);
        }
        self.impl.updated = false;
    }

    /// Effective 256-colour palette (host defaults plus any OSC 4 overrides).
    pub fn colorPalette(self: *const Terminal) Error![256]Rgb {
        var palette: [256]Rgb = undefined;
        try types.check(c.ghostty_terminal_get(self.impl.handle, tdata(c.GHOSTTY_TERMINAL_DATA_COLOR_PALETTE), @ptrCast(&palette)));
        return palette;
    }

    /// Host default 256-colour palette, ignoring OSC 4 overrides.
    pub fn defaultPalette(self: *const Terminal) Error![256]Rgb {
        var palette: [256]Rgb = undefined;
        try types.check(c.ghostty_terminal_get(self.impl.handle, tdata(c.GHOSTTY_TERMINAL_DATA_COLOR_PALETTE_DEFAULT), @ptrCast(&palette)));
        return palette;
    }

    /// Replace the host default 256-colour palette; `null` restores the
    /// library default palette. Takes effect on the next `updateRenderState`.
    pub fn setPalette(self: *Terminal, palette: ?*const [256]Rgb) Error!void {
        try self.impl.setOpt(c.GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, if (palette) |p| @ptrCast(p) else null);
        self.impl.updated = false;
    }

    /// Current appearance reported for colour-scheme queries.
    pub fn colorScheme(self: *const Terminal) ColorScheme {
        return self.impl.color_scheme;
    }

    /// Change the appearance. Updates CSI ? 996 n answers and, when the
    /// program enabled mode 2031, queues an unsolicited `CSI ? 997 ; n n`
    /// report in the response buffer (drain with `takeResponses`).
    pub fn setColorScheme(self: *Terminal, scheme: ColorScheme) Error!void {
        const impl = self.impl;
        impl.color_scheme = scheme;
        if (!impl.mode(c.GHOSTTY_MODE_REPORT_COLOR_SCHEME)) return;

        var buf: [32]u8 = undefined;
        var written: usize = 0;
        try types.check(c.ghostty_color_scheme_report_encode(scheme.toC(), &buf, buf.len, &written));
        impl.response_oom = false;
        impl.pushResponse(buf[0..written]);
        if (impl.response_oom) return error.OutOfMemory;
    }

    // -- Clipboard writes (OSC 52 / OSC 1337 Copy / Kitty clipboard) -----------

    /// Last accepted clipboard write, or an empty slice after a clear. The
    /// buffer is terminal-owned and remains valid until the next `feed`,
    /// `resize`, `reset` or `deinit`.
    pub fn clipboardContents(self: *const Terminal) []const u8 {
        return self.impl.clipboard.items;
    }

    /// Number of accepted clipboard writes or clears. Rejected writes and
    /// read requests do not bump it.
    pub fn clipboardChangeCount(self: *const Terminal) u64 {
        return self.impl.clipboard_generation;
    }

    /// Number of clipboard writes rejected for being empty of text, too large,
    /// containing NUL, or out of memory.
    pub fn clipboardRejectCount(self: *const Terminal) u64 {
        return self.impl.clipboard_rejects;
    }

    // -- Selection / clipboard -------------------------------------------------

    fn gridRef(self: *const Terminal, p: Point) Error!c.GhosttyGridRef {
        var ref: c.GhosttyGridRef = std.mem.zeroes(c.GhosttyGridRef);
        try types.check(c.ghostty_terminal_grid_ref(self.impl.handle, types.pointToC(p), &ref));
        return ref;
    }

    /// Set the active selection on the active screen. The terminal copies the
    /// selection, so the points do not need to stay alive. Returns
    /// `error.InvalidValue` if a point is out of bounds.
    pub fn setSelection(self: *Terminal, sel: Selection) Error!void {
        var cs: c.GhosttySelection = .{
            .start = try self.gridRef(sel.start),
            .end = try self.gridRef(sel.end),
            .rectangle = sel.rectangle,
        };
        try self.impl.setOpt(c.GHOSTTY_TERMINAL_OPT_SELECTION, @ptrCast(&cs));
        self.impl.updated = false;
    }

    /// Select all selectable content (scrollback included).
    pub fn selectAll(self: *Terminal) Error!void {
        var cs: c.GhosttySelection = std.mem.zeroes(c.GhosttySelection);
        try types.check(c.ghostty_terminal_select_all(self.impl.handle, &cs));
        try self.impl.setOpt(c.GHOSTTY_TERMINAL_OPT_SELECTION, @ptrCast(&cs));
        self.impl.updated = false;
    }

    /// Clear the active selection.
    pub fn clearSelection(self: *Terminal) void {
        _ = c.ghostty_terminal_set(self.impl.handle, opt(c.GHOSTTY_TERMINAL_OPT_SELECTION), null);
        self.impl.updated = false;
    }

    /// True when a selection is active on the active screen.
    pub fn hasSelection(self: *const Terminal) bool {
        var cs: c.GhosttySelection = std.mem.zeroes(c.GhosttySelection);
        const res = c.ghostty_terminal_get(self.impl.handle, tdata(c.GHOSTTY_TERMINAL_DATA_SELECTION), @ptrCast(&cs));
        return res == c.GHOSTTY_SUCCESS;
    }

    /// Extract the selected text with libghostty-vt's plain formatter
    /// (unwrap wrapped lines, trim trailing blanks — the same text Ghostty
    /// copies to the clipboard). Returns an owned slice allocated with
    /// `allocator` (free it with that allocator), or `null` when nothing is
    /// selected.
    ///
    /// For HTML/VT output, or formatting without a selection, call the
    /// formatter directly through `rawHandle()`.
    pub fn selectedText(self: *const Terminal, gpa: Allocator) Error!?[]u8 {
        var cs: c.GhosttySelection = std.mem.zeroes(c.GhosttySelection);
        const res = c.ghostty_terminal_get(self.impl.handle, tdata(c.GHOSTTY_TERMINAL_DATA_SELECTION), @ptrCast(&cs));
        if (res == c.GHOSTTY_NO_VALUE) return null;
        try types.check(res);

        var fmt: c.GhosttyFormatter = null;
        try types.check(c.ghostty_formatter_terminal_new(null, &fmt, self.impl.handle));
        defer c.ghostty_formatter_free(fmt);

        try types.check(c.ghostty_formatter_set(fmt, fmtOpt(c.GHOSTTY_FORMATTER_OPT_SELECTION), @ptrCast(&cs)));
        var emit: c.GhosttyFormatterFormat = @intCast(c.GHOSTTY_FORMATTER_FORMAT_PLAIN);
        try types.check(c.ghostty_formatter_set(fmt, fmtOpt(c.GHOSTTY_FORMATTER_OPT_EMIT), @ptrCast(&emit)));
        var unwrap = true;
        try types.check(c.ghostty_formatter_set(fmt, fmtOpt(c.GHOSTTY_FORMATTER_OPT_UNWRAP), @ptrCast(&unwrap)));
        var trim = true;
        try types.check(c.ghostty_formatter_set(fmt, fmtOpt(c.GHOSTTY_FORMATTER_OPT_TRIM), @ptrCast(&trim)));

        return try formatAlloc(fmt, gpa);
    }

    fn formatAlloc(fmt: c.GhosttyFormatter, gpa: Allocator) Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);

        var attempt: usize = 0;
        while (attempt < 4) : (attempt += 1) {
            var needed: usize = 0;
            const res = c.ghostty_formatter_format_buf(
                fmt,
                if (out.items.len == 0) null else out.items.ptr,
                out.items.len,
                &needed,
            );
            if (res == c.GHOSTTY_SUCCESS) {
                if (needed > out.items.len) return error.Unexpected;
                out.shrinkRetainingCapacity(needed);
                return try out.toOwnedSlice(gpa);
            }
            if (res != c.GHOSTTY_OUT_OF_SPACE) try types.check(res);
            if (needed == 0) return try out.toOwnedSlice(gpa);
            try out.resize(gpa, needed);
        }
        return error.Unexpected;
    }

    /// Hyperlink URI (OSC 8) attached to the cell at `p`, copied into `buf`.
    /// Returns null when the cell has no hyperlink; `error.OutOfSpace` when
    /// `buf` is too small. The render state only exposes a hyperlink flag per
    /// cell, so this grid-ref lookup is the documented way to get the URI.
    pub fn hyperlinkUri(self: *const Terminal, p: Point, buf: []u8) Error!?[]const u8 {
        const ref = try self.gridRef(p);
        var len: usize = 0;
        const res = c.ghostty_grid_ref_hyperlink_uri(&ref, if (buf.len == 0) null else buf.ptr, buf.len, &len);
        if (res == c.GHOSTTY_OUT_OF_SPACE) return error.OutOfSpace;
        try types.check(res);
        if (len == 0) return null;
        return buf[0..len];
    }

    // -- Paste -----------------------------------------------------------------

    /// True when `text` is safe to paste without bracketed paste: no line
    /// terminators and no `ESC [ 201 ~` end marker.
    pub fn pasteIsSafe(text: []const u8) bool {
        return c.ghostty_paste_is_safe(text.ptr, text.len);
    }

    /// Paste text according to the terminal's current modes: brackets it when
    /// mode 2004 is on, strips/rewrites unsafe control bytes, and would emit
    /// a Kitty paste event when mode 5522 + a clipboard-read callback are
    /// installed (this adapter does not install clipboard callbacks, so plain
    /// text is always used). The encoded bytes are delivered through the
    /// PTY-write callback into the response buffer; drain them with
    /// `takeResponses()` and write them to the PTY.
    ///
    /// Returns true when something was queued, false for empty input. Unsafe
    /// text (newline or paste-end marker when unbracketed) returns
    /// `error.Rejected`; confirm with the user and call again with
    /// `allow_unsafe = true`.
    pub fn paste(self: *Terminal, text: []const u8, allow_unsafe: bool) Error!bool {
        if (text.len == 0) return false;
        const impl = self.impl;

        const mime_text = "text/plain";
        var mimes = [_]c.GhosttyString{.{ .ptr = mime_text, .len = mime_text.len }};
        var ctx = PasteCtx{ .text = text };
        const req = c.GhosttyPaste{
            .size = @sizeOf(c.GhosttyPaste),
            .location = @intCast(c.GHOSTTY_CLIPBOARD_LOCATION_STANDARD),
            .source = @intCast(c.GHOSTTY_PASTE_SOURCE_CLIPBOARD),
            .mimes = &mimes,
            .mimes_len = mimes.len,
            .reader = .{ .read = pasteReader, .userdata = &ctx },
            .allow_unsafe = allow_unsafe,
        };
        var pasted = false;
        impl.response_oom = false;
        try types.check(c.ghostty_terminal_paste(impl.handle, &req, &pasted));
        if (impl.response_oom) return error.OutOfMemory;
        return pasted;
    }

    const PasteCtx = struct {
        text: []const u8,
    };

    fn pasteReader(userdata: ?*anyopaque, _: c.GhosttyString, writer: c.GhosttyWriter) callconv(.c) bool {
        const ctx: *PasteCtx = @ptrCast(@alignCast(userdata.?));
        const write = writer.write orelse return false;
        return write(writer.userdata, ctx.text.ptr, ctx.text.len);
    }
};
