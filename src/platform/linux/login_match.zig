//! Password-to-account matching for the console login gate and encrypted-boot
//! handoff. Mirrors Omarchy's omarchy-login-match: compare the typed password
//! against each human account's shadow hash with libxcrypt, then let the
//! caller verify the matched account through PAM. Linux-only (root `--login`).

const std = @import("std");
const c = @import("c_system");

pub const max_user_len = 63;

pub const UserName = struct {
    buf: [max_user_len + 1]u8 = @splat(0),
    len: usize = 0,

    pub fn slice(self: *const UserName) []const u8 {
        return self.buf[0..self.len];
    }
};

pub fn validAccountName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_user_len) return false;
    if (!(std.ascii.isLower(name[0]) or name[0] == '_')) return false;
    for (name[1..]) |ch| {
        if (!(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '_' or ch == '-')) return false;
    }
    return true;
}

pub fn isHumanUid(uid: u32) bool {
    return uid >= 1000 and uid < 60000;
}

pub fn hasHumanShell(shell: []const u8) bool {
    if (shell.len == 0) return false;
    return !std.mem.endsWith(u8, shell, "nologin") and !std.mem.endsWith(u8, shell, "false");
}

fn constantTimeEqual(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |x, y| diff |= x ^ y;
    return diff == 0;
}

/// Find a human account whose shadow password hash matches `password`.
/// `preferred` wins when two accounts share a password (the installer owner).
pub fn matchPassword(password: []const u8, preferred: ?[]const u8) ?UserName {
    if (password.len == 0 or password.len > 511) return null;
    var pass_z: [512]u8 = @splat(0);
    defer {
        const vp: [*]volatile u8 = @ptrCast(&pass_z);
        for (0..pass_z.len) |i| vp[i] = 0;
    }
    @memcpy(pass_z[0..password.len], password);

    var first: ?UserName = null;
    var pref: ?UserName = null;
    var name_z: [max_user_len + 1]u8 = @splat(0);
    var hash_z: [512]u8 = @splat(0);
    var crypt_data: c.struct_crypt_data = std.mem.zeroes(c.struct_crypt_data);
    defer {
        const vp: [*]volatile u8 = @ptrCast(&crypt_data);
        for (0..@sizeOf(c.struct_crypt_data)) |i| vp[i] = 0;
    }

    c.setpwent();
    defer c.endpwent();
    while (true) {
        const pw_ptr = c.getpwent();
        if (pw_ptr == null) break;
        const pw = pw_ptr[0];
        if (pw.pw_uid < 1000 or pw.pw_uid >= 60000) continue;
        const shell_ptr = pw.pw_shell;
        if (shell_ptr == null) continue;
        const shell = std.mem.span(@as([*:0]const u8, @ptrCast(shell_ptr)));
        if (!hasHumanShell(shell)) continue;
        const name_ptr = pw.pw_name;
        if (name_ptr == null) continue;
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(name_ptr)));
        if (!validAccountName(name)) continue;
        @memcpy(name_z[0..name.len], name);
        name_z[name.len] = 0;

        const sp_ptr = c.getspnam(@ptrCast(&name_z));
        if (sp_ptr == null) continue;
        const sp = sp_ptr[0];
        const hash_ptr = sp.sp_pwdp;
        if (hash_ptr == null) continue;
        const hash = std.mem.span(@as([*:0]const u8, @ptrCast(hash_ptr)));
        if (hash.len < 2 or hash.len >= hash_z.len or hash[0] != '$') continue;
        @memcpy(hash_z[0..hash.len], hash);
        hash_z[hash.len] = 0;

        const out = c.crypt_r(@ptrCast(&pass_z), @ptrCast(&hash_z), &crypt_data);
        if (out == null) continue;
        const got = std.mem.span(@as([*:0]const u8, @ptrCast(out)));
        if (!constantTimeEqual(got, hash)) continue;

        var hit: UserName = .{};
        @memcpy(hit.buf[0..name.len], name);
        hit.len = name.len;
        if (preferred) |p| {
            if (std.mem.eql(u8, name, p)) {
                pref = hit;
                break;
            }
        }
        if (first == null) first = hit;
    }
    return pref orelse first;
}

pub fn hasCandidateUsers() bool {
    c.setpwent();
    defer c.endpwent();
    while (true) {
        const pw_ptr = c.getpwent();
        if (pw_ptr == null) break;
        const pw = pw_ptr[0];
        if (pw.pw_uid < 1000 or pw.pw_uid >= 60000) continue;
        const shell_ptr = pw.pw_shell;
        if (shell_ptr == null) continue;
        const shell = std.mem.span(@as([*:0]const u8, @ptrCast(shell_ptr)));
        if (!hasHumanShell(shell)) continue;
        const name_ptr = pw.pw_name;
        if (name_ptr == null) continue;
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(name_ptr)));
        if (validAccountName(name)) return true;
    }
    return false;
}

test "login_match: account filters" {
    try std.testing.expect(validAccountName("jack"));
    try std.testing.expect(validAccountName("a_b-2"));
    try std.testing.expect(!validAccountName(""));
    try std.testing.expect(!validAccountName("Bad"));
    try std.testing.expect(isHumanUid(1000));
    try std.testing.expect(!isHumanUid(999));
    try std.testing.expect(!isHumanUid(60000));
    try std.testing.expect(hasHumanShell("/bin/bash"));
    try std.testing.expect(!hasHumanShell("/usr/sbin/nologin"));
    try std.testing.expect(!hasHumanShell("/bin/false"));
}
