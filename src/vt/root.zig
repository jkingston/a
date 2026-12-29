//! `a`'s terminal core adapter: a snapshot-oriented Zig API over
//! libghostty-vt 1.1.0's stable C ABI.
//!
//! Start with `Terminal` and `Snapshot`:
//!
//!   * `Terminal.init(gpa, options)` creates the emulator; `feed` parses PTY
//!     bytes; `resize`, scrollback viewport methods, `modes`, colour and
//!     selection helpers cover the rest of terminal state.
//!   * `updateRenderState()` + `captureSnapshot(&snapshot)` materialise one
//!     owned, renderer-ready frame (cells with grapheme clusters, resolved
//!     colours, styles, cursor, palette, image placements, dirty rows).
//!   * `KeyEncoder` / `MouseEncoder` encode input events using the terminal's
//!     live modes.
//!
//! The public surface deliberately exposes no libghostty-vt handles except
//! `Terminal.rawHandle()` (escape hatch) and `raw` (the translated C module,
//! for constants such as `GHOSTTY_KEY_*`). See `NOTES.md` for lifetimes,
//! build wiring, upstream pin and known gaps.

const std = @import("std");
const c = @import("ghostty_vt_c");

pub const types = @import("types.zig");
pub const snapshot = @import("snapshot.zig");
pub const terminal = @import("terminal.zig");
pub const input = @import("input.zig");

pub const Terminal = terminal.Terminal;
pub const Options = terminal.Options;
pub const Modes = terminal.Modes;
pub const DefaultColors = terminal.DefaultColors;

pub const Snapshot = snapshot.Snapshot;
pub const Cell = snapshot.Cell;
pub const Cursor = snapshot.Cursor;
pub const Colors = snapshot.Colors;
pub const ImagePlacement = snapshot.ImagePlacement;
pub const ImageProtocol = snapshot.ImageProtocol;
pub const ImageLayer = snapshot.ImageLayer;
pub const ImageFormat = snapshot.ImageFormat;
pub const ImagePixels = snapshot.ImagePixels;
pub const KittyPlacementKind = snapshot.KittyPlacementKind;
pub const RowRange = snapshot.RowRange;

pub const KeyEncoder = input.KeyEncoder;
pub const KeyEvent = input.KeyEvent;
pub const KeyAction = input.KeyAction;
pub const Key = input.Key;
pub const MouseEncoder = input.MouseEncoder;
pub const MouseEvent = input.MouseEvent;
pub const MouseAction = input.MouseAction;
pub const MouseButton = input.MouseButton;
pub const MouseGeometry = input.MouseGeometry;

pub const Error = types.Error;
pub const Rgb = types.Rgb;
pub const rgb = types.rgb;
pub const Dirty = types.Dirty;
pub const Screen = types.Screen;
pub const CursorStyle = types.CursorStyle;
pub const Underline = types.Underline;
pub const StyleFlags = types.StyleFlags;
pub const Wide = types.Wide;
pub const ColorScheme = types.ColorScheme;
pub const Mods = types.Mods;
pub const Scrollbar = types.Scrollbar;
pub const Point = types.Point;
pub const PointTag = types.PointTag;
pub const Selection = types.Selection;
pub const SurfacePosition = types.SurfacePosition;

/// The translated libghostty-vt C API. Provided for constants
/// (`GHOSTTY_KEY_*`, `GHOSTTY_MODE_*`, ...) and as an escape hatch for APIs
/// the adapter does not wrap yet (Kitty image pixels, formatter variants).
pub const raw = c;

/// Version string of the linked libghostty-vt library ("1.1.0" for a release
/// build, "1.1.0-dev" for a git checkout of the `vt-1.1.0` tag).
pub fn libraryVersion() []const u8 {
    return std.mem.span(c.ghostty_version());
}

test {
    _ = @import("types.zig");
    _ = @import("terminal.zig");
    _ = @import("input.zig");
    _ = @import("tests.zig");
}
