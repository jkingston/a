//! Native font backend for the terminal renderer:
//!   * fontconfig  — family/style matching (default `CaskaydiaCove NFM`)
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
        if (!(config.size_pt >= 1.0 and config.size_pt <= 255.0) or
            !(config.dpi >= 36.0 and config.dpi <= 1000.0)) return font;

        if (c.FcInit() == 0) return font;
        // Fontconfig is only needed while resolving/opening faces. Release
        // its directory/cache heap after initialization; lazy face opens below
        // re-initialize it for the brief lookup.
        defer _ = c.FcFini();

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

        // Bold / italic / bold-italic are opened lazily on first use in
        // `faceFor`; only the regular face is needed at the login prompt.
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

    /// A face for `style`, opening a missing primary variant on demand and
    /// falling back to regular (then any other loaded primary face).
    fn faceFor(self: *Font, style: Style) ?*const FaceSlot {
        const exact = style.index();
        if (self.primary[exact] == null and exact != 0) {
            if (self.library) |lib| {
                if (c.FcInit() != 0) {
                    defer _ = c.FcFini();
                    if (openPrimaryFace(lib, self.allocator, &self.config, style)) |opened| {
                        self.primary[exact] = opened.slot;
                    }
                }
            }
        }
        if (self.primary[exact]) |*slot| return slot;
        if (self.primary[0]) |*slot| return slot;
        inline for (0..Style.count) |i| {
            if (self.primary[i]) |*slot| return slot;
        }
        return null;
    }

    fn loadFlags(self: *const Font) c.FT_Int32 {
        const base: c.FT_Int32 = if (self.config.hinting)
            c.FT_LOAD_DEFAULT | c.FT_LOAD_TARGET_LIGHT
        else
            c.FT_LOAD_NO_HINTING;
        const color_flag: c.FT_Int32 = @intCast(c.FT_LOAD_COLOR);
        return if (self.config.color_glyphs) base | color_flag else base;
    }

    /// Rasterize a backend glyph id with the primary face for `style`.
    pub fn rasterizeGlyphId(self: *Font, allocator: std.mem.Allocator, glyph_id: u32, style: Style) !GlyphMask {
        if (self.using_bitmap_fallback or self.library == null) {
            return self.bitmap.rasterizeGlyph(allocator, '?', style);
        }
        const slot = self.faceFor(style) orelse return self.bitmap.rasterizeGlyph(allocator, '?', style);
        return renderGlyph(allocator, slot.ft_face, glyph_id, self.loadFlags(), &self.metrics);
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
        if (gid != 0) return renderGlyph(allocator, slot.ft_face, gid, self.loadFlags(), &self.metrics);

        if (self.fallbackSlotFor(codepoint, style)) |fb| {
            const fgid = c.FT_Get_Char_Index(fb.ft_face, codepoint);
            if (fgid != 0) return renderGlyph(allocator, fb.ft_face, fgid, self.loadFlags(), &self.metrics);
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

    fn openFromFamilies(self: *Font, families: []const []const u8, style: Style, codepoint: u21) ?FaceSlot {
        for (families) |family| {
            if (openCharsetFace(self.library, self.allocator, &self.config, style, family, codepoint)) |slot| return slot;
        }
        return null;
    }

    /// Find (or open and cache) a fallback face containing `codepoint`.
    /// Returns a pointer into `fallback_faces`; only valid until the next call.
    fn fallbackSlotFor(self: *Font, codepoint: u21, style: Style) ?*FaceSlot {
        for (self.fallback_faces.items) |*slot| {
            if (c.FT_Get_Char_Index(slot.ft_face, codepoint) != 0) return slot;
        }
        if (self.library == null) return null;
        if (self.fallback_faces.items.len >= max_fallback_faces) return null;
        if (c.FcInit() == 0) return null;
        defer _ = c.FcFini();

        // Try configured fallback families, then generic monospace, requiring
        // that the opened face actually covers the codepoint.
        var opened: ?FaceSlot = null;
        // Emoji-presentation codepoints try colour/emoji faces first: generic
        // fallback matches (e.g. fontconfig's LastResort) map every codepoint
        // and would otherwise shadow the colour emoji face.
        const wants_emoji = codepoint >= 0x1F000 or (codepoint >= 0x2600 and codepoint <= 0x27BF);
        if (wants_emoji) opened = self.openFromFamilies(self.config.emoji_families, style, codepoint);
        if (opened == null) opened = self.openFromFamilies(self.config.fallback_families, style, codepoint);
        if (opened == null and !wants_emoji) opened = self.openFromFamilies(self.config.emoji_families, style, codepoint);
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
/// the configured point size + DPI, and attach a HarfBuzz font. When `charset_cp` is non-null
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

    const pixel_size = font_types.pixelsFromPoints(config.size_pt, config.dpi);
    const fam_z = toFcString(family, allocator) orelse return null;
    defer allocator.free(fam_z);
    _ = c.FcPatternAddString(pat, c.FC_FAMILY, fam_z.ptr);
    _ = c.FcPatternAddDouble(pat, c.FC_PIXEL_SIZE, @floatCast(pixel_size));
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
    const char_size: c.FT_F26Dot6 = @intFromFloat(@round(config.size_pt * 64.0));
    const dpi_u16: c_uint = @intFromFloat(@round(std.math.clamp(config.dpi, 36.0, 1000.0)));
    if (c.FT_Set_Char_Size(ft_face, 0, char_size, dpi_u16, dpi_u16) != 0) {
        // Bitmap-only faces (e.g. colour emoji strike fonts such as Noto
        // Color Emoji / Apple Color Emoji) reject arbitrary sizes: pick the
        // fixed strike closest to the requested pixel size instead. The
        // renderer scales the resulting bitmap down to the cell box.
        if (ft_face.*.num_fixed_sizes <= 0 or ft_face.*.available_sizes == null) {
            _ = c.FT_Done_Face(ft_face);
            return null;
        }
        var best: c_int = 0;
        var best_diff: f64 = std.math.inf(f64);
        for (0..@intCast(ft_face.*.num_fixed_sizes)) |i| {
            const strike = ft_face.*.available_sizes[i];
            const px = @as(f64, @floatFromInt(strike.y_ppem)) / 64.0;
            const diff = @abs(px - pixel_size);
            if (diff < best_diff) {
                best_diff = diff;
                best = @intCast(i);
            }
        }
        if (c.FT_Select_Size(ft_face, best) != 0) {
            _ = c.FT_Done_Face(ft_face);
            return null;
        }
    }
    const hb_font = c.hb_ft_font_create_referenced(ft_face) orelse {
        _ = c.FT_Done_Face(ft_face);
        return null;
    };
    c.hb_ft_font_set_load_flags(hb_font, if (config.hinting)
        c.FT_LOAD_DEFAULT | c.FT_LOAD_TARGET_LIGHT
    else
        c.FT_LOAD_NO_HINTING);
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
    // then to the face's maximum advance. Measure unhinted so the cell grid
    // matches HarfBuzz's fractional advances (hinted advances can round to a
    // whole pixel and drift relative to shaped runs).
    const width_flags: c.FT_Int32 = c.FT_LOAD_NO_HINTING;
    const cell_width = measureAdvance(ft_face, 'M', width_flags) orelse
        measureAdvance(ft_face, '0', width_flags) orelse
        measureAdvance(ft_face, ' ', width_flags) orelse
        @max(@as(f32, 1.0), @as(f32, @floatFromInt(sm.max_advance)) / 64.0);

    // Font-wide underline metrics are in font units; scale to pixels at the
    // effective pixel size.
    const pixel_size = font_types.pixelsFromPoints(config.size_pt, config.dpi);
    const upem: f32 = if (ft_face.*.units_per_EM != 0) @floatFromInt(ft_face.*.units_per_EM) else 1000.0;
    const unit_scale = pixel_size / upem;
    // FreeType's underline_position is negative below the baseline; Metrics
    // uses positive = below the baseline.
    const underline_position = @max(@as(f32, 1.0), -@as(f32, @floatFromInt(ft_face.*.underline_position)) * unit_scale);
    const underline_thickness = @max(@as(f32, 1.0), @as(f32, @floatFromInt(ft_face.*.underline_thickness)) * unit_scale);
    // No strikeout metrics in FT_FaceRec: place it ~28% of the em above the
    // baseline (roughly mid x-height).
    const strike_position = -@max(@as(f32, 1.0), pixel_size * 0.28);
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
    metrics: *const Metrics,
) !GlyphMask {
    const err = c.FT_Load_Glyph(ft_face, @intCast(glyph_id), load_flags);
    if (err != 0) return error.GlyphLoadFailed;
    const slot = ft_face.*.glyph;
    // Scalable fonts load an outline; bitmap-only fonts (some emoji/symbol
    // faces) are already bitmaps and cannot be rendered again. With
    // FT_LOAD_COLOR FreeType synthesizes a BGRA bitmap for COLR/CBDT/sbix
    // glyphs, so FT_Render_Glyph produces a color bitmap for them.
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

    const mode = bitmap.pixel_mode;
    const pitch: i32 = bitmap.pitch;
    const row_stride: usize = @intCast(if (pitch < 0) -pitch else pitch);
    const buf: [*]const u8 = @ptrCast(bitmap.buffer);

    if (mode == c.FT_PIXEL_MODE_BGRA) {
        return renderColorGlyph(allocator, buf, width, rows, row_stride, metrics);
    }

    const conv = convertCoverage(allocator, mode, width, rows, row_stride, buf, @intCast(bitmap.num_grays)) catch |conv_err| switch (conv_err) {
        error.UnsupportedPixelMode => return .{ .width = 0, .height = 0, .left = left, .top = top, .advance = advance },
        else => return conv_err,
    };
    if (conv.width == 0 or conv.height == 0) {
        if (conv.coverage.len > 0) allocator.free(conv.coverage);
        return .{ .width = 0, .height = 0, .left = left, .top = top, .advance = advance };
    }
    return .{
        .width = conv.width,
        .height = conv.height,
        .left = left,
        .top = top,
        .advance = advance,
        .coverage = conv.coverage,
    };
}

const ConvertedCoverage = struct {
    width: u16,
    height: u16,
    coverage: []u8,
};

/// Convert any FreeType non-colour bitmap layout to a tightly packed 8-bit
/// coverage mask. Supported modes: GRAY, MONO, GRAY2, GRAY4, LCD (horizontal
/// RGB subpixel) and LCD_V (vertical RGB subpixel). Subpixel modes are folded
/// to grayscale per pixel (maximum of the three channel coverages) because the
/// atlas is a single-channel coverage texture; this preserves both glyph shape
/// and crisp edges when fonts only ship embedded subpixel bitmaps.
fn convertCoverage(
    allocator: std.mem.Allocator,
    mode: c_int,
    width: u16,
    rows: u16,
    row_stride: usize,
    buf: [*]const u8,
    num_grays: u32,
) error{ UnsupportedPixelMode, InvalidBitmap, OutOfMemory }!ConvertedCoverage {
    const w: usize = width;
    const h: usize = rows;
    switch (mode) {
        c.FT_PIXEL_MODE_GRAY => {
            if (row_stride < w) return error.InvalidBitmap;
            const coverage = try allocator.alloc(u8, w * h);
            errdefer allocator.free(coverage);
            for (0..h) |r| {
                @memcpy(coverage[r * w ..][0..w], (buf + r * row_stride)[0..w]);
            }
            return .{ .width = width, .height = rows, .coverage = coverage };
        },
        c.FT_PIXEL_MODE_MONO => {
            const min_stride = (w + 7) / 8;
            if (row_stride < min_stride) return error.InvalidBitmap;
            const coverage = try allocator.alloc(u8, w * h);
            errdefer allocator.free(coverage);
            for (0..h) |r| {
                const src = buf + r * row_stride;
                for (0..w) |x| {
                    const bit = (src[x / 8] >> @intCast(7 - (x % 8))) & 1;
                    coverage[r * w + x] = if (bit != 0) 255 else 0;
                }
            }
            return .{ .width = width, .height = rows, .coverage = coverage };
        },
        c.FT_PIXEL_MODE_GRAY2, c.FT_PIXEL_MODE_GRAY4 => {
            const bits: usize = if (mode == c.FT_PIXEL_MODE_GRAY2) 2 else 4;
            const min_stride = (w * bits + 7) / 8;
            if (row_stride < min_stride) return error.InvalidBitmap;
            const default_levels: u32 = if (bits == 2) 4 else 16;
            const levels = if (num_grays > 1) num_grays else default_levels;
            const coverage = try allocator.alloc(u8, w * h);
            errdefer allocator.free(coverage);
            for (0..h) |r| {
                const src = buf + r * row_stride;
                for (0..w) |x| {
                    const bit_pos = x * bits;
                    const byte = src[bit_pos / 8];
                    const shift: u3 = @intCast(8 - bits - (bit_pos % 8));
                    const mask: u8 = @intCast((@as(u16, 1) << @intCast(bits)) - 1);
                    const v: u32 = (byte >> shift) & mask;
                    coverage[r * w + x] = @intCast((v * 255 + (levels - 1) / 2) / (levels - 1));
                }
            }
            return .{ .width = width, .height = rows, .coverage = coverage };
        },
        c.FT_PIXEL_MODE_LCD => {
            // FreeType LCD bitmaps are `3 * pixel_width` bytes wide: three
            // consecutive coverage bytes (R, G, B) per pixel.
            const out_w = w / 3;
            if (w % 3 != 0 or row_stride < w or out_w == 0) return error.InvalidBitmap;
            const coverage = try allocator.alloc(u8, out_w * h);
            errdefer allocator.free(coverage);
            for (0..h) |r| {
                const src = buf + r * row_stride;
                for (0..out_w) |x| {
                    const p = src[x * 3 ..][0..3];
                    coverage[r * out_w + x] = @max(p[0], @max(p[1], p[2]));
                }
            }
            return .{ .width = @intCast(out_w), .height = rows, .coverage = coverage };
        },
        c.FT_PIXEL_MODE_LCD_V => {
            // Vertical subpixel bitmaps stack the three channel bytes in
            // consecutive rows; `rows` is three times the pixel height.
            const out_h = h / 3;
            if (h % 3 != 0 or row_stride < w or out_h == 0) return error.InvalidBitmap;
            const coverage = try allocator.alloc(u8, w * out_h);
            errdefer allocator.free(coverage);
            for (0..out_h) |y| {
                const r0 = buf + (y * 3 + 0) * row_stride;
                const r1 = buf + (y * 3 + 1) * row_stride;
                const r2 = buf + (y * 3 + 2) * row_stride;
                for (0..w) |x| {
                    coverage[y * w + x] = @max(r0[x], @max(r1[x], r2[x]));
                }
            }
            return .{ .width = width, .height = @intCast(out_h), .coverage = coverage };
        },
        else => return error.UnsupportedPixelMode,
    }
}

/// Average `src` (premultiplied RGBA8888, `sw x sh`) down to `dw x dh` with a
/// box filter. Only called when shrinking (`dw <= sw`, `dh <= sh`).
fn scalePremultipliedRgba(
    allocator: std.mem.Allocator,
    src: []const u8,
    sw: usize,
    sh: usize,
    dw: usize,
    dh: usize,
) ![]u8 {
    const dst = try allocator.alloc(u8, dw * dh * 4);
    errdefer allocator.free(dst);
    for (0..dh) |dy| {
        const y0 = dy * sh / dh;
        const y1 = @max(y0 + 1, (dy + 1) * sh / dh);
        for (0..dw) |dx| {
            const x0 = dx * sw / dw;
            const x1 = @max(x0 + 1, (dx + 1) * sw / dw);
            var sum: [4]u64 = .{ 0, 0, 0, 0 };
            var n: u64 = 0;
            for (y0..@min(y1, sh)) |sy| {
                for (x0..@min(x1, sw)) |sx| {
                    const p = src[(sy * sw + sx) * 4 ..][0..4];
                    sum[0] += p[0];
                    sum[1] += p[1];
                    sum[2] += p[2];
                    sum[3] += p[3];
                    n += 1;
                }
            }
            const out = dst[(dy * dw + dx) * 4 ..][0..4];
            for (0..4) |k| out[k] = @intCast((sum[k] + n / 2) / n);
        }
    }
    return dst;
}

/// Convert premultiplied RGBA8888 pixels in place to straight alpha.
fn unpremultiplyRgba(px: []u8) void {
    var i: usize = 0;
    while (i + 3 < px.len) : (i += 4) {
        const a: u32 = px[i + 3];
        if (a == 255) continue;
        if (a == 0) {
            px[i] = 0;
            px[i + 1] = 0;
            px[i + 2] = 0;
            continue;
        }
        for (0..3) |k| {
            const v = (@as(u32, px[i + k]) * 255 + a / 2) / a;
            px[i + k] = @intCast(@min(v, 255));
        }
    }
}

fn roundToI32(v: f32) i32 {
    return @intFromFloat(@round(v));
}

/// Turn a FreeType colour bitmap (`FT_PIXEL_MODE_BGRA`: BGRA order,
/// premultiplied alpha in sRGB byte space) into a straight-alpha RGBA
/// `GlyphMask` scaled to fit the terminal cell box.
///
/// Colour glyphs (emoji, COLR/CBDT) often come from a fixed bitmap strike that
/// is much larger than the cell (e.g. 109 px emoji for a 14 px font), so the
/// bitmap is box-filtered down to fit within `2 * cell_width` by
/// `cell_height`. The result is centred like a glyph whose advance equals its
/// width: `advance = width`, `left = 0`, and `top` places the bitmap centred
/// vertically in the cell row (the grid centres on `advance` over the cell
/// span, which handles single- and double-width cells automatically).
fn renderColorGlyph(
    allocator: std.mem.Allocator,
    src_bgra: [*]const u8,
    width: u16,
    rows: u16,
    row_stride: usize,
    metrics: *const Metrics,
) !GlyphMask {
    const sw: usize = width;
    const sh: usize = rows;
    const src = try allocator.alloc(u8, sw * sh * 4);
    defer allocator.free(src);

    // BGRA premultiplied -> RGBA premultiplied (channel swap only).
    for (0..sh) |r| {
        const row = src_bgra + r * row_stride;
        for (0..sw) |x| {
            const b = row[x * 4 + 0];
            const g = row[x * 4 + 1];
            const rr = row[x * 4 + 2];
            const a = row[x * 4 + 3];
            const out = src[(r * sw + x) * 4 ..][0..4];
            out[0] = rr;
            out[1] = g;
            out[2] = b;
            out[3] = a;
        }
    }

    const max_w: usize = @max(1, @as(usize, @intCast(roundToI32(@max(metrics.cell_width, 1.0) * 2.0))));
    const max_h: usize = @max(1, @as(usize, @intCast(roundToI32(@max(metrics.cell_height, 1.0)))));

    var dw: usize = sw;
    var dh: usize = sh;
    if (sw > max_w or sh > max_h) {
        const scale_w = @as(f64, @floatFromInt(max_w)) / @as(f64, @floatFromInt(sw));
        const scale_h = @as(f64, @floatFromInt(max_h)) / @as(f64, @floatFromInt(sh));
        const scale = @min(scale_w, scale_h);
        dw = @max(1, @min(max_w, @as(usize, @intFromFloat(@round(@as(f64, @floatFromInt(sw)) * scale)))));
        dh = @max(1, @min(max_h, @as(usize, @intFromFloat(@round(@as(f64, @floatFromInt(sh)) * scale)))));
    }

    var pixels: []u8 = undefined;
    if (dw == sw and dh == sh) {
        pixels = try allocator.dupe(u8, src);
    } else {
        pixels = try scalePremultipliedRgba(allocator, src, sw, sh, dw, dh);
    }
    errdefer allocator.free(pixels);
    unpremultiplyRgba(pixels);

    const cell_h_i: i32 = roundToI32(@max(metrics.cell_height, 1.0));
    const ascent_i: i32 = roundToI32(metrics.ascent);
    const top_i: i32 = ascent_i - @divFloor(cell_h_i - @as(i32, @intCast(dh)), 2);
    return .{
        .width = @intCast(dw),
        .height = @intCast(dh),
        .left = 0,
        .top = @intCast(std.math.clamp(top_i, std.math.minInt(i16), std.math.maxInt(i16))),
        .advance = @floatFromInt(dw),
        .coverage = pixels,
        .format = .rgba,
    };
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

test "native font: default family (CaskaydiaCove NFM) loads with sane metrics and rasterizes" {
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
    var base = try Font.init(alloc, .{ .size_pt = 14, .dpi = 72.0 });
    defer base.deinit();
    const natural = base.metrics.cell_height;

    var scaled = try Font.init(alloc, .{ .size_pt = 14, .dpi = 72.0, .line_height_scale = 1.5 });
    defer scaled.deinit();
    try testing.expect(!scaled.using_bitmap_fallback);
    try testing.expectApproxEqAbs(@ceil(natural * 1.5), scaled.metrics.cell_height, 0.001);
    try testing.expectApproxEqAbs(base.metrics.cell_width, scaled.metrics.cell_width, 0.001);
    try testing.expectApproxEqAbs(base.metrics.ascent, scaled.metrics.ascent, 0.001);

    var unhinted = try Font.init(alloc, .{ .size_pt = 14, .dpi = 72.0, .hinting = false, .ligatures = false });
    defer unhinted.deinit();
    try testing.expect(!unhinted.using_bitmap_fallback);
    var mask = try unhinted.rasterizeGlyph(alloc, 'g', .{});
    defer mask.deinit(alloc);
    try testing.expect(mask.width > 0);

    var small = try Font.init(alloc, .{ .size_pt = 10, .dpi = 72.0 });
    defer small.deinit();
    var big = try Font.init(alloc, .{ .size_pt = 24, .dpi = 72.0 });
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
        try testing.expect(mask.isValid());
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
    var font = try Font.init(alloc, .{ .size_pt = 15, .dpi = 72.0 });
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

test "native font: color glyphs rasterize into straight-alpha RGBA masks scaled to the cell" {
    const alloc = testing.allocator;
    // Any installed color emoji font works; skip when the host has none.
    const families = [_][]const u8{
        "Noto Color Emoji",
        "Apple Color Emoji",
        "Segoe UI Emoji",
        "Twemoji",
        "JoyPixels",
    };
    var checked = false;
    for (families) |family| {
        var font = try Font.init(alloc, .{ .family = family, .size_pt = 16.0, .dpi = 72.0 });
        defer font.deinit();
        if (font.using_bitmap_fallback) continue;
        var mask = font.rasterizeGlyph(alloc, 0x1F600, .{}) catch continue;
        defer mask.deinit(alloc);
        if (mask.format != .rgba or mask.isEmpty()) continue;
        checked = true;
        std.debug.print("native font: color emoji {s} -> {d}x{d} rgba (cell {d:.2}x{d:.2})\n", .{
            family, mask.width, mask.height, font.metrics.cell_width, font.metrics.cell_height,
        });

        try testing.expect(mask.isValid());
        try testing.expect(mask.coverage.len == @as(usize, mask.width) * mask.height * 4);
        // Emoji are fitted inside a 2-cell-wide, 1-cell-tall box.
        try testing.expect(mask.width <= @as(u16, @intFromFloat(@round(font.metrics.cell_width * 2.0))) + 1);
        try testing.expect(mask.height <= @as(u16, @intFromFloat(@round(font.metrics.cell_height))) + 1);
        try testing.expect(mask.width > 2 and mask.height > 2);
        try testing.expectEqual(@as(i16, 0), mask.left);
        try testing.expectEqual(@as(f32, @floatFromInt(mask.width)), mask.advance);

        // Straight alpha: opaque pixels exist and their RGB is not all zero;
        // at least one semi-transparent edge pixel exists.
        var opaque_colored: usize = 0;
        var semi: usize = 0;
        var i: usize = 0;
        while (i + 3 < mask.coverage.len) : (i += 4) {
            const a = mask.coverage[i + 3];
            if (a == 255) {
                if (mask.coverage[i] != 0 or mask.coverage[i + 1] != 0 or mask.coverage[i + 2] != 0) opaque_colored += 1;
            } else if (a > 0 and a < 255) {
                semi += 1;
            }
        }
        try testing.expect(opaque_colored > 0);
        try testing.expect(semi > 0);

        // With color loading disabled the same glyph is not an RGBA mask.
        var mono = try Font.init(alloc, .{ .family = family, .size_pt = 16.0, .dpi = 72.0, .color_glyphs = false });
        defer mono.deinit();
        var plain = mono.rasterizeGlyph(alloc, 0x1F600, .{}) catch GlyphMask{};
        defer plain.deinit(alloc);
        try testing.expect(plain.format == .alpha);
        break;
    }
    if (!checked) return error.SkipZigTest;

    // A normal terminal font (no emoji family configured) should reach the
    // colour emoji fallback face through fontconfig when one is installed.
    var def = try Font.init(alloc, .{ .size_pt = 14.0, .dpi = 72.0 });
    defer def.deinit();
    if (!def.using_bitmap_fallback) {
        var dm = def.rasterizeGlyph(alloc, 0x1F600, .{}) catch GlyphMask{};
        defer dm.deinit(alloc);
        if (dm.format == .rgba and !dm.isEmpty()) {
            std.debug.print("native font: default-font emoji fallback -> {d}x{d} rgba (cell {d:.2}x{d:.2})\n", .{
                dm.width, dm.height, def.metrics.cell_width, def.metrics.cell_height,
            });
            try testing.expect(dm.width <= @as(u16, @intFromFloat(@round(def.metrics.cell_width * 2.0))) + 1);
            try testing.expect(dm.height <= @as(u16, @intFromFloat(@round(def.metrics.cell_height))) + 1);
        }
    }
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

test "bitmap coverage conversion handles MONO, GRAY2, GRAY4 and LCD/LCD_V" {
    const alloc = testing.allocator;

    {
        const src = [_]u8{ 0x1B, 0x00 }; // 00 01 10 11 = 0,1,2,3
        const conv = try convertCoverage(alloc, c.FT_PIXEL_MODE_GRAY2, 4, 1, 1, &src, 4);
        defer alloc.free(conv.coverage);
        try testing.expectEqual(@as(u16, 4), conv.width);
        try testing.expectEqual(@as(u16, 1), conv.height);
        try testing.expectEqualSlices(u8, &.{ 0, 85, 170, 255 }, conv.coverage);
    }
    {
        const src = [_]u8{0xFA}; // 15, 10
        const conv = try convertCoverage(alloc, c.FT_PIXEL_MODE_GRAY4, 2, 1, 1, &src, 16);
        defer alloc.free(conv.coverage);
        try testing.expectEqualSlices(u8, &.{ 255, 170 }, conv.coverage);
    }
    {
        // 10 pixels: 1 0 1 0 0 0 0 0 | 0 1
        const src = [_]u8{ 0xA0, 0x40 };
        const conv = try convertCoverage(alloc, c.FT_PIXEL_MODE_MONO, 10, 1, 2, &src, 2);
        defer alloc.free(conv.coverage);
        try testing.expectEqualSlices(u8, &.{ 255, 0, 255, 0, 0, 0, 0, 0, 0, 255 }, conv.coverage);
    }
    {
        // Two horizontal LCD pixels (six coverage bytes -> width two).
        const src = [_]u8{ 10, 20, 30, 200, 100, 50 };
        const conv = try convertCoverage(alloc, c.FT_PIXEL_MODE_LCD, 6, 1, 6, &src, 256);
        defer alloc.free(conv.coverage);
        try testing.expectEqual(@as(u16, 2), conv.width);
        try testing.expectEqual(@as(u16, 1), conv.height);
        try testing.expectEqualSlices(u8, &.{ 30, 200 }, conv.coverage);
    }
    {
        // Two vertical LCD pixels: 6 rows x 2 columns, channels stacked in rows.
        const src = [_]u8{
            1,  2,
            3,  4,
            5,  6,
            7,  8,
            9,  10,
            11, 12,
        };
        const conv = try convertCoverage(alloc, c.FT_PIXEL_MODE_LCD_V, 2, 6, 2, &src, 256);
        defer alloc.free(conv.coverage);
        try testing.expectEqual(@as(u16, 2), conv.width);
        try testing.expectEqual(@as(u16, 2), conv.height);
        try testing.expectEqualSlices(u8, &.{ 5, 6, 11, 12 }, conv.coverage);
    }
    {
        const src = [_]u8{0};
        try testing.expectError(error.UnsupportedPixelMode, convertCoverage(alloc, c.FT_PIXEL_MODE_BGRA, 1, 1, 4, &src, 256));
        try testing.expectError(error.InvalidBitmap, convertCoverage(alloc, c.FT_PIXEL_MODE_GRAY4, 4, 1, 1, &src, 16));
    }
}
