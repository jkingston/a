//! Small, stable value types shared by the `src/vt` adapter.
//!
//! Nothing here exposes a libghostty-vt handle or iterator: these are plain
//! Zig values that the rest of `a` (renderer, input, app, tests) can store and
//! copy freely across terminal calls. Conversion to and from the C ABI happens
//! only inside `src/vt`.

const std = @import("std");
const c = @import("ghostty_vt_c");

/// Errors reported by the adapter. Every variant except `NotUpdated` maps
/// directly from a `GhosttyResult` returned by libghostty-vt.
pub const Error = error{
    /// Allocation failed (Zig allocator or libghostty-vt).
    OutOfMemory,
    /// A handle, enum value, point or option value was rejected.
    InvalidValue,
    /// A caller-provided buffer was too small.
    OutOfSpace,
    /// The requested value is not set (for example no active selection).
    NoValue,
    /// A callback or formatter I/O operation failed.
    IoError,
    /// Output accounting overflowed inside libghostty-vt, or an image size
    /// computation overflowed `usize`.
    LimitExceeded,
    /// A paste was refused because it could inject commands (pass
    /// `allow_unsafe = true` after confirming with the user).
    Rejected,
    /// The linked library was built without the requested feature.
    Unsupported,
    /// libghostty-vt returned a result code this adapter does not know.
    Unexpected,
    /// `Terminal.captureSnapshot` was called before `updateRenderState`.
    NotUpdated,
};

pub fn check(res: c.GhosttyResult) Error!void {
    return switch (res) {
        c.GHOSTTY_SUCCESS => {},
        c.GHOSTTY_OUT_OF_MEMORY => error.OutOfMemory,
        c.GHOSTTY_INVALID_VALUE => error.InvalidValue,
        c.GHOSTTY_OUT_OF_SPACE => error.OutOfSpace,
        c.GHOSTTY_NO_VALUE => error.NoValue,
        c.GHOSTTY_IO_ERROR => error.IoError,
        c.GHOSTTY_LIMIT_EXCEEDED => error.LimitExceeded,
        c.GHOSTTY_REJECTED => error.Rejected,
        c.GHOSTTY_UNSUPPORTED => error.Unsupported,
        else => error.Unexpected,
    };
}

/// 24-bit RGB colour. Alias of the frozen libghostty-vt `GhosttyColorRgb`
/// layout (`{ r: u8, g: u8, b: u8 }`), so literals such as
/// `.{ .r = 0xd7, .g = 0xda, .b = 0xe0 }` work directly.
pub const Rgb = c.GhosttyColorRgb;

pub fn rgb(r: u8, g: u8, b: u8) Rgb {
    return .{ .r = r, .g = g, .b = b };
}

/// Global dirty state reported by the render state after an update.
pub const Dirty = enum {
    /// Nothing changed; rendering can be skipped.
    none,
    /// Some rows changed; use `Snapshot.dirty_rows` to redraw incrementally.
    partial,
    /// Global state changed (resize, screen switch, scroll, theme, ...);
    /// redraw the whole viewport.
    full,
};

pub fn dirtyFromC(v: c.GhosttyRenderStateDirty) Dirty {
    return switch (v) {
        c.GHOSTTY_RENDER_STATE_DIRTY_FALSE => .none,
        c.GHOSTTY_RENDER_STATE_DIRTY_PARTIAL => .partial,
        c.GHOSTTY_RENDER_STATE_DIRTY_FULL => .full,
        else => .full,
    };
}

/// Which screen buffer is active.
pub const Screen = enum {
    primary,
    alternate,
};

/// Cursor shape requested by DECSCUSR / the default cursor style option.
pub const CursorStyle = enum(u8) {
    bar,
    block,
    underline,
    block_hollow,

    pub fn fromC(v: c.GhosttyCursorStyle) CursorStyle {
        return switch (v) {
            c.GHOSTTY_CURSOR_STYLE_BAR => .bar,
            c.GHOSTTY_CURSOR_STYLE_BLOCK => .block,
            c.GHOSTTY_CURSOR_STYLE_UNDERLINE => .underline,
            c.GHOSTTY_CURSOR_STYLE_BLOCK_HOLLOW => .block_hollow,
            else => .block,
        };
    }

    pub fn toC(self: CursorStyle) c.GhosttyCursorStyle {
        return switch (self) {
            .bar => @intCast(c.GHOSTTY_CURSOR_STYLE_BAR),
            .block => @intCast(c.GHOSTTY_CURSOR_STYLE_BLOCK),
            .underline => @intCast(c.GHOSTTY_CURSOR_STYLE_UNDERLINE),
            .block_hollow => @intCast(c.GHOSTTY_CURSOR_STYLE_BLOCK_HOLLOW),
        };
    }
};

/// SGR underline style (bits 8..10 of `GhosttyStyleFlags`).
pub const Underline = enum(u8) {
    none = 0,
    single = 1,
    double = 2,
    curly = 3,
    dotted = 4,
    dashed = 5,

    fn fromC(v: u16) Underline {
        return switch (v) {
            0 => .none,
            1 => .single,
            2 => .double,
            3 => .curly,
            4 => .dotted,
            5 => .dashed,
            else => .none,
        };
    }
};

/// Text attributes of a cell. Mirrors `GHOSTTY_STYLE_FLAG_*` bits 0..7;
/// underline style is carried separately in `Cell.underline`.
pub const StyleFlags = packed struct(u8) {
    bold: bool = false,
    italic: bool = false,
    faint: bool = false,
    blink: bool = false,
    inverse: bool = false,
    invisible: bool = false,
    strikethrough: bool = false,
    overline: bool = false,

    pub fn fromC(raw: c.GhosttyStyleFlags) StyleFlags {
        return @bitCast(@as(u8, @truncate(raw)));
    }

    pub fn any(self: StyleFlags) bool {
        return @as(u8, @bitCast(self)) != 0;
    }
};

/// Returns the underline style encoded in a raw `GhosttyStyleFlags` value.
pub fn underlineFromFlags(raw: c.GhosttyStyleFlags) Underline {
    return Underline.fromC((raw >> c.GHOSTTY_STYLE_UNDERLINE_SHIFT) & 0x7);
}

/// Horizontal extent of a cell.
pub const Wide = enum(u8) {
    /// Ordinary single-column cell.
    narrow = 0,
    /// Left (leading) cell of a double-width grapheme.
    wide = 1,
    /// Right-hand spacer of a double-width cell; has no text.
    spacer_tail = 2,
    /// Left-hand spacer emitted by some programs before a wide cell; has no
    /// text. Rare; renderers can skip it.
    spacer_head = 3,

    pub fn fromC(v: c.GhosttyCellWide) Wide {
        return switch (v) {
            c.GHOSTTY_CELL_WIDE_NARROW => .narrow,
            c.GHOSTTY_CELL_WIDE_WIDE => .wide,
            c.GHOSTTY_CELL_WIDE_SPACER_TAIL => .spacer_tail,
            c.GHOSTTY_CELL_WIDE_SPACER_HEAD => .spacer_head,
            else => .narrow,
        };
    }

    /// True for the trailing spacer cell of a wide grapheme.
    pub fn isSpacer(self: Wide) bool {
        return self == .spacer_tail or self == .spacer_head;
    }
};

/// Light or dark appearance, used for mode 2031 reports and CSI ? 996 n.
pub const ColorScheme = enum(u8) {
    light = 0,
    dark = 1,

    pub fn fromC(v: c.GhosttyColorScheme) ColorScheme {
        return if (v == c.GHOSTTY_COLOR_SCHEME_DARK) .dark else .light;
    }

    pub fn toC(self: ColorScheme) c.GhosttyColorScheme {
        return switch (self) {
            .light => @intCast(c.GHOSTTY_COLOR_SCHEME_LIGHT),
            .dark => @intCast(c.GHOSTTY_COLOR_SCHEME_DARK),
        };
    }
};

/// Keyboard modifiers. Same bit layout as `GhosttyMods`
/// (`GHOSTTY_MODS_SHIFT/CTRL/ALT/SUPER/CAPS_LOCK/NUM_LOCK`).
pub const Mods = packed struct(u16) {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    super: bool = false,
    caps_lock: bool = false,
    num_lock: bool = false,
    /// Left/right side bits of `GhosttyMods` (bits 6..9). Encoders use these
    /// for kitty keyboard alternate/associated reporting when set.
    shift_side: bool = false,
    ctrl_side: bool = false,
    alt_side: bool = false,
    super_side: bool = false,
    _reserved: u6 = 0,

    pub fn toC(self: Mods) c.GhosttyMods {
        return @bitCast(self);
    }

    pub fn fromC(v: c.GhosttyMods) Mods {
        return @bitCast(v);
    }
};

/// Scrollbar geometry from `GHOSTTY_TERMINAL_DATA_SCROLLBAR`.
pub const Scrollbar = struct {
    /// Total rows (scrollback + active area).
    total: u64 = 0,
    /// Row offset of the viewport's first line in the total area.
    offset: u64 = 0,
    /// Number of visible rows (the viewport height).
    len: u64 = 0,
};

/// Coordinate-space tag for `Point`, matching `GhosttyPointTag`.
pub const PointTag = enum {
    /// Active area (cursor addressable rows; y is relative to the top of the
    /// active area, not the viewport).
    active,
    /// Visible viewport (y is the viewport row).
    viewport,
    /// Whole screen including scrollback (y is an absolute row).
    screen,
    /// Scrollback history only (before the active area).
    history,
};

/// A cell location in one of the terminal's coordinate spaces.
pub const Point = struct {
    tag: PointTag = .viewport,
    x: u16 = 0,
    y: u32 = 0,

    pub fn active(x: u16, y: u32) Point {
        return .{ .tag = .active, .x = x, .y = y };
    }
    pub fn viewport(x: u16, y: u32) Point {
        return .{ .tag = .viewport, .x = x, .y = y };
    }
};

pub fn pointToC(p: Point) c.GhosttyPoint {
    const tag: c.GhosttyPointTag = switch (p.tag) {
        .active => @intCast(c.GHOSTTY_POINT_TAG_ACTIVE),
        .viewport => @intCast(c.GHOSTTY_POINT_TAG_VIEWPORT),
        .screen => @intCast(c.GHOSTTY_POINT_TAG_SCREEN),
        .history => @intCast(c.GHOSTTY_POINT_TAG_HISTORY),
    };
    return .{ .tag = tag, .value = .{ .coordinate = .{ .x = p.x, .y = p.y } } };
}

/// A selection range in the adapter's coordinate space. Both ends are
/// inclusive. Linear selections run in reading order from `start` to `end`
/// (which may be in either direction); `rectangle` selects a block instead.
pub const Selection = struct {
    start: Point,
    end: Point,
    rectangle: bool = false,
};

/// A mouse position in surface-space pixels, origin at the top-left of the
/// terminal surface (including any padding).
pub const SurfacePosition = struct {
    x: f32 = 0,
    y: f32 = 0,
};

test "type mappings match libghostty-vt constants" {
    try std.testing.expectEqual(@as(usize, 3), @sizeOf(Rgb));
    try std.testing.expectEqual(Dirty.none, dirtyFromC(c.GHOSTTY_RENDER_STATE_DIRTY_FALSE));
    try std.testing.expectEqual(Dirty.partial, dirtyFromC(c.GHOSTTY_RENDER_STATE_DIRTY_PARTIAL));
    try std.testing.expectEqual(Dirty.full, dirtyFromC(c.GHOSTTY_RENDER_STATE_DIRTY_FULL));

    // Flag bit order is part of the C ABI (bits 0..7).
    var flags: c.GhosttyStyleFlags = 0;
    flags |= @intCast(c.GHOSTTY_STYLE_FLAG_BOLD);
    try std.testing.expect(StyleFlags.fromC(flags).bold);
    try std.testing.expectEqual(Underline.single, underlineFromFlags(@intCast(c.GHOSTTY_SGR_UNDERLINE_SINGLE << 8)));
    try std.testing.expectEqual(Underline.curly, underlineFromFlags(@intCast(c.GHOSTTY_SGR_UNDERLINE_CURLY << 8)));

    const mods: Mods = .{ .shift = true, .ctrl = true };
    try std.testing.expectEqual(@as(c.GhosttyMods, 0b11), mods.toC());
}
