//! Read the LUKS passphrase cached by systemd-cryptsetup during boot.
//!
//! With `sd-encrypt` and `password-cache=yes`, systemd-cryptsetup stores the
//! interactively entered passphrase in root's user keyring under the key
//! description `cryptsetup` (type `user`, NUL-separated attempts; the last
//! non-empty entry is the successful one). The root broker consumes it once to
//! authenticate the configured login user through PAM and then invalidates
//! the key. Linux-only (imported only by the DRM app module).

const std = @import("std");
const c = @import("c_system");

pub const max_passphrase_len: usize = 511;

pub const BootPassphrase = struct {
    buf: [max_passphrase_len]u8 = undefined,
    len: usize = 0,

    pub fn slice(self: *const BootPassphrase) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn deinit(self: *BootPassphrase) void {
        const vp: [*]volatile u8 = @ptrCast(&self.buf);
        for (0..self.buf.len) |i| vp[i] = 0;
        self.len = 0;
    }
};

pub const ReadError = error{NoCachedPassphrase};

/// Extract the last non-empty NUL-separated entry from a key payload.
pub fn lastSegment(payload: []const u8) ?[]const u8 {
    var last: ?[]const u8 = null;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= payload.len) : (i += 1) {
        if (i == payload.len or payload[i] == 0) {
            if (i > start) last = payload[start..i];
            start = i + 1;
        }
    }
    return last;
}

/// Read (and invalidate) the cached `cryptsetup` passphrase from root's user
/// keyring. Returns `error.NoCachedPassphrase` when absent or invalid.
pub fn readBootPassphrase() ReadError!BootPassphrase {
    // request_key() finds the cached key and makes this process a possessor,
    // which grants read permission (plain keyctl_search + keyctl_read on the
    // user keyring fails with EACCES). a@.service uses KeyringMode=inherit.
    const raw_serial = c.request_key("user", "cryptsetup", null, 0);
    if (raw_serial < 0) return error.NoCachedPassphrase;
    const serial: c.key_serial_t = @intCast(raw_serial);

    var payload: [4096]u8 = undefined;
    defer {
        const vp: [*]volatile u8 = @ptrCast(&payload);
        for (0..payload.len) |i| vp[i] = 0;
    }

    const n = c.keyctl_read(serial, &payload, payload.len);
    if (n < 0) {
        _ = c.keyctl_invalidate(serial);
        return error.NoCachedPassphrase;
    }
    const len: usize = @intCast(n);
    if (len > payload.len) {
        _ = c.keyctl_invalidate(serial);
        return error.NoCachedPassphrase;
    }
    const segment = lastSegment(payload[0..len]) orelse {
        _ = c.keyctl_invalidate(serial);
        return error.NoCachedPassphrase;
    };
    if (segment.len == 0 or segment.len > max_passphrase_len) {
        _ = c.keyctl_invalidate(serial);
        return error.NoCachedPassphrase;
    }

    var out: BootPassphrase = .{};
    @memcpy(out.buf[0..segment.len], segment);
    out.len = segment.len;
    // The passphrase is consumed once, whether or not PAM accepts it.
    _ = c.keyctl_invalidate(serial);
    _ = c.keyctl_unlink(serial, c.KEY_SPEC_USER_KEYRING);
    return out;
}

test "keyring: lastSegment chooses the last non-empty NUL-separated attempt" {
    try std.testing.expectEqualStrings("second", lastSegment("first\x00second\x00").?);
    try std.testing.expectEqualStrings("first", lastSegment("first\x00\x00").?);
    try std.testing.expectEqualStrings("plain", lastSegment("plain").?);
    try std.testing.expect(lastSegment("") == null);
    try std.testing.expect(lastSegment("\x00\x00") == null);
}
