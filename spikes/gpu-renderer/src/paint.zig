//! Sink-based terminal painter: the layout/paint logic of `src/render/grid.zig`
//! refactored over a tiny `Sink` interface so the exact same code feeds either
//! the CPU `Frame` (reference / fallback / golden tests) or a GPU quad list.
//!
//! This file is a spike: in production this body should live in
//! `src/render/grid.zig` (with `grid.render` reduced to a thin wrapper around
//! `paint(..., cpuTarget.sink(), ...)`), so there is one implementation of
//! colours, rounding, wide cells, shaping and decorations.
//!
//! `GlyphCache` abstracts atlas insertion so the CPU path keeps `grid.zig`'s
//! clear-and-retry-on-AtlasFull behaviour while the GPU path can additionally
//! record which atlas rectangles became dirty for texture upload.

const std = @import("std");
const render = @import("render_bridge.zig").render;

pub const Rgb = render.color.Rgb;
pub const Rgba = render.color.Rgba;
pub const Atlas = render.atlas.Atlas;
pub const AtlasEntry = render.atlas.Atlas.Entry;
pub const GlyphMask = render.font_types.GlyphMask;
pub const GlyphKey = render.font_types.GlyphKey;
pub const Style = render.font_types.Style;
pub const Metrics = render.font_types.Metrics;
pub const Cell = render.grid.Cell;
pub const Snapshot = render.grid.Snapshot;
pub const Theme = render.grid.Theme;
pub const Cursor = render.grid.Cursor;
pub const Selection = render.grid.Selection;
pub const RenderOptions = render.grid.RenderOptions;
pub const resolveCellColors = render.grid.resolveCellColors;

// ---------------------------------------------------------------------------
// Sink + glyph cache interfaces
// ---------------------------------------------------------------------------

/// Destination for painter output. Calls arrive in final painter order
/// (backgrounds, glyphs, decorations, cursor overlay), so a GPU sink can emit
/// one ordered quad list without depth testing or separate passes.
pub const Sink = struct {
    ctx: *anyopaque,
    fill_rect_fn: *const fn (ctx: *anyopaque, x: i32, y: i32, w: i32, h: i32, rgb: Rgb) void,
    glyph_fn: *const fn (ctx: *anyopaque, atlas: *const Atlas, entry: AtlasEntry, x: i32, y: i32, rgb: Rgb) void,

    pub fn fillRect(self: Sink, x: i32, y: i32, w: i32, h: i32, rgb: Rgb) void {
        if (w <= 0 or h <= 0) return;
        self.fill_rect_fn(self.ctx, x, y, w, h, rgb);
    }

    /// `x`, `y` are the top-left of the glyph bitmap; the sink composites the
    /// atlas coverage mask in `rgb`.
    pub fn glyph(self: Sink, atlas: *const Atlas, entry: AtlasEntry, x: i32, y: i32, rgb: Rgb) void {
        if (entry.w == 0 or entry.h == 0) return;
        self.glyph_fn(self.ctx, atlas, entry, x, y, rgb);
    }
};

/// On-demand glyph insertion into the atlas. The painter frees `mask` right
/// after the call; the returned entry is only read for placement/UVs.
pub const GlyphCache = struct {
    ctx: *anyopaque,
    get_fn: *const fn (ctx: *anyopaque, key: GlyphKey, mask: GlyphMask) anyerror!?AtlasEntry,

    pub fn get(self: GlyphCache, key: GlyphKey, mask: GlyphMask) anyerror!?AtlasEntry {
        return self.get_fn(self.ctx, key, mask);
    }
};

// ---------------------------------------------------------------------------
// CPU target: Frame sink + grid.zig's cache policy (reference implementation)
// ---------------------------------------------------------------------------

pub const CpuTarget = struct {
    frame: *render.frame.Frame,
    atlas: *Atlas,

    pub fn sink(self: *CpuTarget) Sink {
        return .{ .ctx = self, .fill_rect_fn = fillRectFn, .glyph_fn = glyphFn };
    }

    pub fn cache(self: *CpuTarget) GlyphCache {
        return .{ .ctx = self, .get_fn = getEntryFn };
    }

    fn fillRectFn(ctx: *anyopaque, x: i32, y: i32, w: i32, h: i32, rgb: Rgb) void {
        const self: *CpuTarget = @ptrCast(@alignCast(ctx));
        self.frame.fillRect(x, y, w, h, rgb);
    }

    fn glyphFn(ctx: *anyopaque, atlas: *const Atlas, entry: AtlasEntry, x: i32, y: i32, rgb: Rgb) void {
        const self: *CpuTarget = @ptrCast(@alignCast(ctx));
        self.frame.blendMaskRegion(
            x,
            y,
            entry.w,
            entry.h,
            atlas.pixels,
            atlas.width,
            entry.x,
            entry.y,
            rgb,
            255,
        );
    }

    /// Same policy as `grid.cachedEntry`: look up, else insert; on AtlasFull
    /// clear once and retry; skip glyphs too large for any page.
    fn getEntryFn(ctx: *anyopaque, key: GlyphKey, mask: GlyphMask) anyerror!?AtlasEntry {
        const self: *CpuTarget = @ptrCast(@alignCast(ctx));
        if (self.atlas.lookup(key)) |entry| return entry;
        const entry = self.atlas.insert(key, mask) catch |err| switch (err) {
            error.AtlasFull => blk: {
                self.atlas.clear();
                break :blk self.atlas.insert(key, mask) catch |err2| switch (err2) {
                    error.GlyphTooLarge => return null,
                    else => return err2,
                };
            },
            error.GlyphTooLarge => return null,
            else => return err,
        };
        return entry;
    }
};

// ---------------------------------------------------------------------------
// Small helpers (identical to src/render/grid.zig)
// ---------------------------------------------------------------------------

fn roundToI32(v: f32) i32 {
    return @intFromFloat(@round(v));
}

fn cellLeft(col: u32, cell_width: f32) i32 {
    return roundToI32(@as(f32, @floatFromInt(col)) * cell_width);
}

fn cellTop(row: u32, cell_height: f32) i32 {
    return roundToI32(@as(f32, @floatFromInt(row)) * cell_height);
}

fn clampI32(v: i32, lo: i32, hi: i32) i32 {
    if (hi < lo) return lo;
    return @min(@max(v, lo), hi);
}

fn cellIndex(cols: u32, row: u32, col: u32) usize {
    return @as(usize, row) * @as(usize, cols) + @as(usize, col);
}

fn rasterizeImpl(
    allocator: std.mem.Allocator,
    font: anytype,
    style: Style,
    glyph_id: u32,
    fallback_cp: u21,
) !struct { key: GlyphKey, mask: GlyphMask } {
    const FontType = @TypeOf(font.*);
    if (comptime @hasDecl(FontType, "rasterizeGlyphId")) {
        if (glyph_id != 0) {
            const mask = try font.rasterizeGlyphId(allocator, glyph_id, style);
            return .{ .key = GlyphKey.forGlyphId(glyph_id, style), .mask = mask };
        }
    }
    const mask = try font.rasterizeGlyph(allocator, fallback_cp, style);
    return .{ .key = GlyphKey.forCodepoint(fallback_cp, style), .mask = mask };
}

fn drawDecorations(
    sink: Sink,
    x0: i32,
    x1: i32,
    line_top: i32,
    line_bottom: i32,
    baseline_y: i32,
    m: Metrics,
    rgb: Rgb,
    underline: bool,
    strike: bool,
) void {
    const cell_h = line_bottom - line_top;
    if (cell_h <= 0 or x1 <= x0) return;
    if (underline) {
        const th: i32 = @min(cell_h, @max(1, roundToI32(m.underline_thickness)));
        const y = clampI32(baseline_y + roundToI32(m.underline_position) - @divFloor(th, 2), line_top, line_bottom - th);
        sink.fillRect(x0, y, x1 - x0, th, rgb);
    }
    if (strike) {
        const th: i32 = @min(cell_h, @max(1, roundToI32(m.strike_thickness)));
        const y = clampI32(baseline_y + roundToI32(m.strike_position) - @divFloor(th, 2), line_top, line_bottom - th);
        sink.fillRect(x0, y, x1 - x0, th, rgb);
    }
}

// ---------------------------------------------------------------------------
// Painter
// ---------------------------------------------------------------------------

/// Paint `snapshot` through `sink`. Mirrors `grid.render` call-for-call.
pub fn paint(
    sink: Sink,
    cache: GlyphCache,
    atlas: *const Atlas,
    snapshot: *const Snapshot,
    font: anytype,
    options: RenderOptions,
) !void {
    comptime {
        if (!@hasDecl(@TypeOf(font.*), "rasterizeGlyph")) @compileError("font must declare rasterizeGlyph");
    }
    const m = font.metrics;
    const cols = snapshot.cols;
    const rows = snapshot.rows;
    if (cols == 0 or rows == 0) return;
    if (snapshot.cells.len < @as(usize, cols) * @as(usize, rows)) return error.InvalidSnapshot;
    if (!(m.cell_width > 0 and m.cell_height > 0)) return error.InvalidMetrics;

    const theme = options.theme;

    // Clear the area the grid will occupy.
    sink.fillRect(0, 0, cellLeft(cols, m.cell_width), cellTop(rows, m.cell_height), theme.background);

    const block_cursor: ?Cursor = blk: {
        const cur = options.cursor orelse break :blk null;
        if (!cur.visible or cur.style != .block) break :blk null;
        if (cur.row >= rows or cur.col >= cols) break :blk null;
        break :blk cur;
    };

    for (0..rows) |ry| {
        const row: u32 = @intCast(ry);
        const line_top = cellTop(row, m.cell_height);
        const line_bottom = cellTop(row + 1, m.cell_height);
        const baseline_y = line_top + roundToI32(m.ascent);

        // Pass 1: backgrounds (and block-cursor / selection backgrounds).
        var col: u32 = 0;
        while (col < cols) {
            const cell = snapshot.cells[cellIndex(cols, row, col)];
            if (cell.width == 0) {
                col += 1;
                continue;
            }
            const span: u32 = @min(if (cell.width >= 2) @as(u32, 2) else 1, cols - col);
            const rc = resolveCellColors(cell, theme, row, col, cols, options.selection, block_cursor);
            if (!rc.bg.eql(theme.background)) {
                const x0 = cellLeft(col, m.cell_width);
                const x1 = cellLeft(col + span, m.cell_width);
                sink.fillRect(x0, line_top, x1 - x0, line_bottom - line_top, rc.bg);
            }
            col += span;
        }

        // Pass 2: shape and draw runs of same-style drawable cells.
        col = 0;
        while (col < cols) {
            const cell = snapshot.cells[cellIndex(cols, row, col)];
            if (cell.width == 0) {
                col += 1;
                continue;
            }
            const style = cell.style();
            const start_col = col;
            var end_col = col;
            while (end_col < cols) {
                const c = snapshot.cells[cellIndex(cols, row, end_col)];
                if (c.width == 0 or !c.style().eql(style)) break;
                const span: u32 = @min(if (c.width >= 2) @as(u32, 2) else 1, cols - end_col);
                end_col += span;
            }
            try paintRun(
                sink,
                cache,
                atlas,
                snapshot,
                font,
                start_col,
                end_col,
                row,
                style,
                line_top,
                line_bottom,
                baseline_y,
                options,
                block_cursor,
            );
            col = end_col;
        }
    }

    if (options.cursor) |cur| {
        drawCursorOverlay(sink, snapshot, m, theme, cur);
    }
}

const RunCell = struct {
    col: u32,
    width: u8,
    cp: u21,
    byte_offset: u32,
};

fn paintRun(
    sink: Sink,
    cache: GlyphCache,
    atlas: *const Atlas,
    snapshot: *const Snapshot,
    font: anytype,
    start_col: u32,
    end_col: u32,
    row: u32,
    style: Style,
    line_top: i32,
    line_bottom: i32,
    baseline_y: i32,
    options: RenderOptions,
    block_cursor: ?Cursor,
) !void {
    const allocator = atlas.allocator;
    const cols = snapshot.cols;
    const m = font.metrics;
    const max_cells: usize = @intCast(end_col - start_col);
    if (max_cells == 0) return;

    const run = try allocator.alloc(RunCell, max_cells);
    defer allocator.free(run);
    const text_buf = try allocator.alloc(u8, max_cells * 4);
    defer allocator.free(text_buf);

    var run_count: usize = 0;
    var text_len: usize = 0;
    var c: u32 = start_col;
    while (c < end_col) {
        const cell = snapshot.cells[cellIndex(cols, row, c)];
        const cp: u21 = if (cell.codepoint == 0) ' ' else cell.codepoint;
        run[run_count] = .{ .col = c, .width = cell.width, .cp = cp, .byte_offset = @intCast(text_len) };
        run_count += 1;
        const n = std.unicode.utf8Encode(cp, text_buf[text_len..][0..4]) catch blk: {
            text_buf[text_len] = '?';
            break :blk 1;
        };
        text_len += n;
        c += @min(if (cell.width >= 2) @as(u32, 2) else 1, end_col - c);
    }
    const text = text_buf[0..text_len];
    const run_cells = run[0..run_count];
    const theme = options.theme;
    const selection = options.selection;

    const FontType = @TypeOf(font.*);
    const has_shaping_decls = @hasDecl(FontType, "shapeRun") and @hasDecl(FontType, "rasterizeGlyphId");
    const bitmap_fallback_active = if (comptime @hasField(FontType, "using_bitmap_fallback"))
        font.using_bitmap_fallback
    else
        false;

    if (has_shaping_decls and !bitmap_fallback_active) {
        var shaped: render.font_types.ShapedList = .empty;
        defer shaped.deinit(allocator);
        try font.shapeRun(allocator, text, style, &shaped);

        var gi: usize = 0;
        while (gi < shaped.items.len) {
            const cluster = shaped.items[gi].cluster;
            var r: usize = 0;
            while (r + 1 < run_count and run_cells[r + 1].byte_offset <= cluster) r += 1;
            var gj = gi + 1;
            while (gj < shaped.items.len and shaped.items[gj].cluster == cluster) gj += 1;
            var r2: usize = r + 1;
            if (gj < shaped.items.len) {
                const next_cluster = shaped.items[gj].cluster;
                while (r2 < run_count and run_cells[r2].byte_offset < next_cluster) r2 += 1;
            } else {
                r2 = run_count;
            }
            if (r2 <= r) r2 = r + 1;

            const first = run_cells[r];
            const last = run_cells[r2 - 1];
            const last_end_col: u32 = @min(last.col + @as(u32, if (last.width >= 2) 2 else 1), cols);
            const base_x = cellLeft(first.col, m.cell_width);
            const span_w = cellLeft(last_end_col, m.cell_width) - base_x;

            var total_advance: f32 = 0;
            for (shaped.items[gi..gj]) |g| total_advance += g.advance;
            const center = roundToI32((@as(f32, @floatFromInt(span_w)) - total_advance) * 0.5);
            const origin_x = base_x + center;

            const cell = snapshot.cells[cellIndex(cols, row, first.col)];
            if (!cell.attrs.hidden) {
                const fg = resolveCellColors(cell, theme, row, first.col, cols, selection, block_cursor).fg;

                var pen: f32 = 0;
                for (shaped.items[gi..gj]) |g| {
                    const pen_x = origin_x + roundToI32(pen + g.x_offset);
                    const pen_y = baseline_y + roundToI32(g.y_offset);
                    // Cache-first: only rasterize on an atlas miss. This is the
                    // difference between ~0.15 ms and ~15 ms per frame with the
                    // native font (FreeType + fallback-face lookup per glyph).
                    const key = if (g.glyph_id != 0)
                        GlyphKey.forGlyphId(g.glyph_id, style)
                    else
                        GlyphKey.forCodepoint(first.cp, style);
                    if (atlas.lookup(key)) |entry| {
                        sink.glyph(
                            atlas,
                            entry,
                            pen_x + @as(i32, entry.left),
                            pen_y - @as(i32, entry.top),
                            fg,
                        );
                    } else {
                        var lookup = try rasterizeImpl(allocator, font, style, g.glyph_id, first.cp);
                        defer lookup.mask.deinit(allocator);
                        if (!lookup.mask.isEmpty()) {
                            if (try cache.get(lookup.key, lookup.mask)) |entry| {
                                sink.glyph(
                                    atlas,
                                    entry,
                                    pen_x + @as(i32, entry.left),
                                    pen_y - @as(i32, entry.top),
                                    fg,
                                );
                            }
                        }
                    }
                    pen += g.advance;
                }
            }
            gi = gj;
        }
    } else {
        for (run_cells) |rc| {
            const cp = rc.cp;
            if (cp == ' ' or cp < 0x20) continue;
            const cell = snapshot.cells[cellIndex(cols, row, rc.col)];
            if (cell.attrs.hidden) continue;
            const fg = resolveCellColors(cell, theme, row, rc.col, cols, selection, block_cursor).fg;
            const span: u32 = @min(if (rc.width >= 2) @as(u32, 2) else 1, cols - rc.col);
            const base_x = cellLeft(rc.col, m.cell_width);
            const span_w = cellLeft(rc.col + span, m.cell_width) - base_x;

            const key = GlyphKey.forCodepoint(cp, style);
            if (atlas.lookup(key)) |entry| {
                const center = roundToI32((@as(f32, @floatFromInt(span_w)) - entry.advance) * 0.5);
                sink.glyph(
                    atlas,
                    entry,
                    base_x + center + @as(i32, entry.left),
                    baseline_y - @as(i32, entry.top),
                    fg,
                );
            } else {
                var lookup = try rasterizeImpl(allocator, font, style, 0, cp);
                defer lookup.mask.deinit(allocator);
                if (lookup.mask.isEmpty()) continue;
                // Centre the glyph's advance box inside the cell span.
                const center = roundToI32((@as(f32, @floatFromInt(span_w)) - lookup.mask.advance) * 0.5);
                const entry = (try cache.get(lookup.key, lookup.mask)) orelse continue;
                sink.glyph(
                    atlas,
                    entry,
                    base_x + center + @as(i32, entry.left),
                    baseline_y - @as(i32, entry.top),
                    fg,
                );
            }
        }
    }

    // Decorations are drawn per cell (after glyphs) so they span full cells.
    for (run_cells) |rc| {
        const cell = snapshot.cells[cellIndex(cols, row, rc.col)];
        if (cell.attrs.hidden) continue;
        if (!cell.attrs.underline and !cell.attrs.strike) continue;
        const span: u32 = @min(if (rc.width >= 2) @as(u32, 2) else 1, cols - rc.col);
        const x0 = cellLeft(rc.col, m.cell_width);
        const x1 = cellLeft(rc.col + span, m.cell_width);
        const fg = resolveCellColors(cell, theme, row, rc.col, cols, selection, block_cursor).fg;
        drawDecorations(sink, x0, x1, line_top, line_bottom, baseline_y, m, fg, cell.attrs.underline, cell.attrs.strike);
    }
}

fn drawCursorOverlay(sink: Sink, snapshot: *const Snapshot, m: Metrics, theme: *const Theme, cursor: Cursor) void {
    if (!cursor.visible) return;
    if (cursor.row >= snapshot.rows or cursor.col >= snapshot.cols) return;
    if (cursor.style == .block) return; // handled during colour resolution

    const cols = snapshot.cols;
    var lead_col = cursor.col;
    var span: u32 = 1;
    const cell = snapshot.cells[cellIndex(cols, cursor.row, cursor.col)];
    if (cell.width == 0 and cursor.col > 0) {
        const prev = snapshot.cells[cellIndex(cols, cursor.row, cursor.col - 1)];
        if (prev.width >= 2) {
            lead_col = cursor.col - 1;
            span = 2;
        }
    } else if (cell.width >= 2) {
        span = 2;
    }
    span = @min(span, cols - lead_col);

    const x0 = cellLeft(lead_col, m.cell_width);
    const x1 = cellLeft(lead_col + span, m.cell_width);
    const y0 = cellTop(cursor.row, m.cell_height);
    const y1 = cellTop(cursor.row + 1, m.cell_height);
    const w = x1 - x0;
    const h = y1 - y0;
    if (w <= 0 or h <= 0) return;

    const cur_rgb = theme.resolve(cursor.color orelse .default, theme.cursor);
    switch (cursor.style) {
        .block => unreachable,
        .bar => {
            const bar_w = @min(w, @max(1, roundToI32(m.cell_width / 8.0)));
            sink.fillRect(x0, y0, bar_w, h, cur_rgb);
        },
        .underline => {
            const thick = @min(h, @max(2, roundToI32(m.cell_height * 0.1)));
            sink.fillRect(x0, y1 - thick, w, thick, cur_rgb);
        },
    }
}
