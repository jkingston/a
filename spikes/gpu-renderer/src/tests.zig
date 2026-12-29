//! Tests for the GPU renderer spike. `zig build test` needs a working EGL
//! surfaceless + GLES driver (Mesa llvmpipe in CI/containers):
//!   LIBGL_ALWAYS_SOFTWARE=1 zig build test

const std = @import("std");
const testing = std.testing;
const render = @import("render_bridge.zig").render;
const rl = @import("render_list.zig");
const harness = @import("harness.zig");
const egl_ctx = @import("egl_ctx.zig");
const util = @import("util.zig");

test "Quad is 36 bytes; solid quads use the sentinel UV, glyph quads atlas UVs" {
    try testing.expectEqual(@as(usize, 36), @sizeOf(rl.Quad));
    var list = rl.RenderList.init(testing.allocator);
    defer list.deinit();
    list.appendSolid(3, 4, 6, 9, render.color.Rgb.fromHex(0x112233));
    try testing.expectEqual(@as(usize, 1), list.count());
    const q = list.quads.items[0];
    try testing.expectEqual(@as(f32, 3), q.x);
    try testing.expectEqual(@as(f32, 9), q.h);
    try testing.expect(q.u0 < 0);
    try testing.expectEqualSlices(u8, &.{ 0x11, 0x22, 0x33, 255 }, &q.rgba);
    try testing.expectEqual(@as(usize, 36), list.uploadBytes(true));
    try testing.expectEqual(@as(usize, 80), list.uploadBytes(false));

    // Empty entries are skipped; non-empty entries map to atlas UVs (v=0 is
    // the first uploaded atlas row, no flip).
    list.clear();
    list.appendGlyph(1024, 512, .{ .x = 0, .y = 0, .w = 0, .h = 0 }, 0, 0, render.color.Rgb.fromHex(0xFFFFFF));
    try testing.expectEqual(@as(usize, 0), list.count());
    list.appendGlyph(1024, 512, .{ .x = 64, .y = 32, .w = 8, .h = 16, .left = 1, .top = 12 }, 10, 20, render.color.Rgb.fromHex(0xABCDEF));
    try testing.expectEqual(@as(usize, 1), list.count());
    const g = list.quads.items[0];
    try testing.expectApproxEqAbs(@as(f32, 64.0 / 1024.0), g.u0, 1e-7);
    try testing.expectApproxEqAbs(@as(f32, 32.0 / 512.0), g.v0, 1e-7);
    try testing.expectApproxEqAbs(@as(f32, 72.0 / 1024.0), g.u1, 1e-7);
    try testing.expectApproxEqAbs(@as(f32, 48.0 / 512.0), g.v1, 1e-7);
    try testing.expectEqual(@as(usize, 0), list.solid_count);
    try testing.expectEqual(@as(usize, 1), list.glyph_count);
}

test "dirty-rect tracking unions glyph insertions and marks clears" {
    var ga = try rl.GpuAtlas.init(testing.allocator, 64, 64);
    defer ga.deinit();
    try testing.expect(ga.full_upload); // first sync uploads the page
    const cov = [_]u8{ 1, 2, 3, 4, 5, 6 };
    const key_a = render.font_types.GlyphKey.forCodepoint('A', .{});
    const e = (try ga.getEntry(key_a, .{ .width = 3, .height = 2, .coverage = &cov })).?;
    try testing.expectEqual(@as(u32, 0), ga.dirty.?.x0);
    try testing.expectEqual(@as(u32, 3), ga.dirty.?.x1);
    try testing.expectEqual(@as(u32, 2), ga.dirty.?.y1);
    // Duplicate lookup does not grow the dirty rect.
    const again = (try ga.getEntry(key_a, .{ .width = 3, .height = 2, .coverage = &cov })).?;
    try testing.expectEqual(e.x, again.x);
    try testing.expectEqual(@as(u32, 3), ga.dirty.?.x1);
    // Second glyph on the same shelf extends the dirty rect horizontally.
    const key_b = render.font_types.GlyphKey.forCodepoint('B', .{});
    const e2 = (try ga.getEntry(key_b, .{ .width = 3, .height = 2, .coverage = &cov })).?;
    try testing.expectEqual(@as(u32, 4), e2.x);
    try testing.expectEqual(@as(u32, 7), ga.dirty.?.x1);
    try testing.expectEqual(@as(usize, 0), ga.clears);
}

test "CPU sink painter is pixel-identical to grid.render on all scenes" {
    const allocator = testing.allocator;
    const scenes = try harness.buildScenes(allocator);
    defer harness.freeScenes(allocator, scenes);
    var font = harness.FallbackFont.init();
    var atlas = try harness.Atlas.init(allocator, 256, 256);
    defer atlas.deinit();
    for (scenes) |*scene| {
        const ref = try harness.cpuReference(allocator, 640, 480, scene, &font, &atlas);
        defer allocator.free(ref);
        const via_sink = try harness.cpuPaintViaSink(allocator, 640, 480, scene, &font, &atlas);
        defer allocator.free(via_sink);
        const d = harness.diffXrgb(ref, via_sink, 640, 480);
        try testing.expectEqual(@as(usize, 0), d.mismatched_pixels);
    }
}

fn testGpuParity(api: egl_ctx.Api, atlas_dim: u16) !void {
    const allocator = testing.allocator;
    var sum = try harness.verifyApi(allocator, api, 640, 480, atlas_dim, atlas_dim);
    defer sum.deinit(allocator);
    std.debug.print("\n{s} {d}x{d} atlas: {d} scenes, max channel diff {d}, mismatched px {d}\n", .{
        api.label(), atlas_dim, atlas_dim, sum.reports.items.len, sum.max_diff, sum.total_mismatched,
    });
    for (sum.reports.items) |r| {
        std.debug.print("  {s:<42} quads={d:<5} atlas_up={d:<6} mismatched={d:<5} maxdiff={d}\n", .{
            r.name, r.quads, r.atlas_bytes, r.diff.mismatched_pixels, r.diff.max_channel_diff,
        });
    }
    try testing.expectEqual(@as(usize, 0), sum.failed_scenes);
    try testing.expect(sum.passed(1));
    // Every solid fill and uniform background must be bit-exact; AA glyph
    // edges may differ by at most 1 channel LSB from GPU blend rounding.
    try testing.expect(sum.max_diff <= 1);
}

test "GLES3 instanced renderer matches CPU reference on all parity scenes" {
    try testGpuParity(.gles3, 1024);
}

test "GLES2 batched renderer matches CPU reference on all parity scenes" {
    try testGpuParity(.gles2, 1024);
}

fn testNativeParity(api: egl_ctx.Api) !void {
    const allocator = testing.allocator;
    var sum = try harness.verifyNativeApi(allocator, api, 1024, 640, 1024, 1024, "DejaVu Sans Mono", 14.0);
    defer sum.deinit(allocator);
    std.debug.print("\n{s} native font: {s}\n", .{ api.label(), sum.fontDesc() });
    for (sum.reports.items) |r| {
        std.debug.print("  {s:<32} quads={d:<5} (glyph {d:<5}) mismatched={d:<4} maxdiff={d}\n", .{
            r.name, r.quads, r.glyphs, r.diff.mismatched_pixels, r.diff.max_channel_diff,
        });
    }
    try testing.expectEqual(@as(usize, 0), sum.failed_scenes);
    try testing.expect(sum.passed(1));
    try testing.expect(sum.max_diff <= 1);
}

test "native FreeType/HarfBuzz shaped-font renderer matches CPU reference (GLES3)" {
    try testNativeParity(.gles3);
}

test "native FreeType/HarfBuzz shaped-font renderer matches CPU reference (GLES2)" {
    try testNativeParity(.gles2);
}

test "atlas clear during deferred emission retries the frame and stays pixel-identical" {
    const allocator = testing.allocator;
    inline for ([_]egl_ctx.Api{ .gles3, .gles2 }) |api| {
        var run = try harness.GpuRun.init(allocator, api, 640, 480, 128, 128);
        defer run.deinit();
        var font = harness.FallbackFont.init();
        var list = rl.RenderList.init(allocator);
        defer list.deinit();
        var cpu_atlas = try harness.Atlas.init(allocator, 128, 128);
        defer cpu_atlas.deinit();

        // Scene A: 20x15 unique non-ASCII codepoints. The bitmap font draws
        // '?' for each, but atlas keys are per codepoint, filling ~300 of the
        // 128x128 page's 336 glyph slots.
        var a = try harness.Scene.init(allocator, 20, 15);
        defer a.deinit();
        var row: u32 = 0;
        while (row < 15) : (row += 1) {
            var col: u32 = 0;
            while (col < 20) : (col += 1) {
                const cp: u21 = 0x0400 + @as(u21, @intCast(row * 20 + col));
                a.at(col, row).* = .{ .codepoint = cp, .fg = .fromPalette(@intCast(1 + (row + col) % 14)) };
            }
        }
        run.setBackground(a.theme.background);
        try run.paintList(&list, &a, &font);
        try run.submit(&list);
        allocator.free(try run.finishAndRead());
        const clears_before = run.atlas.clears;
        try testing.expect(clears_before == 0);
        try testing.expect(run.atlas.atlas.count() > 250);

        // Scene B needs ~100 new glyphs: only ~36 slots are free, so the page
        // clears mid-emission. The emitter must throw away the stale quads and
        // re-emit against the fresh page.
        var b = harness.Scene.fromCard(allocator, try render.grid.makeTestCard(allocator, 40, 8));
        defer b.deinit();
        try run.paintList(&list, &b, &font);
        try testing.expectEqual(clears_before + 1, run.atlas.clears);
        run.setBackground(b.theme.background);
        try run.submit(&list);
        const gpu_px = try run.finishAndRead();
        defer allocator.free(gpu_px);
        const cpu_px = try harness.cpuReference(allocator, 640, 480, &b, &font, &cpu_atlas);
        defer allocator.free(cpu_px);
        const d = harness.diffXrgb(cpu_px, gpu_px, 640, 480);
        try testing.expectEqual(@as(usize, 0), d.mismatched_pixels);
    }
}

test "a frame whose glyphs cannot fit one atlas page fails loudly, not silently" {
    const allocator = testing.allocator;
    var run = try harness.GpuRun.init(allocator, .gles3, 640, 480, 64, 64);
    defer run.deinit();
    var font = harness.FallbackFont.init();
    var list = rl.RenderList.init(allocator);
    defer list.deinit();
    var card = harness.Scene.fromCard(allocator, try render.grid.makeTestCard(allocator, 80, 24));
    defer card.deinit();
    run.setBackground(card.theme.background);
    try testing.expectError(error.GlyphAtlasOverflow, run.paintList(&list, &card, &font));
}

test "incremental atlas uploads stay pixel-identical (128x128 page, ES3 + ES2)" {
    const allocator = testing.allocator;
    inline for ([_]egl_ctx.Api{ .gles3, .gles2 }) |api| {
        var sum = try harness.verifyApi(allocator, api, 640, 480, 128, 128);
        defer sum.deinit(allocator);
        try testing.expect(sum.passed(1));
        // Scene 0 ("blank-2x2") does the first full-page upload; scene 1 (the
        // test card) must add glyphs via a sub-rectangle upload, not a full one.
        try testing.expect(sum.reports.items[0].atlas_full);
        try testing.expect(sum.reports.items[1].atlas_bytes > 0);
        try testing.expect(!sum.reports.items[1].atlas_full);
    }
}

test "arg parsing helpers" {
    try testing.expectEqual(@as(u32, 80), std.fmt.parseInt(u32, "80", 10) catch 0);
    _ = util;
}
