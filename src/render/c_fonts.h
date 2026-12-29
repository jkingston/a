/*
 * Header-only translation unit for Zig's translate-c step.
 *
 * Zig 0.17 removed @cImport, so the renderer's native font backend translates
 * the system FreeType, fontconfig and HarfBuzz headers through this file with
 * the build system's `addTranslateC`. There is no implementation here and no C
 * source is compiled; only declarations reach Zig as the `c_fonts` module.
 *
 * Include directories:
 *   Arch:    pkg-config --cflags freetype2 harfbuzz fontconfig
 *   Homebrew: pkg-config --cflags freetype2 harfbuzz fontconfig
 */
#ifndef A_RENDER_C_FONTS_H
#define A_RENDER_C_FONTS_H

#include <ft2build.h>
#include <freetype/freetype.h>
#include <fontconfig/fontconfig.h>
#include <harfbuzz/hb.h>
#include <harfbuzz/hb-ft.h>

#endif /* A_RENDER_C_FONTS_H */
