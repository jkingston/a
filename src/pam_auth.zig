//! Minimal PAM password authentication helper for the console lock screen.
//!
//! Uses the system `login` PAM stack so password expiry, account lockout,
//! faillock and site PAM policy all apply. Linux-only (compiled only into the
//! DRM app module).

const std = @import("std");
const c = @import("c_system");

fn secureZero(buf: []u8) void {
    const volatile_buf: [*]volatile u8 = @ptrCast(buf.ptr);
    for (0..buf.len) |i| volatile_buf[i] = 0;
}

const ConvCtx = struct {
    user: [*:0]const u8,
    password: [*:0]const u8,
};

fn convFn(
    num_msg: c_int,
    msg: [*c][*c]const c.struct_pam_message,
    resp: [*c][*c]c.struct_pam_response,
    appdata: ?*anyopaque,
) callconv(.c) c_int {
    if (num_msg <= 0 or num_msg > c.PAM_MAX_NUM_MSG) return c.PAM_CONV_ERR;
    const ctx: *const ConvCtx = @ptrCast(@alignCast(appdata orelse return c.PAM_CONV_ERR));
    const n: usize = @intCast(num_msg);
    const raw = c.calloc(n, @sizeOf(c.struct_pam_response)) orelse return c.PAM_CONV_ERR;
    const responses: [*c]c.struct_pam_response = @ptrCast(@alignCast(raw));
    if (responses == null) return c.PAM_CONV_ERR;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const m = msg[i];
        if (m == null) {
            freeResponses(responses, i);
            return c.PAM_CONV_ERR;
        }
        const style = m.*.msg_style;
        if (style == c.PAM_PROMPT_ECHO_ON or style == c.PAM_PROMPT_ECHO_OFF) {
            const source = if (style == c.PAM_PROMPT_ECHO_ON) ctx.user else ctx.password;
            const dup = c.strdup(source);
            if (dup == null) {
                freeResponses(responses, i);
                return c.PAM_CONV_ERR;
            }
            responses[i].resp = dup;
        } else {
            responses[i].resp = null;
        }
        responses[i].resp_retcode = 0;
    }
    if (resp == null) {
        freeResponses(responses, n);
        return c.PAM_CONV_ERR;
    }
    resp[0] = responses;
    return c.PAM_SUCCESS;
}

fn freeResponses(responses: [*c]c.struct_pam_response, count: usize) void {
    var i: usize = 0;
    while (i < count) : (i += 1) {
        if (responses[i].resp != null) c.free(responses[i].resp);
    }
    c.free(responses);
}

/// Authenticate the login gate through the dedicated `a-login` PAM service.
/// `/bin/login -f` still creates the real account session afterwards.
pub fn authenticateLogin(user: []const u8, password: []const u8) bool {
    return authenticateService("a-login", user, password);
}

/// Authenticate the lock screen through the dedicated `a-lock` PAM service.
pub fn authenticateLock(user: []const u8, password: []const u8) bool {
    return authenticateService("a-lock", user, password);
}

pub fn authenticateService(service: [:0]const u8, user: []const u8, password: []const u8) bool {
    if (user.len == 0 or user.len > 255 or password.len > 511) return false;
    var user_buf: [256]u8 = undefined;
    @memcpy(user_buf[0..user.len], user);
    user_buf[user.len] = 0;
    var pass_buf: [512]u8 = undefined;
    @memcpy(pass_buf[0..password.len], password);
    pass_buf[password.len] = 0;
    defer secureZero(&pass_buf);
    var ctx: ConvCtx = .{ .user = @ptrCast(&user_buf), .password = @ptrCast(&pass_buf) };
    var conv: c.struct_pam_conv = .{ .conv = convFn, .appdata_ptr = &ctx };
    var pamh: ?*c.pam_handle_t = null;
    const start_rc = c.pam_start(service.ptr, @ptrCast(&user_buf), &conv, &pamh);
    if (start_rc != c.PAM_SUCCESS or pamh == null) return false;
    const auth_rc = c.pam_authenticate(pamh, 0);
    if (auth_rc != c.PAM_SUCCESS) {
        _ = c.pam_end(pamh, auth_rc);
        return false;
    }
    const acct_rc = c.pam_acct_mgmt(pamh, 0);
    _ = c.pam_end(pamh, acct_rc);
    return acct_rc == c.PAM_SUCCESS;
}
