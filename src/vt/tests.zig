//! Integration tests for the libghostty-vt adapter. Every test drives the
//! public `src/vt/root.zig` API; `testing.allocator` catches adapter leaks
//! (key/mouse encoders use libghostty-vt's own default allocator).

const std = @import("std");
const vt = @import("root.zig");
const c = vt.raw;
const testing = std.testing;

const FG = vt.rgb(0xdc, 0xdf, 0xe4);
const BG = vt.rgb(0x10, 0x12, 0x18);
const CUR = vt.rgb(0xff, 0xc8, 0x50);

fn baseOptions(cols: u16, rows: u16) vt.Options {
    return .{
        .cols = cols,
        .rows = rows,
        .foreground = FG,
        .background = BG,
        .cursor = CUR,
        .scrollback_limit = 500,
        .terminfo_name = "xterm-ghostty",
    };
}

fn expectNext(term: *vt.Terminal, expected: []const u8) !void {
    try testing.expectEqualStrings(expected, term.pendingResponses());
    const r = try term.takeResponses();
    defer testing.allocator.free(r);
    try testing.expectEqualStrings(expected, r);
    try testing.expectEqual(@as(usize, 0), term.pendingResponses().len);
}

/// Row text with wide spacers skipped and blank cells rendered as spaces;
/// trailing spaces removed.
fn rowText(snap: *const vt.Snapshot, y: u16, buf: []u8) []const u8 {
    var n: usize = 0;
    for (snap.row(y)) |*cell| {
        if (cell.wide.isSpacer()) continue;
        const t = if (cell.grapheme_len > 0) snap.text(cell) else " ";
        @memcpy(buf[n..][0..t.len], t);
        n += t.len;
    }
    return std.mem.trimEnd(u8, buf[0..n], " ");
}

fn updateAndCapture(term: *vt.Terminal, snap: *vt.Snapshot) !vt.Dirty {
    const dirty = try term.updateRenderState();
    try term.captureSnapshot(snap);
    try testing.expectEqual(dirty, snap.dirty);
    return dirty;
}

/// Transmit-and-display a raw Kitty graphics image (`a=T`) with one direct
/// chunk (`t=d`, implicit), one cell per pixel. `format_code` is Kitty's `f`:
/// 24 for RGB, 32 for RGBA, 100 for PNG.
fn transmitKittyImage(
    term: *vt.Terminal,
    image_id: u32,
    format_code: u8,
    width: u32,
    height: u32,
    pixels: []const u8,
) !void {
    var b64: [256]u8 = undefined;
    const enc_len = std.base64.standard.Encoder.calcSize(pixels.len);
    try testing.expect(enc_len <= b64.len);
    _ = std.base64.standard.Encoder.encode(b64[0..enc_len], pixels);
    var seq_buf: [512]u8 = undefined;
    const seq = try std.fmt.bufPrint(
        &seq_buf,
        "\x1b_Ga=T,f={d},s={d},v={d},c={d},r={d},i={d},q=2;{s}\x1b\\",
        .{ format_code, width, height, width, height, image_id, b64[0..enc_len] },
    );
    try term.feed(seq);
}

fn placementById(snap: *const vt.Snapshot, image_id: u32) ?vt.ImagePlacement {
    for (snap.images.items) |img| {
        if (img.image_id == image_id) return img;
    }
    return null;
}

test "options validation and library version" {
    try testing.expectError(error.InvalidValue, vt.Terminal.init(testing.allocator, .{ .cols = 0, .rows = 24 }));
    try testing.expectError(error.InvalidValue, vt.Terminal.init(testing.allocator, .{ .cols = 80, .rows = 0 }));
    var long: [129]u8 = undefined;
    @memset(&long, 'x');
    try testing.expectError(error.InvalidValue, vt.Terminal.init(testing.allocator, .{ .terminfo_name = &long }));

    try testing.expect(vt.libraryVersion().len > 0);
    try testing.expect(std.mem.startsWith(u8, c.GHOSTTY_VT_VERSION, "1.1."));

    var term = try vt.Terminal.init(testing.allocator, .{ .cols = 5, .rows = 2 });
    defer term.deinit();
    try testing.expectEqual(@as(usize, 100_000), term.scrollbackLimit());
    try testing.expectEqual(@as(usize, 0), term.scrollbackRows());
    try testing.expect(term.rawHandle() != null);
    try testing.expectEqual(@as(usize, 0), term.pendingResponses().len);
}

test "feed UTF-8, SGR, truecolor, 256-colour, wide, emoji and graphemes" {
    var term = try vt.Terminal.init(testing.allocator, baseOptions(24, 6));
    defer term.deinit();
    var snap = vt.Snapshot.init(testing.allocator);
    defer snap.deinit();

    try term.feed("Hi \x1b[1;3;4:3;58:2:1:2:3;38;2;255;128;0;48;5;236mX\x1b[0m \x1b[38;5;196mR\x1b[0m \xe4\xbd\xa0\xe5\xa5\xbd \xf0\x9f\x91\x8d e\xcc\x81\r\n");
    try testing.expectEqual(@as(usize, 0), term.pendingResponses().len);

    try testing.expectEqual(vt.Dirty.full, try updateAndCapture(&term, &snap));
    try testing.expectEqual(@as(u16, 24), snap.cols);
    try testing.expectEqual(@as(u16, 6), snap.rows);
    try testing.expectEqual(@as(usize, 0), snap.dirty_rows.items.len);
    try testing.expect(snap.dirtyRange() == null);
    try testing.expectEqual(@as(usize, 24 * 6), snap.cells.items.len);

    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("Hi X R \xe4\xbd\xa0\xe5\xa5\xbd \xf0\x9f\x91\x8d e\xcc\x81", rowText(&snap, 0, &buf));
    try testing.expectEqualStrings("", rowText(&snap, 1, &buf));

    // Default-coloured blank cell.
    {
        const blank = snap.cellAt(0, 1);
        try testing.expectEqual(@as(u32, 0), blank.grapheme_len);
        try testing.expectEqual(vt.Wide.narrow, blank.wide);
        try testing.expectEqual(FG, blank.fg);
        try testing.expectEqual(BG, blank.bg);
        try testing.expect(blank.fg_is_default and blank.bg_is_default);
        try testing.expect(!blank.flags.any());
        try testing.expectEqual(vt.Underline.none, blank.underline);
        try testing.expect(!blank.underline_color_explicit);
        try testing.expect(!blank.selected);
        try testing.expect(!blank.hyperlink);
    }

    // "X" at column 3: bold + italic + curly underline with explicit RGB
    // underline colour, truecolor fg, palette-236 bg.
    {
        const cell = snap.cellAt(3, 0);
        try testing.expectEqualStrings("X", snap.text(cell));
        try testing.expect(cell.flags.bold);
        try testing.expect(cell.flags.italic);
        try testing.expect(!cell.flags.faint);
        try testing.expect(!cell.flags.inverse);
        try testing.expectEqual(vt.Underline.curly, cell.underline);
        try testing.expectEqual(vt.rgb(255, 128, 0), cell.fg);
        try testing.expect(!cell.fg_is_default);
        try testing.expectEqual(vt.rgb(1, 2, 3), cell.underline_color);
        try testing.expect(cell.underline_color_explicit);
        try testing.expectEqual(snap.colors.palette[236], cell.bg);
        try testing.expect(!cell.bg_is_default);
        try testing.expectEqual(vt.Wide.narrow, cell.wide);
    }

    // "R" at column 5: SGR 38;5;196 resolves through the palette to pure red;
    // bg falls back to the default background. Underline colour falls back to
    // the resolved foreground.
    {
        const cell = snap.cellAt(5, 0);
        try testing.expectEqualStrings("R", snap.text(cell));
        try testing.expectEqual(vt.rgb(255, 0, 0), cell.fg);
        try testing.expect(!cell.fg_is_default);
        try testing.expectEqual(BG, cell.bg);
        try testing.expect(cell.bg_is_default);
        try testing.expectEqual(cell.fg, cell.underline_color);
        try testing.expect(!cell.underline_color_explicit);
    }

    // Layout: "Hi X R " is 7 columns (0..6), then 你 at 7/8, 好 at 9/10,
    // space at 11, thumbs-up at 12/13, space at 14, e+combining at 15.
    {
        const lead = snap.cellAt(7, 0);
        try testing.expectEqualStrings("\xe4\xbd\xa0", snap.text(lead));
        try testing.expectEqual(vt.Wide.wide, lead.wide);
        const tail = snap.cellAt(8, 0);
        try testing.expectEqual(vt.Wide.spacer_tail, tail.wide);
        try testing.expect(tail.wide.isSpacer());
        try testing.expectEqual(@as(u32, 0), tail.grapheme_len);
        try testing.expectEqualStrings("\xe5\xa5\xbd", snap.cellText(9, 0));
        try testing.expectEqual(vt.Wide.wide, snap.cellAt(9, 0).wide);
        try testing.expectEqualStrings("\xf0\x9f\x91\x8d", snap.cellText(12, 0));
        try testing.expectEqual(vt.Wide.wide, snap.cellAt(12, 0).wide);
        const cluster = snap.cellAt(15, 0);
        try testing.expectEqualStrings("e\xcc\x81", snap.text(cluster));
        try testing.expectEqual(vt.Wide.narrow, cluster.wide);
    }

    // Cursor and resolved colours.
    try testing.expect(snap.cursor.in_viewport);
    try testing.expectEqual(@as(u16, 0), snap.cursor.x);
    try testing.expectEqual(@as(u16, 1), snap.cursor.y);
    try testing.expect(!snap.cursor.wide_tail);
    try testing.expect(snap.cursor.visible);
    try testing.expect(!snap.cursor.blinking);
    try testing.expectEqual(vt.CursorStyle.block, snap.cursor.style);
    try testing.expect(!snap.cursor.password_input);
    try testing.expectEqual(FG, snap.colors.foreground);
    try testing.expectEqual(BG, snap.colors.background);
    try testing.expect(snap.colors.cursor_explicit);
    try testing.expectEqual(CUR, snap.colors.cursor);
    try testing.expectEqual(CUR, snap.colors.cursorColor());

    // Underline colour via palette index (58;5;1) and underline style via
    // simple SGR 4 (single).
    try term.feed("\x1b[2;1H\x1b[4;58:5:1mA\x1b[0m\x1b[4mB");
    _ = try updateAndCapture(&term, &snap);
    {
        const a = snap.cellAt(0, 1);
        try testing.expectEqual(vt.Underline.single, a.underline);
        try testing.expectEqual(snap.colors.palette[1], a.underline_color);
        try testing.expect(a.underline_color_explicit);
        const b = snap.cellAt(1, 1);
        try testing.expectEqual(vt.Underline.single, b.underline);
        try testing.expectEqual(b.fg, b.underline_color);
        try testing.expect(!b.underline_color_explicit);
    }

    // DECSCUSR 5: blinking bar.
    try term.feed("\x1b[5 q");
    _ = try updateAndCapture(&term, &snap);
    try testing.expectEqual(vt.CursorStyle.bar, snap.cursor.style);
    try testing.expect(snap.cursor.blinking);

    // DECSCUSR 3: blinking underline; DECSCUSR 2: steady block.
    try term.feed("\x1b[3 q");
    _ = try updateAndCapture(&term, &snap);
    try testing.expectEqual(vt.CursorStyle.underline, snap.cursor.style);
    try testing.expect(snap.cursor.blinking);
    try term.feed("\x1b[2 q");
    _ = try updateAndCapture(&term, &snap);
    try testing.expectEqual(vt.CursorStyle.block, snap.cursor.style);
    try testing.expect(!snap.cursor.blinking);

    // Other style flags: faint, blink, inverse, invisible, strike, overline.
    try term.feed("\x1b[2;4H\x1b[2;5;6;7;8;9;53mS\x1b[0m");
    _ = try updateAndCapture(&term, &snap);
    {
        const s = snap.cellAt(3, 1);
        try testing.expect(s.flags.faint);
        try testing.expect(s.flags.blink);
        try testing.expect(s.flags.inverse);
        try testing.expect(s.flags.invisible);
        try testing.expect(s.flags.strikethrough);
        try testing.expect(s.flags.overline);
        try testing.expect(!s.flags.bold);
        try testing.expect(!s.flags.italic);
    }
}

test "grapheme clusters: mode 2027 default, ZWJ/flag, long cluster, reset" {
    var term = try vt.Terminal.init(testing.allocator, baseOptions(16, 4));
    defer term.deinit();
    var snap = vt.Snapshot.init(testing.allocator);
    defer snap.deinit();

    const family = "\xf0\x9f\x91\xa8\xe2\x80\x8d\xf0\x9f\x91\xa9\xe2\x80\x8d\xf0\x9f\x91\xa7\xe2\x80\x8d\xf0\x9f\x91\xa6";
    const flag = "\xf0\x9f\x87\xab\xf0\x9f\x87\xb7";

    // Default: mode 2027 on -> family and flag are single wide cells.
    try term.feed(family ++ " " ++ flag ++ " ");
    _ = try updateAndCapture(&term, &snap);
    try testing.expectEqualStrings(family, snap.cellText(0, 0));
    try testing.expectEqual(vt.Wide.wide, snap.cellAt(0, 0).wide);
    try testing.expectEqual(vt.Wide.spacer_tail, snap.cellAt(1, 0).wide);
    try testing.expectEqualStrings(" ", snap.cellText(2, 0));
    try testing.expectEqualStrings(flag, snap.cellText(3, 0));
    try testing.expectEqual(vt.Wide.wide, snap.cellAt(3, 0).wide);
    try testing.expectEqual(vt.Wide.spacer_tail, snap.cellAt(4, 0).wide);
    try testing.expectEqualStrings(" ", snap.cellText(5, 0));

    // Mode 2027 off: the same bytes split into one cell per codepoint run.
    try term.feed("\x1b[?2027l\x1b[2;1H" ++ family);
    _ = try updateAndCapture(&term, &snap);
    try testing.expectEqualStrings("\xf0\x9f\x91\xa8\xe2\x80\x8d", snap.cellText(0, 1));
    try testing.expect(snap.cellText(0, 1).len < family.len);
    try testing.expectEqual(vt.Wide.wide, snap.cellAt(0, 1).wide);

    // Re-enable; mode 2027 is restored by a full reset (reset default).
    try term.feed("\x1b[?2027h\x1b[2;1H" ++ family);
    term.reset();
    try term.feed(family);
    _ = try updateAndCapture(&term, &snap);
    try testing.expectEqualStrings(family, snap.cellText(0, 0));

    // Grapheme longer than the 64-byte stack buffer in captureCell: 1 + 2*40
    // bytes = 81 bytes, must arrive intact through the resize/retry path.
    var cluster: [81]u8 = undefined;
    cluster[0] = 'a';
    for (0..40) |i| {
        cluster[1 + i * 2] = 0xcc;
        cluster[2 + i * 2] = 0x81;
    }
    try term.feed("\r\n" ++ &cluster);
    _ = try updateAndCapture(&term, &snap);
    {
        const cell = snap.cellAt(0, 1);
        try testing.expectEqual(@as(u32, cluster.len), cell.grapheme_len);
        try testing.expectEqualStrings(&cluster, snap.text(cell));
        try testing.expectEqual(vt.Wide.narrow, cell.wide);
    }

    // An explicit non-default option turns clustering off.
    var plain = try vt.Terminal.init(testing.allocator, .{ .cols = 16, .rows = 2, .grapheme_clustering = false });
    defer plain.deinit();
    var psnap = vt.Snapshot.init(testing.allocator);
    defer psnap.deinit();
    try plain.feed(family);
    _ = try updateAndCapture(&plain, &psnap);
    try testing.expectEqualStrings("\xf0\x9f\x91\xa8\xe2\x80\x8d", psnap.cellText(0, 0));
}

test "dirty tracking: full -> none -> partial -> none, mutations invalidate" {
    var term = try vt.Terminal.init(testing.allocator, baseOptions(20, 5));
    defer term.deinit();
    var snap = vt.Snapshot.init(testing.allocator);
    defer snap.deinit();

    try testing.expect(!term.renderStateReady());
    try testing.expectError(error.NotUpdated, term.captureSnapshot(&snap));

    try term.feed("hello\r\nworld");
    try testing.expectEqual(vt.Dirty.full, try term.updateRenderState());
    try testing.expect(term.renderStateReady());

    // A mutation before capture invalidates the pending update.
    try term.feed("");
    try testing.expect(!term.renderStateReady());
    try testing.expectError(error.NotUpdated, term.captureSnapshot(&snap));

    try testing.expectEqual(vt.Dirty.full, try term.updateRenderState());
    try term.captureSnapshot(&snap);
    try testing.expectEqual(vt.Dirty.full, snap.dirty);
    try testing.expect(!term.renderStateReady());
    try testing.expectError(error.NotUpdated, term.captureSnapshot(&snap));
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("hello", rowText(&snap, 0, &buf));
    try testing.expectEqualStrings("world", rowText(&snap, 1, &buf));

    // No changes: none, empty dirty list, snapshot still holds the frame.
    try testing.expectEqual(vt.Dirty.none, try updateAndCapture(&term, &snap));
    try testing.expectEqual(vt.Dirty.none, snap.dirty);
    try testing.expectEqual(@as(usize, 0), snap.dirty_rows.items.len);
    try testing.expect(snap.dirtyRange() == null);
    try testing.expectEqualStrings("hello", rowText(&snap, 0, &buf));

    // Overwrite one cell on row 0; the cursor moves there from row 1.
    try term.feed("\x1b[1;2HQ");
    try testing.expectEqual(vt.Dirty.partial, try updateAndCapture(&term, &snap));
    try testing.expectEqual(vt.Dirty.partial, snap.dirty);
    try testing.expectEqualStrings("hQllo", rowText(&snap, 0, &buf));
    var saw_row0 = false;
    var saw_row1 = false;
    for (snap.dirty_rows.items) |dy| {
        try testing.expect(dy < snap.rows);
        if (dy == 0) saw_row0 = true;
        if (dy == 1) saw_row1 = true;
    }
    try testing.expect(saw_row0);
    try testing.expect(saw_row1);
    const range = snap.dirtyRange().?;
    try testing.expectEqual(snap.dirty_rows.items[0], range.first);
    try testing.expectEqual(snap.dirty_rows.items[snap.dirty_rows.items.len - 1], range.last);

    // Clean again -> none.
    try testing.expectEqual(vt.Dirty.none, try updateAndCapture(&term, &snap));

    // Screen switch is always a full redraw.
    try term.feed("\x1b[?1049h");
    try testing.expectEqual(vt.Dirty.full, try updateAndCapture(&term, &snap));
    try testing.expectEqualStrings("", rowText(&snap, 0, &buf));
    try testing.expectEqual(@as(usize, 0), snap.dirty_rows.items.len);

    // Scroll and resize invalidate and report full.
    try term.feed("\x1b[?1049l");
    _ = try updateAndCapture(&term, &snap);
    try term.resize(10, 5, 8, 16);
    try testing.expectEqual(vt.Dirty.full, try updateAndCapture(&term, &snap));
    try testing.expectEqual(@as(u16, 10), snap.cols);
    try testing.expect(snap.dirtyRange() == null);
}

test "replies: DA, DSR, DECRQM, colour scheme, XTVERSION via response buffer" {
    var term = try vt.Terminal.init(testing.allocator, baseOptions(20, 5));
    defer term.deinit();

    try term.feed("hello");
    try testing.expectEqual(@as(usize, 0), term.pendingResponses().len);

    try term.feed("\x1b[3;5H");
    try term.feed("\x1b[c");
    try expectNext(&term, "\x1b[?62;22c");
    try term.feed("\x1b[>c");
    try expectNext(&term, "\x1b[>1;0;0c");
    try term.feed("\x1b[6n");
    try expectNext(&term, "\x1b[3;5R");
    try term.feed("\x1b[5n");
    try expectNext(&term, "\x1b[0n");
    try term.feed("\x1b[?2026$p");
    try expectNext(&term, "\x1b[?2026;2$y");
    try term.feed("\x1b[?996n");
    try expectNext(&term, "\x1b[?997;1n");
    try term.feed("\x1b[>q");
    try expectNext(&term, "\x1bP>|libghostty\x1b\\");

    // Multiple replies in one chunk accumulate in order.
    try term.feed("\x1b[6n\x1b[5n\x1b[?2004$p");
    try expectNext(&term, "\x1b[3;5R\x1b[0n\x1b[?2004;2$y");

    // takeResponses returns an owned copy; clearResponses drops silently.
    try term.feed("\x1b[5n");
    const owned = try term.takeResponses();
    try testing.expectEqualStrings("\x1b[0n", owned);
    try testing.expectEqual(@as(usize, 0), term.pendingResponses().len);
    testing.allocator.free(owned);

    try term.feed("\x1b[5n");
    term.clearResponses();
    try testing.expectEqual(@as(usize, 0), term.pendingResponses().len);

    // Light colour scheme reports ;2.
    var light = try vt.Terminal.init(testing.allocator, .{ .cols = 10, .rows = 3, .color_scheme = .light });
    defer light.deinit();
    try light.feed("\x1b[?996n");
    try expectNext(&light, "\x1b[?997;2n");

    // Terminfo name is reported for XTGETTCAP "TN" (uppercase hex, wrapped
    // in the XTGETTCAP success envelope).
    try term.feed("\x1bP+q544e\x1b\\");
    try expectNext(&term, "\x1bP1+r544E=787465726D2D67686F73747479\x1b\\");

    // In-band size reports (mode 2048) use the pixel geometry passed to
    // resize: CSI 48 ; rows ; cols ; height_px ; width_px t.
    try term.feed("\x1b[?2048h");
    try testing.expectEqual(@as(usize, 0), term.pendingResponses().len);
    try term.resize(10, 5, 9, 18);
    try expectNext(&term, "\x1b[48;5;10;90;90t");
}

test "title, pwd, split sequences and reset" {
    var term = try vt.Terminal.init(testing.allocator, baseOptions(20, 5));
    defer term.deinit();
    var snap = vt.Snapshot.init(testing.allocator);
    defer snap.deinit();

    try testing.expectEqualStrings("", term.title());
    try testing.expectEqualStrings("", term.pwd());
    try testing.expectEqual(@as(u64, 0), term.titleChangeCount());
    try testing.expectEqual(@as(u64, 0), term.pwdChangeCount());

    try term.feed("abc\x1b]2;hello title\x07");
    try testing.expectEqualStrings("hello title", term.title());
    try testing.expectEqual(@as(u64, 1), term.titleChangeCount());

    try term.feed("\x1b]0;second\x1b\\");
    try testing.expectEqualStrings("second", term.title());
    try testing.expectEqual(@as(u64, 2), term.titleChangeCount());

    // Split OSC across feeds: parsed incrementally, callback fires once.
    try term.feed("\x1b]2;split");
    try testing.expectEqual(@as(u64, 2), term.titleChangeCount());
    try term.feed(" title\x07");
    try testing.expectEqualStrings("split title", term.title());
    try testing.expectEqual(@as(u64, 3), term.titleChangeCount());

    try term.feed("\x1b]7;file://host/tmp/dir\x1b\\");
    try testing.expectEqualStrings("file://host/tmp/dir", term.pwd());
    try testing.expectEqual(@as(u64, 1), term.pwdChangeCount());

    try term.setTitle("manual");
    try testing.expectEqualStrings("manual", term.title());
    try term.feed("Z");
    try testing.expectEqualStrings("manual", term.title());

    _ = try updateAndCapture(&term, &snap);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("abcZ", rowText(&snap, 0, &buf));

    term.reset();
    try testing.expectEqualStrings("", term.title());
    try testing.expectEqualStrings("", term.pwd());
    // Counters are event counts, not state: they keep their value.
    try testing.expectEqual(@as(u64, 3), term.titleChangeCount());
    try testing.expectEqual(@as(u64, 1), term.pwdChangeCount());
    try testing.expectEqual(vt.Dirty.full, try updateAndCapture(&term, &snap));
    try testing.expectEqualStrings("", rowText(&snap, 0, &buf));
}

test "clipboard: OSC 52 write, read ignored, clear, iTerm2 and split sequences" {
    var term = try vt.Terminal.init(testing.allocator, baseOptions(20, 5));
    defer term.deinit();

    try testing.expectEqualStrings("", term.clipboardContents());
    try testing.expectEqual(@as(u64, 0), term.clipboardChangeCount());

    var b64: [128]u8 = undefined;
    const text = "hello from osc 52\nline two";
    const enc = b64[0..std.base64.standard.Encoder.calcSize(text.len)];
    _ = std.base64.standard.Encoder.encode(enc, text);
    var seq_buf: [256]u8 = undefined;
    const seq = try std.fmt.bufPrint(&seq_buf, "\x1b]52;c;{s}\x1b\\", .{enc});
    try term.feed(seq);
    try testing.expectEqual(@as(usize, 0), term.pendingResponses().len);
    try testing.expectEqualStrings(text, term.clipboardContents());
    try testing.expectEqual(@as(u64, 1), term.clipboardChangeCount());

    // OSC 52 reads are never answered and do not change the clipboard.
    try term.feed("\x1b]52;c;?\x1b\\");
    try testing.expectEqual(@as(usize, 0), term.pendingResponses().len);
    try testing.expectEqualStrings(text, term.clipboardContents());
    try testing.expectEqual(@as(u64, 1), term.clipboardChangeCount());

    // iTerm2 Copy= reaches the same buffer; the primary selector is accepted.
    try term.feed("\x1b]1337;Copy=:aVRlcm0=\x1b\\");
    try testing.expectEqualStrings("iTerm", term.clipboardContents());
    try testing.expectEqual(@as(u64, 2), term.clipboardChangeCount());
    try term.feed("\x1b]52;p;cHJpbWFyeQ==\x07");
    try testing.expectEqualStrings("primary", term.clipboardContents());
    try testing.expectEqual(@as(u64, 3), term.clipboardChangeCount());

    // An empty payload is the protocol's clear request.
    try term.feed("\x1b]52;c;\x1b\\");
    try testing.expectEqualStrings("", term.clipboardContents());
    try testing.expectEqual(@as(u64, 4), term.clipboardChangeCount());

    // A split OSC commits exactly once.
    try term.feed("\x1b]52;c;c3BsaXR0");
    try testing.expectEqualStrings("", term.clipboardContents());
    try term.feed("ZWQ=\x1b\\");
    try testing.expectEqualStrings("splitted", term.clipboardContents());
    try testing.expectEqual(@as(u64, 5), term.clipboardChangeCount());
    try testing.expectEqual(@as(u64, 0), term.clipboardRejectCount());
}

test "clipboard: rejects NUL and oversized writes without changing previous contents" {
    var term = try vt.Terminal.init(testing.allocator, baseOptions(20, 5));
    defer term.deinit();

    // "keep"
    try term.feed("\x1b]52;c;a2VlcA==\x1b\\");
    try testing.expectEqualStrings("keep", term.clipboardContents());
    try testing.expectEqual(@as(u64, 1), term.clipboardChangeCount());

    // "a\0b": NUL is rejected for text pasted into a shell.
    try term.feed("\x1b]52;c;YQBi\x1b\\");
    try testing.expectEqualStrings("keep", term.clipboardContents());
    try testing.expectEqual(@as(u64, 1), term.clipboardChangeCount());
    try testing.expectEqual(@as(u64, 1), term.clipboardRejectCount());

    // One byte over the adapter limit must fail atomically.
    const big = try testing.allocator.alloc(u8, vt.terminal.max_clipboard_bytes + 1);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    const enc = try testing.allocator.alloc(u8, std.base64.standard.Encoder.calcSize(big.len));
    defer testing.allocator.free(enc);
    _ = std.base64.standard.Encoder.encode(enc, big);
    const seq = try std.fmt.allocPrint(testing.allocator, "\x1b]52;c;{s}\x1b\\", .{enc});
    defer testing.allocator.free(seq);
    try term.feed(seq);
    try testing.expectEqualStrings("keep", term.clipboardContents());
    try testing.expectEqual(@as(u64, 1), term.clipboardChangeCount());
    try testing.expectEqual(@as(u64, 2), term.clipboardRejectCount());
}

test "XTVERSION identity and XTGETTCAP parity" {
    var opts = baseOptions(20, 5);
    opts.xtversion = "a 0.1.0-test";
    var term = try vt.Terminal.init(testing.allocator, opts);
    defer term.deinit();

    try term.feed("\x1b[>q");
    try expectNext(&term, "\x1bP>|a 0.1.0-test\x1b\\");

    // TN reflects the configured terminfo name (Ghostty's primary name).
    try term.feed("\x1bP+q544e\x1b\\");
    try expectNext(&term, "\x1bP1+r544E=787465726D2D67686F73747479\x1b\\");

    // Values match the capability table used to generate xterm-ghostty.terminfo:
    // critical base fixes, truecolor, keyboard, decorations, clipboard.
    try term.feed("\x1bP+q6B6273\x1b\\");
    try expectNext(&term, "\x1bP1+r6B6273=7F\x1b\\"); // kbs = ^?
    try term.feed("\x1bP+q5365\x1b\\");
    try expectNext(&term, "\x1bP1+r5365=1B5B302071\x1b\\"); // Se = ESC[0 q
    try term.feed("\x1bP+q524742\x1b\\");
    try expectNext(&term, "\x1bP1+r524742=38\x1b\\"); // RGB = 8
    try term.feed("\x1bP+q636F6C6F7273\x1b\\");
    try expectNext(&term, "\x1bP1+r636F6C6F7273=323536\x1b\\"); // colors = 256
    try term.feed("\x1bP+q66756C6C6B6264\x1b\\");
    try expectNext(&term, "\x1bP1+r66756C6C6B6264\x1b\\"); // fullkbd boolean
    try term.feed("\x1bP+q536D756C78\x1b\\");
    try expectNext(&term, "\x1bP1+r536D756C78=5C455B343A25703125646D\x1b\\"); // Smulx
    try term.feed("\x1bP+q536D6F6C\x1b\\");
    try expectNext(&term, "\x1bP1+r536D6F6C=1B5B35336D\x1b\\"); // Smol = ESC[53m
    try term.feed("\x1bP+q4D73\x1b\\");
    try expectNext(&term, "\x1bP1+r4D73=5C455D35323B25703125733B25703225735C303037\x1b\\"); // Ms
}

test "modes: alternate screen, cursor keys, paste, mouse, focus, kitty flags" {
    var term = try vt.Terminal.init(testing.allocator, baseOptions(20, 4));
    defer term.deinit();
    var snap = vt.Snapshot.init(testing.allocator);
    defer snap.deinit();

    try term.feed("primary");
    _ = try updateAndCapture(&term, &snap);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("primary", rowText(&snap, 0, &buf));

    var m = term.modes();
    try testing.expectEqual(vt.Screen.primary, m.screen);
    try testing.expect(!m.isAltScreen());
    try testing.expect(m.cursor_visible);
    try testing.expect(!m.cursor_pending_wrap);
    try testing.expect(!m.app_cursor_keys);
    try testing.expect(!m.bracketed_paste);
    try testing.expect(!m.mouse_sgr);
    try testing.expect(!m.mouseReporting());
    try testing.expectEqual(@as(u8, 0), m.kitty_keyboard_flags);
    try testing.expect(!m.synchronized_output);
    try testing.expect(!m.report_color_scheme);
    try testing.expect(!m.reverse_video);

    // Alternate screen: cleared, cursor home, primary hidden.
    try term.feed("\x1b[?1049h");
    try testing.expectEqual(vt.Dirty.full, try updateAndCapture(&term, &snap));
    try testing.expectEqualStrings("", rowText(&snap, 0, &buf));
    m = term.modes();
    try testing.expectEqual(vt.Screen.alternate, m.screen);
    try testing.expect(m.isAltScreen());

    try term.feed("\x1b[?25l\x1b[?1h\x1b[?2004h\x1b[?1000h\x1b[?1002h\x1b[?1003h\x1b[?1006h\x1b[?1004h\x1b[?2031h\x1b[?1007h\x1b[?5h\x1b[>5u");
    m = term.modes();
    try testing.expect(!m.cursor_visible);
    try testing.expect(m.app_cursor_keys);
    try testing.expect(!m.app_keypad);
    try testing.expect(m.bracketed_paste);
    try testing.expect(!m.mouse_x10);
    try testing.expect(m.mouse_normal and m.mouse_button and m.mouse_any);
    try testing.expect(m.mouse_sgr);
    try testing.expect(!m.mouse_utf8 and !m.mouse_urxvt and !m.mouse_sgr_pixels);
    try testing.expect(m.mouse_alternate_scroll);
    try testing.expect(m.mouse_tracking);
    try testing.expect(m.mouseReporting());
    try testing.expect(m.focus_events);
    try testing.expect(m.report_color_scheme);
    try testing.expect(m.reverse_video);
    try testing.expectEqual(@as(u8, 5), m.kitty_keyboard_flags);
    try testing.expect(!m.synchronized_output);

    // Cursor visibility and reverse video reach the snapshot.
    _ = try updateAndCapture(&term, &snap);
    try testing.expect(!snap.cursor.visible);
    try testing.expect(snap.reverse_video);

    // Kitty flags stack: push 1, pop back to 5, pop to 0.
    try term.feed("\x1b[>1u");
    try testing.expectEqual(@as(u8, 1), term.modes().kitty_keyboard_flags);
    try term.feed("\x1b[<u");
    try testing.expectEqual(@as(u8, 5), term.modes().kitty_keyboard_flags);
    try term.feed("\x1b[<u\x1b[<u\x1b[<u");
    try testing.expectEqual(@as(u8, 0), term.modes().kitty_keyboard_flags);

    // Turning modes off clears flags; cursor visibility is a separate mode
    // and persists across the 1049 round trip unless explicitly restored.
    try term.feed("\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1006l\x1b[?1007l\x1b[?5l");
    m = term.modes();
    try testing.expect(!m.mouse_normal and !m.mouse_button and !m.mouse_any and !m.mouse_sgr);
    try testing.expect(!m.mouse_tracking);
    try testing.expect(!m.mouseReporting());
    try testing.expect(!m.reverse_video);
    try testing.expect(!m.cursor_visible);

    // Back to primary restores content and cursor position.
    try term.feed("\x1b[?1049l");
    try testing.expectEqual(vt.Dirty.full, try updateAndCapture(&term, &snap));
    try testing.expectEqualStrings("primary", rowText(&snap, 0, &buf));
    try testing.expect(!snap.reverse_video);
    try testing.expectEqual(vt.Screen.primary, term.modes().screen);
    try testing.expectEqual(@as(u16, 7), snap.cursor.x);
    try testing.expect(!term.modes().cursor_visible);

    try term.feed("\x1b[?25h");
    try testing.expect(term.modes().cursor_visible);

    // X10 mouse mode and format modes are reported individually.
    try term.feed("\x1b[?9h");
    m = term.modes();
    try testing.expect(m.mouse_x10);
    try testing.expect(m.mouseReporting());
    try testing.expect(m.mouse_tracking);
    try term.feed("\x1b[?9l\x1b[?1005h\x1b[?1015h\x1b[?1016h\x1b[?66h");
    m = term.modes();
    try testing.expect(!m.mouse_tracking);
    try testing.expect(!m.mouseReporting());
    try testing.expect(m.mouse_utf8 and m.mouse_urxvt and m.mouse_sgr_pixels);
    try testing.expect(m.app_keypad);
    try term.feed("\x1b[?1005l\x1b[?1015l\x1b[?1016l\x1b[?66l");
}

test "synchronized output (render hold) state and implicit release" {
    var term = try vt.Terminal.init(testing.allocator, baseOptions(20, 4));
    defer term.deinit();
    var snap = vt.Snapshot.init(testing.allocator);
    defer snap.deinit();

    try testing.expect(!term.isRenderHeld());
    try testing.expectEqual(@as(u64, 0), term.renderHoldChangeCount());
    try testing.expect(!term.modes().synchronized_output);

    try term.feed("\x1b[?2026h");
    try testing.expect(term.isRenderHeld());
    try testing.expectEqual(@as(u64, 1), term.renderHoldChangeCount());
    try testing.expect(term.modes().synchronized_output);

    // Capturing while held still works; callers decide when to draw.
    try term.feed("partial frame");
    try testing.expectEqual(vt.Dirty.full, try updateAndCapture(&term, &snap));
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("partial frame", rowText(&snap, 0, &buf));

    // Setting again does not re-fire the callback.
    try term.feed("\x1b[?2026h");
    try testing.expect(term.isRenderHeld());
    try testing.expectEqual(@as(u64, 1), term.renderHoldChangeCount());

    try term.feed("\x1b[?2026l");
    try testing.expect(!term.isRenderHeld());
    try testing.expectEqual(@as(u64, 2), term.renderHoldChangeCount());
    try testing.expect(!term.modes().synchronized_output);

    // Resize ends the hold (and fires the callback).
    try term.feed("\x1b[?2026h");
    try testing.expect(term.isRenderHeld());
    try term.resize(10, 4, 8, 16);
    try testing.expect(!term.isRenderHeld());
    try testing.expectEqual(@as(u64, 4), term.renderHoldChangeCount());
    try testing.expect(!term.modes().synchronized_output);

    // RIS ends the hold too.
    try term.feed("\x1b[?2026h");
    try testing.expect(term.isRenderHeld());
    try term.feed("\x1bc");
    try testing.expect(!term.isRenderHeld());
    try testing.expectEqual(@as(u64, 6), term.renderHoldChangeCount());

    // DECRQM reports the current state through the response buffer.
    try term.feed("\x1b[?2026$p");
    try expectNext(&term, "\x1b[?2026;2$y");
    try term.feed("\x1b[?2026h\x1b[?2026$p");
    try expectNext(&term, "\x1b[?2026;1$y");
    try term.feed("\x1b[?2026l");
}

test "colour scheme 2031: query, unsolicited report on change, gating" {
    var term = try vt.Terminal.init(testing.allocator, .{ .cols = 10, .rows = 3, .color_scheme = .light });
    defer term.deinit();

    try testing.expectEqual(vt.ColorScheme.light, term.colorScheme());
    try term.feed("\x1b[?996n");
    try expectNext(&term, "\x1b[?997;2n");

    // Mode 2031 off: changing the scheme queues nothing.
    try term.setColorScheme(.dark);
    try testing.expectEqual(vt.ColorScheme.dark, term.colorScheme());
    try testing.expectEqual(@as(usize, 0), term.pendingResponses().len);
    try term.feed("\x1b[?996n");
    try expectNext(&term, "\x1b[?997;1n");

    // Mode 2031 on: change queues CSI ? 997 ; n n.
    try term.feed("\x1b[?2031h");
    try testing.expect(term.modes().report_color_scheme);
    try term.setColorScheme(.light);
    try expectNext(&term, "\x1b[?997;2n");

    // Setting the same scheme again still reports (explicit refresh).
    try term.setColorScheme(.light);
    try expectNext(&term, "\x1b[?997;2n");

    // Disabling mode 2031 stops unsolicited reports again.
    try term.feed("\x1b[?2031l");
    try testing.expect(!term.modes().report_color_scheme);
    try term.setColorScheme(.dark);
    try testing.expectEqual(@as(usize, 0), term.pendingResponses().len);
}

test "resize and reflow: columns wrap/unwrap, rows spill/pull scrollback" {
    var term = try vt.Terminal.init(testing.allocator, baseOptions(80, 24));
    defer term.deinit();
    var snap = vt.Snapshot.init(testing.allocator);
    defer snap.deinit();
    var buf: [256]u8 = undefined;

    var a100: [100]u8 = undefined;
    @memset(&a100, 'A');
    var exp80: [80]u8 = undefined;
    @memset(&exp80, 'A');
    var exp40: [40]u8 = undefined;
    @memset(&exp40, 'A');

    try term.feed(&a100);
    try term.feed("\r\ntail");
    _ = try updateAndCapture(&term, &snap);
    try testing.expectEqualStrings(&exp80, rowText(&snap, 0, &buf));
    try testing.expectEqualStrings(exp80[0..20], rowText(&snap, 1, &buf));
    try testing.expectEqualStrings("tail", rowText(&snap, 2, &buf));
    try testing.expectEqual(@as(u16, 4), snap.cursor.x);
    try testing.expectEqual(@as(u16, 2), snap.cursor.y);

    try term.resize(40, 24, 8, 16);
    try testing.expectEqual(vt.Dirty.full, try updateAndCapture(&term, &snap));
    try testing.expectEqual(@as(u16, 40), snap.cols);
    try testing.expectEqualStrings(&exp40, rowText(&snap, 0, &buf));
    try testing.expectEqualStrings(&exp40, rowText(&snap, 1, &buf));
    try testing.expectEqualStrings(exp80[0..20], rowText(&snap, 2, &buf));
    try testing.expectEqualStrings("tail", rowText(&snap, 3, &buf));
    try testing.expectEqual(@as(u16, 4), snap.cursor.x);
    try testing.expectEqual(@as(u16, 3), snap.cursor.y);

    try term.resize(80, 24, 8, 16);
    _ = try updateAndCapture(&term, &snap);
    try testing.expectEqualStrings(&exp80, rowText(&snap, 0, &buf));
    try testing.expectEqualStrings(exp80[0..20], rowText(&snap, 1, &buf));
    try testing.expectEqualStrings("tail", rowText(&snap, 2, &buf));
    try testing.expectEqual(@as(u16, 4), snap.cursor.x);
    try testing.expectEqual(@as(u16, 2), snap.cursor.y);

    // Shrinking rows pushes top lines into scrollback; growing pulls them back.
    term.reset();
    var line_buf: [16]u8 = undefined;
    for (0..24) |i| {
        const line = try std.fmt.bufPrint(&line_buf, "r{d:0>2}", .{i});
        try term.feed(line);
        if (i + 1 < 24) try term.feed("\r\n");
    }
    _ = try updateAndCapture(&term, &snap);
    try testing.expectEqualStrings("r00", rowText(&snap, 0, &buf));

    try term.resize(80, 10, 8, 16);
    _ = try updateAndCapture(&term, &snap);
    try testing.expectEqual(@as(usize, 24), term.totalRows());
    try testing.expectEqual(@as(usize, 14), term.scrollbackRows());
    const bar = try term.scrollbarInfo();
    try testing.expectEqual(@as(u64, 24), bar.total);
    try testing.expectEqual(@as(u64, 14), bar.offset);
    try testing.expectEqual(@as(u64, 10), bar.len);
    try testing.expectEqual(@as(u16, 10), snap.rows);
    try testing.expectEqualStrings("r14", rowText(&snap, 0, &buf));
    try testing.expectEqualStrings("r23", rowText(&snap, 9, &buf));

    try term.resize(80, 24, 8, 16);
    _ = try updateAndCapture(&term, &snap);
    try testing.expectEqual(@as(usize, 0), term.scrollbackRows());
    try testing.expectEqualStrings("r00", rowText(&snap, 0, &buf));
    try testing.expectEqualStrings("r23", rowText(&snap, 23, &buf));
    try testing.expect(term.viewportActive());

    // Invalid sizes are rejected without touching the terminal.
    try testing.expectError(error.InvalidValue, term.resize(0, 24, 8, 16));
    try testing.expectError(error.InvalidValue, term.resize(80, 0, 8, 16));
}

test "scrollback viewport: top/bottom/delta/row, scrollbar info, cursor visibility" {
    var term = try vt.Terminal.init(testing.allocator, baseOptions(80, 24));
    defer term.deinit();
    var snap = vt.Snapshot.init(testing.allocator);
    defer snap.deinit();
    var buf: [96]u8 = undefined;
    var line_buf: [16]u8 = undefined;

    for (0..150) |i| {
        const line = try std.fmt.bufPrint(&line_buf, "line {d:0>3}", .{i});
        try term.feed(line);
        if (i + 1 < 150) try term.feed("\r\n");
    }
    _ = try updateAndCapture(&term, &snap);
    try testing.expectEqual(@as(usize, 150), term.totalRows());
    try testing.expectEqual(@as(usize, 126), term.scrollbackRows());
    try testing.expect(term.viewportActive());
    var bar = try term.scrollbarInfo();
    try testing.expectEqual(vt.Scrollbar{ .total = 150, .offset = 126, .len = 24 }, bar);
    try testing.expectEqualStrings("line 126", rowText(&snap, 0, &buf));
    try testing.expectEqualStrings("line 149", rowText(&snap, 23, &buf));
    try testing.expect(snap.cursor.in_viewport);
    try testing.expectEqual(@as(u16, 8), snap.cursor.x);
    try testing.expectEqual(@as(u16, 23), snap.cursor.y);

    // Top of scrollback: full redraw, cursor scrolled out of the viewport.
    try term.scrollViewportTop();
    try testing.expect(!term.viewportActive());
    try testing.expectEqual(vt.Dirty.full, try updateAndCapture(&term, &snap));
    try testing.expectEqualStrings("line 000", rowText(&snap, 0, &buf));
    try testing.expectEqualStrings("line 023", rowText(&snap, 23, &buf));
    try testing.expect(!snap.cursor.in_viewport);
    try testing.expectEqual(@as(u16, 0), snap.cursor.x);
    try testing.expectEqual(@as(u16, 0), snap.cursor.y);
    bar = try term.scrollbarInfo();
    try testing.expectEqual(@as(u64, 0), bar.offset);

    // Bottom then -3 lines.
    try term.scrollViewportBottom();
    try testing.expect(term.viewportActive());
    _ = try updateAndCapture(&term, &snap);
    try term.scrollViewportDelta(-3);
    try testing.expect(!term.viewportActive());
    try testing.expect(try updateAndCapture(&term, &snap) != .none);
    try testing.expectEqualStrings("line 123", rowText(&snap, 0, &buf));
    try testing.expectEqualStrings("line 146", rowText(&snap, 23, &buf));
    try testing.expect(!snap.cursor.in_viewport);
    bar = try term.scrollbarInfo();
    try testing.expectEqual(@as(u64, 123), bar.offset);

    // Absolute row offset (scrollbar drag) and clamping at the bottom.
    try term.scrollViewportRow(10);
    _ = try updateAndCapture(&term, &snap);
    try testing.expectEqualStrings("line 010", rowText(&snap, 0, &buf));
    try testing.expectEqual(@as(u64, 10), (try term.scrollbarInfo()).offset);
    try testing.expect(!term.viewportActive());

    try term.scrollViewportRow(10_000);
    try testing.expect(term.viewportActive());
    try testing.expectEqual(@as(u64, 126), (try term.scrollbarInfo()).offset);
    _ = try updateAndCapture(&term, &snap);
    try testing.expectEqualStrings("line 126", rowText(&snap, 0, &buf));

    // Positive delta from the bottom stays clamped at the bottom.
    try term.scrollViewportDelta(5);
    try testing.expect(term.viewportActive());
    try testing.expectEqual(@as(u64, 126), (try term.scrollbarInfo()).offset);

    // Semantic prompt scrolling is a harmless no-op without OSC 133 markers.
    try term.scrollViewportDeltaPrompt(-1);
    try testing.expect(term.viewportActive());

    // Scrollback limit getter/setter.
    try testing.expectEqual(@as(usize, 500), term.scrollbackLimit());
    try term.setScrollbackLimit(50);
    try testing.expectEqual(@as(usize, 50), term.scrollbackLimit());

    // Alt screen has no scrollback: viewport stays active/clamped.
    try term.feed("\x1b[?1049h");
    try term.scrollViewportTop();
    try testing.expect(term.viewportActive());
    _ = try updateAndCapture(&term, &snap);
    try testing.expectEqualStrings("", rowText(&snap, 0, &buf));
}

test "large scrollback retains history beyond one library page" {
    var term = try vt.Terminal.init(testing.allocator, .{
        .cols = 20,
        .rows = 5,
        .scrollback_limit = 100_000,
    });
    defer term.deinit();

    var line_buf: [32]u8 = undefined;
    var i: usize = 0;
    while (i < 4000) : (i += 1) {
        const line = try std.fmt.bufPrint(&line_buf, "line {d}\r\n", .{i});
        try term.feed(line);
    }
    // The library's 10 kB byte default would prune this to roughly one
    // ~400 KiB page; the unlimited byte option must let the line limit rule.
    try testing.expect(term.scrollbackRows() > 1000);
}

test "selection: set/clear, selected flags, selectedText, selectAll, hyperlink" {
    var term = try vt.Terminal.init(testing.allocator, baseOptions(20, 5));
    defer term.deinit();
    var snap = vt.Snapshot.init(testing.allocator);
    defer snap.deinit();

    try term.feed("Hello, world!\r\nsecond line\r\nlink \x1b]8;;https://example.com\x1b\\here\x1b]8;;\x1b\\ end");
    _ = try updateAndCapture(&term, &snap);

    try testing.expect(!term.hasSelection());
    try testing.expect(try term.selectedText(testing.allocator) == null);
    try testing.expect(snap.cellAt(5, 2).hyperlink);
    try testing.expect(!snap.cellAt(0, 0).hyperlink);
    try testing.expect(!snap.cellAt(9, 2).hyperlink);

    // Single-line selection "Hello".
    try term.setSelection(.{ .start = vt.Point.active(0, 0), .end = vt.Point.active(4, 0) });
    try testing.expect(term.hasSelection());
    try testing.expect(try updateAndCapture(&term, &snap) != .none);
    try testing.expect(snap.cellAt(0, 0).selected);
    try testing.expect(snap.cellAt(4, 0).selected);
    try testing.expect(!snap.cellAt(5, 0).selected);
    try testing.expect(!snap.cellAt(0, 1).selected);
    {
        const text = (try term.selectedText(testing.allocator)).?;
        defer testing.allocator.free(text);
        try testing.expectEqualStrings("Hello", text);
    }

    // Selection spanning two rows.
    try term.setSelection(.{ .start = vt.Point.active(7, 0), .end = vt.Point.active(5, 1) });
    {
        const text = (try term.selectedText(testing.allocator)).?;
        defer testing.allocator.free(text);
        try testing.expectEqualStrings("world!\nsecond", text);
    }

    // Reversed direction yields the same text in reading order.
    try term.setSelection(.{ .start = vt.Point.active(5, 1), .end = vt.Point.active(0, 0) });
    {
        const text = (try term.selectedText(testing.allocator)).?;
        defer testing.allocator.free(text);
        try testing.expectEqualStrings("Hello, world!\nsecond", text);
    }

    // Rectangle selection: one column block per row.
    try term.setSelection(.{ .start = vt.Point.active(0, 0), .end = vt.Point.active(2, 1), .rectangle = true });
    {
        const text = (try term.selectedText(testing.allocator)).?;
        defer testing.allocator.free(text);
        try testing.expectEqualStrings("Hel\nsec", text);
    }

    // Select all (unwrap + trim plain text).
    try term.selectAll();
    try testing.expect(term.hasSelection());
    {
        const text = (try term.selectedText(testing.allocator)).?;
        defer testing.allocator.free(text);
        try testing.expectEqualStrings("Hello, world!\nsecond line\nlink here end", text);
    }

    // Selection can be extracted with a different allocator than the
    // terminal's; snapshot capture before freeing must still show flags.
    _ = try updateAndCapture(&term, &snap);
    try testing.expect(snap.cellAt(0, 2).selected);
    try testing.expect(snap.cellAt(12, 2).selected);

    // Clearing returns to null text.
    term.clearSelection();
    try testing.expect(!term.hasSelection());
    try testing.expect(try term.selectedText(testing.allocator) == null);
    _ = try updateAndCapture(&term, &snap);
    try testing.expect(!snap.cellAt(0, 0).selected);

    // Out-of-bounds points are rejected.
    try testing.expectError(error.InvalidValue, term.setSelection(.{ .start = vt.Point.active(99, 0), .end = vt.Point.active(0, 0) }));
    try testing.expectError(error.InvalidValue, term.setSelection(.{ .start = vt.Point.active(0, 0), .end = vt.Point.active(0, 99) }));

    // Hyperlink URI lookup via grid ref (the render state has only a flag).
    term.clearSelection();
    var ubuf: [64]u8 = undefined;
    const uri = (try term.hyperlinkUri(vt.Point.active(5, 2), &ubuf)).?;
    try testing.expectEqualStrings("https://example.com", uri);
    try testing.expect(try term.hyperlinkUri(vt.Point.active(0, 0), &ubuf) == null);
    try testing.expect(try term.hyperlinkUri(vt.Point.active(9, 2), &ubuf) == null);
    var tiny: [3]u8 = undefined;
    try testing.expectError(error.OutOfSpace, term.hyperlinkUri(vt.Point.active(5, 2), &tiny));
    try testing.expectError(error.InvalidValue, term.hyperlinkUri(vt.Point.active(99, 2), &ubuf));
}

test "colours: defaults, palette, live theme update, OSC overrides" {
    const fg2 = vt.rgb(0x22, 0x33, 0x44);
    const bg2 = vt.rgb(0x04, 0x05, 0x06);
    var palette: [256]vt.Rgb = std.mem.zeroes([256]vt.Rgb);
    palette[1] = vt.rgb(10, 20, 30);
    palette[2] = vt.rgb(40, 50, 60);

    var opts = baseOptions(12, 4);
    opts.palette = &palette;
    var term = try vt.Terminal.init(testing.allocator, opts);
    defer term.deinit();
    var snap = vt.Snapshot.init(testing.allocator);
    defer snap.deinit();

    try testing.expectEqual(vt.DefaultColors{ .foreground = FG, .background = BG, .cursor = CUR }, term.defaultColors());
    var pal = try term.defaultPalette();
    try testing.expectEqual(vt.rgb(10, 20, 30), pal[1]);
    try testing.expectEqual(vt.rgb(40, 50, 60), pal[2]);
    pal = try term.colorPalette();
    try testing.expectEqual(vt.rgb(10, 20, 30), pal[1]);

    // SGR 31 -> palette index 1 through the host-supplied palette.
    try term.feed("\x1b[31mA\x1b[32mB\x1b[0m");
    _ = try updateAndCapture(&term, &snap);
    try testing.expectEqual(vt.rgb(10, 20, 30), snap.cellAt(0, 0).fg);
    try testing.expectEqual(vt.rgb(40, 50, 60), snap.cellAt(1, 0).fg);
    try testing.expectEqual(FG, snap.colors.foreground);
    try testing.expectEqual(BG, snap.colors.background);

    // Live theme change: new default fg/bg, cursor default cleared.
    try term.setDefaultColors(.{ .foreground = fg2, .background = bg2, .cursor = null });
    try testing.expectEqual(vt.DefaultColors{ .foreground = fg2, .background = bg2, .cursor = null }, term.defaultColors());

    // Existing default-coloured cells pick up the new defaults; explicit
    // palette colours are unchanged.
    try term.feed("\x1b[2;1HC");
    _ = try updateAndCapture(&term, &snap);
    try testing.expectEqual(vt.rgb(10, 20, 30), snap.cellAt(0, 0).fg);
    try testing.expectEqual(bg2, snap.cellAt(0, 0).bg);
    {
        const c_cell = snap.cellAt(0, 1);
        try testing.expectEqualStrings("C", snap.text(c_cell));
        try testing.expectEqual(fg2, c_cell.fg);
        try testing.expectEqual(bg2, c_cell.bg);
        try testing.expect(c_cell.fg_is_default and c_cell.bg_is_default);
    }
    try testing.expectEqual(fg2, snap.colors.foreground);
    try testing.expectEqual(bg2, snap.colors.background);
    try testing.expect(!snap.colors.cursor_explicit);
    try testing.expectEqual(fg2, snap.colors.cursorColor());

    // Palette replacement is picked up by existing palette-indexed cells.
    var palette2: [256]vt.Rgb = std.mem.zeroes([256]vt.Rgb);
    palette2[1] = vt.rgb(99, 88, 77);
    palette2[2] = vt.rgb(11, 22, 33);
    try term.setPalette(&palette2);
    pal = try term.defaultPalette();
    try testing.expectEqual(vt.rgb(99, 88, 77), pal[1]);
    _ = try updateAndCapture(&term, &snap);
    try testing.expectEqual(vt.rgb(99, 88, 77), snap.cellAt(0, 0).fg);
    try testing.expectEqual(vt.rgb(11, 22, 33), snap.cellAt(1, 0).fg);
    try testing.expectEqual(vt.rgb(99, 88, 77), snap.colors.palette[1]);

    // OSC 10 overrides the effective foreground only: defaultColors() still
    // reports the host default, while cells and snapshot colours use the
    // override.
    try term.feed("\x1b]10;#112233\x07\x1b[3;1HD");
    _ = try updateAndCapture(&term, &snap);
    try testing.expectEqual(vt.rgb(0x11, 0x22, 0x33), snap.colors.foreground);
    try testing.expectEqual(fg2, term.defaultColors().foreground);
    try testing.expectEqual(vt.rgb(0x11, 0x22, 0x33), snap.cellAt(0, 2).fg);

    // Clearing host defaults returns to the library defaults; null palette
    // restores the library default palette.
    try term.setDefaultColors(.{});
    try testing.expectEqual(vt.DefaultColors{}, term.defaultColors());
    try term.setPalette(null);
    try testing.expectEqual((try term.defaultPalette())[1], (try term.colorPalette())[1]);
    _ = try updateAndCapture(&term, &snap);
    try testing.expect(!snap.colors.cursor_explicit);
    try testing.expectEqual(snap.colors.foreground, snap.colors.cursorColor());

    // OSC 12 sets the cursor colour explicitly (used by tmux to blend the
    // copy-mode cursor into the background while scrolling); OSC 112 resets it.
    try term.feed("\x1b]12;#002b36\x07");
    _ = try updateAndCapture(&term, &snap);
    try testing.expect(snap.colors.cursor_explicit);
    try testing.expectEqual(vt.rgb(0x00, 0x2b, 0x36), snap.colors.cursorColor());
    try term.feed("\x1b]112\x07");
    _ = try updateAndCapture(&term, &snap);
    try testing.expect(!snap.colors.cursor_explicit);
    try testing.expectEqual(snap.colors.foreground, snap.colors.cursorColor());
}

test "key encoding: legacy, DECCKM, DECBKM, Kitty flags" {
    var term = try vt.Terminal.init(testing.allocator, baseOptions(20, 5));
    defer term.deinit();
    var ke = try vt.KeyEncoder.init();
    defer ke.deinit();
    var buf: [128]u8 = undefined;

    const a_ev = vt.KeyEvent{ .key = @intCast(c.GHOSTTY_KEY_A), .utf8 = "a", .unshifted_codepoint = 'a' };
    const ctrl_c = vt.KeyEvent{ .key = @intCast(c.GHOSTTY_KEY_C), .mods = .{ .ctrl = true }, .utf8 = "c", .unshifted_codepoint = 'c' };
    const up = vt.KeyEvent{ .key = @intCast(c.GHOSTTY_KEY_ARROW_UP) };

    try ke.sync(&term);
    try testing.expectEqualStrings("a", try ke.encode(a_ev, &buf));
    try testing.expectEqualStrings("\x03", try ke.encode(ctrl_c, &buf));
    try testing.expectEqualStrings("\x1b[A", try ke.encode(up, &buf));
    try testing.expectEqualStrings("\x1b[1;2A", try ke.encode(.{ .key = @intCast(c.GHOSTTY_KEY_ARROW_UP), .mods = .{ .shift = true } }, &buf));
    try testing.expectEqualStrings("\r", try ke.encode(.{ .key = @intCast(c.GHOSTTY_KEY_ENTER) }, &buf));
    try testing.expectEqualStrings("\x7f", try ke.encode(.{ .key = @intCast(c.GHOSTTY_KEY_BACKSPACE) }, &buf));
    try testing.expectEqualStrings("\t", try ke.encode(.{ .key = @intCast(c.GHOSTTY_KEY_TAB) }, &buf));
    try testing.expectEqualStrings("\x1b", try ke.encode(.{ .key = @intCast(c.GHOSTTY_KEY_ESCAPE) }, &buf));
    try testing.expectEqualStrings("\x1bOP", try ke.encode(.{ .key = @intCast(c.GHOSTTY_KEY_F1) }, &buf));
    try testing.expectEqualStrings("\x1b[3~", try ke.encode(.{ .key = @intCast(c.GHOSTTY_KEY_DELETE) }, &buf));
    try testing.expectEqualStrings("A", try ke.encode(.{ .key = @intCast(c.GHOSTTY_KEY_A), .mods = .{ .shift = true }, .utf8 = "A", .unshifted_codepoint = 'a' }, &buf));

    // Empty events (no key, no text) produce no bytes.
    try testing.expectEqualStrings("", try ke.encode(.{}, &buf));

    // Out-of-space is reported, not truncated.
    var tiny_buf: [2]u8 = undefined;
    try testing.expectError(error.OutOfSpace, ke.encode(up, &tiny_buf));
    var empty_buf: [0]u8 = undefined;
    try testing.expectError(error.OutOfSpace, ke.encode(a_ev, &empty_buf));

    // DECCKM (mode 1): arrows switch to SS3.
    try term.feed("\x1b[?1h");
    try ke.sync(&term);
    try testing.expectEqualStrings("\x1bOA", try ke.encode(up, &buf));
    try testing.expectEqualStrings("\x1b[1;2A", try ke.encode(.{ .key = @intCast(c.GHOSTTY_KEY_ARROW_UP), .mods = .{ .shift = true } }, &buf));
    try term.feed("\x1b[?1l");
    try ke.sync(&term);
    try testing.expectEqualStrings("\x1b[A", try ke.encode(up, &buf));

    // DECBKM (mode 67): backspace sends BS instead of DEL.
    try term.feed("\x1b[?67h");
    try ke.sync(&term);
    try testing.expectEqualStrings("\x08", try ke.encode(.{ .key = @intCast(c.GHOSTTY_KEY_BACKSPACE) }, &buf));
    try term.feed("\x1b[?67l");

    // Kitty keyboard protocol flags stack top is copied by sync().
    try term.feed("\x1b[>1u");
    try ke.sync(&term);
    try testing.expectEqualStrings("\x1b[A", try ke.encode(up, &buf));
    try testing.expectEqualStrings("\x1b[99;5u", try ke.encode(ctrl_c, &buf));
    try testing.expectEqualStrings("a", try ke.encode(a_ev, &buf));

    try term.feed("\x1b[>5u");
    try ke.sync(&term);
    try testing.expectEqualStrings("a", try ke.encode(a_ev, &buf));
    try testing.expectEqualStrings("\x1b[99;5u", try ke.encode(ctrl_c, &buf));

    // Flags 1+2 (disambiguate + report events): release is reported as CSI u.
    try term.feed("\x1b[>3u");
    try ke.sync(&term);
    try testing.expectEqualStrings("a", try ke.encode(a_ev, &buf));
    try testing.expectEqualStrings("\x1b[97;1:3u", try ke.encode(.{ .action = .release, .key = @intCast(c.GHOSTTY_KEY_A), .utf8 = "a", .unshifted_codepoint = 'a' }, &buf));
    try testing.expectEqualStrings("a", try ke.encode(.{ .action = .repeat, .key = @intCast(c.GHOSTTY_KEY_A), .utf8 = "a", .unshifted_codepoint = 'a' }, &buf));

    // Neovim enables flags 1+2 and expects Shift+; to arrive as ':' text.
    // The consumed Shift is what turns the event from a Kitty chord into text.
    const shift_semi = vt.KeyEvent{
        .key = @intCast(c.GHOSTTY_KEY_SEMICOLON),
        .mods = .{ .shift = true },
        .consumed_mods = .{ .shift = true },
        .utf8 = ":",
        .unshifted_codepoint = ';',
    };
    try testing.expectEqualStrings(":", try ke.encode(shift_semi, &buf));
    try testing.expectEqualStrings("{", try ke.encode(.{
        .key = @intCast(c.GHOSTTY_KEY_BRACKET_LEFT),
        .mods = .{ .shift = true },
        .consumed_mods = .{ .shift = true },
        .utf8 = "{",
        .unshifted_codepoint = '[',
    }, &buf));
    try testing.expectEqualStrings("}", try ke.encode(.{
        .key = @intCast(c.GHOSTTY_KEY_BRACKET_RIGHT),
        .mods = .{ .shift = true },
        .consumed_mods = .{ .shift = true },
        .utf8 = "}",
        .unshifted_codepoint = ']',
    }, &buf));
    // Without consumed_mods the encoder reports a shifted key chord instead.
    try testing.expectEqualStrings("\x1b[59;2u", try ke.encode(.{
        .key = @intCast(c.GHOSTTY_KEY_SEMICOLON),
        .mods = .{ .shift = true },
        .utf8 = ":",
        .unshifted_codepoint = ';',
    }, &buf));

    // Pop all Kitty flags: legacy encoding returns.
    try term.feed("\x1b[<u\x1b[<u\x1b[<u\x1b[<u");
    try ke.sync(&term);
    try testing.expectEqualStrings("a", try ke.encode(a_ev, &buf));
    try testing.expectEqualStrings("\x03", try ke.encode(ctrl_c, &buf));
}

test "mouse encoding: modes, formats, wheel, modifiers, motion dedup, padding" {
    var term = try vt.Terminal.init(testing.allocator, baseOptions(80, 24));
    defer term.deinit();
    var me = try vt.MouseEncoder.init();
    defer me.deinit();
    var buf: [128]u8 = undefined;
    const geom: vt.MouseGeometry = .{
        .screen_width = 640,
        .screen_height = 384,
        .cell_width = 8,
        .cell_height = 16,
    };
    const at = vt.SurfacePosition{ .x = 20, .y = 20 };

    // Tracking off: nothing is emitted.
    try me.sync(&term, geom);
    try testing.expectEqualStrings("", try me.encode(.{ .action = .press, .button = .left, .pos = at }, &buf));

    // Mode 1000 + SGR 1006: press/release buttons and wheel.
    try term.feed("\x1b[?1000h\x1b[?1006h");
    try me.sync(&term, geom);
    try testing.expectEqualStrings("\x1b[<0;3;2M", try me.encode(.{ .action = .press, .button = .left, .pos = at }, &buf));
    try testing.expectEqualStrings("\x1b[<0;3;2m", try me.encode(.{ .action = .release, .button = .left, .pos = at }, &buf));
    try testing.expectEqualStrings("\x1b[<2;3;2M", try me.encode(.{ .action = .press, .button = .right, .pos = at }, &buf));
    try testing.expectEqualStrings("\x1b[<1;3;2M", try me.encode(.{ .action = .press, .button = .middle, .pos = at }, &buf));
    try testing.expectEqualStrings("\x1b[<64;3;2M", try me.encode(.{ .action = .press, .button = .four, .pos = at }, &buf));
    try testing.expectEqualStrings("\x1b[<65;3;2M", try me.encode(.{ .action = .press, .button = .five, .pos = at }, &buf));
    try testing.expectEqualStrings("\x1b[<66;3;2M", try me.encode(.{ .action = .press, .button = .six, .pos = at }, &buf));
    try testing.expectEqualStrings("\x1b[<67;3;2M", try me.encode(.{ .action = .press, .button = .seven, .pos = at }, &buf));
    try testing.expectEqualStrings("\x1b[<20;3;2M", try me.encode(.{ .action = .press, .button = .left, .mods = .{ .ctrl = true, .shift = true }, .pos = at }, &buf));

    // Mode 1002 (button-event): drag motion is reported, same-cell motion is
    // deduplicated, release uses the last cell.
    try term.feed("\x1b[?1000l\x1b[?1002h");
    try me.sync(&term, geom);
    try me.setAnyButtonPressed(true);
    try testing.expectEqualStrings("\x1b[<32;3;2M", try me.encode(.{ .action = .motion, .button = .left, .pos = at }, &buf));
    try testing.expectEqualStrings("", try me.encode(.{ .action = .motion, .button = .left, .pos = at }, &buf));
    const at2 = vt.SurfacePosition{ .x = 27, .y = 20 };
    try testing.expectEqualStrings("\x1b[<32;4;2M", try me.encode(.{ .action = .motion, .button = .left, .pos = at2 }, &buf));
    try me.setAnyButtonPressed(false);
    try testing.expectEqualStrings("\x1b[<0;4;2m", try me.encode(.{ .action = .release, .button = .left, .pos = at2 }, &buf));
    // Motion with no button in 1002 mode is ignored.
    try testing.expectEqualStrings("", try me.encode(.{ .action = .motion, .pos = at }, &buf));

    // Mode 1003 (any-event): motion without buttons reports button 3 + 32.
    try term.feed("\x1b[?1002l\x1b[?1003h");
    try me.sync(&term, geom);
    try testing.expectEqualStrings("\x1b[<35;5;3M", try me.encode(.{ .action = .motion, .pos = .{ .x = 36, .y = 36 } }, &buf));

    // Legacy X10 format: ESC [ M Cs Cx Cy with 32-based encoding.
    try term.feed("\x1b[?1003l\x1b[?1006l\x1b[?1000h");
    try me.sync(&term, geom);
    try testing.expectEqualStrings("\x1b[M #\"", try me.encode(.{ .action = .press, .button = .left, .pos = at }, &buf));
    try testing.expectEqualStrings("\x1b[M##\"", try me.encode(.{ .action = .release, .button = .left, .pos = at }, &buf));

    // SGR-Pixels (1016) reports pixel coordinates.
    try term.feed("\x1b[?1006h\x1b[?1016h");
    try me.sync(&term, geom);
    try testing.expectEqualStrings("\x1b[<0;20;20M", try me.encode(.{ .action = .press, .button = .left, .pos = at }, &buf));

    // Padding shifts the cell origin.
    try term.feed("\x1b[?1016l\x1b[?1006l\x1b[?1000l\x1b[?1000h\x1b[?1006h");
    const padded: vt.MouseGeometry = .{
        .screen_width = 640,
        .screen_height = 384,
        .cell_width = 8,
        .cell_height = 16,
        .padding_left = 16,
        .padding_top = 8,
    };
    try me.sync(&term, padded);
    try testing.expectEqualStrings("\x1b[<0;3;2M", try me.encode(.{ .action = .press, .button = .left, .pos = .{ .x = 36, .y = 28 } }, &buf));

    // Tracking disabled again -> no output.
    try term.feed("\x1b[?1000l\x1b[?1006l");
    try me.sync(&term, geom);
    try testing.expectEqualStrings("", try me.encode(.{ .action = .press, .button = .left, .pos = at }, &buf));

    // Geometry validation and buffer-too-small handling.
    try testing.expectError(error.InvalidValue, me.sync(&term, .{ .screen_width = 10, .screen_height = 10, .cell_width = 0, .cell_height = 1 }));
    var zero_buf: [0]u8 = undefined;
    try testing.expectError(error.OutOfSpace, me.encode(.{ .action = .press, .button = .left, .pos = at }, &zero_buf));
}

test "paste: plain, bracketed, unsafe rejection, allow override, safety check" {
    var term = try vt.Terminal.init(testing.allocator, baseOptions(20, 5));
    defer term.deinit();

    try testing.expect(vt.Terminal.pasteIsSafe("hello world"));
    try testing.expect(!vt.Terminal.pasteIsSafe("a\nb"));
    try testing.expect(!vt.Terminal.pasteIsSafe("a\rb"));
    try testing.expect(!vt.Terminal.pasteIsSafe("x\x1b[201~y"));
    try testing.expect(vt.Terminal.pasteIsSafe("x\x1b[1;5Ay"));

    // Empty paste is a no-op.
    try testing.expect(!try term.paste("", false));
    try testing.expectEqual(@as(usize, 0), term.pendingResponses().len);

    // Unbracketed plain text passes through.
    try testing.expect(try term.paste("hello", false));
    try expectNext(&term, "hello");

    // Unbracketed newline/CR/paste-end marker are rejected without queueing.
    try testing.expectError(error.Rejected, term.paste("a\nb", false));
    try testing.expectError(error.Rejected, term.paste("a\rb", false));
    try testing.expectError(error.Rejected, term.paste("x\x1b[201~y", false));
    try testing.expectEqual(@as(usize, 0), term.pendingResponses().len);

    // allow_unsafe lets them through, with newlines rewritten to CR.
    try testing.expect(try term.paste("a\nb", true));
    try expectNext(&term, "a\rb");
    try testing.expect(try term.paste("a\rb", true));
    try expectNext(&term, "a\rb");

    // Control ESC bytes are replaced by spaces; paste-end marker is neutralised.
    try testing.expect(try term.paste("x\x1by", false));
    try expectNext(&term, "x y");
    try testing.expect(try term.paste("x\x1b[201~y", true));
    try expectNext(&term, "x [201~y");

    // Bracketed paste (mode 2004): frame is added, newlines are preserved.
    try term.feed("\x1b[?2004h");
    try testing.expect(try term.paste("hello", false));
    try expectNext(&term, "\x1b[200~hello\x1b[201~");
    try testing.expect(try term.paste("a\nb", false));
    try expectNext(&term, "\x1b[200~a\nb\x1b[201~");

    // The paste-end marker inside the payload is rejected even bracketed.
    try testing.expectError(error.Rejected, term.paste("x\x1b[201~y", false));
    try testing.expectEqual(@as(usize, 0), term.pendingResponses().len);
    try testing.expect(try term.paste("x\x1b[201~y", true));
    try expectNext(&term, "\x1b[200~x [201~y\x1b[201~");

    // Pasting does not feed the terminal's screen; it only queues PTY input.
    try term.feed("\x1b[?2004l");
    var snap = vt.Snapshot.init(testing.allocator);
    defer snap.deinit();
    _ = try updateAndCapture(&term, &snap);
    var rbuf: [32]u8 = undefined;
    try testing.expectEqualStrings("", rowText(&snap, 0, &rbuf));
}

test "Kitty graphics: placement in snapshot, raw pixels, alt-screen survival" {
    var term = try vt.Terminal.init(testing.allocator, .{
        .cols = 80,
        .rows = 24,
        .kitty_storage_limit = 16 * 1024 * 1024,
        .foreground = FG,
        .background = BG,
    });
    defer term.deinit();
    var snap = vt.Snapshot.init(testing.allocator);
    defer snap.deinit();

    try term.feed("\x1b[10;5H"); // viewport row 9, col 4
    const pixels = [_]u8{ 255, 0, 0, 0, 255, 0 };
    var b64: [16]u8 = undefined;
    const b64_len = std.base64.standard.Encoder.calcSize(pixels.len);
    _ = std.base64.standard.Encoder.encode(&b64, &pixels);
    var seq_buf: [256]u8 = undefined;
    const seq = try std.fmt.bufPrint(&seq_buf, "\x1b_Ga=T,f=24,s=2,v=1,c=2,r=1,i=7,q=2;{s}\x1b\\", .{b64[0..b64_len]});
    try term.feed(seq);

    _ = try updateAndCapture(&term, &snap);
    try testing.expectEqual(@as(usize, 1), snap.images.items.len);
    const img = snap.images.items[0];
    try testing.expectEqual(vt.ImageProtocol.kitty, img.protocol);
    try testing.expectEqual(@as(u32, 7), img.image_id);
    try testing.expect(img.image_generation != 0);
    try testing.expectEqual(vt.ImageLayer.above_text, img.layer);
    try testing.expectEqual(@as(i32, 0), img.z);
    try testing.expectEqual(@as(i32, 4), img.viewport_col);
    try testing.expectEqual(@as(i32, 9), img.viewport_row);
    try testing.expectEqual(@as(u32, 2), img.cols);
    try testing.expectEqual(@as(u32, 1), img.rows);
    try testing.expectEqual(@as(u32, 0), img.cell_offset_x);
    try testing.expectEqual(@as(u32, 0), img.cell_offset_y);
    try testing.expectEqual(@as(u32, 16), img.pixel_width);
    try testing.expectEqual(@as(u32, 16), img.pixel_height);
    try testing.expectEqual(@as(u32, 2), img.source_width);
    try testing.expectEqual(@as(u32, 1), img.source_height);
    try testing.expectEqual(@as(u32, 0), img.placement_id);
    try testing.expectEqual(vt.KittyPlacementKind.fixed, img.kitty_kind.?);

    // a=T with c=2 advances the text cursor by two columns; no text is drawn.
    try testing.expectEqual(@as(u16, 6), snap.cursor.x);
    try testing.expectEqual(@as(u16, 9), snap.cursor.y);
    var row_buf: [128]u8 = undefined;
    try testing.expectEqualStrings("", rowText(&snap, 9, &row_buf));

    // Image pixels stay in libghostty-vt's storage; fetched by image id
    // through the documented raw handle escape hatch.
    var gfx: c.GhosttyKittyGraphics = null;
    try vt.types.check(c.ghostty_terminal_get(term.rawHandle(), @intCast(c.GHOSTTY_TERMINAL_DATA_KITTY_GRAPHICS), @ptrCast(&gfx)));
    try testing.expect(gfx != null);
    const kimg = c.ghostty_kitty_graphics_image(gfx, 7);
    try testing.expect(kimg != null);
    var iw: u32 = 0;
    var ih: u32 = 0;
    var ifmt: c.GhosttyKittyImageFormat = undefined;
    var ipx: c.GhosttyString = .{ .ptr = null, .len = 0 };
    try vt.types.check(c.ghostty_kitty_graphics_image_get(kimg, @intCast(c.GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_WIDTH), @ptrCast(&iw)));
    try vt.types.check(c.ghostty_kitty_graphics_image_get(kimg, @intCast(c.GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_HEIGHT), @ptrCast(&ih)));
    try vt.types.check(c.ghostty_kitty_graphics_image_get(kimg, @intCast(c.GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_FORMAT), @ptrCast(&ifmt)));
    try vt.types.check(c.ghostty_kitty_graphics_image_get(kimg, @intCast(c.GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_PIXELS), @ptrCast(&ipx)));
    try testing.expectEqual(@as(u32, 2), iw);
    try testing.expectEqual(@as(u32, 1), ih);
    try testing.expectEqual(@as(c.GhosttyKittyImageFormat, @intCast(c.GHOSTTY_KITTY_IMAGE_FORMAT_RGB)), ifmt);
    try testing.expectEqualSlices(u8, &pixels, ipx.ptr[0..ipx.len]);

    // The primary screen's placement survives an alternate-screen round trip.
    try term.feed("\x1b[?1049h");
    try testing.expectEqual(vt.Dirty.full, try updateAndCapture(&term, &snap));
    try testing.expectEqual(@as(usize, 0), snap.images.items.len);
    try term.feed("\x1b[?1049l");
    _ = try updateAndCapture(&term, &snap);
    try testing.expectEqual(@as(usize, 1), snap.images.items.len);
    try testing.expectEqual(img.image_id, snap.images.items[0].image_id);
}

test "snapshot ownership: independent of terminal, reusable, survives recapture" {
    var term = try vt.Terminal.init(testing.allocator, baseOptions(10, 3));
    defer term.deinit();
    var s1 = vt.Snapshot.init(testing.allocator);
    defer s1.deinit();
    var s2 = vt.Snapshot.init(testing.allocator);
    defer s2.deinit();
    var buf: [128]u8 = undefined;

    try term.feed("one");
    try testing.expectEqual(vt.Dirty.full, try updateAndCapture(&term, &s1));
    try term.feed("\r\ntwo");
    try testing.expectEqual(vt.Dirty.partial, try updateAndCapture(&term, &s2));

    // s1 is untouched by later feeds and captures.
    try testing.expectEqualStrings("one", rowText(&s1, 0, &buf));
    try testing.expectEqualStrings("", rowText(&s1, 1, &buf));
    try testing.expectEqual(vt.Dirty.full, s1.dirty);
    try testing.expectEqual(@as(u16, 0), s1.cursor.y);
    try testing.expectEqual(@as(u16, 3), s1.cursor.x);

    // s2 shows the new frame.
    try testing.expectEqualStrings("one", rowText(&s2, 0, &buf));
    try testing.expectEqualStrings("two", rowText(&s2, 1, &buf));
    try testing.expectEqual(vt.Dirty.partial, s2.dirty);
    try testing.expectEqual(@as(u16, 1), s2.cursor.y);
    try testing.expectEqual(@as(u16, 3), s2.cursor.x);
    var has_row1 = false;
    for (s2.dirty_rows.items) |dy| {
        if (dy == 1) has_row1 = true;
    }
    try testing.expect(has_row1);

    // Reusing s1 for a much larger frame reallocates and preserves nothing
    // from the old frame.
    try term.resize(40, 10, 8, 16);
    _ = try updateAndCapture(&term, &s1);
    try testing.expectEqual(@as(u16, 40), s1.cols);
    try testing.expectEqual(@as(u16, 10), s1.rows);
    try testing.expectEqual(@as(usize, 400), s1.cells.items.len);
    try testing.expectEqualStrings("two", rowText(&s1, 1, &buf));
    try testing.expectEqualStrings("one", rowText(&s1, 0, &buf));
    try testing.expectEqual(@as(usize, 0), s1.dirty_rows.items.len);
    // s2 still holds the old 10x3 frame.
    try testing.expectEqual(@as(u16, 10), s2.cols);
    try testing.expectEqualStrings("two", rowText(&s2, 1, &buf));

    // Deinit is safe on a used snapshot and leaves it reusable.
    s1.deinit();
    s1 = vt.Snapshot.init(testing.allocator);
    defer s1.deinit();
    _ = try updateAndCapture(&term, &s1);
    try testing.expectEqual(@as(u16, 40), s1.cols);
}

const Digest = struct {
    h: std.crypto.hash.sha2.Sha256 = .init(.{}),

    fn add(self: *Digest, bytes: []const u8) void {
        self.h.update(bytes);
    }

    fn addInt(self: *Digest, comptime T: type, v: T) void {
        var buf: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buf, v, .little);
        self.h.update(&buf);
    }

    fn addBool(self: *Digest, v: bool) void {
        self.add(&[_]u8{@intFromBool(v)});
    }

    fn addFrame(self: *Digest, label: []const u8, snap: *const vt.Snapshot) void {
        self.add(label);
        self.add("\x00");
        self.addInt(u16, snap.cols);
        self.addInt(u16, snap.rows);
        self.addInt(u8, @backingInt(snap.dirty));
        self.addInt(u32, @intCast(snap.dirty_rows.items.len));
        for (snap.dirty_rows.items) |y| self.addInt(u16, y);

        self.addBool(snap.cursor.in_viewport);
        self.addInt(u16, snap.cursor.x);
        self.addInt(u16, snap.cursor.y);
        self.addBool(snap.cursor.wide_tail);
        self.addBool(snap.cursor.visible);
        self.addBool(snap.cursor.blinking);
        self.addBool(snap.cursor.password_input);
        self.addInt(u8, @backingInt(snap.cursor.style));

        const colors = &snap.colors;
        self.add(&[_]u8{ colors.foreground.r, colors.foreground.g, colors.foreground.b });
        self.add(&[_]u8{ colors.background.r, colors.background.g, colors.background.b });
        self.add(&[_]u8{ colors.cursor.r, colors.cursor.g, colors.cursor.b });
        self.addBool(colors.cursor_explicit);
        self.addBool(snap.reverse_video);
        for (colors.palette) |col| self.add(&[_]u8{ col.r, col.g, col.b });

        self.addInt(u32, @intCast(snap.images.items.len));
        for (snap.images.items) |img| {
            self.addInt(u32, img.image_id);
            self.addInt(u8, @backingInt(img.layer));
            self.addInt(i32, img.z);
            self.addInt(i32, img.viewport_col);
            self.addInt(i32, img.viewport_row);
            self.addInt(u32, img.cols);
            self.addInt(u32, img.rows);
            self.addInt(u32, img.pixel_width);
            self.addInt(u32, img.pixel_height);
            self.addInt(u32, img.source_width);
            self.addInt(u32, img.source_height);
        }

        for (0..snap.rows) |y| {
            for (snap.row(@intCast(y))) |*cell| {
                const text = snap.text(cell);
                self.addInt(u32, @intCast(text.len));
                self.add(text);
                self.addInt(u8, @backingInt(cell.wide));
                self.add(&[_]u8{ cell.fg.r, cell.fg.g, cell.fg.b });
                self.add(&[_]u8{ cell.bg.r, cell.bg.g, cell.bg.b });
                self.add(&[_]u8{ cell.underline_color.r, cell.underline_color.g, cell.underline_color.b });
                self.addBool(cell.underline_color_explicit);
                self.addInt(u8, @bitCast(cell.flags));
                self.addInt(u8, @backingInt(cell.underline));
                self.addBool(cell.selected);
                self.addBool(cell.hyperlink);
                self.addBool(cell.fg_is_default);
                self.addBool(cell.bg_is_default);
            }
        }
    }

    fn hex(self: *Digest) [64]u8 {
        var out: [32]u8 = undefined;
        self.h.final(&out);
        return std.fmt.bytesToHex(out, .lower);
    }
};

/// SHA-256 over every frame captured by the deterministic scenario below with
/// libghostty-vt 1.1.0 (vt-1.1.0, 58deb5fb9250) and Zig 0.17.0. Updated when
/// underline_color_explicit and reverse_video were added to the digest.
const EXPECTED_SCENARIO_DIGEST = "3c87730b92eae766c948a7a1a1ced389686539bbcc9a7f747af82cd051f672cd";

test "deterministic scenario digest" {
    var term = try vt.Terminal.init(testing.allocator, .{
        .cols = 80,
        .rows = 24,
        .foreground = FG,
        .background = BG,
        .cursor = CUR,
        .scrollback_limit = 500,
        .kitty_storage_limit = 16 * 1024 * 1024,
    });
    defer term.deinit();
    var snap = vt.Snapshot.init(testing.allocator);
    defer snap.deinit();
    var d: Digest = .{};

    // 1. Rich initial frame.
    try term.feed("Hello, \x1b[1;38;2;255;128;0mworld\x1b[0m!\r\n");
    try term.feed("\x1b[38;5;196mred256\x1b[0m \x1b[48;2;10;20;30;38;2;200;210;220mtc-bg\x1b[0m\r\n");
    try term.feed("wide: \xe4\xbd\xa0\xe5\xa5\xbd \xf0\x9f\x91\x8d e\xcc\x81 \xf0\x9f\x91\xa8\xe2\x80\x8d\xf0\x9f\x91\xa9\xe2\x80\x8d\xf0\x9f\x91\xa7\xe2\x80\x8d\xf0\x9f\x91\xa6\r\n");
    try term.feed("\x1b]8;;https://example.com\x1b\\link\x1b]8;;\x1b\\\r\n");
    try term.feed("\x1b]2;scenario title\x07\x1b]7;file://host/home/user\x1b\\");
    try term.feed("\x1b[5 q\x1b[4:3;58:5:2;3mU\x1b[0m");
    _ = try updateAndCapture(&term, &snap);
    d.addFrame("initial", &snap);

    // 2. No-op update.
    try testing.expectEqual(vt.Dirty.none, try updateAndCapture(&term, &snap));
    d.addFrame("clean", &snap);

    // 3. Partial update (one cell + cursor move).
    try term.feed("\x1b[1;3HX");
    try testing.expectEqual(vt.Dirty.partial, try updateAndCapture(&term, &snap));
    d.addFrame("edit", &snap);

    // 4. Selection.
    try term.setSelection(.{ .start = vt.Point.active(0, 0), .end = vt.Point.active(4, 0) });
    _ = try updateAndCapture(&term, &snap);
    d.addFrame("selected", &snap);
    term.clearSelection();
    _ = try updateAndCapture(&term, &snap);

    // 5. Alternate screen and back.
    try term.feed("\x1b[?1049h\x1b[1;1H\x1b[38;2;10;200;120mALT\x1b[0m");
    try testing.expectEqual(vt.Dirty.full, try updateAndCapture(&term, &snap));
    d.addFrame("alt", &snap);
    try term.feed("\x1b[?1049l");
    try testing.expectEqual(vt.Dirty.full, try updateAndCapture(&term, &snap));
    d.addFrame("primary-after-alt", &snap);

    // 6. Scrollback viewport.
    term.reset();
    var line_buf: [32]u8 = undefined;
    for (0..150) |i| {
        const line = try std.fmt.bufPrint(&line_buf, "line {d:0>3}", .{i});
        try term.feed(line);
        if (i + 1 < 150) try term.feed("\r\n");
    }
    _ = try updateAndCapture(&term, &snap);
    d.addFrame("scroll-bottom", &snap);
    try term.scrollViewportTop();
    _ = try updateAndCapture(&term, &snap);
    d.addFrame("scroll-top", &snap);
    try term.scrollViewportBottom();
    _ = try updateAndCapture(&term, &snap);
    try term.scrollViewportDelta(-3);
    _ = try updateAndCapture(&term, &snap);
    d.addFrame("scroll-up-3", &snap);

    // 7. Resize and reflow.
    term.reset();
    var a100: [100]u8 = undefined;
    @memset(&a100, 'A');
    try term.feed(&a100);
    try term.feed("\r\ntail");
    _ = try updateAndCapture(&term, &snap);
    d.addFrame("pre-reflow", &snap);
    try term.resize(40, 24, 8, 16);
    try testing.expectEqual(vt.Dirty.full, try updateAndCapture(&term, &snap));
    d.addFrame("reflow-40", &snap);
    try term.resize(80, 24, 8, 16);
    _ = try updateAndCapture(&term, &snap);
    d.addFrame("reflow-80", &snap);

    term.reset();
    for (0..24) |i| {
        const line = try std.fmt.bufPrint(&line_buf, "r{d:0>2}", .{i});
        try term.feed(line);
        if (i + 1 < 24) try term.feed("\r\n");
    }
    _ = try updateAndCapture(&term, &snap);
    try term.resize(80, 10, 8, 16);
    _ = try updateAndCapture(&term, &snap);
    d.addFrame("rows-10", &snap);
    try term.resize(80, 24, 8, 16);
    _ = try updateAndCapture(&term, &snap);
    d.addFrame("rows-24-again", &snap);

    // 8. Kitty graphics placement.
    term.reset();
    try term.feed("\x1b[10;5H");
    const pixels = [_]u8{ 255, 0, 0, 0, 255, 0 };
    var b64: [16]u8 = undefined;
    const b64_len = std.base64.standard.Encoder.calcSize(pixels.len);
    _ = std.base64.standard.Encoder.encode(&b64, &pixels);
    var seq_buf: [256]u8 = undefined;
    const seq = try std.fmt.bufPrint(&seq_buf, "\x1b_Ga=T,f=24,s=2,v=1,c=2,r=1,i=7,q=2;{s}\x1b\\", .{b64[0..b64_len]});
    try term.feed(seq);
    _ = try updateAndCapture(&term, &snap);
    d.addFrame("kitty-image", &snap);

    const got = d.hex();
    try testing.expectEqualStrings(EXPECTED_SCENARIO_DIGEST, &got);
}

// The Kitty graphics tests below transmit images, which advances
// libghostty-vt's process-global monotonic generation ids. They live after
// the deterministic scenario above so the pinned digest (which hashes one
// image generation) stays stable; keep new image tests after this point.
test "Kitty graphics: fetch pixels RGB/RGBA, snapshot pairing, missing image" {
    // Format mapping covers layouts raw Kitty transfers cannot request
    // directly (gray/gray_alpha only come from a decoder), PNG (never stored,
    // decoded before storage) and unknown future values.
    try testing.expectEqual(vt.ImageFormat.rgb, try vt.ImageFormat.fromC(@intCast(c.GHOSTTY_KITTY_IMAGE_FORMAT_RGB)));
    try testing.expectEqual(vt.ImageFormat.rgba, try vt.ImageFormat.fromC(@intCast(c.GHOSTTY_KITTY_IMAGE_FORMAT_RGBA)));
    try testing.expectEqual(vt.ImageFormat.gray_alpha, try vt.ImageFormat.fromC(@intCast(c.GHOSTTY_KITTY_IMAGE_FORMAT_GRAY_ALPHA)));
    try testing.expectEqual(vt.ImageFormat.gray, try vt.ImageFormat.fromC(@intCast(c.GHOSTTY_KITTY_IMAGE_FORMAT_GRAY)));
    try testing.expectError(error.Unsupported, vt.ImageFormat.fromC(@intCast(c.GHOSTTY_KITTY_IMAGE_FORMAT_PNG)));
    try testing.expectError(error.Unsupported, vt.ImageFormat.fromC(@intCast(999)));
    try testing.expectEqual(@as(u8, 3), vt.ImageFormat.rgb.bytesPerPixel());
    try testing.expectEqual(@as(u8, 4), vt.ImageFormat.rgba.bytesPerPixel());
    try testing.expectEqual(@as(u8, 1), vt.ImageFormat.gray.bytesPerPixel());
    try testing.expectEqual(@as(u8, 2), vt.ImageFormat.gray_alpha.bytesPerPixel());

    var term = try vt.Terminal.init(testing.allocator, .{
        .cols = 40,
        .rows = 10,
        .kitty_storage_limit = 16 * 1024 * 1024,
    });
    defer term.deinit();
    var snap = vt.Snapshot.init(testing.allocator);
    defer snap.deinit();

    try testing.expectEqual(@as(u64, 0), try term.kittyGraphicsGeneration());

    const rgb = [_]u8{ 10, 20, 30, 40, 50, 60 };
    const rgba = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 255 };
    try transmitKittyImage(&term, 11, 24, 2, 1, &rgb);
    try transmitKittyImage(&term, 12, 32, 2, 2, &rgba);

    _ = try updateAndCapture(&term, &snap);
    try testing.expectEqual(@as(usize, 2), snap.images.items.len);
    const p_rgb = placementById(&snap, 11) orelse return error.TestUnexpectedResult;
    const p_rgba = placementById(&snap, 12) orelse return error.TestUnexpectedResult;

    {
        var px = (try term.fetchSnapshotImagePixels(testing.allocator, p_rgb)) orelse return error.TestUnexpectedResult;
        defer px.deinit(testing.allocator);
        try testing.expectEqual(@as(u32, 2), px.width);
        try testing.expectEqual(@as(u32, 1), px.height);
        try testing.expectEqual(vt.ImageFormat.rgb, px.format);
        try testing.expectEqual(@as(usize, 6), px.stride);
        try testing.expectEqual(@as(usize, 6), px.expected_len);
        try testing.expectEqual(@as(usize, 6), px.pixels.len);
        try testing.expectEqual(@as(u8, 3), px.bytesPerPixel());
        try testing.expect(px.generation != 0);
        try testing.expectEqual(p_rgb.image_generation, px.generation);
        try testing.expectEqualSlices(u8, &rgb, px.pixels);
    }

    {
        var px = (try term.fetchImagePixels(testing.allocator, 12, p_rgba.image_generation)) orelse return error.TestUnexpectedResult;
        defer px.deinit(testing.allocator);
        try testing.expectEqual(@as(u32, 2), px.width);
        try testing.expectEqual(@as(u32, 2), px.height);
        try testing.expectEqual(vt.ImageFormat.rgba, px.format);
        try testing.expectEqual(@as(usize, 8), px.stride);
        try testing.expectEqual(@as(usize, 16), px.expected_len);
        try testing.expectEqual(@as(usize, 16), px.pixels.len);
        try testing.expectEqual(p_rgba.image_generation, px.generation);
        try testing.expectEqualSlices(u8, &rgba, px.pixels);
    }

    // Missing image, absent generation and wrong generation are all misses.
    try testing.expect((try term.fetchImagePixels(testing.allocator, 999, null)) == null);
    try testing.expect((try term.fetchImagePixels(testing.allocator, 11, p_rgb.image_generation + 1)) == null);
    try testing.expect((try term.kittyImageGeneration(999)) == null);
    try testing.expectEqual(p_rgb.image_generation, (try term.kittyImageGeneration(11)).?);

    // Arena-friendly: the arena releases the pixels; deinit is not required.
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const px = (try term.fetchImagePixels(arena.allocator(), 11, null)) orelse return error.TestUnexpectedResult;
        try testing.expectEqualSlices(u8, &rgb, px.pixels);
    }
}

test "Kitty graphics: replacement bumps generation and fetched copies stay owned" {
    var term = try vt.Terminal.init(testing.allocator, .{
        .cols = 40,
        .rows = 10,
        .kitty_storage_limit = 16 * 1024 * 1024,
    });
    defer term.deinit();
    var snap = vt.Snapshot.init(testing.allocator);
    defer snap.deinit();

    const first = [_]u8{ 255, 0, 0, 0, 255, 0 };
    const second = [_]u8{ 0, 0, 255, 255, 255, 0 };
    try transmitKittyImage(&term, 21, 24, 2, 1, &first);
    _ = try updateAndCapture(&term, &snap);
    const p1 = placementById(&snap, 21) orelse return error.TestUnexpectedResult;
    const storage_gen_1 = try term.kittyGraphicsGeneration();
    try testing.expect(storage_gen_1 != 0);
    var old = (try term.fetchSnapshotImagePixels(testing.allocator, p1)) orelse return error.TestUnexpectedResult;
    defer old.deinit(testing.allocator);
    const gen1 = old.generation;
    try testing.expectEqual(gen1, (try term.kittyImageGeneration(21)).?);

    // Replace the same id with the same dimensions but new pixels.
    try transmitKittyImage(&term, 21, 24, 2, 1, &second);

    // The owned copy is untouched by the storage mutation, and old
    // generation/placement lookups report a miss instead of new pixels.
    try testing.expectEqualSlices(u8, &first, old.pixels);
    try testing.expectEqual(gen1, old.generation);
    try testing.expect((try term.fetchImagePixels(testing.allocator, 21, gen1)) == null);
    try testing.expect((try term.fetchSnapshotImagePixels(testing.allocator, p1)) == null);

    var fresh = (try term.fetchImagePixels(testing.allocator, 21, null)) orelse return error.TestUnexpectedResult;
    defer fresh.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, &second, fresh.pixels);
    try testing.expect(fresh.generation != gen1);
    try testing.expectEqual(fresh.generation, (try term.kittyImageGeneration(21)).?);
    try testing.expectEqualSlices(u8, &first, old.pixels);
    try testing.expect(try term.kittyGraphicsGeneration() != storage_gen_1);

    _ = try updateAndCapture(&term, &snap);
    const p2 = placementById(&snap, 21) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(fresh.generation, p2.image_generation);
    try testing.expect(p2.image_generation != p1.image_generation);
    var via_snap = (try term.fetchSnapshotImagePixels(testing.allocator, p2)) orelse return error.TestUnexpectedResult;
    defer via_snap.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, &second, via_snap.pixels);

    // Reset drops the image; the earlier owned copy remains valid.
    term.reset();
    try testing.expect((try term.fetchImagePixels(testing.allocator, 21, null)) == null);
    try testing.expect((try term.kittyImageGeneration(21)) == null);
    try testing.expectEqualSlices(u8, &first, old.pixels);
}

test "Kitty graphics: storage limit and disabled protocol yield no pixels" {
    const pixels = [_]u8{ 255, 0, 0, 0, 255, 0 }; // 2x1 RGB = 6 bytes
    {
        var term = try vt.Terminal.init(testing.allocator, .{
            .cols = 20,
            .rows = 5,
            .kitty_storage_limit = pixels.len - 1,
        });
        defer term.deinit();
        // An image larger than the limit is rejected outright.
        try transmitKittyImage(&term, 31, 24, 2, 1, &pixels);
        try testing.expect((try term.fetchImagePixels(testing.allocator, 31, null)) == null);
        try testing.expect((try term.kittyImageGeneration(31)) == null);

        // A smaller image still fits.
        const small = [_]u8{ 1, 2, 3 };
        try transmitKittyImage(&term, 32, 24, 1, 1, &small);
        var px = (try term.fetchImagePixels(testing.allocator, 32, null)) orelse return error.TestUnexpectedResult;
        defer px.deinit(testing.allocator);
        try testing.expectEqualSlices(u8, &small, px.pixels);
    }
    {
        var term = try vt.Terminal.init(testing.allocator, .{
            .cols = 20,
            .rows = 5,
            .kitty_storage_limit = 0,
        });
        defer term.deinit();
        try transmitKittyImage(&term, 33, 24, 2, 1, &pixels);
        try testing.expect((try term.fetchImagePixels(testing.allocator, 33, null)) == null);
        try testing.expect((try term.kittyImageGeneration(33)) == null);
    }
}

/// Fake process-global PNG decoder for the sys-interface test. Ignores the
/// payload and returns a 1x1 RGBA pixel allocated with `ghostty_alloc`, which
/// the library owns and frees with the same allocator.
fn stubDecodePng(
    _: ?*anyopaque,
    allocator: [*c]const c.GhosttyAllocator,
    _: [*c]const u8,
    _: usize,
    out: [*c]c.GhosttySysImage,
) callconv(.c) bool {
    if (out == null) return false;
    const len: usize = 4;
    const ptr = c.ghostty_alloc(allocator, len);
    if (ptr == null) return false;
    ptr[0] = 200;
    ptr[1] = 100;
    ptr[2] = 50;
    ptr[3] = 255;
    out[0] = .{ .width = 1, .height = 1, .data = ptr, .data_len = len };
    return true;
}

test "Kitty graphics: PNG needs sys decoder; decoded image fetches as RGBA" {
    const png_payload = "\x89PNG\r\n\x1a\nstub";

    // Without a decoder installed, PNG transfers are rejected.
    {
        var term = try vt.Terminal.init(testing.allocator, .{
            .cols = 20,
            .rows = 5,
            .kitty_storage_limit = 1024,
        });
        defer term.deinit();
        try transmitKittyImage(&term, 41, 100, 1, 1, png_payload);
        try testing.expect((try term.fetchImagePixels(testing.allocator, 41, null)) == null);
    }

    // Process-global callback, installed at startup before terminals use it;
    // this test is single-threaded and restores the default immediately.
    try vt.types.check(c.ghostty_sys_set(@intCast(c.GHOSTTY_SYS_OPT_DECODE_PNG), @ptrCast(&stubDecodePng)));
    defer _ = c.ghostty_sys_set(@intCast(c.GHOSTTY_SYS_OPT_DECODE_PNG), null);

    var term = try vt.Terminal.init(testing.allocator, .{
        .cols = 20,
        .rows = 5,
        .kitty_storage_limit = 1024,
    });
    defer term.deinit();
    try transmitKittyImage(&term, 41, 100, 1, 1, png_payload);
    var px = (try term.fetchImagePixels(testing.allocator, 41, null)) orelse return error.TestUnexpectedResult;
    defer px.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 1), px.width);
    try testing.expectEqual(@as(u32, 1), px.height);
    try testing.expectEqual(vt.ImageFormat.rgba, px.format);
    try testing.expectEqual(@as(usize, 4), px.stride);
    try testing.expectEqual(@as(usize, 4), px.expected_len);
    try testing.expectEqualSlices(u8, &.{ 200, 100, 50, 255 }, px.pixels);
}

test "Kitty graphics: Unicode placeholder virtual placement scrolls and resizes" {
    var term = try vt.Terminal.init(testing.allocator, .{
        .cols = 20,
        .rows = 6,
        .kitty_storage_limit = 16 * 1024 * 1024,
        .foreground = FG,
        .background = BG,
    });
    defer term.deinit();
    var snap = vt.Snapshot.init(testing.allocator);
    defer snap.deinit();

    // 2x2 RGBA image; transmit only (no placement yet) then create a virtual
    // placement occupying 2 columns x 2 rows.
    const px = [_]u8{
        255, 0, 0,   255, 0,   255, 0, 255,
        0,   0, 255, 255, 255, 255, 0, 255,
    };
    var b64: [64]u8 = undefined;
    const n = std.base64.standard.Encoder.calcSize(px.len);
    _ = std.base64.standard.Encoder.encode(b64[0..n], &px);
    var seq_buf: [256]u8 = undefined;
    try term.feed(try std.fmt.bufPrint(&seq_buf, "\x1b_Ga=t,f=32,s=2,v=2,i=42,q=2;{s}\x1b\\", .{b64[0..n]}));
    try term.feed("\x1b_Ga=p,U=1,i=42,c=2,r=2,q=2\x1b\\");

    // Print a 2x2 grid of U+10EEEE placeholders with row/column diacritics.
    // U+0305 = 0, U+030D = 1. Foreground colour 42 carries the image id.
    try term.feed("\x1b[2;3H\x1b[38;5;42m");
    try term.feed("\u{10EEEE}\u{0305}\u{0305}\u{10EEEE}\u{0305}\u{030D}\r\n");
    try term.feed("\u{10EEEE}\u{030D}\u{0305}\u{10EEEE}\u{030D}\u{030D}");

    _ = try updateAndCapture(&term, &snap);
    var count: usize = 0;
    var rows_seen: u32 = 0;
    var cols_seen: u32 = 0;
    for (snap.images.items) |img| {
        if (img.image_id != 42) continue;
        count += 1;
        rows_seen += img.rows;
        cols_seen = @max(cols_seen, img.cols);
        // Unicode placeholders draw behind text (cells remain selectable).
        try testing.expectEqual(vt.ImageLayer.below_text, img.layer);
        try testing.expect(img.cols >= 2);
        try testing.expect(img.rows >= 1);
        try testing.expect(img.pixel_width > 0 and img.pixel_height > 0);
    }
    try testing.expectEqual(@as(usize, 2), count);
    try testing.expectEqual(@as(u32, 2), rows_seen);
    try testing.expectEqual(@as(u32, 2), cols_seen);

    // The placeholder cells are normal text: scrolling moves the resolved
    // image placements with them.
    var before_row_sum: i64 = 0;
    for (snap.images.items) |img| {
        if (img.image_id == 42) before_row_sum += img.viewport_row;
    }
    try term.feed("\r\n\r\n\r\n\r\n");
    _ = try updateAndCapture(&term, &snap);
    var after_found = false;
    var after_row_sum: i64 = 0;
    for (snap.images.items) |img| {
        if (img.image_id == 42) {
            after_found = true;
            after_row_sum += img.viewport_row;
        }
    }
    try testing.expect(after_found);
    try testing.expect(after_row_sum < before_row_sum);

    // Resizing reflows placeholder cells and keeps the virtual placement
    // resolvable without leaking stored image state.
    try term.resize(12, 6, 8, 16);
    _ = try updateAndCapture(&term, &snap);
    try testing.expectEqual(vt.Dirty.full, snap.dirty);
    try testing.expect(snap.images.items.len >= 1);
    var resized_found = false;
    for (snap.images.items) |img| {
        if (img.image_id == 42) {
            resized_found = true;
            try testing.expect(img.cols >= 1 and img.rows >= 1);
        }
    }
    try testing.expect(resized_found);
}

/// Base64-encode a local image path for a Kitty `t=f` file transmission.
fn kittyFilePayload(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    const out = try alloc.alloc(u8, std.base64.standard.Encoder.calcSize(path.len));
    errdefer alloc.free(out);
    _ = std.base64.standard.Encoder.encode(out, path);
    return out;
}

test "Kitty graphics: glow t=f file images stay off by default" {
    try vt.types.check(c.ghostty_sys_set(@intCast(c.GHOSTTY_SYS_OPT_DECODE_PNG), @ptrCast(&stubDecodePng)));
    defer _ = c.ghostty_sys_set(@intCast(c.GHOSTTY_SYS_OPT_DECODE_PNG), null);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "glow.png",
        .data = "\x89PNG\r\n\x1a\nstub",
    });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(testing.io, &dir_buf);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const image_path = try std.fmt.bufPrint(&path_buf, "{s}/glow.png", .{dir_buf[0..dir_len]});
    const payload = try kittyFilePayload(testing.allocator, image_path);
    defer testing.allocator.free(payload);

    var term = try vt.Terminal.init(testing.allocator, .{
        .cols = 20,
        .rows = 4,
        .kitty_storage_limit = 1024 * 1024,
    });
    defer term.deinit();
    var snap = vt.Snapshot.init(testing.allocator);
    defer snap.deinit();

    // Exact shape emitted by glow 3.1.1 for a small local PNG.
    const seq = try std.fmt.allocPrint(
        testing.allocator,
        "\x1b_Gf=100,q=2,i=8630472,t=f,C=1,c=2,r=1,a=T;{s}\x1b\\",
        .{payload},
    );
    defer testing.allocator.free(seq);
    try term.feed(seq);
    _ = try updateAndCapture(&term, &snap);

    try testing.expect(placementById(&snap, 8630472) == null);
    try testing.expect((try term.fetchImagePixels(testing.allocator, 8630472, null)) == null);
}

test "Kitty graphics: glow file and placeholder fixtures render with file media enabled" {
    try vt.types.check(c.ghostty_sys_set(@intCast(c.GHOSTTY_SYS_OPT_DECODE_PNG), @ptrCast(&stubDecodePng)));
    defer _ = c.ghostty_sys_set(@intCast(c.GHOSTTY_SYS_OPT_DECODE_PNG), null);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "glow.png",
        .data = "\x89PNG\r\n\x1a\nstub",
    });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(testing.io, &dir_buf);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const image_path = try std.fmt.bufPrint(&path_buf, "{s}/glow.png", .{dir_buf[0..dir_len]});
    const payload = try kittyFilePayload(testing.allocator, image_path);
    defer testing.allocator.free(payload);

    // Direct CLI mode: glow emits inline transmit-and-display with t=f and C=1.
    {
        var term = try vt.Terminal.init(testing.allocator, .{
            .cols = 20,
            .rows = 4,
            .kitty_storage_limit = 1024 * 1024,
            .kitty_file_media = true,
        });
        defer term.deinit();
        var snap = vt.Snapshot.init(testing.allocator);
        defer snap.deinit();

        const seq = try std.fmt.allocPrint(
            testing.allocator,
            "\x1b_Gf=100,q=2,i=8630472,t=f,C=1,c=2,r=1,a=T;{s}\x1b\\",
            .{payload},
        );
        defer testing.allocator.free(seq);
        try term.feed(seq);
        _ = try updateAndCapture(&term, &snap);

        const img = placementById(&snap, 8630472) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(vt.ImageProtocol.kitty, img.protocol);
        try testing.expectEqual(vt.ImageLayer.above_text, img.layer);
        try testing.expectEqual(vt.KittyPlacementKind.fixed, img.kitty_kind.?);
        try testing.expectEqual(@as(u32, 2), img.cols);
        try testing.expectEqual(@as(u32, 1), img.rows);
        try testing.expectEqual(@as(u32, 16), img.pixel_width);
        try testing.expectEqual(@as(u32, 16), img.pixel_height);
        try testing.expectEqual(@as(u16, 0), snap.cursor.x); // C=1 leaves the cursor alone

        var px = (try term.fetchImagePixels(testing.allocator, 8630472, null)) orelse
            return error.TestUnexpectedResult;
        defer px.deinit(testing.allocator);
        try testing.expectEqual(@as(u32, 1), px.width);
        try testing.expectEqual(@as(u32, 1), px.height);
        try testing.expectEqualSlices(u8, &.{ 200, 100, 50, 255 }, px.pixels);
    }

    // TUI mode: glow transmits via t=f, creates a virtual placement, then
    // prints a placeholder grid using a truecolor foreground image id and a
    // row diacritic only on the first cell of each row.
    {
        const id: u32 = 0x123456;
        var term = try vt.Terminal.init(testing.allocator, .{
            .cols = 20,
            .rows = 6,
            .kitty_storage_limit = 16 * 1024 * 1024,
            .kitty_file_media = true,
        });
        defer term.deinit();
        var snap = vt.Snapshot.init(testing.allocator);
        defer snap.deinit();

        const transmit = try std.fmt.allocPrint(
            testing.allocator,
            "\x1b_Ga=t,f=100,t=f,i={d},q=2;{s}\x1b\\",
            .{ id, payload },
        );
        defer testing.allocator.free(transmit);
        const place = try std.fmt.allocPrint(
            testing.allocator,
            "\x1b_Ga=p,U=1,i={d},c=2,r=2,q=2\x1b\\",
            .{id},
        );
        defer testing.allocator.free(place);

        try term.feed(transmit);
        try term.feed(place);
        try term.feed("\x1b[1;1H");
        try term.feed("\x1b[38;2;18;52;86m\u{10EEEE}\u{0305}\u{10EEEE}\x1b[39m\r\n");
        try term.feed("\x1b[38;2;18;52;86m\u{10EEEE}\u{030D}\u{10EEEE}\x1b[39m");
        _ = try updateAndCapture(&term, &snap);

        var count: usize = 0;
        var rows_seen: u32 = 0;
        var cols_seen: u32 = 0;
        for (snap.images.items) |img| {
            if (img.image_id != id) continue;
            count += 1;
            rows_seen += img.rows;
            cols_seen = @max(cols_seen, img.cols);
            try testing.expectEqual(vt.ImageLayer.below_text, img.layer);
            try testing.expect(img.pixel_width > 0 and img.pixel_height > 0);
        }
        try testing.expectEqual(@as(usize, 2), count);
        try testing.expectEqual(@as(u32, 2), rows_seen);
        try testing.expectEqual(@as(u32, 2), cols_seen);

        var px = (try term.fetchImagePixels(testing.allocator, id, null)) orelse
            return error.TestUnexpectedResult;
        defer px.deinit(testing.allocator);
        try testing.expectEqual(@as(u32, 1), px.width);
        try testing.expectEqual(@as(u32, 1), px.height);
        try testing.expectEqualSlices(u8, &.{ 200, 100, 50, 255 }, px.pixels);
    }
}
