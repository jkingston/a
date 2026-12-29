//! Native font backend for the terminal renderer:
//!   * fontconfig  — family/style matching (default `CaskaydiaMono NFM`)
//!   * FreeType    — face loading, glyph rasterization to 8-bit coverage
//!   * HarfBuzz    — UTF-8 run shaping (kerning, ligatures, clusters)
//!
//! Linux (Arch) and macOS (Homebrew) are supported through `@cImport`; no C
//! source files are needed. Build/link requirements are documented in
//! `NOTES.md`. Import this module only from build targets that link the
//! libraries; pure-Zig modules (`color`, `frame`, `atlas`, `grid`,
//! `fallback_font`) never import it.
//!
//! `Font` implements the same duck-typed interface as
//! `fallback_font.FallbackFont` (`metrics` field + `rasterizeGlyph`), plus the
//! optional sharp/shaped methods (`rasterizeGlyphId`, `shapeRun`) that make
//! `grid.render` use shaping and glyph-id atlas keys.
//!
//! If fontconfig/FreeType cannot be initialised, or no usable face can be
//! opened, `Font.init` transparently degrades to the built-in 5x7 bitmap font
//! (`using_bitmap_fallback == true`) instead of failing. If the requested
//! family is missing, fontconfig substitutes (or `Config.fallback_families`
//! are tried) and `requested_family_found` is false.

const std = @import("std");
const font_types = @import("font_types.zig");
const fallback_font = @import("fallback_font.zig");

// Zig 0.17 removed the `@cImport` builtin; the identical C declarations are
// produced by the build system's translate-c step from `c_fonts.h` (which only
// contains #includes of the system headers) and imported as the `c_fonts`
// module. See `build.zig` in this directory and `NOTES.md` for the build.zig
// snippet to wire it into the root project.
const c = @import("c_fonts");

pub const Style = font_types.Style;
pub const Metrics = font_types.Metrics;
pub const GlyphMask = font_types.GlyphMask;
pub const ShapedGlyph = font_types.ShapedGlyph;
pub const ShapedList = font_types.ShapedList;
pub const Config = font_types.Config;

pub const max_fallback_faces = 8;

const FaceSlot = struct {
    ft_face: c.FT_Face,
    hb_font: ?*c.hb_font_t,

    fn destroy(self: *FaceSlot) void {
        if (self.hb_font) |hb| c.hb_font_destroy(hb);
        if (self.ft_face != null) _ = c.FT_Done_Face(self.ft_face);
        self.* = undefined;
    }
};

const OpenedFace = struct {
    slot: FaceSlot,
    family_matched: bool,
};

pub const Font = struct {
    allocator: std.mem.Allocator,
    metrics: Metrics,
    config: Config,
    /// True when the 5x7 bitmap font is serving all requests (no system fonts).
    using_bitmap_fallback: bool = true,
    /// True when the requested `Config.family` was actually matched by
    /// fontconfig for the regular face (false for substitutes/fallbacks).
    requested_family_found: bool = false,
    /// FreeType library handle; null in bitmap-fallback mode.
    library: c.FT_Library = null,
    /// Regular, bold, italic, bold-italic (indexed by `Style.index`).
    primary: [Style.count]?FaceSlot = @splat(null),
    /// Extra faces opened on demand for codepoints missing from the primary
    /// faces (CJK, symbols, emoji outlines, ...).
    fallback_faces: std.ArrayListUnmanaged(FaceSlot) = .empty,
    bitmap: fallback_font.FallbackFont = .init(),

    /// Initialise the native backend. Never fails because fonts are missing:
    /// on any fontconfig/FreeType failure it returns a bitmap-fallback `Font`
    /// (`using_bitmap_fallback == true`). Only allocator failures propagate.
    pub fn init(allocator: std.mem.Allocator, config: Config) !Font {
        var font: Font = .{
            .allocator = allocator,
            .metrics = fallback_font.default_metrics,
            .config = config,
            .bitmap = fallback_font.FallbackFont.init(),
        };
        if (!config.use_system_fonts) return font;
        if (!(config.size_px >= 1.0 and config.size_px <= 512.0)) return font;

        if (c.FcInit() == 0) return font;

        var library: c.FT_Library = null;
        if (c.FT_Init_FreeType(&library) != 0 or library == null) return font;
        font.library = library;
        errdefer {
            font.deinitPartial();
        }

        // Load the regular face first; it decides whether the backend is usable.
        const regular = openPrimaryFace(library, allocator, &config, .{}) orelse {
            font.deinitPartial();
            return .{
                .allocator = allocator,
                .metrics = fallback_font.default_metrics,
                .config = config,
                .bitmap = fallback_font.FallbackFont.init(),
            };
        };
        font.primary[0] = regular.slot;
        font.requested_family_found = regular.family_matched;
        font.using_bitmap_fallback = false;
        font.metrics = computeMetrics(regular.slot.ft_face, &config);

        // Bold / italic / bold-italic are best effort; missing variants fall
        // back to the regular face in `faceFor`.
        inline for (1..Style.count) |i| {
            const st = Style.fromIndex(i);
            if (openPrimaryFace(library, allocator, &config, st)) |opened| {
                font.primary[i] = opened.slot;
            }
        }
        return font;
    }

    pub fn deinit(self: *Font) void {
        for (&self.primary) |*slot| {
            if (slot.*) |*s| s.destroy();
            slot.* = null;
        }
        for (self.fallback_faces.items) |*slot| slot.destroy();
        self.fallback_faces.deinit(self.allocator);
        if (self.library) |lib| _ = c.FT_Done_FreeType(lib);
        self.* = undefined;
    }

    fn deinitPartial(self: *Font) void {
        for (&self.primary) |*slot| {
            if (slot.*) |*s| s.destroy();
            slot.* = null;
        }
        for (self.fallback_faces.items) |*slot| slot.destroy();
        self.fallback_faces.deinit(self.allocator);
        self.fallback_faces = .empty;
        if (self.library) |lib| _ = c.FT_Done_FreeType(lib);
        self.library = null;
    }

    /// A face for `style`, preferring the exact variant and falling back to
    /// regular (then any other loaded primary face).
    fn faceFor(self: *const Font, style: Style) ?*const FaceSlot {
        const exact = style.index();
        if (self.primary[exact]) |*slot| return slot;
        if (self.primary[0]) |*slot| return slot;
        inline for (0..Style.count) |i| {
            if (self.primary[i]) |*slot| return slot;
        }
        return null;
    }

    fn loadFlags(self: *const Font) c.FT_Int32 {
        return if (self.config.hinting) c.FT_LOAD_DEFAULT else c.FT_LOAD_NO_HINTING;
    }

    /// Rasterize a backend glyph id with the primary face for `style`.
    pub fn rasterizeGlyphId(self: *Font, allocator: std.mem.Allocator, glyph_id: u32, style: Style) !GlyphMask {
        if (self.using_bitmap_fallback or self.library == null) {
            return self.bitmap.rasterizeGlyph(allocator, '?', style);
        }
        const slot = self.faceFor(style) orelse return self.bitmap.rasterizeGlyph(allocator, '?', style);
        return renderGlyph(allocator, slot.ft_face, glyph_id, self.loadFlags());
    }

    /// Rasterize a Unicode codepoint. Order: primary face, on-demand fontconfig
    /// fallback faces covering `codepoint`, then the built-in 5x7 replacement
    /// glyph. Spaces/control characters return an empty advancing mask.
    pub fn rasterizeGlyph(self: *Font, allocator: std.mem.Allocator, codepoint: u21, style: Style) !GlyphMask {
        if (self.using_bitmap_fallback or self.library == null) {
            return self.bitmap.rasterizeGlyph(allocator, codepoint, style);
        }
        if (codepoint == 0 or codepoint == ' ' or codepoint < 0x20 or codepoint == 0x7F) {
            return .{
                .width = 0,
                .height = 0,
                .left = 0,
                .top = 0,
                .advance = self.metrics.cell_width,
            };
        }
        const slot = self.faceFor(style) orelse return self.bitmap.rasterizeGlyph(allocator, codepoint, style);
        const gid = c.FT_Get_Char_Index(slot.ft_face, codepoint);
        if (gid != 0) return renderGlyph(allocator, slot.ft_face, gid, self.loadFlags());

        if (self.fallbackSlotFor(codepoint, style)) |fb| {
            const fgid = c.FT_Get_Char_Index(fb.ft_face, codepoint);
            if (fgid != 0) return renderGlyph(allocator, fb.ft_face, fgid, self.loadFlags());
        }
        // Still missing everywhere: built-in 5x7 '?' placeholder.
        return self.bitmap.rasterizeGlyph(allocator, codepoint, style);
    }

    /// Shape a UTF-8 run with HarfBuzz. Appends glyphs (with byte-offset
    /// clusters and pixel advances) to `out`; `out` is not cleared first.
    pub fn shapeRun(
        self: *Font,
        allocator: std.mem.Allocator,
        text: []const u8,
        style: Style,
        out: *ShapedList,
    ) !void {
        if (text.len == 0) return;
        if (self.using_bitmap_fallback or self.library == null) return error.BitmapFontHasNoShaping;
        const slot = self.faceFor(style) orelse return error.NoUsableFace;
        const hb_font = slot.hb_font orelse return error.NoUsableFace;

        const buf = c.hb_buffer_create() orelse return error.OutOfMemory;
        defer c.hb_buffer_destroy(buf);
        c.hb_buffer_add_utf8(buf, text.ptr, @intCast(text.len), 0, @intCast(text.len));
        c.hb_buffer_set_direction(buf, c.HB_DIRECTION_LTR);
        c.hb_buffer_guess_segment_properties(buf);

        if (self.config.ligatures) {
            c.hb_shape(hb_font, buf, null, 0);
        } else {
            var features: [4]c.hb_feature_t = undefined;
            var feature_count: usize = 0;
            const disable = [_][*:0]const u8{ "liga=0", "clig=0", "calt=0", "dlig=0" };
            for (disable) |spec| {
                if (c.hb_feature_from_string(spec, -1, &features[feature_count]) != 0) {
                    feature_count += 1;
                }
            }
            c.hb_shape(hb_font, buf, &features, @intCast(feature_count));
        }

        var count: c_uint = 0;
        const infos = c.hb_buffer_get_glyph_infos(buf, &count);
        const positions = c.hb_buffer_get_glyph_positions(buf, &count);
        if (count > 0 and (infos == null or positions == null)) return error.ShapingFailed;

        try out.ensureUnusedCapacity(allocator, count);
        for (0..count) |i| {
            const info = infos[i];
            const pos = positions[i];
            out.appendAssumeCapacity(.{
                .glyph_id = @intCast(info.codepoint),
                .cluster = @intCast(info.cluster),
                .advance = @as(f32, @floatFromInt(pos.x_advance)) / 64.0,
                .x_offset = @as(f32, @floatFromInt(pos.x_offset)) / 64.0,
                .y_offset = @as(f32, @floatFromInt(pos.y_offset)) / 64.0,
            });
        }
    }

    /// Find (or open and cache) a fallback face containing `codepoint`.
    /// Returns a pointer into `fallback_faces`; only valid until the next call.
    fn fallbackSlotFor(self: *Font, codepoint: u21, style: Style) ?*FaceSlot {
        for (self.fallback_faces.items) |*slot| {
            if (c.FT_Get_Char_Index(slot.ft_face, codepoint) != 0) return slot;
        }
        if (self.library == null) return null;
        if (self.fallback_faces.items.len >= max_fallback_faces) return null;

        // Try configured fallback families, then generic monospace, requiring
        // that the opened face actually covers the codepoint.
        var opened: ?FaceSlot = null;
        for (self.config.fallback_families) |family| {
            if (openCharsetFace(self.library, self.allocator, &self.config, style, family, codepoint)) |slot| {
                opened = slot;
                break;
            }
        }
        if (opened == null) {
            opened = openCharsetFace(self.library, self.allocator, &self.config, style, "monospace", codepoint);
        }
        const slot = opened orelse return null;
        self.fallback_faces.append(self.allocator, slot) catch {
            var s = slot;
            s.destroy();
            return null;
        };
        return &self.fallback_faces.items[self.fallback_faces.items.len - 1];
    }
};

// ---------------------------------------------------------------------------
// fontconfig + FreeType face opening
// ---------------------------------------------------------------------------

fn toFcString(slice: []const u8, allocator: std.mem.Allocator) ?[:0]u8 {
    return allocator.dupeSentinel(u8, slice, 0) catch null;
}

fn patternContainsFamily(match: *c.FcPattern, family: []const u8) bool {
    var i: c_int = 0;
    while (true) : (i += 1) {
        var fam: [*c]c.FcChar8 = null;
        if (c.FcPatternGetString(match, c.FC_FAMILY, i, &fam) != c.FcResultMatch) break;
        if (fam == null) break;
        const s = std.mem.span(@as([*:0]const u8, @ptrCast(fam)));
        if (std.ascii.eqlIgnoreCase(s, family)) return true;
    }
    return false;
}

/// Map `config.weight` (CSS 100..900) plus the cell's bold attribute to a
/// fontconfig weight constant. Bold cells request at least weight 700 so they
/// stay distinct from a heavier base weight. Values are the numeric FC_WEIGHT_*
/// constants (fontconfig's scale is not linear in CSS weight).
pub fn fontWeightToFc(base_weight: u16, bold: bool) c_int {
    const clamped: u16 = @min(@max(base_weight, 100), 900);
    const css: u16 = if (bold) @max(clamped, 700) else clamped;
    if (css < 150) return 0; // FC_WEIGHT_THIN
    if (css < 250) return 40; // FC_WEIGHT_EXTRALIGHT
    if (css < 350) return 50; // FC_WEIGHT_LIGHT
    if (css < 450) return 80; // FC_WEIGHT_REGULAR
    if (css < 550) return 100; // FC_WEIGHT_MEDIUM
    if (css < 650) return 180; // FC_WEIGHT_DEMIBOLD
    if (css < 750) return 200; // FC_WEIGHT_BOLD
    if (css < 850) return 205; // FC_WEIGHT_EXTRABOLD
    return 210; // FC_WEIGHT_BLACK
}

/// Match `family` + `style` through fontconfig, open the file with FreeType at
/// `config.size_px`, and attach a HarfBuzz font. When `charset_cp` is non-null
/// the pattern asks for a face covering that codepoint (fallback lookup).
fn openPatternFace(
    library: c.FT_Library,
    allocator: std.mem.Allocator,
    family: []const u8,
    style: Style,
    config: *const Config,
    charset_cp: ?u21,
) ?OpenedFace {
    if (library == null) return null;
    const pat = c.FcPatternCreate() orelse return null;
    defer c.FcPatternDestroy(pat);

    const fam_z = toFcString(family, allocator) orelse return null;
    defer allocator.free(fam_z);
    _ = c.FcPatternAddString(pat, c.FC_FAMILY, fam_z.ptr);
    _ = c.FcPatternAddDouble(pat, c.FC_PIXEL_SIZE, @floatCast(config.size_px));
    const weight: c_int = fontWeightToFc(config.weight, style.bold);
    const slant: c_int = if (style.italic) @intCast(c.FC_SLANT_ITALIC) else @intCast(c.FC_SLANT_ROMAN);
    _ = c.FcPatternAddInteger(pat, c.FC_WEIGHT, weight);
    _ = c.FcPatternAddInteger(pat, c.FC_SLANT, slant);

    var charset: ?*c.FcCharSet = null;
    defer if (charset != null) c.FcCharSetDestroy(charset);
    if (charset_cp) |cp| {
        charset = c.FcCharSetCreate() orelse return null;
        if (c.FcCharSetAddChar(charset, @intCast(cp)) == 0) return null;
        _ = c.FcPatternAddCharSet(pat, c.FC_CHARSET, charset);
    }

    _ = c.FcConfigSubstitute(null, pat, c.FcMatchPattern);
    c.FcDefaultSubstitute(pat);

    var result: c.FcResult = c.FcResultMatch;
    const match = c.FcFontMatch(null, pat, &result) orelse return null;
    defer c.FcPatternDestroy(match);
    if (result != c.FcResultMatch) return null;

    var file: [*c]c.FcChar8 = null;
    if (c.FcPatternGetString(match, c.FC_FILE, 0, &file) != c.FcResultMatch or file == null) return null;
    var face_index: c_int = 0;
    _ = c.FcPatternGetInteger(match, c.FC_INDEX, 0, &face_index);

    const matched_family = if (charset_cp == null) patternContainsFamily(match, family) else false;

    var ft_face: c.FT_Face = null;
    if (c.FT_New_Face(library, @ptrCast(file), @intCast(face_index), &ft_face) != 0 or ft_face == null) return null;
    const char_size: c.FT_F26Dot6 = @intFromFloat(@round(config.size_px * 64.0));
    if (c.FT_Set_Char_Size(ft_face, 0, char_size, 72, 72) != 0) {
        _ = c.FT_Done_Face(ft_face);
        return null;
    }
    const hb_font = c.hb_ft_font_create_referenced(ft_face) orelse {
        _ = c.FT_Done_Face(ft_face);
        return null;
    };
    c.hb_ft_font_set_load_flags(hb_font, if (config.hinting) c.FT_LOAD_DEFAULT else c.FT_LOAD_NO_HINTING);
    return .{
        .slot = .{ .ft_face = ft_face, .hb_font = hb_font },
        .family_matched = matched_family,
    };
}

/// Open the best primary face for `style`: requested family first, then any
/// configured fallback family, then `monospace`, then fontconfig's substitute.
fn openPrimaryFace(
    library: c.FT_Library,
    allocator: std.mem.Allocator,
    config: *const Config,
    style: Style,
) ?OpenedFace {
    var substitute: ?OpenedFace = null;
    defer if (substitute) |*sub| {
        var s = sub.slot;
        s.destroy();
    };

    // 1. Requested family.
    if (openPatternFace(library, allocator, config.family, style, config, null)) |opened| {
        if (opened.family_matched) return opened;
        substitute = opened;
    }
    // 2. Configured fallback families (only accept real family matches). These
    // are substitutes for the requested family, so `family_matched` is false.
    for (config.fallback_families) |family| {
        if (openPatternFace(library, allocator, family, style, config, null)) |opened| {
            if (opened.family_matched) {
                var result = opened;
                result.family_matched = false;
                return result;
            }
            var s = opened.slot;
            s.destroy();
        }
    }
    // 3. Generic monospace.
    if (openPatternFace(library, allocator, "monospace", style, config, null)) |opened| {
        if (opened.family_matched) {
            var result = opened;
            result.family_matched = false;
            return result;
        }
        var s = opened.slot;
        s.destroy();
    }
    // 4. Whatever fontconfig substituted for the requested family.
    if (substitute) |sub| {
        substitute = null; // ownership moves to the caller
        var result = sub;
        result.family_matched = false;
        return result;
    }
    return null;
}

/// Find a face for `family` (or any font, via fontconfig's sorting) that
/// actually contains `codepoint`. Returns null when the match lacks it.
fn openCharsetFace(
    library: c.FT_Library,
    allocator: std.mem.Allocator,
    config: *const Config,
    style: Style,
    family: []const u8,
    codepoint: u21,
) ?FaceSlot {
    const opened = openPatternFace(library, allocator, family, style, config, codepoint) orelse return null;
    var slot = opened.slot;
    if (c.FT_Get_Char_Index(slot.ft_face, codepoint) == 0) {
        slot.destroy();
        return null;
    }
    return slot;
}

// ---------------------------------------------------------------------------
// Metrics and glyph rendering
// ---------------------------------------------------------------------------

fn measureAdvance(ft_face: c.FT_Face, codepoint: u21, load_flags: c.FT_Int32) ?f32 {
    const gid = c.FT_Get_Char_Index(ft_face, codepoint);
    if (gid == 0) return null;
    if (c.FT_Load_Glyph(ft_face, gid, load_flags) != 0) return null;
    const advance = ft_face.*.glyph.*.advance.x;
    if (advance <= 0) return null;
    return @as(f32, @floatFromInt(advance)) / 64.0;
}

fn computeMetrics(ft_face: c.FT_Face, config: *const Config) Metrics {
    const load_flags: c.FT_Int32 = if (config.hinting) c.FT_LOAD_DEFAULT else c.FT_LOAD_NO_HINTING;
    const size = ft_face.*.size;
    const sm = size.*.metrics;

    const ascent = @as(f32, @floatFromInt(sm.ascender)) / 64.0;
    const descent = -@as(f32, @floatFromInt(sm.descender)) / 64.0;
    const natural_height = @as(f32, @floatFromInt(sm.height)) / 64.0;
    const scale = @max(0.5, config.line_height_scale);
    // Ceil so ascent + descent always fit inside one row (FreeType's scaled
    // height can round below ascender - descender by a fraction of a pixel).
    const cell_height = @max(@as(f32, 1.0), @ceil(@max(natural_height, ascent + descent) * scale));

    // Monospace cell width from a representative glyph; fall back to space and
    // then to the face's maximum advance.
    const cell_width = measureAdvance(ft_face, 'M', load_flags) orelse
        measureAdvance(ft_face, '0', load_flags) orelse
        measureAdvance(ft_face, ' ', load_flags) orelse
        @max(@as(f32, 1.0), @as(f32, @floatFromInt(sm.max_advance)) / 64.0);

    // Font-wide underline metrics are in font units; scale to pixels at size_px.
    const upem: f32 = if (ft_face.*.units_per_EM != 0) @floatFromInt(ft_face.*.units_per_EM) else 1000.0;
    const unit_scale = config.size_px / upem;
    // FreeType's underline_position is negative below the baseline; Metrics
    // uses positive = below the baseline.
    const underline_position = @max(@as(f32, 1.0), -@as(f32, @floatFromInt(ft_face.*.underline_position)) * unit_scale);
    const underline_thickness = @max(@as(f32, 1.0), @as(f32, @floatFromInt(ft_face.*.underline_thickness)) * unit_scale);
    // No strikeout metrics in FT_FaceRec: place it ~28% of the em above the
    // baseline (roughly mid x-height).
    const strike_position = -@max(@as(f32, 1.0), config.size_px * 0.28);
    const strike_thickness = underline_thickness;

    return .{
        .ascent = ascent,
        .descent = descent,
        .line_height = cell_height,
        .cell_width = cell_width,
        .cell_height = cell_height,
        .underline_position = underline_position,
        .underline_thickness = underline_thickness,
        .strike_position = strike_position,
        .strike_thickness = strike_thickness,
    };
}

fn renderGlyph(
    allocator: std.mem.Allocator,
    ft_face: c.FT_Face,
    glyph_id: u32,
    load_flags: c.FT_Int32,
) !GlyphMask {
    const err = c.FT_Load_Glyph(ft_face, @intCast(glyph_id), load_flags);
    if (err != 0) return error.GlyphLoadFailed;
    const slot = ft_face.*.glyph;
    // Scalable fonts load an outline; bitmap-only fonts (some emoji/symbol
    // faces) are already bitmaps and cannot be rendered again.
    if (slot.*.format != c.FT_GLYPH_FORMAT_BITMAP) {
        const rerr = c.FT_Render_Glyph(slot, c.FT_RENDER_MODE_NORMAL);
        if (rerr != 0) return error.GlyphRenderFailed;
    }

    const advance = @as(f32, @floatFromInt(slot.*.advance.x)) / 64.0;
    const bitmap = slot.*.bitmap;
    const width: u16 = @intCast(bitmap.width);
    const rows: u16 = @intCast(bitmap.rows);
    const left: i16 = @intCast(slot.*.bitmap_left);
    const top: i16 = @intCast(slot.*.bitmap_top);

    if (width == 0 or rows == 0 or bitmap.buffer == null) {
        return .{ .width = 0, .height = 0, .left = left, .top = top, .advance = advance };
    }

    // Only 8-bit greyscale coverage and 1-bit monochrome bitmaps are supported.
    // Color/alpha bitmaps (FT_PIXEL_MODE_BGRA, LCD) are treated as blank.
    const mode = bitmap.pixel_mode;
    if (mode != c.FT_PIXEL_MODE_GRAY and mode != c.FT_PIXEL_MODE_MONO) {
        return .{ .width = 0, .height = 0, .left = left, .top = top, .advance = advance };
    }

    const coverage = try allocator.alloc(u8, @as(usize, width) * @as(usize, rows));
    errdefer allocator.free(coverage);
    const pitch: i32 = bitmap.pitch;
    const row_stride: usize = @intCast(if (pitch < 0) -pitch else pitch);
    const buf: [*]const u8 = @ptrCast(bitmap.buffer);
    switch (mode) {
        c.FT_PIXEL_MODE_GRAY => {
            for (0..rows) |r| {
                const src = buf + r * row_stride;
                @memcpy(coverage[r * width ..][0..width], src[0..width]);
            }
        },
        c.FT_PIXEL_MODE_MONO => {
            for (0..rows) |r| {
                const src = buf + r * row_stride;
                for (0..width) |x| {
                    const byte = src[x / 8];
                    const bit = (byte >> @intCast(7 - (x % 8))) & 1;
                    coverage[r * width + x] = if (bit != 0) 255 else 0;
                }
            }
        },
        else => unreachable,
    }
    return .{ .width = width, .height = rows, .left = left, .top = top, .advance = advance, .coverage = coverage };
}

// ---------------------------------------------------------------------------
// Tests (native; run with libs linked — see NOTES.md)
// ---------------------------------------------------------------------------

const testing = std.testing;
const frame_mod = @import("frame.zig");
const grid_mod = @import("grid.zig");
const atlas_mod = @import("atlas.zig");
const Rgb = @import("color.zig").Rgb;
const GlyphKey = font_types.GlyphKey;

test "native font: default family (CaskaydiaMono NFM) loads with sane metrics and rasterizes" {
    const alloc = testing.allocator;
    var font = try Font.init(alloc, .{});
    defer font.deinit();

    try testing.expect(!font.using_bitmap_fallback);
    try testing.expect(font.library != null);
    try testing.expect(font.requested_family_found);
    try testing.expect(font.primary[0] != null);

    const m = font.metrics;
    try testing.expect(m.cell_width > 2 and m.cell_width < 40);
    try testing.expect(m.cell_height > 6 and m.cell_height < 80);
    try testing.expect(m.cell_height >= m.cell_width);
    try testing.expect(m.ascent > 0);
    try testing.expect(m.descent >= 0);
    try testing.expectEqual(m.cell_height, m.line_height);
    try testing.expect(m.ascent + m.descent <= m.cell_height + 0.001);
    try testing.expect(m.underline_thickness >= 1);
    try testing.expect(m.underline_position > 0);
    try testing.expect(m.strike_position < 0);

    // 'A' rasterizes to a non-empty 8-bit coverage bitmap with coverage 255
    // somewhere and near-cell-width advance.
    var mask = try font.rasterizeGlyph(alloc, 'A', .{});
    defer mask.deinit(alloc);
    try testing.expect(mask.width > 0 and mask.width <= 40);
    try testing.expect(mask.height > 0 and mask.height <= 40);
    try testing.expect(mask.coverage.len == @as(usize, mask.width) * mask.height);
    var nonzero: usize = 0;
    var max: u8 = 0;
    for (mask.coverage) |cov| {
        if (cov != 0) nonzero += 1;
        if (cov > max) max = cov;
    }
    try testing.expect(nonzero > 5);
    try testing.expect(max >= 200);
    try testing.expectApproxEqAbs(m.cell_width, mask.advance, 0.5);

    // Two consecutive calls are deterministic.
    var mask2 = try font.rasterizeGlyph(alloc, 'A', .{});
    defer mask2.deinit(alloc);
    try testing.expectEqualSlices(u8, mask.coverage, mask2.coverage);
    try testing.expectEqual(mask.width, mask2.width);

    // Space advances a full cell without a bitmap.
    var space = try font.rasterizeGlyph(alloc, ' ', .{});
    defer space.deinit(alloc);
    try testing.expectEqual(@as(u16, 0), space.width);
    try testing.expectEqual(@as(u16, 0), space.height);
    try testing.expectApproxEqAbs(m.cell_width, space.advance, 0.01);

    // Bold/italic variants are loaded (or fall back cleanly) and rasterize.
    for ([_]Style{ .{ .bold = true }, .{ .italic = true }, .{ .bold = true, .italic = true } }) |st| {
        var styled = try font.rasterizeGlyph(alloc, 'A', st);
        defer styled.deinit(alloc);
        try testing.expect(styled.width > 0 and styled.height > 0);
    }
}

test "native font: line_height_scale, unhinted mode and custom size" {
    const alloc = testing.allocator;
    var base = try Font.init(alloc, .{ .size_px = 14 });
    defer base.deinit();
    const natural = base.metrics.cell_height;

    var scaled = try Font.init(alloc, .{ .size_px = 14, .line_height_scale = 1.5 });
    defer scaled.deinit();
    try testing.expect(!scaled.using_bitmap_fallback);
    try testing.expectApproxEqAbs(@ceil(natural * 1.5), scaled.metrics.cell_height, 0.001);
    try testing.expectApproxEqAbs(base.metrics.cell_width, scaled.metrics.cell_width, 0.001);
    try testing.expectApproxEqAbs(base.metrics.ascent, scaled.metrics.ascent, 0.001);

    var unhinted = try Font.init(alloc, .{ .size_px = 14, .hinting = false, .ligatures = false });
    defer unhinted.deinit();
    try testing.expect(!unhinted.using_bitmap_fallback);
    var mask = try unhinted.rasterizeGlyph(alloc, 'g', .{});
    defer mask.deinit(alloc);
    try testing.expect(mask.width > 0);

    var small = try Font.init(alloc, .{ .size_px = 10 });
    defer small.deinit();
    var big = try Font.init(alloc, .{ .size_px = 24 });
    defer big.deinit();
    try testing.expect(!small.using_bitmap_fallback and !big.using_bitmap_fallback);
    try testing.expect(big.metrics.cell_width > small.metrics.cell_width);
    try testing.expect(big.metrics.cell_height > small.metrics.cell_height);
}

test "native font: HarfBuzz shaping reports clusters and pixel advances" {
    const alloc = testing.allocator;
    var font = try Font.init(alloc, .{});
    defer font.deinit();
    if (font.using_bitmap_fallback) return error.SkipZigTest;

    const m = font.metrics;

    // Single 'A'.
    var shaped: ShapedList = .empty;
    defer shaped.deinit(alloc);
    try font.shapeRun(alloc, "A", .{}, &shaped);
    try testing.expectEqual(@as(usize, 1), shaped.items.len);
    try testing.expectEqual(@as(u32, 0), shaped.items[0].cluster);
    try testing.expect(shaped.items[0].glyph_id != 0);
    try testing.expectApproxEqAbs(m.cell_width, shaped.items[0].advance, 0.5);

    // "AV" (kerning may shrink the pair in non-mono fonts; in a mono font the
    // total is two cells). Clusters are 0 and 1.
    shaped.clearRetainingCapacity();
    try font.shapeRun(alloc, "AV", .{}, &shaped);
    try testing.expect(shaped.items.len >= 1);
    var total: f32 = 0;
    for (shaped.items) |g| {
        total += g.advance;
        try testing.expect(g.cluster == 0 or g.cluster == 1);
        try testing.expect(g.glyph_id != 0);
    }
    try testing.expectApproxEqAbs(m.cell_width * 2, total, 0.5);

    // "fi": one ligature glyph or two glyphs, total advance = 2 cells and the
    // cluster byte offsets stay within the UTF-8 string.
    shaped.clearRetainingCapacity();
    try font.shapeRun(alloc, "fi", .{}, &shaped);
    try testing.expect(shaped.items.len >= 1 and shaped.items.len <= 2);
    total = 0;
    for (shaped.items) |g| {
        total += g.advance;
        try testing.expect(g.cluster <= 1);
        try testing.expect(g.glyph_id != 0);
    }
    try testing.expectApproxEqAbs(m.cell_width * 2, total, 0.5);

    // Multi-byte UTF-8 clusters are byte offsets: "é" is two bytes -> next
    // cluster starts at 2. Primary face may lack a glyph (id 0) for exotic
    // codepoints, which is allowed; advance should still be roughly a cell.
    shaped.clearRetainingCapacity();
    try font.shapeRun(alloc, "éa", .{}, &shaped);
    try testing.expect(shaped.items.len >= 1);
    var saw_cluster2 = false;
    for (shaped.items) |g| {
        if (g.cluster == 2) saw_cluster2 = true;
    }
    try testing.expect(saw_cluster2);

    // Empty text appends nothing.
    shaped.clearRetainingCapacity();
    try font.shapeRun(alloc, "", .{}, &shaped);
    try testing.expectEqual(@as(usize, 0), shaped.items.len);

    // Disabled ligatures still shape.
    shaped.clearRetainingCapacity();
    try font.shapeRun(alloc, "fi", .{ .bold = true }, &shaped);
    try testing.expect(shaped.items.len >= 1);
}

test "native font: missing family falls back gracefully, disabled system fonts use bitmap" {
    const alloc = testing.allocator;

    // Missing family: fontconfig substitutes or Config.fallback_families is used.
    var missing = try Font.init(alloc, .{ .family = "Definitely Not A Real Font Family 12345" });
    defer missing.deinit();
    try testing.expect(!missing.requested_family_found);
    // A substitute was found locally (monospace/sans fallback), otherwise the
    // bitmap font is active; either way glyphs and metrics work.
    if (!missing.using_bitmap_fallback) {
        try testing.expect(missing.primary[0] != null);
        try testing.expect(missing.metrics.cell_width > 0);
        var mask = try missing.rasterizeGlyph(alloc, 'A', .{});
        defer mask.deinit(alloc);
        try testing.expect(mask.width > 0 and mask.height > 0);
    } else {
        try testing.expectEqual(fallback_font.default_metrics, missing.metrics);
    }

    // System fonts disabled: pure bitmap fallback, identical to FallbackFont.
    var pure = try Font.init(alloc, .{ .use_system_fonts = false });
    defer pure.deinit();
    try testing.expect(pure.using_bitmap_fallback);
    try testing.expect(pure.library == null);
    try testing.expectEqual(fallback_font.default_metrics, pure.metrics);
    var bm = try pure.rasterizeGlyph(alloc, 'A', .{});
    defer bm.deinit(alloc);
    var ref_font = fallback_font.FallbackFont.init();
    var ref = try ref_font.rasterizeGlyph(alloc, 'A', .{});
    defer ref.deinit(alloc);
    try testing.expectEqualSlices(u8, ref.coverage, bm.coverage);
    try testing.expectEqual(ref.width, bm.width);
    // No shaping in bitmap mode.
    var shaped: ShapedList = .empty;
    defer shaped.deinit(alloc);
    try testing.expectError(error.BitmapFontHasNoShaping, pure.shapeRun(alloc, "fi", .{}, &shaped));
}

test "native font: codepoints missing from the primary face use fallback faces or the bitmap placeholder" {
    const alloc = testing.allocator;
    var font = try Font.init(alloc, .{});
    defer font.deinit();
    if (font.using_bitmap_fallback) return error.SkipZigTest;

    // CJK, box drawing, a Nerd Font private-use icon and an emoji: every one
    // must produce either a real glyph, a fallback-face glyph, or the 5x7 '?'
    // placeholder. None may fail or return garbage.
    const cps = [_]u21{ 0x6C49, 0x2500, 0xF015, 0x1F600, 0x03B1 };
    for (cps) |cp| {
        var mask = try font.rasterizeGlyph(alloc, cp, .{});
        defer mask.deinit(alloc);
        try testing.expect(mask.width > 0 and mask.height > 0);
        try testing.expect(mask.coverage.len == @as(usize, mask.width) * mask.height);
        var any = false;
        for (mask.coverage) |cov| {
            if (cov != 0) any = true;
        }
        try testing.expect(any);
    }
    // Fallback faces (if opened) are capped and freed without leaks.
    try testing.expect(font.fallback_faces.items.len <= max_fallback_faces);
}

test "native font + atlas + grid: shaped rendering and the test card draw many colours" {
    const alloc = testing.allocator;
    var font = try Font.init(alloc, .{ .size_px = 15 });
    defer font.deinit();
    if (font.using_bitmap_fallback) return error.SkipZigTest;

    var frame = try frame_mod.Frame.init(alloc, 640, 400);
    defer frame.deinit(alloc);
    var atlas = try atlas_mod.Atlas.init(alloc, 512, 512);
    defer atlas.deinit();
    const theme = grid_mod.Theme.defaultDark();

    // 40x12 cells should fit comfortably in the frame.
    const cols: u32 = 40;
    const rows: u32 = 12;
    try testing.expect(font.metrics.cell_width * cols <= 640);
    try testing.expect(font.metrics.cell_height * rows <= 400);

    var cells: [cols * rows]grid_mod.Cell = @splat(.{});
    grid_mod.putText(&cells, cols, rows, 0, 0, "Hello, 世界! fi ffi AV WA", .{ .fg = .fromHex(0xFFFFFF) });
    grid_mod.putText(&cells, cols, rows, 0, 1, "bold italic underline", .{
        .attrs = .{ .bold = true, .italic = true, .underline = true },
        .fg = .fromPalette(11),
    });
    var snap: grid_mod.Snapshot = .{ .cells = &cells, .cols = cols, .rows = rows };
    try grid_mod.render(&frame, &snap, &font, &atlas, .{
        .theme = &theme,
        .cursor = .{ .row = 0, .col = 0, .style = .bar },
        .selection = .{ .start = .{ .row = 0, .col = 24 }, .end = .{ .row = 0, .col = 30 } },
    });

    // Atlas must have glyph-id entries from the shaped path.
    var glyph_keys: usize = 0;
    var it = atlas.entries.iterator();
    while (it.next()) |e| {
        if (e.key_ptr.*.kind == .glyph) glyph_keys += 1;
    }
    try testing.expect(glyph_keys >= 8);
    try testing.expect(atlas.count() > 10);

    // Non-background pixels exist and several distinct foreground colours too.
    var distinct = std.AutoHashMap(u32, void).init(alloc);
    defer distinct.deinit();
    var non_bg: usize = 0;
    for (frame.pixels) |px| {
        try distinct.put(px, {});
        if (px != theme.background.toXrgb()) non_bg += 1;
    }
    try testing.expect(non_bg > 2000);
    try testing.expect(distinct.count() > 8);

    // Full test card through the native font.
    var card = try frame_mod.Frame.init(alloc, 80 * 9, 24 * 18);
    defer card.deinit(alloc);
    try grid_mod.renderTestCard(alloc, &card, &font, &atlas, &theme);
    var card_colors = std.AutoHashMap(u32, void).init(alloc);
    defer card_colors.deinit();
    for (card.pixels) |px| try card_colors.put(px, {});
    try testing.expect(card_colors.count() > 100);
}

test "native font: bitmap-fallback Font still renders through grid (shaping disabled automatically)" {
    const alloc = testing.allocator;
    var font = try Font.init(alloc, .{ .use_system_fonts = false });
    defer font.deinit();
    try testing.expect(font.using_bitmap_fallback);

    var frame = try frame_mod.Frame.init(alloc, 24, 9);
    defer frame.deinit(alloc);
    var atlas = try atlas_mod.Atlas.init(alloc, 64, 64);
    defer atlas.deinit();
    const theme = grid_mod.Theme.defaultDark();
    const fg = Rgb.fromHex(0x00FF00);
    var cells: [4]grid_mod.Cell = @splat(.{});
    cells[0] = .{ .codepoint = 'A', .fg = .{ .rgb = fg } };
    cells[1] = .{ .codepoint = 'B', .fg = .{ .rgb = fg } };
    var snap: grid_mod.Snapshot = .{ .cells = &cells, .cols = 4, .rows = 1 };
    try grid_mod.render(&frame, &snap, &font, &atlas, .{ .theme = &theme });

    // 'A' row 0 ".###." -> x 1..3 inked; 'B' row 0 "####." -> x 6..9 inked.
    try testing.expectEqual(fg.toXrgb(), frame.getPixel(1, 0).?);
    try testing.expectEqual(fg.toXrgb(), frame.getPixel(6, 0).?);
    try testing.expectEqual(fg.toXrgb(), frame.getPixel(9, 0).?);
    try testing.expectEqual(theme.background.toXrgb(), frame.getPixel(0, 0).?);
    try testing.expect(atlas.contains(GlyphKey.forCodepoint('A', .{})));
    try testing.expect(atlas.contains(GlyphKey.forCodepoint('B', .{})));
}

test "font weight mapping honours CSS weights and bold cells" {
    try testing.expectEqual(@as(c_int, 0), fontWeightToFc(100, false));
    try testing.expectEqual(@as(c_int, 50), fontWeightToFc(300, false));
    try testing.expectEqual(@as(c_int, 80), fontWeightToFc(400, false));
    try testing.expectEqual(@as(c_int, 100), fontWeightToFc(500, false));
    try testing.expectEqual(@as(c_int, 200), fontWeightToFc(700, false));
    try testing.expectEqual(@as(c_int, 210), fontWeightToFc(900, false));
    // Bold cells are at least bold even when the base weight is lighter.
    try testing.expectEqual(@as(c_int, 200), fontWeightToFc(400, true));
    try testing.expectEqual(@as(c_int, 210), fontWeightToFc(900, true));
    // Out-of-range values clamp instead of failing.
    try testing.expectEqual(@as(c_int, 0), fontWeightToFc(0, false));
    try testing.expectEqual(@as(c_int, 210), fontWeightToFc(5000, false));
}
