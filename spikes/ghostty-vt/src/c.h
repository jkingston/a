// Translate-c root for the spike. Zig 0.17 removed `@cImport`; the build wires
// this header through `b.addTranslateC` and exports it as `ghostty_vt_c`.
#define GHOSTTY_STATIC
#include <ghostty/vt.h>
