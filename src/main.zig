const std = @import("std");
const a = @import("a");

pub fn main(init: std.process.Init) !void {
    try a.app.main(init);
}
