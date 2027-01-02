//! Terminal-style Plymouth script themes generated from the theme catalog.
//!
//! Styles:
//!   prompt  — centered `a ~ $ _` prompt, small `a linux` subtitle, ASCII bar
//!   bootlog — left-aligned staged boot log (`[  OK  ] ...`) ending in a prompt
//!   banner  — large `a _` wordmark, subtitle, ASCII bar
//!   minimal — centered `a _` and a short ASCII bar
//!
//! Everything uses ASCII glyphs (`_`, `#`, `-`, `[`, `]`, `*`) so no glyph can
//! turn into tofu in the initramfs font subset. Colors come from the semantic
//! theme tokens and are written with enough precision to round-trip exactly
//! to the theme's sRGB hex values (so the handoff to `a` is seamless).

const std = @import("std");
const Io = std.Io;
const env_mod = @import("env.zig");
const catalog_mod = @import("catalog.zig");
const theme_mod = @import("theme.zig");
const color = @import("color.zig");
const fsutil = @import("fsutil.zig");

pub const styles = [_][]const u8{ "prompt", "bootlog", "banner", "minimal" };
pub const default_theme = "a";
pub const default_source_id = "solarized-dark";
pub const default_style = "prompt";
/// Repeated glyph sequence for typed password characters. ASCII-only so it
/// survives the initramfs font subset; alternating star/spark reads as a
/// password mask without looking like bare hashes.
pub const password_mask = "*+";

const SplashError = error{ MissingColor, OutOfMemory, WriteFailed };

pub const RenderResult = struct {
    themes: usize,
    files: usize,
};

const boot_lines = [_]struct { tag: []const u8, text: []const u8 }{
    .{ .tag = "[  OK  ]", .text = "Mounted root filesystem" },
    .{ .tag = "[  OK  ]", .text = "Loaded system services" },
    .{ .tag = "[  OK  ]", .text = "Started device manager" },
    .{ .tag = "[  OK  ]", .text = "Ready for console login" },
};

const Style = struct {
    kind: []const u8 = "center",
    main_text: []const u8,
    cursor_text: []const u8 = "_",
    subtitle: []const u8,
    have_subtitle: bool,
    font_main: []const u8,
    font_cursor: []const u8,
    font_sub: []const u8,
    font_bar: []const u8,
    font_dialog: []const u8,
    segments: u8,
    seg_gap: u8,
    main_y: f64 = 0.46,
    bar_y: f64 = 0.62,
    // bootlog layout
    left_frac: f64 = 0.12,
    top_frac: f64 = 0.24,
    line_gap: f64 = 8,
    header_gap: f64 = 16,
    prompt_gap: f64 = 18,
};

fn styleConfig(style: []const u8) Style {
    if (std.mem.eql(u8, style, "bootlog")) return .{
        .kind = "bootlog",
        .main_text = "a ~ $",
        .subtitle = " ",
        .have_subtitle = false,
        .font_main = "CaskaydiaCove NFM 18",
        .font_cursor = "CaskaydiaCove NFM 18",
        .font_sub = "CaskaydiaCove NFM 14",
        .font_bar = "CaskaydiaCove NFM 14",
        .font_dialog = "CaskaydiaCove NFM 20",
        .segments = 20,
        .seg_gap = 3,
        .bar_y = 0.88,
    };
    if (std.mem.eql(u8, style, "banner")) return .{
        .main_text = "a",
        .subtitle = "a linux",
        .have_subtitle = true,
        .font_main = "CaskaydiaCove NFM 88",
        .font_cursor = "CaskaydiaCove NFM 88",
        .font_sub = "CaskaydiaCove NFM 16",
        .font_bar = "CaskaydiaCove NFM 18",
        .font_dialog = "CaskaydiaCove NFM 22",
        .segments = 32,
        .seg_gap = 4,
        .main_y = 0.440,
        .bar_y = 0.640,
    };
    if (std.mem.eql(u8, style, "minimal")) return .{
        .main_text = "a",
        .subtitle = " ",
        .have_subtitle = false,
        .font_main = "CaskaydiaCove NFM 34",
        .font_cursor = "CaskaydiaCove NFM 34",
        .font_sub = "CaskaydiaCove NFM 14",
        .font_bar = "CaskaydiaCove NFM 15",
        .font_dialog = "CaskaydiaCove NFM 20",
        .segments = 16,
        .seg_gap = 4,
        .main_y = 0.480,
        .bar_y = 0.575,
    };
    return .{
        .main_text = "a ~ $",
        .subtitle = "a linux",
        .have_subtitle = true,
        .font_main = "CaskaydiaCove NFM 36",
        .font_cursor = "CaskaydiaCove NFM 36",
        .font_sub = "CaskaydiaCove NFM 15",
        .font_bar = "CaskaydiaCove NFM 17",
        .font_dialog = "CaskaydiaCove NFM 22",
        .segments = 24,
        .seg_gap = 4,
        .main_y = 0.470,
        .bar_y = 0.630,
    };
}

fn textColor(th: *const theme_mod.Theme, name: []const u8) SplashError!color.Rgb {
    return th.getColor(name) orelse error.MissingColor;
}

fn putColor(w: *Io.Writer, c: color.Rgb) !void {
    // 9 decimals: 43/255 = 0.168627451, so Plymouth's float round-trip maps
    // back to the exact sRGB byte instead of rounding down one channel.
    try w.print("{d:.9}, {d:.9}, {d:.9}", .{
        @as(f64, @floatFromInt(c.r)) / 255.0,
        @as(f64, @floatFromInt(c.g)) / 255.0,
        @as(f64, @floatFromInt(c.b)) / 255.0,
    });
}

fn writeTextImage(w: *Io.Writer, var_name: []const u8, text: []const u8, col: color.Rgb, font: []const u8, alignment: []const u8) !void {
    try w.print("{s} = Image.Text(\"", .{var_name});
    try w.writeAll(text);
    try w.writeAll("\", ");
    try putColor(w, col);
    try w.print(", 1.0, \"{s}\", \"{s}\");\n", .{ font, alignment });
}

fn renderScript(a: std.mem.Allocator, th: *const theme_mod.Theme, style: []const u8) ![]u8 {
    const bg = try textColor(th, "bg");
    const fg = try textColor(th, "fg");
    const muted = try textColor(th, "muted");
    const accent = try textColor(th, "accent");
    const subtle = try textColor(th, "subtle");
    const p = styleConfig(style);

    var buf: Io.Writer.Allocating = .init(a);
    defer buf.deinit();
    const w = &buf.writer;

    try w.writeAll("Window.SetBackgroundTopColor(");
    try putColor(w, bg);
    try w.writeAll(");\nWindow.SetBackgroundBottomColor(");
    try putColor(w, bg);
    try w.writeAll(");\n\n");

    try w.print("global.kind = \"{s}\";\n", .{p.kind});
    try w.writeAll(
        \\global.status = "normal";
        \\global.angle = 0;
        \\global.progress = 0;
        \\global.bullet_count = 0;
        \\
    );
    try w.print("global.segments = {d};\nglobal.seg_gap = {d};\n", .{ p.segments, p.seg_gap });
    try w.print("global.main_y = {d:.4};\nglobal.bar_y = {d:.4};\n", .{ p.main_y, p.bar_y });
    try w.print("global.left_frac = {d:.4};\nglobal.top_frac = {d:.4};\n", .{ p.left_frac, p.top_frac });
    try w.print("global.line_gap = {d:.1};\nglobal.header_gap = {d:.1};\nglobal.prompt_gap = {d:.1};\n", .{ p.line_gap, p.header_gap, p.prompt_gap });
    try w.print("global.have_subtitle = {d};\nglobal.lines = {d};\n", .{ @intFromBool(p.have_subtitle), boot_lines.len });

    // Main prompt/wordmark, cursor and subtitle.
    try writeTextImage(w, "main_img", p.main_text, fg, p.font_main, "left");
    try writeTextImage(w, "cursor_img", p.cursor_text, accent, p.font_cursor, "left");
    try writeTextImage(w, "sub_img", p.subtitle, muted, p.font_sub, "left");
    try w.writeAll(
        \\main_sprite = Sprite(main_img);
        \\cursor_sprite = Sprite(cursor_img);
        \\sub_sprite = Sprite(sub_img);
        \\
    );

    // ASCII progress bar: [########----------------]
    try writeTextImage(w, "open_img", "[", muted, p.font_bar, "left");
    try writeTextImage(w, "close_img", "]", muted, p.font_bar, "left");
    try writeTextImage(w, "seg_on_img", "#", accent, p.font_bar, "left");
    try writeTextImage(w, "seg_off_img", "-", subtle, p.font_bar, "left");
    try w.writeAll(
        \\open_sprite = Sprite(open_img);
        \\close_sprite = Sprite(close_img);
        \\for (index = 0; index < global.segments; index = index + 1)
        \\  {
        \\    seg_on[index] = Sprite(seg_on_img);
        \\    seg_off[index] = Sprite(seg_off_img);
        \\    seg_on[index].SetOpacity(0);
        \\    seg_off[index].SetOpacity(1);
        \\  }
        \\
    );

    // Password dialog: prompt + `*` bullets.
    try writeTextImage(w, "dialog_img", " ", fg, p.font_dialog, "center");
    try w.writeAll("dialog_sprite = Sprite(dialog_img);\ndialog_sprite.SetOpacity(0);\n");
    for (0..64) |i| {
        var name_buf: [32]u8 = undefined;
        const glyph = password_mask[i % password_mask.len ..][0..1];
        const name = try std.fmt.bufPrint(&name_buf, "bullet_img_{d}", .{i});
        try writeTextImage(w, name, glyph, accent, p.font_dialog, "left");
    }
    for (0..64) |i| {
        try w.print("bullet_sprite[{d}] = Sprite(bullet_img_{d});\nbullet_sprite[{d}].SetOpacity(0);\n", .{ i, i, i });
    }
    if (std.mem.eql(u8, p.kind, "bootlog")) {
        try w.writeAll("line_h = 0;\n");
    }

    if (std.mem.eql(u8, p.kind, "bootlog")) {
        try writeTextImage(w, "header_img", "a linux (tty1)", muted, p.font_sub, "left");
        try w.writeAll("header_sprite = Sprite(header_img);\n");
        for (boot_lines, 0..) |line, i| {
            var tbuf: [32]u8 = undefined;
            var nbuf: [32]u8 = undefined;
            const tname = try std.fmt.bufPrint(&tbuf, "tag_img_{d}", .{i});
            const ntext = try std.fmt.bufPrint(&nbuf, "line_img_{d}", .{i});
            try writeTextImage(w, tname, line.tag, accent, p.font_sub, "left");
            try writeTextImage(w, ntext, line.text, fg, p.font_sub, "left");
            try w.print("tag_sprite[{d}] = Sprite({s});\nline_sprite[{d}] = Sprite({s});\n", .{ i, tname, i, ntext });
        }
        try w.writeAll("tag_w = tag_img_0.GetWidth();\nline_h = line_img_0.GetHeight();\n");
    }

    // Message line.
    try writeTextImage(w, "message_img", " ", muted, p.font_sub, "center");
    try w.writeAll("message_sprite = Sprite(message_img);\nmessage_sprite.SetOpacity(0);\n\n");

    // Layout.
    try w.writeAll(
        \\fun layout()
        \\  {
        \\    local.w;
        \\    local.h;
        \\    local.cx;
        \\    local.main_w;
        \\    local.cursor_w;
        \\    local.seg_w;
        \\    local.open_w;
        \\    local.close_w;
        \\    local.bar_w;
        \\    local.bar_x;
        \\    local.bar_y;
        \\    local.x;
        \\    local.y;
        \\    local.dlg_w;
        \\    local.dlg_y;
        \\    local.bul_w;
        \\    local.bul_total;
        \\    w = Window.GetWidth();
        \\    h = Window.GetHeight();
        \\    cx = w / 2;
        \\    if (global.status == "password")
        \\      {
        \\        main_sprite.SetOpacity(0);
        \\        cursor_sprite.SetOpacity(0);
        \\        sub_sprite.SetOpacity(0);
        \\        open_sprite.SetOpacity(0);
        \\        close_sprite.SetOpacity(0);
        \\        for (index = 0; index < global.segments; index = index + 1)
        \\          {
        \\            seg_on[index].SetOpacity(0);
        \\            seg_off[index].SetOpacity(0);
        \\          }
        \\        if (global.kind == "bootlog")
        \\          {
        \\            header_sprite.SetOpacity(0);
        \\            for (index = 0; index < global.lines; index = index + 1)
        \\              {
        \\                tag_sprite[index].SetOpacity(0);
        \\                line_sprite[index].SetOpacity(0);
        \\              }
        \\          }
        \\        dialog_sprite.SetOpacity(1);
        \\        dlg_w = dialog_img.GetWidth();
        \\        dlg_y = h * 0.43 - dialog_img.GetHeight() / 2;
        \\        dialog_sprite.SetPosition(cx - dlg_w / 2, dlg_y, 20);
        \\        bul_w = bullet_img_0.GetWidth();
        \\        bul_total = global.bullet_count * (bul_w + 4);
        \\        y = dlg_y + dialog_img.GetHeight() + 12;
        \\        for (index = 0; index < global.bullet_count; index = index + 1)
        \\          {
        \\            bullet_sprite[index].SetPosition(cx - bul_total / 2 + index * (bul_w + 4), y, 21);
        \\          }
        \\      }
        \\    else
        \\      {
        \\        dialog_sprite.SetOpacity(0);
        \\        open_sprite.SetOpacity(1);
        \\        close_sprite.SetOpacity(1);
        \\        if (global.kind == "bootlog")
        \\          {
        \\            sub_sprite.SetOpacity(0);
        \\            header_sprite.SetOpacity(1);
        \\            x = w * global.left_frac;
        \\            y = h * global.top_frac;
        \\            header_sprite.SetPosition(x, y, 8);
        \\            y = y + header_img.GetHeight() + global.header_gap;
        \\            for (index = 0; index < global.lines; index = index + 1)
        \\              {
        \\                tag_sprite[index].SetOpacity(1);
        \\                line_sprite[index].SetOpacity(1);
        \\                tag_sprite[index].SetPosition(x, y, 10);
        \\                line_sprite[index].SetPosition(x + tag_w + 10, y, 10);
        \\                y = y + line_h + global.line_gap;
        \\              }
        \\            y = y + global.prompt_gap;
        \\            main_w = main_img.GetWidth();
        \\            cursor_w = cursor_img.GetWidth();
        \\            main_sprite.SetOpacity(1);
        \\            cursor_sprite.SetOpacity(1);
        \\            main_sprite.SetPosition(x, y, 10);
        \\            cursor_sprite.SetPosition(x + main_w + 5, y, 11);
        \\          }
        \\        else
        \\          {
        \\            main_sprite.SetOpacity(1);
        \\            cursor_sprite.SetOpacity(1);
        \\            if (global.have_subtitle == 1)
        \\              sub_sprite.SetOpacity(1);
        \\            else
        \\              sub_sprite.SetOpacity(0);
        \\            main_w = main_img.GetWidth();
        \\            cursor_w = cursor_img.GetWidth();
        \\            x = cx - (main_w + 6 + cursor_w) / 2;
        \\            y = h * global.main_y - main_img.GetHeight() / 2;
        \\            main_sprite.SetPosition(x, y, 10);
        \\            cursor_sprite.SetPosition(x + main_w + 6, y, 11);
        \\            sub_sprite.SetPosition(cx - sub_img.GetWidth() / 2, y + main_img.GetHeight() + 18, 9);
        \\          }
        \\      }
        \\    seg_w = seg_on_img.GetWidth();
        \\    open_w = open_img.GetWidth();
        \\    close_w = close_img.GetWidth();
        \\    bar_w = open_w + close_w + 8 + global.segments * seg_w + (global.segments - 1) * global.seg_gap;
        \\    if (global.kind == "bootlog")
        \\      bar_x = w * global.left_frac;
        \\    else
        \\      bar_x = cx - bar_w / 2;
        \\    bar_y = h * global.bar_y;
        \\    open_sprite.SetPosition(bar_x, bar_y, 5);
        \\    for (index = 0; index < global.segments; index = index + 1)
        \\      {
        \\        seg_on[index].SetPosition(bar_x + open_w + 4 + index * (seg_w + global.seg_gap), bar_y, 5);
        \\        seg_off[index].SetPosition(bar_x + open_w + 4 + index * (seg_w + global.seg_gap), bar_y, 5);
        \\      }
        \\    close_sprite.SetPosition(bar_x + open_w + 4 + global.segments * seg_w + (global.segments - 1) * global.seg_gap + 4, bar_y, 5);
        \\    message_sprite.SetPosition(cx - message_img.GetWidth() / 2, h * 0.80, 30);
        \\  }
        \\
        \\fun refresh_callback()
        \\  {
        \\    local.blink;
        \\    local.lit;
        \\    global.angle = global.angle + 0.08;
        \\    blink = (Math.Cos(global.angle) + 1) / 2;
        \\    if (global.status == "normal")
        \\      cursor_sprite.SetOpacity(0.35 + blink * 0.65);
        \\    if (global.status != "password")
        \\      {
        \\        lit = Math.Int(global.progress * global.segments + 0.999);
        \\        for (index = 0; index < global.segments; index = index + 1)
        \\          {
        \\            if (index < lit)
        \\              {
        \\                seg_on[index].SetOpacity(1);
        \\                seg_off[index].SetOpacity(0);
        \\              }
        \\            else
        \\              {
        \\                seg_on[index].SetOpacity(0);
        \\                seg_off[index].SetOpacity(1);
        \\              }
        \\          }
        \\      }
        \\    layout();
        \\  }
        \\
        \\fun progress_callback(duration, progress)
        \\  {
        \\    global.progress = progress;
        \\    layout();
        \\  }
        \\
        \\fun display_normal_callback()
        \\  {
        \\    global.status = "normal";
        \\    for (index = 0; index < 64; index = index + 1)
        \\      bullet_sprite[index].SetOpacity(0);
        \\    layout();
        \\  }
        \\
        \\fun display_password_callback(prompt, bullets)
        \\  {
        \\    global.status = "password";
        \\    if (bullets > 64)
        \\      global.bullet_count = 64;
        \\    else
        \\      global.bullet_count = bullets;
        \\    global.dialog_img = Image.Text("Enter password", 
    );
    try putColor(w, fg);
    try w.print(", 1.0, \"{s}\", \"center\");\n", .{p.font_dialog});
    try w.writeAll(
        \\    dialog_sprite.SetImage(global.dialog_img);
        \\    for (index = 0; index < 64; index = index + 1)
        \\      {
        \\        if (index < global.bullet_count)
        \\          bullet_sprite[index].SetOpacity(1);
        \\        else
        \\          bullet_sprite[index].SetOpacity(0);
        \\      }
        \\    layout();
        \\  }
        \\
        \\fun display_message_callback(text)
        \\  {
        \\    global.message_img = Image.Text(text, 
    );
    try putColor(w, muted);
    try w.print(", 1.0, \"{s}\", \"center\");\n", .{p.font_sub});
    try w.writeAll(
        \\    message_sprite.SetImage(global.message_img);
        \\    message_sprite.SetOpacity(1);
        \\    layout();
        \\  }
        \\
        \\fun hide_message_callback(text)
        \\  {
        \\    message_sprite.SetOpacity(0);
        \\  }
        \\
        \\Plymouth.SetRefreshFunction(refresh_callback);
        \\Plymouth.SetBootProgressFunction(progress_callback);
        \\Plymouth.SetDisplayNormalFunction(display_normal_callback);
        \\Plymouth.SetDisplayPasswordFunction(display_password_callback);
        \\Plymouth.SetDisplayMessageFunction(display_message_callback);
        \\Plymouth.SetHideMessageFunction(hide_message_callback);
        \\layout();
        \\
    );
    return buf.toOwnedSlice();
}

fn renderPlymouthFile(
    a: std.mem.Allocator,
    name: []const u8,
    th: *const theme_mod.Theme,
    style: []const u8,
) ![]u8 {
    return std.fmt.allocPrint(a,
        \\[Plymouth Theme]
        \\Name=a ({s}, {s})
        \\Description=a terminal splash ({s}, {s})
        \\ModuleName=script
        \\
        \\[script]
        \\ImageDir=/usr/share/plymouth/themes/{s}
        \\ScriptFile=/usr/share/plymouth/themes/{s}/theme.script
        \\Font=CaskaydiaCove NFM 14
        \\MonospaceFont=CaskaydiaCove NFM 14
        \\ConsoleLogBackgroundColor=0x00000000
        \\
    , .{ th.meta.name, style, th.meta.name, style, name, name });
}

fn writeTheme(
    a: std.mem.Allocator,
    io: Io,
    out_dir: []const u8,
    name: []const u8,
    th: *const theme_mod.Theme,
    style: []const u8,
) !usize {
    const theme_dir = try std.fs.path.join(a, &.{ out_dir, "themes", name });
    defer a.free(theme_dir);
    const plymouth = try std.fmt.allocPrint(a, "{s}.plymouth", .{name});
    defer a.free(plymouth);
    const ply_path = try std.fs.path.join(a, &.{ theme_dir, plymouth });
    defer a.free(ply_path);
    const script_path = try std.fs.path.join(a, &.{ theme_dir, "theme.script" });
    defer a.free(script_path);

    const ply_src = try renderPlymouthFile(a, name, th, style);
    defer a.free(ply_src);
    const script_src = try renderScript(a, th, style);
    defer a.free(script_src);

    try fsutil.writeFileAtomic(io, ply_path, ply_src);
    try fsutil.writeFileAtomic(io, script_path, script_src);
    return 2;
}

pub fn renderAll(
    a: std.mem.Allocator,
    io: Io,
    paths: *const env_mod.Paths,
    out_dir: []const u8,
) !RenderResult {
    var cat = try catalog_mod.Catalog.load(a, io, paths);
    defer cat.deinit();

    var result: RenderResult = .{ .themes = 0, .files = 0 };
    var index = std.ArrayList(u8).empty;
    defer index.deinit(a);

    for (cat.themes()) |*entry| {
        const th = &entry.theme;
        for (styles) |style| {
            const name = try std.fmt.allocPrint(a, "a-{s}-{s}", .{ th.meta.id, style });
            defer a.free(name);
            result.files += try writeTheme(a, io, out_dir, name, th, style);
            result.themes += 1;
        }
        try index.appendSlice(a, th.meta.family);
        try index.append(a, '\t');
        try index.appendSlice(a, th.meta.appearance.label());
        try index.append(a, '\t');
        try index.appendSlice(a, th.meta.id);
        try index.append(a, '\t');
        try index.appendSlice(a, th.meta.name);
        try index.append(a, '\n');
    }

    // Default `a` theme matches Solarized Dark + prompt (the service default).
    if (cat.findById(default_source_id)) |entry| {
        const dir = try std.fs.path.join(a, &.{ out_dir, default_theme });
        defer a.free(dir);
        const ply_path = try std.fs.path.join(a, &.{ dir, "a.plymouth" });
        defer a.free(ply_path);
        const script_path = try std.fs.path.join(a, &.{ dir, "theme.script" });
        defer a.free(script_path);
        const ply_src = try renderPlymouthFile(a, default_theme, &entry.theme, default_style);
        defer a.free(ply_src);
        const script_src = try renderScript(a, &entry.theme, default_style);
        defer a.free(script_src);
        try fsutil.writeFileAtomic(io, ply_path, ply_src);
        try fsutil.writeFileAtomic(io, script_path, script_src);
        result.themes += 1;
        result.files += 2;
    }

    const idx_path = try std.fs.path.join(a, &.{ out_dir, "catalog.tsv" });
    defer a.free(idx_path);
    try fsutil.writeFileAtomic(io, idx_path, index.items);
    result.files += 1;
    return result;
}
