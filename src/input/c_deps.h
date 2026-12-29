/*
 * C declarations exposed to the Zig input subsystem.
 *
 * Zig 0.17 removed @cImport; this header is fed to the build system's
 * translate-c step (b.addTranslateC) and imported from Zig as the module
 * "c_deps". It is never compiled as C source and contains no code.
 *
 * Required Linux packages (Arch): libinput, libudev (systemd-libs),
 * libxkbcommon. Runtime keyboard data: xkeyboard-config +
 * /usr/share/X11/locale/<locale>/Compose.
 */
#ifndef A_INPUT_C_DEPS_H
#define A_INPUT_C_DEPS_H

#include <libinput.h>
#include <libudev.h>
#include <linux/input-event-codes.h>
#include <xkbcommon/xkbcommon.h>
#include <xkbcommon/xkbcommon-compose.h>

#endif /* A_INPUT_C_DEPS_H */
