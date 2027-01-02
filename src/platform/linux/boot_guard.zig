//! Guards for the one-shot encrypted-boot passphrase handoff.
//!
//! Mirrors Omarchy's boot-pass conditions: only during a fresh boot window,
//! and only when the LUKS root could have been opened by a typed passphrase
//! (no TPM2/FIDO2/keyfile/keyscript auto-unlock configured).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const c = @import("c_system");

pub const handoff_window_seconds: f64 = 300.0;

pub fn cmdlineHasAutoUnlock(cmdline: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, cmdline, " \t\r\n");
    while (it.next()) |tok| {
        if (std.mem.startsWith(u8, tok, "rd.luks.key")) return true;
        if (std.mem.startsWith(u8, tok, "rd.luks.options=")) {
            if (std.mem.indexOf(u8, tok, "tpm2") != null) return true;
            if (std.mem.indexOf(u8, tok, "fido2") != null) return true;
            if (std.mem.indexOf(u8, tok, "keyfile") != null) return true;
            if (std.mem.indexOf(u8, tok, "keyscript") != null) return true;
            if (std.mem.indexOf(u8, tok, "try-empty-password") != null) return true;
            if (std.mem.indexOf(u8, tok, "tcrypt") != null) return true;
        }
    }
    return false;
}

pub fn crypttabHasAutoUnlock(text: []const u8) bool {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        _ = fields.next() orelse continue; // name
        _ = fields.next() orelse continue; // device
        const keyfile = fields.next() orelse continue;
        if (!std.mem.eql(u8, keyfile, "none") and !std.mem.eql(u8, keyfile, "-")) return true;
        const options = fields.next() orelse continue;
        var opts = std.mem.splitScalar(u8, options, ',');
        while (opts.next()) |opt| {
            if (std.mem.eql(u8, opt, "tpm2-device=auto") or
                std.mem.eql(u8, opt, "fido2-device=auto") or
                std.mem.startsWith(u8, opt, "tpm2") or
                std.mem.startsWith(u8, opt, "fido2") or
                std.mem.startsWith(u8, opt, "keyfile") or
                std.mem.startsWith(u8, opt, "keyscript") or
                std.mem.eql(u8, opt, "try-empty-password")) return true;
        }
    }
    return false;
}

fn readSmall(io: Io, gpa: Allocator, path: []const u8) ?[]u8 {
    _ = io;
    var path_z: [256]u8 = undefined;
    if (path.len >= path_z.len) return null;
    @memcpy(path_z[0..path.len], path);
    path_z[path.len] = 0;
    // Use stdio rather than readFileAlloc: procfs files such as /proc/uptime
    // and /proc/cmdline report size 0, which makes stat-sized reads return an
    // empty buffer.
    const f = c.fopen(@ptrCast(&path_z), "rb") orelse return null;
    defer _ = c.fclose(f);
    var buf: [64 * 1024]u8 = undefined;
    const n = c.fread(&buf, 1, buf.len, f);
    if (n == 0) return null;
    return gpa.dupe(u8, buf[0..n]) catch null;
}

fn dirHasKeys(io: Io, path: []const u8) bool {
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return true, // fail closed when unsure
    };
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch return true) |_| return true;
    return false;
}

/// Return a short reason when the cached-passphrase handoff must be skipped,
/// or null when it is eligible.
pub fn denyReason(io: Io, gpa: Allocator) ?[]const u8 {
    if (readSmall(io, gpa, "/proc/uptime")) |up| {
        defer gpa.free(up);
        var it = std.mem.tokenizeAny(u8, up, " \t\r\n");
        const secs = std.fmt.parseFloat(f64, it.next() orelse "999999") catch 999999;
        if (secs > handoff_window_seconds) return "outside fresh-boot handoff window";
    } else return "cannot read /proc/uptime";

    if (readSmall(io, gpa, "/proc/cmdline")) |cmd| {
        defer gpa.free(cmd);
        if (cmdlineHasAutoUnlock(cmd)) return "kernel cmdline allows automatic disk unlock";
    }

    const crypttabs = [_][]const u8{ "/etc/crypttab", "/etc/crypttab.initramfs" };
    for (crypttabs) |path| {
        if (readSmall(io, gpa, path)) |text| {
            defer gpa.free(text);
            if (crypttabHasAutoUnlock(text)) return "crypttab allows automatic disk unlock";
        }
    }
    if (dirHasKeys(io, "/etc/cryptsetup-keys.d")) return "cryptsetup key files present";
    return null;
}

test "boot_guard: cmdline auto unlock detection" {
    try std.testing.expect(!cmdlineHasAutoUnlock("root=/dev/mapper/a-root rw quiet splash"));
    try std.testing.expect(cmdlineHasAutoUnlock("root=/dev/mapper/a-root rd.luks.key=/keyfile"));
    try std.testing.expect(cmdlineHasAutoUnlock("root=/dev/mapper/a-root rd.luks.options=tpm2-device=auto"));
    try std.testing.expect(cmdlineHasAutoUnlock("root=/dev/mapper/a-root rd.luks.options=fido2-device=auto"));
    try std.testing.expect(!cmdlineHasAutoUnlock("root=/dev/mapper/a-root rd.luks.options=discard,password-cache=yes"));
}

test "boot_guard: crypttab auto unlock detection" {
    try std.testing.expect(!crypttabHasAutoUnlock("a-root UUID=x none x-initrd.attach,discard,password-cache=yes\n"));
    try std.testing.expect(crypttabHasAutoUnlock("a-root UUID=x /etc/keyfile x-initrd.attach\n"));
    try std.testing.expect(crypttabHasAutoUnlock("a-root UUID=x none x-initrd.attach,tpm2-device=auto\n"));
    try std.testing.expect(crypttabHasAutoUnlock("a-root UUID=x none x-initrd.attach,fido2-device=auto\n"));
    try std.testing.expect(!crypttabHasAutoUnlock("# a-root UUID=x /etc/keyfile tpm2-device=auto\n"));
}
