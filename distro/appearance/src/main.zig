const std = @import("std");
const appearance = @import("appearance");
const Io = std.Io;

pub fn main(init: std.process.Init) u8 {
    const io = init.io;
    const arena = init.arena.allocator();

    const raw_args = init.minimal.args.toSlice(arena) catch {
        Io.File.stderr().writeStreamingAll(io, "a-appearance: cannot read arguments\n") catch {};
        return 1;
    };
    var args: std.ArrayList([]const u8) = .empty;
    for (raw_args) |arg| args.append(arena, arg) catch {
        Io.File.stderr().writeStreamingAll(io, "a-appearance: out of memory\n") catch {};
        return 1;
    };

    const env: appearance.env.Env = .{ .process_map = init.environ_map };
    const now_secs = appearance.clock.nowSeconds(io);

    const outcome = appearance.cli.run(arena, io, env, args.items, now_secs) catch |err| {
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "a-appearance: {s}\n", .{@errorName(err)}) catch "a-appearance: error\n";
        Io.File.stderr().writeStreamingAll(io, msg) catch {};
        return 1;
    };
    if (outcome.stdout.len > 0) Io.File.stdout().writeStreamingAll(io, outcome.stdout) catch {};
    if (outcome.stderr.len > 0) Io.File.stderr().writeStreamingAll(io, outcome.stderr) catch {};
    return outcome.code;
}
