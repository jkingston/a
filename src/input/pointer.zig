//! Pointer, wheel and text-selection state machine for `a`.
//!
//! Pure Zig: this file has no libc/libinput dependency and is unit-testable on
//! any host. The lead's event loop feeds decoded libinput events into `Pointer`
//! and acts on the returned `Action`s (mouse reports to the PTY, local
//! selection updates, middle-click PRIMARY paste, scrollback scrolling).
//!
//! Conventions:
//! - Pointer coordinates are pixels relative to the terminal viewport origin
//!   (top-left), clamped to `[0, width-1] x [0, height-1]`.
//! - libinput relative deltas are already accelerated by libinput; we only add
//!   an optional user sensitivity factor on top.
//! - Wheel detents follow libinput's sign: positive y = wheel toward the user
//!   (down), positive x = wheel right.
//! - Cells are zero-based `(col, row)` with row-major ordering.

const std = @import("std");
const math = std.math;

pub const Point = struct {
    x: f32 = 0,
    y: f32 = 0,
};

pub const Cell = struct {
    col: i32 = 0,
    row: i32 = 0,
};

/// Returns true when `a` comes before `b` in row-major (reading) order.
pub fn cellLess(a: Cell, b: Cell) bool {
    return a.row < b.row or (a.row == b.row and a.col < b.col);
}

pub const Viewport = struct {
    width: i32 = 0,
    height: i32 = 0,

    /// Largest valid pixel coordinate on each axis (never negative).
    pub fn maxX(self: Viewport) f32 {
        return @floatFromInt(@max(self.width - 1, 0));
    }

    pub fn maxY(self: Viewport) f32 {
        return @floatFromInt(@max(self.height - 1, 0));
    }
};

/// Mouse buttons, mirroring Linux evdev `BTN_*` codes (0x110..0x117).
pub const Button = enum(u8) {
    left = 0,
    middle = 1,
    right = 2,
    side = 3,
    extra = 4,
    forward = 5,
    back = 6,
    task = 7,

    /// Map an evdev button code (`BTN_LEFT` = 0x110 = 272, ...) to a button.
    pub fn fromEvdevCode(code: u32) ?Button {
        return switch (code) {
            0x110 => .left,
            0x111 => .right,
            0x112 => .middle,
            0x113 => .side,
            0x114 => .extra,
            0x115 => .forward,
            0x116 => .back,
            0x117 => .task,
            else => null,
        };
    }

    pub fn evdevCode(self: Button) u32 {
        return switch (self) {
            .left => 0x110,
            .right => 0x111,
            .middle => 0x112,
            .side => 0x113,
            .extra => 0x114,
            .forward => 0x115,
            .back => 0x116,
            .task => 0x117,
        };
    }
};

fn buttonBit(button: Button) u16 {
    return @as(u16, 1) << @intCast(@backingInt(button));
}

pub const Modifiers = struct {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    super: bool = false,
};

/// Application mouse tracking mode (xterm DECSET 1000/1002/1003).
pub const MouseMode = enum {
    /// No mouse tracking: all mouse input is local.
    none,
    /// Press and release only (DECSET 1000).
    click,
    /// Press, release and motion while a button is held (DECSET 1002).
    drag,
    /// All motion, even with no button held (DECSET 1003).
    motion,
};

pub const Route = enum { local, report };

/// Decide whether a mouse event belongs to the application (mouse reporting)
/// or to the local terminal (selection, scrollback, PRIMARY paste).
///
/// `shift_override` mirrors xterm: holding Shift while an application is
/// tracking the mouse temporarily forces local handling so text can still be
/// selected and the scrollback can be scrolled.
pub fn routeMouse(mode: MouseMode, shift: bool, shift_override: bool) Route {
    if (mode == .none) return .local;
    if (shift and shift_override) return .local;
    return .report;
}

// ---------------------------------------------------------------------------
// Cursor visibility (hide while typing)
// ---------------------------------------------------------------------------

/// Cursor hide-while-typing timer abstraction. The event loop owns the clock
/// and calls `onKey`/`onMotion` when input arrives and `tick` on timers
/// (`nextDeadlineMs` tells it when the next `tick` is due).
pub const CursorVisibility = struct {
    visible: bool = true,
    /// Delay after the most recent key press before hiding. 0 disables
    /// hide-while-typing entirely.
    hide_after_ms: u32 = 0,
    /// Absolute time (same clock as the event loop) at which the cursor hides,
    /// or null when no hide is pending.
    deadline_ms: ?u64 = null,

    /// A key was pressed: arm (or re-arm) the hide deadline. Typing never
    /// re-shows a cursor that is already hidden; mouse motion does that.
    pub fn onKey(self: *CursorVisibility, now_ms: u64) void {
        if (self.hide_after_ms == 0) return;
        if (!self.visible) return;
        self.deadline_ms = now_ms +| self.hide_after_ms;
    }

    /// Pointer/touch motion: show the cursor and cancel any pending hide.
    /// Returns true when visibility changed (hidden -> visible).
    pub fn onMotion(self: *CursorVisibility, now_ms: u64) bool {
        _ = now_ms;
        const changed = !self.visible;
        self.visible = true;
        self.deadline_ms = null;
        return changed;
    }

    /// Advance the timer to `now_ms`. Returns true when visibility changed
    /// (visible -> hidden).
    pub fn tick(self: *CursorVisibility, now_ms: u64) bool {
        const deadline = self.deadline_ms orelse return false;
        if (now_ms < deadline) return false;
        self.deadline_ms = null;
        if (!self.visible) return false;
        self.visible = false;
        return true;
    }

    /// Force the cursor visible (e.g. explicit config change).
    pub fn show(self: *CursorVisibility) void {
        self.visible = true;
        self.deadline_ms = null;
    }

    /// Hide immediately (e.g. leaving the surface).
    pub fn hide(self: *CursorVisibility) void {
        self.visible = false;
        self.deadline_ms = null;
    }

    /// Next timer deadline in milliseconds, if a hide is pending.
    pub fn nextDeadlineMs(self: *const CursorVisibility) ?u64 {
        return self.deadline_ms;
    }
};

// ---------------------------------------------------------------------------
// Text grid adapter, word classification, selection
// ---------------------------------------------------------------------------

/// Read-only view of terminal cell text used to expand word/line selections.
/// `codepoint_at` must return the Unicode scalar stored in a cell; blank cells
/// should be reported as `' '` (0 is also treated as whitespace).
pub const Grid = struct {
    ctx: *const anyopaque,
    cols: i32,
    rows: i32,
    codepoint_at: *const fn (ctx: *const anyopaque, row: i32, col: i32) u21,

    /// Safe lookup: out-of-range cells and `cols/rows <= 0` read as space.
    pub fn codepoint(self: Grid, row: i32, col: i32) u21 {
        if (row < 0 or col < 0 or row >= self.rows or col >= self.cols) return ' ';
        return self.codepoint_at(self.ctx, row, col);
    }
};

pub const WordClass = enum { whitespace, word, punctuation };

/// Character classes used for double-click word selection:
/// - whitespace: ASCII/Latin-1/common Unicode spaces, blank cells
/// - word: ASCII alphanumerics, `_`, and every non-ASCII codepoint (so
///   accented letters, Cyrillic, CJK, emoji stay in one "word")
/// - punctuation: everything else (each contiguous punctuation run is a word)
pub fn classifyCodepoint(cp: u21) WordClass {
    if (cp == 0 or cp == ' ' or cp == '\t' or cp == 0x00A0 or cp == 0x1680 or
        (cp >= 0x2000 and cp <= 0x200B) or cp == 0x2028 or cp == 0x2029 or
        cp == 0x202F or cp == 0x205F or cp == 0x3000 or cp == 0xFEFF)
    {
        return .whitespace;
    }
    if ((cp >= '0' and cp <= '9') or
        (cp >= 'A' and cp <= 'Z') or
        (cp >= 'a' and cp <= 'z') or
        cp == '_' or cp >= 0x80)
    {
        return .word;
    }
    return .punctuation;
}

/// Inclusive, normalized cell span (`start` <= `end` in reading order).
pub const Span = struct {
    start: Cell = .{},
    end: Cell = .{},

    pub fn contains(self: Span, cell: Cell) bool {
        return !cellLess(cell, self.start) and !cellLess(self.end, cell);
    }
};

fn normalize(a: Cell, b: Cell) Span {
    if (cellLess(b, a)) return .{ .start = b, .end = a };
    return .{ .start = a, .end = b };
}

/// Inclusive bounds of the class-run (word, punctuation run or whitespace run)
/// containing `(row, col)`. Never spans multiple rows.
pub fn wordBounds(grid: Grid, row: i32, col: i32) Span {
    if (grid.cols <= 0 or grid.rows <= 0) return .{};
    const r = math.clamp(row, 0, grid.rows - 1);
    const c = math.clamp(col, 0, grid.cols - 1);
    const cls = classifyCodepoint(grid.codepoint(r, c));
    var start = c;
    while (start > 0 and classifyCodepoint(grid.codepoint(r, start - 1)) == cls) start -= 1;
    var end = c;
    while (end + 1 < grid.cols and classifyCodepoint(grid.codepoint(r, end + 1)) == cls) end += 1;
    return .{
        .start = .{ .col = start, .row = r },
        .end = .{ .col = end, .row = r },
    };
}

/// Inclusive bounds of the full row `row` (columns `0 .. cols-1`).
pub fn lineBounds(grid: Grid, row: i32) Span {
    if (grid.cols <= 0 or grid.rows <= 0) return .{};
    const r = math.clamp(row, 0, grid.rows - 1);
    return .{
        .start = .{ .col = 0, .row = r },
        .end = .{ .col = grid.cols - 1, .row = r },
    };
}

/// What a click/drag selects:
/// - `cell`: plain drag, inclusive cell range from anchor to focus
/// - `word`: double-click; anchor and focus expand to whole word runs
/// - `line`: triple-click; anchor and focus rows expand to whole rows
pub const Granularity = enum { cell, word, line };

pub const Phase = enum {
    /// No selection.
    none,
    /// Left button held, local drag in progress.
    dragging,
    /// Button released, selection remains visible.
    done,
};

/// Selection state. `anchor` is where the press happened, `focus` follows the
/// pointer; both are raw cells, expanded lazily by `resolve` using the current
/// `granularity`.
pub const Selection = struct {
    phase: Phase = .none,
    anchor: Cell = .{},
    focus: Cell = .{},
    granularity: Granularity = .cell,
    /// True once focus moved to a cell other than the anchor during the drag.
    moved: bool = false,

    pub fn clear(self: *Selection) void {
        self.* = .{};
    }

    pub fn isActive(self: *const Selection) bool {
        return self.phase != .none;
    }

    pub fn begin(self: *Selection, anchor: Cell, granularity: Granularity) void {
        self.phase = .dragging;
        self.anchor = anchor;
        self.focus = anchor;
        self.granularity = granularity;
        self.moved = false;
    }

    /// Move the focus cell while dragging. No-op unless `phase == .dragging`.
    pub fn extend(self: *Selection, focus: Cell) void {
        if (self.phase != .dragging) return;
        self.focus = focus;
        if (!std.meta.eql(focus, self.anchor)) self.moved = true;
    }

    /// Mark the drag as finished (button released).
    pub fn finish(self: *Selection) void {
        if (self.phase == .dragging) self.phase = .done;
    }

    /// Resolve the selection to an inclusive, normalized span. Returns null
    /// when there is no selection. Grid text is only consulted for word/line
    /// granularity.
    pub fn resolve(self: *const Selection, grid: Grid) ?Span {
        if (self.phase == .none) return null;
        switch (self.granularity) {
            .cell => return normalize(self.anchor, self.focus),
            .word => {
                const a = wordBounds(grid, self.anchor.row, self.anchor.col);
                const f = wordBounds(grid, self.focus.row, self.focus.col);
                if (cellLess(a.start, f.start)) return .{ .start = a.start, .end = f.end };
                return .{ .start = f.start, .end = a.end };
            },
            .line => {
                const a = lineBounds(grid, self.anchor.row);
                const f = lineBounds(grid, self.focus.row);
                if (a.start.row <= f.start.row) return .{ .start = a.start, .end = f.end };
                return .{ .start = f.start, .end = a.end };
            },
        }
    }

    /// Convenience: is `cell` inside the resolved selection?
    pub fn contains(self: *const Selection, grid: Grid, cell: Cell) bool {
        const span = self.resolve(grid) orelse return false;
        return span.contains(cell);
    }
};

// ---------------------------------------------------------------------------
// Wheel scroll accumulation
// ---------------------------------------------------------------------------

pub const WheelConfig = struct {
    /// Rows emitted per detent (1.0 = one row per wheel notch). 0 disables
    /// vertical/horizontal row emission.
    multiplier: f32 = 1.0,
    /// Detents that make up one row: 2.0 means two notches are accumulated
    /// before a row is emitted; 0.5 means one notch emits two rows (together
    /// with `multiplier`). Must be > 0.
    detents_per_row: f32 = 1.0,
};

/// Replace non-finite / out-of-range values with safe defaults.
pub fn saneWheelConfig(cfg: WheelConfig) WheelConfig {
    const multiplier = if (math.isFinite(cfg.multiplier) and cfg.multiplier >= 0 and cfg.multiplier <= 100)
        cfg.multiplier
    else
        1.0;
    const per_row = if (math.isFinite(cfg.detents_per_row) and cfg.detents_per_row > 0 and cfg.detents_per_row <= 100)
        cfg.detents_per_row
    else
        1.0;
    return .{ .multiplier = multiplier, .detents_per_row = per_row };
}

/// Accumulates fractional libinput scroll deltas and emits whole rows.
pub const ScrollAxis = struct {
    // f64 plus a small snap tolerance avoids losing a row to decimal
    // touchpad deltas such as 100 * 0.03 summing just below 3.
    accumulator: f64 = 0,
    multiplier: f32 = 1.0,
    detents_per_row: f32 = 1.0,

    pub fn init(cfg: WheelConfig) ScrollAxis {
        const sane = saneWheelConfig(cfg);
        return .{ .multiplier = sane.multiplier, .detents_per_row = sane.detents_per_row };
    }

    /// Update the scaling factors. The fractional accumulator is preserved.
    pub fn configure(self: *ScrollAxis, cfg: WheelConfig) void {
        const sane = saneWheelConfig(cfg);
        self.multiplier = sane.multiplier;
        self.detents_per_row = sane.detents_per_row;
    }

    /// Add `detents` (positive = wheel down/right per libinput sign) and
    /// return the whole rows now due, in the same sign convention. The
    /// fractional remainder is retained for the next call.
    pub fn addDetents(self: *ScrollAxis, detents: f32) i32 {
        if (!math.isFinite(detents)) return 0;
        const scaled = @as(f64, detents) * @as(f64, self.multiplier) / @as(f64, self.detents_per_row);
        self.accumulator += scaled;
        if (!math.isFinite(self.accumulator)) {
            self.accumulator = 0;
            return 0;
        }
        const nearest = @round(self.accumulator);
        if (@abs(self.accumulator - nearest) <= 1e-4) self.accumulator = nearest;
        const rows_f = math.clamp(@trunc(self.accumulator), -1_000_000.0, 1_000_000.0);
        const rows: i32 = @intFromFloat(rows_f);
        self.accumulator -= rows_f;
        return rows;
    }

    /// Drop the fractional remainder (e.g. when changing scroll context).
    pub fn reset(self: *ScrollAxis) void {
        self.accumulator = 0;
    }
};

// ---------------------------------------------------------------------------
// Actions produced by pointer input
// ---------------------------------------------------------------------------

pub const WheelDir = enum { up, down, left, right };

pub const MouseEventKind = enum { press, release, motion, wheel };

/// Structured mouse event destined for the application (PTY). The terminal
/// core encodes it (X10 / UTF-8 / SGR) according to the negotiated mode.
pub const MouseReport = struct {
    kind: MouseEventKind,
    /// Button for press/release; held button for drag motion (null when none
    /// or when the held button's press was not reported); null for wheel.
    button: ?Button = null,
    /// Wheel direction for `kind == .wheel`.
    wheel: ?WheelDir = null,
    mods: Modifiers = .{},
    /// Cell under the pointer at event time.
    cell: Cell = .{},
    /// Pixel position at event time.
    pos: Point = .{},
};

/// Local scrollback scroll request. Positive `y` moves the view up (toward
/// older output); positive `x` moves the view right.
pub const ScrollDelta = struct {
    x: i32 = 0,
    y: i32 = 0,
};

/// Local middle-click paste intent: paste PRIMARY at `cell`.
pub const PasteRequest = struct {
    cell: Cell = .{},
    mods: Modifiers = .{},
};

pub const SelectionChange = enum { started, updated, finished, cleared };

pub const Action = union(enum) {
    /// Nothing for the caller to do.
    none,
    /// Send a mouse report to the application (PTY).
    report: MouseReport,
    /// Local selection changed; inspect `Pointer.selection`.
    selection: SelectionChange,
    /// Local middle-click paste request (PRIMARY selection).
    paste_primary: PasteRequest,
    /// Local scrollback/view scroll request (usually from the wheel).
    scroll: ScrollDelta,
};

pub const AutoScrollRequest = struct {
    pub const Direction = enum { up, down };
    direction: Direction,
    /// Suggested scroll speed in lines per second (1.0 ..= max configured),
    /// growing as the pointer penetrates deeper into the edge zone.
    lines_per_second: f32,
};

// ---------------------------------------------------------------------------
// Pointer
// ---------------------------------------------------------------------------

pub const Options = struct {
    width: i32 = 0,
    height: i32 = 0,
    cell_width: i32 = 1,
    cell_height: i32 = 1,
    /// Extra multiplier applied to libinput relative deltas (1.0 = raw).
    sensitivity: f32 = 1.0,
    /// Shift forces local handling even when the application tracks the mouse.
    shift_override: bool = true,
    /// Hide cursor after this many ms of typing; 0 disables (cursor only hides
    /// when explicitly asked to).
    hide_on_typing_ms: u32 = 0,
    /// Maximum interval between two clicks that still counts as a multi-click.
    multi_click_ms: u32 = 500,
    /// Cell slop allowed between multi-click presses (0 = same cell only).
    multi_click_slop_cells: i32 = 0,
    wheel: WheelConfig = .{},
    /// Distance from the top/bottom viewport edge that triggers auto-scroll
    /// while dragging a selection.
    autoscroll_zone_px: f32 = 16.0,
    /// Auto-scroll speed at the very edge, in lines per second.
    autoscroll_max_lines_per_sec: f32 = 20.0,
};

pub const Pointer = struct {
    viewport: Viewport = .{},
    cell_width: i32 = 1,
    cell_height: i32 = 1,
    position: Point = .{},

    /// Multiplier on libinput relative motion (already accelerated).
    sensitivity: f32 = 1.0,
    shift_override: bool = true,
    multi_click_ms: u32 = 500,
    multi_click_slop_cells: i32 = 0,
    autoscroll_zone_px: f32 = 16.0,
    autoscroll_max_lines_per_sec: f32 = 20.0,

    /// Application mouse tracking mode (set by the terminal core from DECSET).
    mouse_mode: MouseMode = .none,

    cursor: CursorVisibility = .{},
    selection: Selection = .{},
    wheel_v: ScrollAxis = .{},
    wheel_h: ScrollAxis = .{},
    // Report-mode wheel accumulation is separate from local scrolling:
    // touchpads emit many fractional deltas and each emitted report is one
    // full wheel notch for the application (e.g. tmux copy mode).
    report_wheel_v: ScrollAxis = .{},
    report_wheel_h: ScrollAxis = .{},

    // Internal state.
    pressed_mask: u16 = 0,
    reported_mask: u16 = 0,
    click_count: u8 = 0,
    last_click_ms: u64 = 0,
    last_click_cell: Cell = .{},

    /// Drop transient input state (held buttons, drag selection, scroll
    /// accumulators) when the seat is paused for a VT switch or suspend.
    pub fn resetTransient(self: *Pointer) void {
        self.pressed_mask = 0;
        self.reported_mask = 0;
        self.click_count = 0;
        self.wheel_v.reset();
        self.wheel_h.reset();
        self.report_wheel_v.reset();
        self.report_wheel_h.reset();
        self.selection.clear();
    }

    pub fn init(opts: Options) Pointer {
        var p: Pointer = .{
            .viewport = .{ .width = @max(opts.width, 0), .height = @max(opts.height, 0) },
            .cell_width = @max(opts.cell_width, 1),
            .cell_height = @max(opts.cell_height, 1),
            .shift_override = opts.shift_override,
            .multi_click_ms = opts.multi_click_ms,
            .multi_click_slop_cells = @max(opts.multi_click_slop_cells, 0),
            .autoscroll_zone_px = if (math.isFinite(opts.autoscroll_zone_px)) @max(opts.autoscroll_zone_px, 0) else 0,
            .autoscroll_max_lines_per_sec = if (math.isFinite(opts.autoscroll_max_lines_per_sec)) @max(opts.autoscroll_max_lines_per_sec, 0) else 0,
            .cursor = .{ .hide_after_ms = opts.hide_on_typing_ms },
            .wheel_v = ScrollAxis.init(opts.wheel),
            .wheel_h = ScrollAxis.init(opts.wheel),
        };
        p.setSensitivity(opts.sensitivity);
        return p;
    }

    /// Resize the viewport (pixels) and re-clamp the pointer position.
    pub fn setViewport(self: *Pointer, width: i32, height: i32) void {
        self.viewport = .{ .width = @max(width, 0), .height = @max(height, 0) };
        self.position.x = clampTo(self.position.x, 0, self.viewport.maxX());
        self.position.y = clampTo(self.position.y, 0, self.viewport.maxY());
    }

    /// Cell size in pixels (used by `cellAt`); values below 1 are clamped.
    pub fn setCellSize(self: *Pointer, width: i32, height: i32) void {
        self.cell_width = @max(width, 1);
        self.cell_height = @max(height, 1);
    }

    /// Set the relative-motion sensitivity multiplier (0..10; non-finite -> 1).
    pub fn setSensitivity(self: *Pointer, sensitivity: f32) void {
        self.sensitivity = if (!math.isFinite(sensitivity)) 1.0 else math.clamp(sensitivity, 0.0, 10.0);
    }

    pub fn setWheelConfig(self: *Pointer, cfg: WheelConfig) void {
        self.wheel_v.configure(cfg);
        self.wheel_h.configure(cfg);
    }

    /// Absolute pointer position in viewport pixels (clamped). Also shows the
    /// cursor if it was hidden and records mouse activity.
    pub fn moveTo(self: *Pointer, x: f32, y: f32, mods: Modifiers, now_ms: u64) Action {
        self.rawMoveTo(x, y);
        _ = self.cursor.onMotion(now_ms);
        return self.motionAction(mods);
    }

    /// Relative motion (libinput deltas are already accelerated). Applies the
    /// sensitivity factor, moves and clamps. Also shows the cursor.
    pub fn moveBy(self: *Pointer, dx: f32, dy: f32, mods: Modifiers, now_ms: u64) Action {
        self.rawMoveBy(dx, dy);
        _ = self.cursor.onMotion(now_ms);
        return self.motionAction(mods);
    }

    /// Absolute motion without cursor side effects or reporting (touch input
    /// or programmatic placement).
    pub fn rawMoveTo(self: *Pointer, x: f32, y: f32) void {
        // NaN axes are ignored; +/-infinity clamps to the corresponding edge.
        if (!math.isNan(x)) self.position.x = clampTo(x, 0, self.viewport.maxX());
        if (!math.isNan(y)) self.position.y = clampTo(y, 0, self.viewport.maxY());
    }

    /// Relative motion without cursor side effects or reporting.
    pub fn rawMoveBy(self: *Pointer, dx: f32, dy: f32) void {
        if (math.isFinite(dx)) {
            const nx = self.position.x + dx * self.sensitivity;
            self.position.x = clampTo(nx, 0, self.viewport.maxX());
        }
        if (math.isFinite(dy)) {
            const ny = self.position.y + dy * self.sensitivity;
            self.position.y = clampTo(ny, 0, self.viewport.maxY());
        }
    }

    /// Cell under a pixel position (clamped to the viewport). Uses
    /// floor(pixel / cell_size).
    pub fn cellAt(self: *const Pointer, pos: Point) Cell {
        const x = clampTo(pos.x, 0, self.viewport.maxX());
        const y = clampTo(pos.y, 0, self.viewport.maxY());
        const col: i32 = @intFromFloat(@floor(x / @as(f32, @floatFromInt(self.cell_width))));
        const row: i32 = @intFromFloat(@floor(y / @as(f32, @floatFromInt(self.cell_height))));
        return .{
            .col = @max(col, 0),
            .row = @max(row, 0),
        };
    }

    /// Cell under a pixel position, additionally clamped to a grid of
    /// `cols x rows` cells (use when the grid is smaller than the viewport).
    pub fn cellAtClamped(self: *const Pointer, pos: Point, cols: i32, rows: i32) Cell {
        const c = self.cellAt(pos);
        return .{
            .col = math.clamp(c.col, 0, @max(cols - 1, 0)),
            .row = math.clamp(c.row, 0, @max(rows - 1, 0)),
        };
    }

    /// Cell under the current pointer position.
    pub fn cell(self: *const Pointer) Cell {
        return self.cellAt(self.position);
    }

    // -- Cursor -------------------------------------------------------------

    /// Notify the cursor timer that a key was pressed.
    pub fn onKey(self: *Pointer, now_ms: u64) void {
        self.cursor.onKey(now_ms);
    }

    /// Advance the cursor hide timer. Returns true if the cursor visibility
    /// changed. The event loop should schedule a wakeup at
    /// `cursor.nextDeadlineMs()` when non-null.
    pub fn tick(self: *Pointer, now_ms: u64) bool {
        return self.cursor.tick(now_ms);
    }

    // -- Buttons ------------------------------------------------------------

    /// A mouse button changed state. `mods` are current keyboard modifiers.
    pub fn button(self: *Pointer, btn: Button, pressed: bool, mods: Modifiers, now_ms: u64) Action {
        const bit = buttonBit(btn);
        if (pressed) return self.buttonPress(btn, bit, mods, now_ms);
        return self.buttonRelease(btn, bit, mods);
    }

    fn buttonPress(self: *Pointer, btn: Button, bit: u16, mods: Modifiers, now_ms: u64) Action {
        self.pressed_mask |= bit;
        const route = routeMouse(self.mouse_mode, mods.shift, self.shift_override);
        if (route == .report) {
            self.reported_mask |= bit;
            // A reported click breaks any local multi-click chain.
            self.click_count = 0;
            return .{ .report = self.makeReport(.press, btn, null, mods) };
        }

        if (btn == .left) {
            const c = self.cell();
            const count = self.nextClickCount(c, now_ms);
            const granularity: Granularity = switch (count) {
                1 => .cell,
                2 => .word,
                else => .line,
            };
            self.selection.begin(c, granularity);
            return .{ .selection = .started };
        }

        // Non-left buttons never start a selection; they break click chains.
        self.click_count = 0;
        if (btn == .middle) {
            return .{ .paste_primary = .{ .cell = self.cell(), .mods = mods } };
        }
        return .none;
    }

    fn buttonRelease(self: *Pointer, btn: Button, bit: u16, mods: Modifiers) Action {
        // A press that went to the application always produces its release,
        // even if modifiers/mouse mode changed while the button was held.
        if ((self.reported_mask & bit) != 0) {
            self.reported_mask &= ~bit;
            self.pressed_mask &= ~bit;
            return .{ .report = self.makeReport(.release, btn, null, mods) };
        }
        self.pressed_mask &= ~bit;

        if (btn == .left and self.selection.phase == .dragging) {
            self.selection.finish();
            // A plain click (no drag) does not leave a one-cell selection.
            if (self.selection.granularity == .cell and !self.selection.moved) {
                self.selection.clear();
                return .{ .selection = .cleared };
            }
            return .{ .selection = .finished };
        }
        return .none;
    }

    fn nextClickCount(self: *Pointer, c: Cell, now_ms: u64) u8 {
        const within_time = now_ms >= self.last_click_ms and now_ms - self.last_click_ms <= self.multi_click_ms;
        const dc = @abs(c.col - self.last_click_cell.col);
        const dr = @abs(c.row - self.last_click_cell.row);
        const near = dc <= self.multi_click_slop_cells and dr <= self.multi_click_slop_cells;
        if (within_time and near and self.click_count > 0) {
            self.click_count = @min(self.click_count + 1, 3);
        } else {
            self.click_count = 1;
        }
        self.last_click_ms = now_ms;
        self.last_click_cell = c;
        return self.click_count;
    }

    // -- Motion -------------------------------------------------------------

    fn motionAction(self: *Pointer, mods: Modifiers) Action {
        if (self.mouse_mode == .none) {
            // Local motion only drags an in-progress selection.
            if (self.selection.phase == .dragging) return self.extendDrag();
            return .none;
        }

        const route = routeMouse(self.mouse_mode, mods.shift, self.shift_override);
        if (route == .local) {
            // Shift override while reporting: local drag if a local selection
            // is in progress, otherwise swallow the motion.
            if (self.selection.phase == .dragging) return self.extendDrag();
            return .none;
        }

        switch (self.mouse_mode) {
            .none => unreachable,
            .click => return .none,
            .drag => {
                // Only drag-motion for buttons whose press the app saw.
                if (self.reported_mask == 0) return .none;
                return .{ .report = self.makeReport(.motion, firstButton(self.reported_mask), null, mods) };
            },
            .motion => {
                const held: ?Button = if (self.reported_mask != 0) firstButton(self.reported_mask) else null;
                return .{ .report = self.makeReport(.motion, held, null, mods) };
            },
        }
    }

    fn extendDrag(self: *Pointer) Action {
        const c = self.cell();
        const before = self.selection.focus;
        self.selection.extend(c);
        if (!std.meta.eql(before, self.selection.focus)) return .{ .selection = .updated };
        return .none;
    }

    // -- Wheel --------------------------------------------------------------

    /// Scroll input from libinput, in detents (positive y = wheel down, positive
    /// x = wheel right). Fractional detents accumulate into whole rows/notches
    /// in both local and report mode; report mode emits one wheel event per
    /// accumulated detent on the dominant axis and leaves local accumulators
    /// untouched.
    pub fn scroll(self: *Pointer, dx_detents: f32, dy_detents: f32, mods: Modifiers) Action {
        const dx = if (math.isFinite(dx_detents)) dx_detents else 0;
        const dy = if (math.isFinite(dy_detents)) dy_detents else 0;

        const route = routeMouse(self.mouse_mode, mods.shift, self.shift_override);
        if (route == .report) {
            if (dx == 0 and dy == 0) return .none;
            const vertical = @abs(dy) >= @abs(dx);
            const dir: WheelDir = if (vertical)
                (if (dy > 0) .down else .up)
            else
                (if (dx > 0) .right else .left);
            // One whole detent per report. Fractional touchpad events are
            // accumulated so a single gesture does not flood the application
            // with full wheel notches.
            const rows = if (vertical)
                self.report_wheel_v.addDetents(dy)
            else
                self.report_wheel_h.addDetents(dx);
            if (rows == 0) return .none;
            return .{ .report = self.makeReport(.wheel, null, dir, mods) };
        }

        const rows_y = self.wheel_v.addDetents(dy);
        const rows_x = self.wheel_h.addDetents(dx);
        if (rows_y == 0 and rows_x == 0) return .none;
        return .{ .scroll = .{
            .x = rows_x,
            .y = -rows_y,
        } };
    }

    // -- Auto-scroll --------------------------------------------------------

    /// Auto-scroll request while dragging a local selection near/past the top
    /// or bottom viewport edge. Null when not dragging or not in an edge zone.
    pub fn autoScroll(self: *const Pointer) ?AutoScrollRequest {
        if (self.selection.phase != .dragging) return null;
        if ((self.pressed_mask & buttonBit(.left)) == 0) return null;

        const max_y = self.viewport.maxY();
        if (max_y <= 0) return null;
        const zone = @min(self.autoscroll_zone_px, max_y / 2.0);
        if (!(zone > 0)) return null;

        const y = self.position.y;
        var direction: AutoScrollRequest.Direction = undefined;
        var depth: f32 = undefined;
        if (y < zone) {
            direction = .up;
            depth = (zone - y) / zone;
        } else if (y > max_y - zone) {
            direction = .down;
            depth = (y - (max_y - zone)) / zone;
        } else {
            return null;
        }
        depth = math.clamp(depth, 0.0, 1.0);
        return .{
            .direction = direction,
            .lines_per_second = @max(self.autoscroll_max_lines_per_sec * depth, 1.0),
        };
    }

    fn makeReport(self: *const Pointer, kind: MouseEventKind, btn: ?Button, wheel: ?WheelDir, mods: Modifiers) MouseReport {
        return .{
            .kind = kind,
            .button = btn,
            .wheel = wheel,
            .mods = mods,
            .cell = self.cell(),
            .pos = self.position,
        };
    }
};

fn clampTo(v: f32, lo: f32, hi: f32) f32 {
    if (math.isNan(v)) return lo;
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

fn firstButton(mask: u16) ?Button {
    var i: u4 = 0;
    while (i < 8) : (i += 1) {
        if ((mask & (@as(u16, 1) << i)) != 0) return @fromBackingInt(@intCast(i));
    }
    return null;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn u21Row(comptime s: []const u8) [s.len]u21 {
    var out: [s.len]u21 = undefined;
    for (s, 0..) |ch, i| out[i] = ch;
    return out;
}

const TestGrid = struct {
    lines: []const []const u21,
    cols: i32,

    fn grid(self: *const TestGrid) Grid {
        return .{
            .ctx = self,
            .cols = self.cols,
            .rows = @intCast(self.lines.len),
            .codepoint_at = codepointAt,
        };
    }

    fn codepointAt(ctx: *const anyopaque, row: i32, col: i32) u21 {
        const self: *const TestGrid = @ptrCast(@alignCast(ctx));
        const line = self.lines[@intCast(row)];
        if (col < 0 or col >= line.len) return ' ';
        return line[@intCast(col)];
    }
};

fn expectPoint(p: Point, x: f32, y: f32) !void {
    try testing.expectApproxEqAbs(x, p.x, 0.0001);
    try testing.expectApproxEqAbs(y, p.y, 0.0001);
}

fn expectCell(c: Cell, col: i32, row: i32) !void {
    try testing.expectEqual(col, c.col);
    try testing.expectEqual(row, c.row);
}

fn expectSpan(span: ?Span, start_col: i32, start_row: i32, end_col: i32, end_row: i32) !void {
    const s = span orelse return error.ExpectedSpan;
    try expectCell(s.start, start_col, start_row);
    try expectCell(s.end, end_col, end_row);
}

test "button mapping from evdev and back" {
    try testing.expectEqual(Button.left, Button.fromEvdevCode(272).?);
    try testing.expectEqual(Button.right, Button.fromEvdevCode(273).?);
    try testing.expectEqual(Button.middle, Button.fromEvdevCode(274).?);
    try testing.expectEqual(Button.side, Button.fromEvdevCode(275).?);
    try testing.expectEqual(Button.extra, Button.fromEvdevCode(276).?);
    try testing.expectEqual(Button.forward, Button.fromEvdevCode(277).?);
    try testing.expectEqual(Button.back, Button.fromEvdevCode(278).?);
    try testing.expectEqual(Button.task, Button.fromEvdevCode(279).?);
    try testing.expect(Button.fromEvdevCode(280) == null);
    try testing.expect(Button.fromEvdevCode(0x100) == null);
    inline for (.{ Button.left, Button.middle, Button.right, Button.side, Button.extra, Button.forward, Button.back, Button.task }) |b| {
        try testing.expectEqual(b, Button.fromEvdevCode(b.evdevCode()).?);
    }
}

test "absolute position clamps to viewport" {
    var p = Pointer.init(.{ .width = 800, .height = 600, .cell_width = 8, .cell_height = 16 });
    try expectPoint(p.position, 0, 0);

    _ = p.moveTo(100.5, 200.25, .{}, 0);
    try expectPoint(p.position, 100.5, 200.25);

    _ = p.moveTo(1000, 200, .{}, 1);
    try expectPoint(p.position, 799, 200);

    _ = p.moveTo(-50, -1, .{}, 2);
    try expectPoint(p.position, 0, 0);

    _ = p.moveTo(math.inf(f32), 300, .{}, 3);
    try expectPoint(p.position, 799, 300);

    _ = p.moveTo(-math.inf(f32), -math.inf(f32), .{}, 4);
    try expectPoint(p.position, 0, 0);

    // NaN is ignored (previous valid coordinate kept).
    _ = p.moveTo(10, 20, .{}, 5);
    _ = p.moveTo(math.nan(f32), 50, .{}, 6);
    try expectPoint(p.position, 10, 50);
}

test "relative motion applies sensitivity and clamps at edges" {
    var p = Pointer.init(.{ .width = 100, .height = 50, .sensitivity = 2.0 });
    _ = p.moveTo(10, 10, .{}, 0);
    _ = p.moveBy(5, -3, .{}, 1);
    try expectPoint(p.position, 20, 4);

    // Clamp at top-left.
    _ = p.moveBy(-1000, -1000, .{}, 2);
    try expectPoint(p.position, 0, 0);

    // Clamp at bottom-right.
    _ = p.moveBy(1000, 1000, .{}, 3);
    try expectPoint(p.position, 99, 49);

    // Fractional deltas accumulate exactly (no rounding to ints).
    var q = Pointer.init(.{ .width = 100, .height = 100 });
    _ = q.moveTo(50, 50, .{}, 0);
    _ = q.moveBy(0.25, 0.5, .{}, 1);
    _ = q.moveBy(0.25, 0.5, .{}, 2);
    try expectPoint(q.position, 50.5, 51.0);

    // Non-finite deltas are ignored.
    _ = q.moveBy(math.nan(f32), math.inf(f32), .{}, 3);
    try expectPoint(q.position, 50.5, 51.0);

    // Sensitivity 0 freezes motion; invalid sensitivity falls back to 1.
    p.setSensitivity(0);
    _ = p.moveBy(-10, -10, .{}, 4);
    try expectPoint(p.position, 99, 49);
    p.setSensitivity(math.nan(f32));
    try testing.expectEqual(@as(f32, 1.0), p.sensitivity);
    p.setSensitivity(1000);
    try testing.expectEqual(@as(f32, 10.0), p.sensitivity);

    // Non-finite setViewport dimensions never produce NaN clamping.
    p.setViewport(-10, -10);
    try expectPoint(p.position, 0, 0);
}

test "setViewport re-clamps position" {
    var p = Pointer.init(.{ .width = 100, .height = 100 });
    _ = p.moveTo(90, 90, .{}, 0);
    p.setViewport(50, 40);
    try expectPoint(p.position, 49, 39);
}

test "cell mapping" {
    var p = Pointer.init(.{ .width = 800, .height = 480, .cell_width = 8, .cell_height = 16 });
    _ = p.moveTo(0, 0, .{}, 0);
    try expectCell(p.cell(), 0, 0);

    _ = p.moveTo(7.99, 15.99, .{}, 1);
    try expectCell(p.cell(), 0, 0);

    _ = p.moveTo(8, 16, .{}, 2);
    try expectCell(p.cell(), 1, 1);

    _ = p.moveTo(799, 479, .{}, 3);
    try expectCell(p.cell(), 99, 29);

    // cellAt is total: out-of-range and NaN positions clamp to the viewport.
    try expectCell(p.cellAt(.{ .x = -5, .y = -5 }), 0, 0);
    try expectCell(p.cellAt(.{ .x = 5000, .y = 5000 }), 99, 29);
    try expectCell(p.cellAt(.{ .x = math.nan(f32), .y = math.nan(f32) }), 0, 0);

    // cellAtClamped respects a smaller grid.
    try expectCell(p.cellAtClamped(.{ .x = 799, .y = 479 }, 80, 24), 79, 23);

    // Cell size below 1 is clamped to 1.
    p.setCellSize(0, -4);
    try testing.expectEqual(@as(i32, 1), p.cell_width);
    try testing.expectEqual(@as(i32, 1), p.cell_height);
}

test "cursor hide-while-typing timer" {
    var c: CursorVisibility = .{ .hide_after_ms = 500 };
    try testing.expect(c.visible);
    try testing.expectEqual(@as(?u64, null), c.nextDeadlineMs());

    // Motion before any key does nothing special.
    try testing.expect(!c.onMotion(10));
    try testing.expect(c.visible);

    // Key arms the deadline 500ms later; repeated key extends it.
    c.onKey(100);
    try testing.expectEqual(@as(?u64, 600), c.nextDeadlineMs());
    try testing.expect(!c.tick(599));
    try testing.expect(c.visible);
    c.onKey(400);
    try testing.expectEqual(@as(?u64, 900), c.nextDeadlineMs());
    try testing.expect(!c.tick(899));
    try testing.expect(c.visible);

    // Deadline reached: hides exactly once.
    try testing.expect(c.tick(900));
    try testing.expect(!c.visible);
    try testing.expectEqual(@as(?u64, null), c.nextDeadlineMs());
    try testing.expect(!c.tick(2000));

    // Typing while hidden keeps it hidden and does not arm a timer.
    c.onKey(2100);
    try testing.expect(!c.visible);
    try testing.expectEqual(@as(?u64, null), c.nextDeadlineMs());
    try testing.expect(!c.tick(9999));

    // Motion shows it again (reports the change once) and cancels pending hide.
    c.onKey(10000);
    try testing.expect(c.onMotion(10100));
    try testing.expect(c.visible);
    try testing.expect(!c.onMotion(10101));
    try testing.expectEqual(@as(?u64, null), c.nextDeadlineMs());
    try testing.expect(!c.tick(99999));
    try testing.expect(c.visible);

    // show/hide are immediate.
    c.hide();
    try testing.expect(!c.visible);
    c.show();
    try testing.expect(c.visible);
}

test "cursor hide disabled when hide_after_ms is zero" {
    var c: CursorVisibility = .{ .hide_after_ms = 0 };
    c.onKey(100);
    try testing.expectEqual(@as(?u64, null), c.nextDeadlineMs());
    try testing.expect(!c.tick(1_000_000));
    try testing.expect(c.visible);
}

test "pointer delegates cursor hide-while-typing to motion and keys" {
    var p = Pointer.init(.{ .width = 200, .height = 100, .hide_on_typing_ms = 1000 });
    p.onKey(100);
    try testing.expect(!p.tick(1099));
    try testing.expect(p.cursor.visible);
    try testing.expect(p.tick(1100));
    try testing.expect(!p.cursor.visible);

    // Mouse motion re-shows the cursor and cancels a pending hide.
    p.onKey(2000);
    const before = p.cursor.visible;
    try testing.expect(!before);
    _ = p.moveBy(1, 1, .{}, 2100);
    try testing.expect(p.cursor.visible);
    try testing.expect(!p.tick(5000));
    try testing.expect(p.cursor.visible);

    // Absolute motion also re-shows.
    p.cursor.hide();
    _ = p.moveTo(5, 5, .{}, 6000);
    try testing.expect(p.cursor.visible);
}

test "mouse routing: mode and shift override" {
    try testing.expectEqual(Route.local, routeMouse(.none, false, true));
    try testing.expectEqual(Route.local, routeMouse(.none, true, true));
    try testing.expectEqual(Route.report, routeMouse(.click, false, true));
    try testing.expectEqual(Route.report, routeMouse(.drag, false, true));
    try testing.expectEqual(Route.report, routeMouse(.motion, false, true));
    // Shift forces local handling when override is enabled.
    try testing.expectEqual(Route.local, routeMouse(.click, true, true));
    try testing.expectEqual(Route.local, routeMouse(.drag, true, true));
    try testing.expectEqual(Route.local, routeMouse(.motion, true, true));
    // ...but not when disabled.
    try testing.expectEqual(Route.report, routeMouse(.click, true, false));
    try testing.expectEqual(Route.report, routeMouse(.motion, true, false));
    // No tracking mode means Shift is irrelevant.
    try testing.expectEqual(Route.local, routeMouse(.none, false, false));
}

test "selection: press, drag right, release" {
    var p = Pointer.init(.{ .width = 800, .height = 480, .cell_width = 8, .cell_height = 16 });
    _ = p.moveTo(8 * 2 + 1, 16 * 1 + 1, .{}, 0); // cell (2,1)

    const a1 = p.button(.left, true, .{}, 10);
    try testing.expect(a1 == .selection);
    try testing.expectEqual(SelectionChange.started, a1.selection);
    try testing.expectEqual(Phase.dragging, p.selection.phase);
    try testing.expectEqual(Granularity.cell, p.selection.granularity);
    try expectCell(p.selection.anchor, 2, 1);
    try expectCell(p.selection.focus, 2, 1);

    // Motion within the same cell does not count as a drag.
    const a2 = p.moveBy(2, 0, .{}, 20);
    try testing.expect(a2 == .none);
    try testing.expect(!p.selection.moved);

    // Drag right to cell (5,1).
    _ = p.moveTo(8 * 5 + 4, 16 * 1 + 4, .{}, 30);
    const a3 = p.button(.left, false, .{}, 40);
    try testing.expect(a3 == .selection);
    try testing.expectEqual(SelectionChange.finished, a3.selection);
    try testing.expectEqual(Phase.done, p.selection.phase);
    try testing.expect(p.selection.isActive());

    const r0 = u21Row("hello world");
    const lines = [_][]const u21{&r0};
    const tg = TestGrid{ .lines = &lines, .cols = r0.len };
    const grid = tg.grid();
    try expectSpan(p.selection.resolve(grid), 2, 1, 5, 1);
    try testing.expect(p.selection.contains(grid, .{ .col = 3, .row = 1 }));
    try testing.expect(!p.selection.contains(grid, .{ .col = 6, .row = 1 }));
    try testing.expect(!p.selection.contains(grid, .{ .col = 0, .row = 0 }));
}

test "selection: drag left/up normalizes span" {
    var p = Pointer.init(.{ .width = 800, .height = 480, .cell_width = 8, .cell_height = 16 });
    _ = p.moveTo(8 * 6, 16 * 3, .{}, 0);
    _ = p.button(.left, true, .{}, 10);
    _ = p.moveTo(8 * 4, 16 * 2, .{}, 20);
    try testing.expect(p.selection.moved);
    _ = p.button(.left, false, .{}, 30);

    const r0 = u21Row("0123456789");
    const r1 = u21Row("abcdefghij");
    const r2 = u21Row("ABCDEFGHIJ");
    const r3 = u21Row("klmnopqrst");
    const lines = [_][]const u21{ &r0, &r1, &r2, &r3 };
    const tg = TestGrid{ .lines = &lines, .cols = 10 };
    try expectSpan(p.selection.resolve(tg.grid()), 4, 2, 6, 3);
}

test "selection: plain click clears, drag away and back keeps one cell" {
    var p = Pointer.init(.{ .width = 800, .height = 480, .cell_width = 8, .cell_height = 16 });
    _ = p.moveTo(8 * 3, 16 * 2, .{}, 0);
    _ = p.button(.left, true, .{}, 10);
    const rel = p.button(.left, false, .{}, 20);
    try testing.expect(rel == .selection);
    try testing.expectEqual(SelectionChange.cleared, rel.selection);
    try testing.expectEqual(Phase.none, p.selection.phase);
    try testing.expect(!p.selection.isActive());

    // A second plain click on the same cell at t=30 is a double click (word),
    // but first test the away-and-back single drag with a fresh pointer.
    var q = Pointer.init(.{ .width = 800, .height = 480, .cell_width = 8, .cell_height = 16 });
    _ = q.moveTo(8 * 3, 16 * 2, .{}, 0);
    _ = q.button(.left, true, .{}, 10);
    _ = q.moveTo(8 * 4, 16 * 2, .{}, 20);
    _ = q.moveTo(8 * 3, 16 * 2, .{}, 30);
    const rel2 = q.button(.left, false, .{}, 40);
    try testing.expectEqual(SelectionChange.finished, rel2.selection);
    try testing.expectEqual(Phase.done, q.selection.phase);
    try testing.expect(q.selection.moved);
}

test "selection: double-click selects word, triple-click selects line" {
    const r0 = u21Row("foo bar_baz qux");
    const r1 = u21Row("second line here");
    const lines = [_][]const u21{ &r0, &r1 };
    const tg = TestGrid{ .lines = &lines, .cols = r0.len };
    const grid = tg.grid();

    var p = Pointer.init(.{ .width = 800, .height = 480, .cell_width = 8, .cell_height = 16 });
    // Click inside "bar_baz" (col 6), row 0.
    _ = p.moveTo(8 * 6 + 2, 16 * 0 + 4, .{}, 0);

    // First click: single, released without drag -> cleared.
    _ = p.button(.left, true, .{}, 100);
    const r1a = p.button(.left, false, .{}, 120);
    try testing.expectEqual(SelectionChange.cleared, r1a.selection);
    try testing.expectEqual(Phase.none, p.selection.phase);

    // Second click in time and same cell: word selection immediately spans bar_baz.
    _ = p.button(.left, true, .{}, 300);
    try testing.expectEqual(Granularity.word, p.selection.granularity);
    try testing.expectEqual(Phase.dragging, p.selection.phase);
    try expectSpan(p.selection.resolve(grid), 4, 0, 10, 0);
    const rel2 = p.button(.left, false, .{}, 320);
    try testing.expectEqual(SelectionChange.finished, rel2.selection);
    try testing.expectEqual(Phase.done, p.selection.phase);
    try expectSpan(p.selection.resolve(grid), 4, 0, 10, 0);

    // Third click in time: line selection spans the whole row (15 cols: 0..14).
    _ = p.button(.left, true, .{}, 450);
    try testing.expectEqual(Granularity.line, p.selection.granularity);
    try expectSpan(p.selection.resolve(grid), 0, 0, 14, 0);
    _ = p.button(.left, false, .{}, 470);
    try testing.expectEqual(Phase.done, p.selection.phase);
    try expectSpan(p.selection.resolve(grid), 0, 0, 14, 0);

    // Fourth click in time saturates at line granularity.
    _ = p.button(.left, true, .{}, 500);
    try testing.expectEqual(Granularity.line, p.selection.granularity);
    _ = p.button(.left, false, .{}, 510);
}

test "selection: double-click then drag expands by whole words across rows" {
    const r0 = u21Row("alpha beta gamma");
    const r1 = u21Row("delta epsilon zeta");
    const r2 = u21Row("eta theta iota");
    const lines = [_][]const u21{ &r0, &r1, &r2 };
    const tg = TestGrid{ .lines = &lines, .cols = r0.len };
    const grid = tg.grid();

    var p = Pointer.init(.{ .width = 800, .height = 480, .cell_width = 8, .cell_height = 16 });
    _ = p.moveTo(8 * 7 + 1, 16 * 0 + 1, .{}, 0); // inside "beta"

    _ = p.button(.left, true, .{}, 0);
    _ = p.button(.left, false, .{}, 50);

    // Double click (within 500ms, same cell).
    _ = p.button(.left, true, .{}, 200);
    try testing.expectEqual(Granularity.word, p.selection.granularity);
    try expectSpan(p.selection.resolve(grid), 6, 0, 9, 0);

    // Drag down to "epsilon" (cols 6..12 on row 1).
    _ = p.moveTo(8 * 8 + 1, 16 * 1 + 1, .{}, 250);
    try expectSpan(p.selection.resolve(grid), 6, 0, 12, 1);

    // Continue to "eta" on row 2 (cols 0..2).
    _ = p.moveTo(8 * 1 + 1, 16 * 2 + 1, .{}, 300);
    try expectSpan(p.selection.resolve(grid), 6, 0, 2, 2);

    // Release keeps the word selection.
    const rel = p.button(.left, false, .{}, 350);
    try testing.expectEqual(SelectionChange.finished, rel.selection);
    try expectSpan(p.selection.resolve(grid), 6, 0, 2, 2);

    // Dragging backwards: anchor "epsilon" (row 1), focus "beta" (row 0).
    var q = Pointer.init(.{ .width = 800, .height = 480, .cell_width = 8, .cell_height = 16 });
    _ = q.moveTo(8 * 8, 16 * 1, .{}, 0);
    _ = q.button(.left, true, .{}, 0);
    _ = q.button(.left, false, .{}, 10);
    _ = q.button(.left, true, .{}, 20); // word "epsilon"
    _ = q.moveTo(8 * 7, 16 * 0, .{}, 30); // over "beta"
    try expectSpan(q.selection.resolve(grid), 6, 0, 12, 1);
    _ = q.button(.left, false, .{}, 40);
    try expectSpan(q.selection.resolve(grid), 6, 0, 12, 1);
}

test "selection: triple-click then drag across rows selects whole lines" {
    const r0 = u21Row("alpha beta gamma");
    const r1 = u21Row("delta epsilon zeta");
    const r2 = u21Row("eta theta iota");
    const lines = [_][]const u21{ &r0, &r1, &r2 };
    const tg = TestGrid{ .lines = &lines, .cols = r0.len };

    var p = Pointer.init(.{ .width = 800, .height = 480, .cell_width = 8, .cell_height = 16 });
    _ = p.moveTo(8 * 3, 16 * 1, .{}, 0);
    _ = p.button(.left, true, .{}, 0);
    _ = p.button(.left, false, .{}, 10);
    _ = p.button(.left, true, .{}, 20);
    _ = p.button(.left, false, .{}, 30);
    _ = p.button(.left, true, .{}, 40);
    try testing.expectEqual(Granularity.line, p.selection.granularity);
    _ = p.moveTo(8 * 2, 16 * 2, .{}, 50);
    try expectSpan(p.selection.resolve(tg.grid()), 0, 1, 15, 2);
    _ = p.moveTo(8 * 2, 16 * 0, .{}, 60);
    try expectSpan(p.selection.resolve(tg.grid()), 0, 0, 15, 1);
    _ = p.button(.left, false, .{}, 70);
    try expectSpan(p.selection.resolve(tg.grid()), 0, 0, 15, 1);
}

test "selection: click count resets after timeout, movement, and other buttons" {
    var p = Pointer.init(.{ .width = 800, .height = 480, .cell_width = 8, .cell_height = 16, .multi_click_ms = 400 });
    const pos_a = Point{ .x = 8 * 2 + 1, .y = 16 * 2 + 1 };
    const pos_b = Point{ .x = 8 * 4 + 1, .y = 16 * 2 + 1 };

    // Two clicks 400ms apart: still double.
    _ = p.moveTo(pos_a.x, pos_a.y, .{}, 0);
    _ = p.button(.left, true, .{}, 1000);
    _ = p.button(.left, false, .{}, 1010);
    _ = p.button(.left, true, .{}, 1400);
    try testing.expectEqual(Granularity.word, p.selection.granularity);
    _ = p.button(.left, false, .{}, 1410);

    // Next click 401ms later starts a new chain.
    _ = p.button(.left, true, .{}, 1811);
    try testing.expectEqual(Granularity.cell, p.selection.granularity);
    _ = p.button(.left, false, .{}, 1820);

    // Clicking a different cell starts a new chain too.
    _ = p.button(.left, true, .{}, 1900);
    _ = p.button(.left, false, .{}, 1910);
    _ = p.moveTo(pos_b.x, pos_b.y, .{}, 1920);
    _ = p.button(.left, true, .{}, 1930);
    try testing.expectEqual(Granularity.cell, p.selection.granularity);
    _ = p.button(.left, false, .{}, 1940);

    // A middle click breaks a local left click chain.
    _ = p.moveTo(pos_a.x, pos_a.y, .{}, 2000);
    _ = p.button(.left, true, .{}, 2010);
    _ = p.button(.left, false, .{}, 2020);
    const paste = p.button(.middle, true, .{}, 2030);
    try testing.expect(paste == .paste_primary);
    _ = p.button(.middle, false, .{}, 2040);
    _ = p.button(.left, true, .{}, 2050);
    try testing.expectEqual(Granularity.cell, p.selection.granularity);
    _ = p.button(.left, false, .{}, 2060);

    // Slop configuration allows adjacent-cell multi-clicks.
    var q = Pointer.init(.{ .width = 800, .height = 480, .cell_width = 8, .cell_height = 16, .multi_click_slop_cells = 1 });
    _ = q.moveTo(pos_a.x, pos_a.y, .{}, 0);
    _ = q.button(.left, true, .{}, 100);
    _ = q.button(.left, false, .{}, 110);
    _ = q.moveTo(pos_a.x + 8, pos_a.y, .{}, 120); // adjacent cell
    _ = q.button(.left, true, .{}, 130);
    try testing.expectEqual(Granularity.word, q.selection.granularity);
}

test "word bounds and classification" {
    // "hello, world_2  foo.bar"
    const r0 = u21Row("hello, world_2  foo.bar");
    const lines = [_][]const u21{&r0};
    const tg = TestGrid{ .lines = &lines, .cols = r0.len };
    const grid = tg.grid();

    // Word "hello" cols 0..4.
    try expectSpan(wordBounds(grid, 0, 0), 0, 0, 4, 0);
    try expectSpan(wordBounds(grid, 0, 4), 0, 0, 4, 0);
    // Punctuation run "," col 5.
    try expectSpan(wordBounds(grid, 0, 5), 5, 0, 5, 0);
    // Whitespace col 6.
    try expectSpan(wordBounds(grid, 0, 6), 6, 0, 6, 0);
    // "world_2" cols 7..13 (underscore and digit join).
    try expectSpan(wordBounds(grid, 0, 9), 7, 0, 13, 0);
    // Whitespace run cols 14..15.
    try expectSpan(wordBounds(grid, 0, 14), 14, 0, 15, 0);
    try expectSpan(wordBounds(grid, 0, 15), 14, 0, 15, 0);
    // "foo" cols 16..18, "." col 19, "bar" cols 20..22.
    try expectSpan(wordBounds(grid, 0, 17), 16, 0, 18, 0);
    try expectSpan(wordBounds(grid, 0, 19), 19, 0, 19, 0);
    try expectSpan(wordBounds(grid, 0, 22), 20, 0, 22, 0);

    // Out-of-range inputs clamp to the grid.
    try expectSpan(wordBounds(grid, -5, 100), 20, 0, 22, 0);
    try expectSpan(wordBounds(grid, 99, -1), 0, 0, 4, 0);

    // Unicode: non-ASCII codepoints are word characters, ideographic space is whitespace.
    const urow = [_]u21{ 0x00E9, 0x00E8, ' ', 0x4F60, 0x597D, 0x3000, 0x03B1, 0x03B2, '!', 0x1F600 };
    const ulines = [_][]const u21{&urow};
    const utg = TestGrid{ .lines = &ulines, .cols = urow.len };
    const ugrid = utg.grid();
    try expectSpan(wordBounds(ugrid, 0, 0), 0, 0, 1, 0);
    try expectSpan(wordBounds(ugrid, 0, 2), 2, 0, 2, 0); // ASCII space
    try expectSpan(wordBounds(ugrid, 0, 3), 3, 0, 4, 0); // CJK pair
    try expectSpan(wordBounds(ugrid, 0, 5), 5, 0, 5, 0); // U+3000
    try expectSpan(wordBounds(ugrid, 0, 6), 6, 0, 7, 0); // Greek
    try expectSpan(wordBounds(ugrid, 0, 8), 8, 0, 8, 0); // '!'
    try expectSpan(wordBounds(ugrid, 0, 9), 9, 0, 9, 0); // emoji is a word

    try testing.expectEqual(WordClass.whitespace, classifyCodepoint(0));
    try testing.expectEqual(WordClass.whitespace, classifyCodepoint('\t'));
    try testing.expectEqual(WordClass.whitespace, classifyCodepoint(0x00A0));
    try testing.expectEqual(WordClass.whitespace, classifyCodepoint(0x2003));
    try testing.expectEqual(WordClass.word, classifyCodepoint('_'));
    try testing.expectEqual(WordClass.word, classifyCodepoint('9'));
    try testing.expectEqual(WordClass.punctuation, classifyCodepoint('-'));
    try testing.expectEqual(WordClass.punctuation, classifyCodepoint('.'));

    // Empty grid is handled without panics.
    var empty = TestGrid{ .lines = &[_][]const u21{}, .cols = 0 };
    const eg = empty.grid();
    try expectSpan(wordBounds(eg, 0, 0), 0, 0, 0, 0);
    try expectSpan(lineBounds(eg, 0), 0, 0, 0, 0);
}

test "line bounds clamp to grid" {
    const r0 = u21Row("abcde");
    const r1 = u21Row("fghij");
    const lines = [_][]const u21{ &r0, &r1 };
    const tg = TestGrid{ .lines = &lines, .cols = 5 };
    const grid = tg.grid();
    try expectSpan(lineBounds(grid, 0), 0, 0, 4, 0);
    try expectSpan(lineBounds(grid, 1), 0, 1, 4, 1);
    try expectSpan(lineBounds(grid, 9), 0, 1, 4, 1);
    try expectSpan(lineBounds(grid, -3), 0, 0, 4, 0);
}

test "auto-scroll edge requests while dragging" {
    var p = Pointer.init(.{
        .width = 800,
        .height = 100,
        .cell_width = 8,
        .cell_height = 16,
        .autoscroll_zone_px = 20,
        .autoscroll_max_lines_per_sec = 20,
    });

    // No request when not dragging, even at the edge.
    _ = p.moveTo(100, 0, .{}, 0);
    try testing.expectEqual(@as(?AutoScrollRequest, null), p.autoScroll());

    // Pressing in the middle of the viewport does not request auto-scroll.
    _ = p.moveTo(100, 50, .{}, 5);
    _ = p.button(.left, true, .{}, 10);
    try testing.expectEqual(@as(?AutoScrollRequest, null), p.autoScroll());

    // Dragging to the very top edge: up at max speed.
    _ = p.moveTo(100, 0, .{}, 15);
    const top = p.autoScroll().?;
    try testing.expectEqual(AutoScrollRequest.Direction.up, top.direction);
    try testing.expectApproxEqAbs(@as(f32, 20.0), top.lines_per_second, 0.001);

    // Halfway into the top zone: half speed.
    _ = p.moveTo(100, 10, .{}, 20);
    const half = p.autoScroll().?;
    try testing.expectEqual(AutoScrollRequest.Direction.up, half.direction);
    try testing.expectApproxEqAbs(@as(f32, 10.0), half.lines_per_second, 0.001);

    // Just outside the zone: none.
    _ = p.moveTo(100, 20, .{}, 30);
    try testing.expectEqual(@as(?AutoScrollRequest, null), p.autoScroll());
    _ = p.moveTo(100, 50, .{}, 40);
    try testing.expectEqual(@as(?AutoScrollRequest, null), p.autoScroll());

    // Near the bottom edge: down, speed grows with depth. max_y = 99, zone = 20.
    _ = p.moveTo(100, 88, .{}, 50);
    const low = p.autoScroll().?;
    try testing.expectEqual(AutoScrollRequest.Direction.down, low.direction);
    try testing.expectApproxEqAbs(@as(f32, (88.0 - 79.0) / 20.0 * 20.0), low.lines_per_second, 0.001);
    _ = p.moveTo(100, 99, .{}, 60);
    const bottom = p.autoScroll().?;
    try testing.expectEqual(AutoScrollRequest.Direction.down, bottom.direction);
    try testing.expectApproxEqAbs(@as(f32, 20.0), bottom.lines_per_second, 0.001);

    // Releasing the button ends auto-scroll.
    _ = p.moveTo(100, 0, .{}, 70);
    _ = p.button(.left, false, .{}, 80);
    try testing.expectEqual(@as(?AutoScrollRequest, null), p.autoScroll());

    // Reported presses never start auto-scroll (no local selection).
    p.mouse_mode = .drag;
    _ = p.moveTo(100, 50, .{}, 90);
    _ = p.button(.left, true, .{}, 100);
    _ = p.moveTo(100, 0, .{}, 110);
    try testing.expectEqual(@as(?AutoScrollRequest, null), p.autoScroll());
    _ = p.button(.left, false, .{}, 120);
    p.mouse_mode = .none;

    // Zero zone disables auto-scroll entirely.
    var q = Pointer.init(.{ .width = 800, .height = 100, .autoscroll_zone_px = 0 });
    _ = q.moveTo(100, 0, .{}, 0);
    _ = q.button(.left, true, .{}, 10);
    try testing.expectEqual(@as(?AutoScrollRequest, null), q.autoScroll());
}

test "auto-scroll zone clamps to half the viewport and never exceeds speed bounds" {
    var p = Pointer.init(.{
        .width = 100,
        .height = 11, // max_y = 10, zone 30 clamps to 5
        .autoscroll_zone_px = 30,
        .autoscroll_max_lines_per_sec = 4,
    });
    _ = p.moveTo(10, 0, .{}, 0);
    _ = p.button(.left, true, .{}, 1);
    const up = p.autoScroll().?;
    try testing.expectEqual(AutoScrollRequest.Direction.up, up.direction);
    try testing.expectApproxEqAbs(@as(f32, 4.0), up.lines_per_second, 0.001);

    // Position 5 is exactly the boundary between the two half-zones (no request).
    _ = p.moveTo(10, 5, .{}, 2);
    try testing.expectEqual(@as(?AutoScrollRequest, null), p.autoScroll());
    _ = p.moveTo(10, 6, .{}, 3);
    const down = p.autoScroll().?;
    try testing.expectEqual(AutoScrollRequest.Direction.down, down.direction);
    try testing.expect(down.lines_per_second >= 1.0 and down.lines_per_second <= 4.0);

    // Tiny viewport: no auto-scroll.
    var t = Pointer.init(.{ .width = 10, .height = 1 });
    _ = t.moveTo(0, 0, .{}, 0);
    _ = t.button(.left, true, .{}, 1);
    try testing.expectEqual(@as(?AutoScrollRequest, null), t.autoScroll());
}

test "middle click local paste intent and report mode" {
    var p = Pointer.init(.{ .width = 800, .height = 480, .cell_width = 8, .cell_height = 16 });
    _ = p.moveTo(8 * 4 + 1, 16 * 3 + 1, .{}, 0);

    const press = p.button(.middle, true, .{}, 10);
    try testing.expect(press == .paste_primary);
    try expectCell(press.paste_primary.cell, 4, 3);
    try testing.expect(!p.selection.isActive());

    const rel = p.button(.middle, false, .{}, 20);
    try testing.expect(rel == .none);

    // Right click locally does nothing (no context menu in the terminal).
    const right = p.button(.right, true, .{}, 30);
    try testing.expect(right == .none);
    try testing.expectEqual(@as(?Button, null), if (right == .report) right.report.button else null);
    _ = p.button(.right, false, .{}, 40);

    // Report mode: middle button goes to the app, no paste intent.
    p.mouse_mode = .click;
    const rpress = p.button(.middle, true, .{}, 50);
    try testing.expect(rpress == .report);
    try testing.expectEqual(MouseEventKind.press, rpress.report.kind);
    try testing.expectEqual(Button.middle, rpress.report.button.?);
    try expectCell(rpress.report.cell, 4, 3);
    const rrel = p.button(.middle, false, .{}, 60);
    try testing.expectEqual(MouseEventKind.release, rrel.report.kind);
    try testing.expectEqual(Button.middle, rrel.report.button.?);

    // Shift override: middle click is local again -> paste intent.
    const spress = p.button(.middle, true, .{ .shift = true }, 70);
    try testing.expect(spress == .paste_primary);
    try testing.expect(spress.paste_primary.mods.shift);
    try testing.expect(p.button(.middle, false, .{ .shift = true }, 80) == .none);

    // Shift override disabled: Shift+middle is reported to the app.
    p.shift_override = false;
    const spress2 = p.button(.middle, true, .{ .shift = true }, 90);
    try testing.expect(spress2 == .report);
    try testing.expect(spress2.report.mods.shift);
    _ = p.button(.middle, false, .{ .shift = true }, 100);
}

test "report mode: press, drag motion, release lifecycle" {
    var p = Pointer.init(.{ .width = 800, .height = 480, .cell_width = 8, .cell_height = 16 });
    _ = p.moveTo(8 * 2, 16 * 2, .{}, 0);
    _ = p.moveTo(8 * 3, 16 * 2, .{}, 1);

    // click mode (1000): press/release only, no motion reports.
    p.mouse_mode = .click;
    const press = p.button(.left, true, .{ .ctrl = true }, 10);
    try testing.expect(press == .report);
    try testing.expectEqual(MouseEventKind.press, press.report.kind);
    try testing.expectEqual(Button.left, press.report.button.?);
    try testing.expect(press.report.mods.ctrl);
    try expectCell(press.report.cell, 3, 2);

    try testing.expect(p.moveBy(8, 0, .{}, 20) == .none);
    try testing.expect(!p.selection.isActive());

    const release = p.button(.left, false, .{}, 30);
    try testing.expect(release == .report);
    try testing.expectEqual(MouseEventKind.release, release.report.kind);
    try expectCell(release.report.cell, 4, 2);

    // Events after release are local again.
    try testing.expect(p.button(.left, false, .{}, 40) == .none);
    try testing.expect(p.moveBy(1, 0, .{}, 50) == .none);

    // drag mode (1002): motion only while a reported button is held.
    p.mouse_mode = .drag;
    try testing.expect(p.moveBy(8, 0, .{}, 60) == .none);
    const dpress = p.button(.left, true, .{}, 70);
    try testing.expect(dpress == .report);
    const dmotion = p.moveBy(8, -16, .{}, 80);
    try testing.expect(dmotion == .report);
    try testing.expectEqual(MouseEventKind.motion, dmotion.report.kind);
    try testing.expectEqual(Button.left, dmotion.report.button.?);
    try expectCell(dmotion.report.cell, 6, 1);
    _ = p.button(.left, false, .{}, 90);
    try testing.expect(p.moveBy(8, 0, .{}, 100) == .none);

    // A local press (Shift override) in drag mode does not produce motion
    // reports because the app never saw the press.
    const lpress = p.button(.left, true, .{ .shift = true }, 110);
    try testing.expect(lpress == .selection);
    // Motion must carry the current modifiers: with Shift held it stays local
    // and drags the selection instead of producing a (suppressed) report.
    const upd = p.moveBy(8, 0, .{ .shift = true }, 120);
    try testing.expect(upd == .selection);
    try testing.expectEqual(SelectionChange.updated, upd.selection);
    // Without Shift the motion routes to the app, which never saw the press.
    try testing.expect(p.moveBy(8, 0, .{}, 125) == .none);
    _ = p.button(.left, false, .{ .shift = true }, 140);

    // motion mode (1003): motion reported with and without buttons.
    p.mouse_mode = .motion;
    const m0 = p.moveBy(8, 0, .{}, 150);
    try testing.expect(m0 == .report);
    try testing.expectEqual(MouseEventKind.motion, m0.report.kind);
    try testing.expectEqual(@as(?Button, null), m0.report.button);
    _ = p.button(.right, true, .{}, 160);
    const m1 = p.moveBy(8, 0, .{}, 170);
    try testing.expect(m1 == .report);
    try testing.expectEqual(Button.right, m1.report.button.?);
    const m2 = p.moveBy(0, 0, .{ .shift = true }, 180);
    try testing.expect(m2 == .none);
}

test "report mode: release still reported after mode or modifiers change" {
    var p = Pointer.init(.{ .width = 800, .height = 480 });
    p.mouse_mode = .drag;

    const press = p.button(.right, true, .{}, 10);
    try testing.expect(press == .report);

    // Shift pressed mid-drag: motion is swallowed locally, release still goes
    // to the app because the press did.
    try testing.expect(p.moveBy(5, 5, .{ .shift = true }, 20) == .none);
    const release = p.button(.right, false, .{ .shift = true }, 30);
    try testing.expect(release == .report);
    try testing.expectEqual(MouseEventKind.release, release.report.kind);
    try testing.expectEqual(Button.right, release.report.button.?);

    // Mode disabled mid-press: the release is still delivered.
    _ = p.button(.left, true, .{}, 40);
    p.mouse_mode = .none;
    const release2 = p.button(.left, false, .{}, 50);
    try testing.expect(release2 == .report);
    try testing.expectEqual(Button.left, release2.report.button.?);

    // After that, left is local again.
    const local = p.button(.left, true, .{}, 60);
    try testing.expect(local == .selection);
    _ = p.button(.left, false, .{}, 70);

    // Shift held for the press with override disabled: press and release both
    // reported even though Shift is held throughout.
    p.shift_override = false;
    p.mouse_mode = .click;
    const sp = p.button(.left, true, .{ .shift = true }, 80);
    try testing.expect(sp == .report);
    const sr = p.button(.left, false, .{ .shift = true }, 90);
    try testing.expect(sr == .report);
}

test "multiple buttons: each reported press gets its release" {
    var p = Pointer.init(.{ .width = 800, .height = 480 });
    p.mouse_mode = .motion;
    try testing.expect(p.button(.left, true, .{}, 10) == .report);
    try testing.expect(p.button(.right, true, .{}, 20) == .report);
    const m = p.moveBy(3, 3, .{}, 30);
    try testing.expect(m == .report);
    try testing.expectEqual(Button.left, m.report.button.?);
    const r1 = p.button(.left, false, .{}, 40);
    try testing.expect(r1.report.button.? == .left);
    const r2 = p.button(.right, false, .{}, 50);
    try testing.expect(r2.report.button.? == .right);
    const after = p.moveBy(1, 1, .{}, 60);
    try testing.expect(after == .report);
    try testing.expectEqual(@as(?Button, null), after.report.button);
}

test "scroll accumulation: multiplier and fractional detents" {
    // Fractional detents: four 0.25 notches make one row.
    var axis = ScrollAxis.init(.{ .multiplier = 1.0, .detents_per_row = 1.0 });
    try testing.expectEqual(@as(i32, 0), axis.addDetents(0.25));
    try testing.expectEqual(@as(i32, 0), axis.addDetents(0.25));
    try testing.expectEqual(@as(i32, 0), axis.addDetents(0.25));
    try testing.expectEqual(@as(i32, 1), axis.addDetents(0.25));
    // Negative direction accumulates symmetrically.
    try testing.expectEqual(@as(i32, -1), axis.addDetents(-1.0));
    try testing.expectEqual(@as(i32, -1), axis.addDetents(-1.0));

    // Multiplier 3: one notch is 3 rows, fractional notches accumulate 0.75
    // rows each (0.75 -> 1.5 -> 1.25 -> 1.0 emits 0, 1, 1, 1).
    var multi = ScrollAxis.init(.{ .multiplier = 3.0, .detents_per_row = 1.0 });
    try testing.expectEqual(@as(i32, 3), multi.addDetents(1.0));
    try testing.expectEqual(@as(i32, 0), multi.addDetents(0.25));
    try testing.expectEqual(@as(i32, 1), multi.addDetents(0.25));
    try testing.expectEqual(@as(i32, 1), multi.addDetents(0.25));
    try testing.expectEqual(@as(i32, 1), multi.addDetents(0.25));
    try testing.expectEqual(@as(f64, 0.0), multi.accumulator);

    // detents_per_row = 2: every two notches produce one row.
    var slow = ScrollAxis.init(.{ .multiplier = 1.0, .detents_per_row = 2.0 });
    try testing.expectEqual(@as(i32, 0), slow.addDetents(1.0));
    try testing.expectEqual(@as(i32, 1), slow.addDetents(1.0));
    try testing.expectEqual(@as(i32, 0), slow.addDetents(0.5));
    try testing.expectEqual(@as(i32, 1), slow.addDetents(1.5));

    // Fractional detents accumulate without drift (binary fractions are exact):
    // 0.5 + 0.25 + 0.125 + 0.125 = 1 row.
    var fine = ScrollAxis.init(.{ .multiplier = 1.0, .detents_per_row = 1.0 });
    var total: i32 = 0;
    total += fine.addDetents(0.5);
    total += fine.addDetents(0.25);
    total += fine.addDetents(0.125);
    try testing.expectEqual(@as(i32, 0), total);
    total += fine.addDetents(0.125);
    try testing.expectEqual(@as(i32, 1), total);

    // Decimal f32 deltas that sum just below an integer still emit the row:
    // 100 * 0.03 = 3 rows and 50 * 0.01 * 2 = 1 row.
    var decimal = ScrollAxis.init(.{ .multiplier = 1.0, .detents_per_row = 1.0 });
    total = 0;
    var i: usize = 0;
    while (i < 100) : (i += 1) total += decimal.addDetents(0.03);
    try testing.expectEqual(@as(i32, 3), total);
    try testing.expectEqual(@as(f64, 0.0), decimal.accumulator);

    var decimal_fast = ScrollAxis.init(.{ .multiplier = 2.0, .detents_per_row = 1.0 });
    total = 0;
    i = 0;
    while (i < 50) : (i += 1) total += decimal_fast.addDetents(0.01);
    try testing.expectEqual(@as(i32, 1), total);
    try testing.expectEqual(@as(f64, 0.0), decimal_fast.accumulator);

    // Multiplier 1.5 with 4 notches = 6 rows.
    var fast = ScrollAxis.init(.{ .multiplier = 1.5, .detents_per_row = 1.0 });
    try testing.expectEqual(@as(i32, 6), fast.addDetents(4.0));

    // Zero multiplier emits nothing; negative/non-finite accumulate nothing.
    var off = ScrollAxis.init(.{ .multiplier = -2.0, .detents_per_row = 0.0 });
    try testing.expectEqual(@as(f32, 1.0), off.multiplier);
    try testing.expectEqual(@as(f32, 1.0), off.detents_per_row);
    off.configure(.{ .multiplier = 0.0, .detents_per_row = 1.0 });
    try testing.expectEqual(@as(i32, 0), off.addDetents(5.0));
    off.configure(.{ .multiplier = math.nan(f32), .detents_per_row = math.inf(f32) });
    try testing.expectEqual(@as(f32, 1.0), off.multiplier);
    try testing.expectEqual(@as(f32, 1.0), off.detents_per_row);
    try testing.expectEqual(@as(i32, 0), off.addDetents(math.nan(f32)));
    try testing.expectEqual(@as(i32, 0), off.addDetents(math.inf(f32)));

    // Huge inputs do not trap/overflow.
    var huge = ScrollAxis.init(.{ .multiplier = 100.0, .detents_per_row = 1.0 });
    _ = huge.addDetents(1e30);
    try testing.expect(huge.accumulator >= 0 and math.isFinite(huge.accumulator));

    // Reset drops the remainder.
    var r = ScrollAxis.init(.{});
    try testing.expectEqual(@as(i32, 0), r.addDetents(0.5));
    r.reset();
    try testing.expectEqual(@as(i32, 0), r.addDetents(0.5));
    try testing.expectEqual(@as(i32, 1), r.addDetents(0.5));
}

test "wheel local scrolling maps libinput detents to view rows" {
    var p = Pointer.init(.{ .width = 800, .height = 480, .wheel = .{ .multiplier = 1.0 } });

    // libinput +1 = wheel down -> view moves down (y = -1).
    const down = p.scroll(0, 1, .{});
    try testing.expect(down == .scroll);
    try testing.expectEqual(@as(i32, 0), down.scroll.x);
    try testing.expectEqual(@as(i32, -1), down.scroll.y);

    // libinput -1 = wheel up -> view moves up into scrollback (y = +1).
    const up = p.scroll(0, -1, .{});
    try testing.expectEqual(@as(i32, 1), up.scroll.y);

    // Fractional detents emit nothing until a whole row accumulates.
    try testing.expect(p.scroll(0, 0.25, .{}) == .none);
    try testing.expect(p.scroll(0, 0.25, .{}) == .none);
    try testing.expect(p.scroll(0, 0.25, .{}) == .none);
    const row = p.scroll(0, 0.25, .{});
    try testing.expectEqual(@as(i32, -1), row.scroll.y);

    // Multiplier 3: one notch = 3 rows.
    p.setWheelConfig(.{ .multiplier = 3.0, .detents_per_row = 1.0 });
    const fast = p.scroll(0, -1, .{});
    try testing.expectEqual(@as(i32, 3), fast.scroll.y);

    // detents_per_row 2: two notches per row.
    p.setWheelConfig(.{ .multiplier = 1.0, .detents_per_row = 2.0 });
    try testing.expect(p.scroll(0, 1, .{}) == .none);
    const slow = p.scroll(0, 1, .{});
    try testing.expectEqual(@as(i32, -1), slow.scroll.y);

    // Horizontal: positive (right) -> view right (x = +1).
    p.setWheelConfig(.{});
    const right = p.scroll(1, 0, .{});
    try testing.expectEqual(@as(i32, 1), right.scroll.x);
    try testing.expectEqual(@as(i32, 0), right.scroll.y);
    const left = p.scroll(-2, 0, .{});
    try testing.expectEqual(@as(i32, -2), left.scroll.x);

    // Combined diagonal emits both axes.
    const diag = p.scroll(1, -2, .{});
    try testing.expectEqual(@as(i32, 1), diag.scroll.x);
    try testing.expectEqual(@as(i32, 2), diag.scroll.y);

    // Non-finite values are ignored.
    try testing.expect(p.scroll(math.nan(f32), math.inf(f32), .{}) == .none);
}

test "wheel report routing vs local selection and shift override" {
    var p = Pointer.init(.{ .width = 800, .height = 480, .cell_width = 8, .cell_height = 16 });
    _ = p.moveTo(8 * 5, 16 * 4, .{}, 0);

    // No mouse mode: wheel is local even though mode is none.
    const local = p.scroll(0, 1, .{});
    try testing.expect(local == .scroll);
    try testing.expectEqual(@as(i32, -1), local.scroll.y);

    p.mouse_mode = .click;
    // Report mode: wheel goes to the app, local accumulator untouched.
    const rep_down = p.scroll(0, 1, .{ .alt = true });
    try testing.expect(rep_down == .report);
    try testing.expectEqual(MouseEventKind.wheel, rep_down.report.kind);
    try testing.expectEqual(WheelDir.down, rep_down.report.wheel.?);
    try testing.expect(rep_down.report.mods.alt);
    try expectCell(rep_down.report.cell, 5, 4);
    try testing.expectEqual(@as(f32, 0), p.wheel_v.accumulator);

    const rep_up = p.scroll(0, -1, .{});
    try testing.expectEqual(WheelDir.up, rep_up.report.wheel.?);
    const rep_right = p.scroll(1, 0, .{});
    try testing.expectEqual(WheelDir.right, rep_right.report.wheel.?);
    const rep_left = p.scroll(-1, 0, .{});
    try testing.expectEqual(WheelDir.left, rep_left.report.wheel.?);

    // Diagonal input picks the dominant axis.
    const rep_diag = p.scroll(0.25, -1.0, .{});
    try testing.expectEqual(WheelDir.up, rep_diag.report.wheel.?);
    const rep_diag2 = p.scroll(2.0, 1.0, .{});
    try testing.expectEqual(WheelDir.right, rep_diag2.report.wheel.?);

    // Zero wheel deltas produce nothing in report mode.
    try testing.expect(p.scroll(0, 0, .{}) == .none);

    // Shift override: wheel scrolls locally even while tracking is active.
    const shift_local = p.scroll(0, 1, .{ .shift = true });
    try testing.expect(shift_local == .scroll);
    try testing.expectEqual(@as(i32, -1), shift_local.scroll.y);

    // With override disabled, Shift+wheel is reported.
    p.shift_override = false;
    const shift_rep = p.scroll(0, 1, .{ .shift = true });
    try testing.expect(shift_rep == .report);
    try testing.expect(shift_rep.report.mods.shift);

    // Drag and motion modes also report wheels unless Shift overrides.
    p.shift_override = true;
    p.mouse_mode = .drag;
    try testing.expect(p.scroll(0, 1, .{}) == .report);
    p.mouse_mode = .motion;
    try testing.expect(p.scroll(0, 1, .{}) == .report);
}

test "wheel report mode accumulates fractional touchpad detents" {
    var p = Pointer.init(.{ .width = 800, .height = 480, .cell_width = 8, .cell_height = 16 });
    p.mouse_mode = .drag;

    // 20 touchpad events of 0.05 detent make one physical detent and thus one
    // SGR wheel report, not 20 notches.
    var reports: usize = 0;
    var up_reports: usize = 0;
    var i: usize = 0;
    while (i < 20) : (i += 1) {
        const action = p.scroll(0, 0.05, .{});
        if (action == .report) {
            reports += 1;
            try testing.expectEqual(WheelDir.down, action.report.wheel.?);
        } else {
            try testing.expect(action == .none);
        }
    }
    try testing.expectEqual(@as(usize, 1), reports);
    try testing.expectEqual(@as(f64, 0.0), p.report_wheel_v.accumulator);
    try testing.expectEqual(@as(f64, 0.0), p.wheel_v.accumulator);

    // Reverse direction cancels fractional accumulation rather than emitting.
    i = 0;
    while (i < 19) : (i += 1) try testing.expect(p.scroll(0, 0.05, .{}) == .none);
    try testing.expect(p.scroll(0, -0.05, .{}) == .none);
    try testing.expectEqual(@as(usize, 0), up_reports);
    // 19 positive - 1 negative = 18 net; two more positive reach one detent.
    i = 0;
    while (i < 2) : (i += 1) {
        const action = p.scroll(0, 0.05, .{});
        if (action == .report) {
            up_reports += 1;
            try testing.expectEqual(WheelDir.down, action.report.wheel.?);
        }
    }
    try testing.expectEqual(@as(usize, 1), up_reports);

    // Horizontal touchpad deltas accumulate on the horizontal axis.
    var horizontal_reports: usize = 0;
    i = 0;
    while (i < 20) : (i += 1) {
        const action = p.scroll(0.05, 0, .{});
        if (action == .report) {
            horizontal_reports += 1;
            try testing.expectEqual(WheelDir.right, action.report.wheel.?);
        }
    }
    try testing.expectEqual(@as(usize, 1), horizontal_reports);

    // Reset drops fractional report-delta state (VT switch/suspend).
    try testing.expect(p.scroll(0, 0.05, .{}) == .none);
    p.resetTransient();
    try testing.expectEqual(@as(f64, 0.0), p.report_wheel_v.accumulator);
    try testing.expect(p.scroll(0, 0.05, .{}) == .none);
}

test "selection is cleared and replaced by a new local press" {
    var p = Pointer.init(.{ .width = 800, .height = 480, .cell_width = 8, .cell_height = 16 });
    _ = p.moveTo(8 * 1, 16 * 1, .{}, 0);
    _ = p.button(.left, true, .{}, 10);
    _ = p.moveTo(8 * 3, 16 * 1, .{}, 20);
    _ = p.button(.left, false, .{}, 30);
    try testing.expectEqual(Phase.done, p.selection.phase);

    // Press again at a new cell after the multi-click window: fresh start.
    _ = p.moveTo(8 * 6, 16 * 4, .{}, 1000);
    const started = p.button(.left, true, .{}, 1000);
    try testing.expectEqual(SelectionChange.started, started.selection);
    try testing.expectEqual(Phase.dragging, p.selection.phase);
    try testing.expectEqual(Granularity.cell, p.selection.granularity);
    try expectCell(p.selection.anchor, 6, 4);
    try expectCell(p.selection.focus, 6, 4);
    try testing.expect(!p.selection.moved);

    // A second local press while still dragging restarts the selection; a
    // different cell is a fresh single click (cell granularity).
    _ = p.moveTo(8 * 2, 16 * 2, .{}, 1010);
    _ = p.button(.left, true, .{}, 1020);
    try expectCell(p.selection.anchor, 2, 2);
    try testing.expectEqual(Granularity.cell, p.selection.granularity);
    try testing.expect(!p.selection.moved);
    _ = p.button(.left, false, .{}, 1030);
}

test "selection resolve returns null when inactive" {
    const r0 = u21Row("abc");
    const lines = [_][]const u21{&r0};
    const tg = TestGrid{ .lines = &lines, .cols = 3 };
    var sel: Selection = .{};
    try testing.expectEqual(@as(?Span, null), sel.resolve(tg.grid()));
    try testing.expect(!sel.contains(tg.grid(), .{}));
    sel.begin(.{ .col = 1, .row = 0 }, .cell);
    sel.finish();
    // extend is a no-op once finished.
    sel.extend(.{ .col = 2, .row = 0 });
    try expectSpan(sel.resolve(tg.grid()), 1, 0, 1, 0);
    sel.clear();
    try testing.expectEqual(@as(?Span, null), sel.resolve(tg.grid()));
}

test "span containment" {
    const s: Span = .{ .start = .{ .col = 2, .row = 1 }, .end = .{ .col = 3, .row = 2 } };
    try testing.expect(!s.contains(.{ .col = 1, .row = 1 }));
    try testing.expect(s.contains(.{ .col = 2, .row = 1 }));
    try testing.expect(s.contains(.{ .col = 9, .row = 1 }));
    try testing.expect(s.contains(.{ .col = 0, .row = 2 }));
    try testing.expect(s.contains(.{ .col = 3, .row = 2 }));
    try testing.expect(!s.contains(.{ .col = 4, .row = 2 }));
    try testing.expect(!s.contains(.{ .col = 0, .row = 0 }));
    try testing.expect(!s.contains(.{ .col = 0, .row = 3 }));
}
