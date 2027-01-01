//! Standalone renderer demo: renders the test card to a binary PPM (P6) file
//! using the native font backend (or the bitmap fallback if no font is found).
//!
//! Build/run from `src/render`:
//!   mise exec -- zig build demo -- /tmp/card.ppm
//!   mise exec -- zig build demo -- /tmp/card.ppm "CaskaydiaCove NFM" 15
//!
//! Convert for viewing on macOS: `sips -s format png /tmp/card.ppm --out /tmp/card.png`.

const std = @import("std");
const render = @import("render.zig");
const font_mod = @import("font.zig");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    const out_path: []const u8 = if (args.len > 1) args[1] else "render-card.ppm";
    const family: []const u8 = if (args.len > 2) args[2] else "CaskaydiaCove NFM";
    const size_pt: f32 = if (args.len > 3) (std.fmt.parseFloat(f32, args[3]) catch 15.0) else 15.0;

    var font = try font_mod.Font.init(arena, .{
        .family = family,
        .size_pt = size_pt,
        .dpi = 72.0,
    });
    defer font.deinit();

    const m = font.metrics;
    const cols: u32 = 80;
    const rows: u32 = 24;
    const width: u32 = @intFromFloat(@ceil(@as(f32, @floatFromInt(cols)) * m.cell_width));
    const height: u32 = @intFromFloat(@ceil(@as(f32, @floatFromInt(rows)) * m.cell_height));

    var frame = try render.frame.Frame.init(arena, width, height);
    defer frame.deinit(arena);
    var atlas = try render.atlas.Atlas.initDefault(arena);
    defer atlas.deinit();
    const theme = render.grid.Theme.defaultDark();

    try render.grid.renderTestCard(arena, &frame, &font, &atlas, &theme);

    var header_buf: [64]u8 = undefined;
    const header = try std.fmt.bufPrint(&header_buf, "P6\n{d} {d}\n255\n", .{ width, height });
    var out: std.ArrayListUnmanaged(u8) = .empty;
    try out.appendSlice(arena, header);
    try out.ensureUnusedCapacity(arena, @as(usize, width) * @as(usize, height) * 3);
    for (frame.pixels) |px| {
        out.appendAssumeCapacity(@intCast((px >> 16) & 0xFF));
        out.appendAssumeCapacity(@intCast((px >> 8) & 0xFF));
        out.appendAssumeCapacity(@intCast(px & 0xFF));
    }

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = out.items });

    std.debug.print(
        "rendered {d}x{d} cells = {d}x{d} px; family='{s}' found={} fallback={} cell={d:.2}x{d:.2} ascent={d:.2} descent={d:.2} atlas_glyphs={d} -> {s}\n",
        .{
            cols,
            rows,
            width,
            height,
            family,
            font.requested_family_found,
            font.using_bitmap_fallback,
            m.cell_width,
            m.cell_height,
            m.ascent,
            m.descent,
            atlas.count(),
            out_path,
        },
    );
}
