//! A tiny fixed-buffer diagnostic used by the parsers. No allocation, so it
//! can be filled on any error path without worrying about cleanup.

const std = @import("std");

pub const Diagnostic = struct {
    line: usize = 0,
    buf: [512]u8 = undefined,
    len: usize = 0,

    pub fn clear(self: *Diagnostic) void {
        self.line = 0;
        self.len = 0;
    }

    pub fn isSet(self: *const Diagnostic) bool {
        return self.len > 0;
    }

    pub fn set(self: *Diagnostic, line: usize, comptime fmt: []const u8, args: anytype) void {
        self.line = line;
        const written = std.fmt.bufPrint(&self.buf, fmt, args) catch blk: {
            break :blk self.buf[0..];
        };
        self.len = written.len;
    }

    pub fn message(self: *const Diagnostic) []const u8 {
        return self.buf[0..self.len];
    }
};
