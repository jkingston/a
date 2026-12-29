//! Minimal systemd-logind D-Bus client for the console session.
//!
//! Tracks the login session belonging to the PTY child (matched by session
//! `Leader` PID), forwards `Lock`/`Unlock` signals, and reports
//! `PrepareForSleep` so the console can lock before suspend and redraw after
//! resume. Session/user lookups use `ListSessions` once per event.
//!
//! This is a small synchronous sd-bus wrapper integrated into the DRM event
//! loop through `fd()` / `events()` / `process()`. All callbacks only queue
//! fixed-size events; the application handles them after `process()` returns,
//! so synchronous bus calls never run from inside a signal callback.

const std = @import("std");
const c = @import("c_system");

const LoginDest = "org.freedesktop.login1";
const ManagerPath = "/org/freedesktop/login1";
const ManagerIface = "org.freedesktop.login1.Manager";
const SessionIface = "org.freedesktop.login1.Session";

const queue_cap = 64;
const path_cap = 128;

pub const PathBuf = struct {
    buf: [path_cap]u8 = undefined,
    len: usize = 0,

    pub fn slice(self: *const PathBuf) []const u8 {
        return self.buf[0..self.len];
    }

    fn set(self: *PathBuf, s: []const u8) bool {
        if (s.len > self.buf.len) return false;
        @memcpy(self.buf[0..s.len], s);
        self.len = s.len;
        return true;
    }
};

pub const Event = union(enum) {
    session_new: PathBuf,
    session_removed: PathBuf,
    lock: PathBuf,
    prepare_sleep: bool,
};

pub const SessionInfo = struct {
    uid: u32,
    name: PathBuf,
    path: PathBuf,
};

pub const Logind = struct {
    bus: ?*c.sd_bus = null,
    slots: [4]?*c.sd_bus_slot = .{ null, null, null, null },
    queue: [queue_cap]Event = undefined,
    q_head: usize = 0,
    q_tail: usize = 0,
    q_count: usize = 0,
    dropped: u64 = 0,

    pub fn init(self: *Logind) !void {
        self.* = .{};
        var bus: ?*c.sd_bus = null;
        if (c.sd_bus_default_system(&bus) < 0 or bus == null) return error.LogindUnavailable;
        self.bus = bus;
        _ = c.sd_bus_set_method_call_timeout(self.bus, 2 * std.time.us_per_s);

        const matches = [_][*:0]const u8{
            "type='signal',sender='org.freedesktop.login1',interface='org.freedesktop.login1.Manager',member='SessionNew'",
            "type='signal',sender='org.freedesktop.login1',interface='org.freedesktop.login1.Manager',member='SessionRemoved'",
            "type='signal',sender='org.freedesktop.login1',interface='org.freedesktop.login1.Manager',member='PrepareForSleep'",
            "type='signal',sender='org.freedesktop.login1',interface='org.freedesktop.login1.Session',member='Lock'",
        };
        for (matches, 0..) |rule, i| {
            var slot: ?*c.sd_bus_slot = null;
            if (c.sd_bus_add_match(self.bus, &slot, rule, onSignal, self) < 0) {
                self.deinit();
                return error.LogindMatchFailed;
            }
            self.slots[i] = slot;
        }
    }

    pub fn deinit(self: *Logind) void {
        for (&self.slots) |*slot| {
            if (slot.*) |s| {
                _ = c.sd_bus_slot_unref(s);
                slot.* = null;
            }
        }
        if (self.bus) |b| {
            _ = c.sd_bus_unref(b);
            self.bus = null;
        }
    }

    pub fn isActive(self: *const Logind) bool {
        return self.bus != null;
    }

    /// Bus fd to poll, or -1 when unavailable.
    pub fn fd(self: *const Logind) i32 {
        const b = self.bus orelse return -1;
        return c.sd_bus_get_fd(b);
    }

    /// poll() events requested by sd-bus.
    pub fn events(self: *const Logind) i16 {
        const b = self.bus orelse return 0;
        const ev = c.sd_bus_get_events(b);
        var out: i16 = 0;
        if ((ev & c.EPOLLIN) != 0) out |= std.posix.POLL.IN;
        if ((ev & c.EPOLLOUT) != 0) out |= std.posix.POLL.OUT;
        // Be conservative: if sd-bus does not advertise a direction yet, still
        // wake on readable events (the fd simply stays quiet when idle).
        if (out == 0) out = std.posix.POLL.IN;
        return out;
    }

    /// Take a logind `sleep` `delay` inhibitor so lock/display teardown runs
    /// before the machine suspends. The returned fd must be closed to release
    /// the inhibitor (which lets logind continue with suspend).
    pub fn acquireSleepInhibitor(self: *const Logind) ?c_int {
        const b = self.bus orelse return null;
        var reply: ?*c.sd_bus_message = null;
        if (c.sd_bus_call_method(
            b,
            LoginDest,
            ManagerPath,
            ManagerIface,
            "Inhibit",
            null,
            &reply,
            "ssss",
            @as([*:0]const u8, "sleep"),
            @as([*:0]const u8, "a console"),
            @as([*:0]const u8, "Lock console and release display before sleep"),
            @as([*:0]const u8, "delay"),
        ) < 0 or reply == null) return null;
        defer _ = c.sd_bus_message_unref(reply);
        var inh_fd: c_int = -1;
        if (c.sd_bus_message_read(reply, "h", &inh_fd) < 0 or inh_fd < 0) return null;
        // sd-bus owns the fd returned by reading 'h' and closes it when the
        // reply message is unreffed; duplicate it so the inhibitor stays held.
        const dup_fd = c.fcntl(inh_fd, c.F_DUPFD_CLOEXEC, @as(c_int, 0));
        if (dup_fd < 0) return null;
        return dup_fd;
    }

    /// Dispatch pending bus messages (invokes match callbacks, which only
    /// enqueue events) and flush queued output.
    pub fn process(self: *Logind) void {
        const b = self.bus orelse return;
        while (true) {
            const rc = c.sd_bus_process(b, null);
            if (rc < 0) {
                self.dropBus();
                return;
            }
            if (rc == 0) break;
        }
        _ = c.sd_bus_flush(b);
    }

    fn dropBus(self: *Logind) void {
        self.deinit();
    }

    pub fn nextEvent(self: *Logind) ?Event {
        if (self.q_count == 0) return null;
        const ev = self.queue[self.q_head];
        self.q_head = (self.q_head + 1) % queue_cap;
        self.q_count -= 1;
        return ev;
    }

    fn push(self: *Logind, ev: Event) void {
        if (self.q_count == queue_cap) {
            self.dropped += 1;
            return;
        }
        self.queue[self.q_tail] = ev;
        self.q_tail = (self.q_tail + 1) % queue_cap;
        self.q_count += 1;
    }

    fn onSignal(m: ?*c.sd_bus_message, userdata: ?*anyopaque, _: ?*c.sd_bus_error) callconv(.c) c_int {
        const self: *Logind = @ptrCast(@alignCast(userdata orelse return 0));
        const msg = m orelse return 0;
        const member_c = c.sd_bus_message_get_member(msg);
        if (member_c == null) return 0;
        const member = std.mem.span(member_c);

        if (std.mem.eql(u8, member, "PrepareForSleep")) {
            var sleeping: c_int = 0;
            if (c.sd_bus_message_read(msg, "b", &sleeping) < 0) return 0;
            self.push(.{ .prepare_sleep = sleeping != 0 });
            return 0;
        }
        if (std.mem.eql(u8, member, "Lock")) {
            const path_c = c.sd_bus_message_get_path(msg) orelse return 0;
            var pb: PathBuf = .{};
            if (!pb.set(std.mem.span(path_c))) return 0;
            self.push(.{ .lock = pb });
            return 0;
        }
        if (std.mem.eql(u8, member, "SessionNew") or std.mem.eql(u8, member, "SessionRemoved")) {
            // Signature: SessionNew(s id, o object_path)
            var id: [*c]const u8 = null;
            var path: [*c]const u8 = null;
            if (c.sd_bus_message_read(msg, "so", &id, &path) < 0) return 0;
            if (path == null) return 0;
            var pb: PathBuf = .{};
            if (!pb.set(std.mem.span(path))) return 0;
            self.push(if (std.mem.eql(u8, member, "SessionNew")) .{ .session_new = pb } else .{ .session_removed = pb });
        }
        return 0;
    }

    /// Read the `Leader` PID property of a session object path.
    pub fn sessionLeader(self: *const Logind, path: []const u8) ?u32 {
        const b = self.bus orelse return null;
        var path_z: [path_cap + 1]u8 = undefined;
        if (path.len >= path_z.len) return null;
        @memcpy(path_z[0..path.len], path);
        path_z[path.len] = 0;
        var reply: ?*c.sd_bus_message = null;
        const rc = c.sd_bus_get_property(
            b,
            LoginDest,
            @ptrCast(&path_z),
            SessionIface,
            "Leader",
            null,
            &reply,
            "u",
        );
        if (rc < 0 or reply == null) return null;
        defer _ = c.sd_bus_message_unref(reply);
        var pid: u32 = 0;
        if (c.sd_bus_message_read(reply, "u", &pid) < 0) return null;
        return pid;
    }

    /// Find the session whose Leader PID equals `leader_pid`, returning its
    /// uid, user name, and object path.
    pub fn findSessionByLeader(self: *const Logind, leader_pid: u32) ?SessionInfo {
        const b = self.bus orelse return null;
        var reply: ?*c.sd_bus_message = null;
        if (c.sd_bus_call_method(
            b,
            LoginDest,
            ManagerPath,
            ManagerIface,
            "ListSessions",
            null,
            &reply,
            "",
        ) < 0 or reply == null) return null;
        defer _ = c.sd_bus_message_unref(reply);
        if (c.sd_bus_message_enter_container(reply, 'a', "(susso)") < 0) return null;
        defer _ = c.sd_bus_message_exit_container(reply);
        while (c.sd_bus_message_at_end(reply, 0) == 0) {
            var id: [*c]const u8 = null;
            var uid: u32 = 0;
            var user: [*c]const u8 = null;
            var seat: [*c]const u8 = null;
            var path: [*c]const u8 = null;
            if (c.sd_bus_message_read(reply, "(susso)", &id, &uid, &user, &seat, &path) < 0) return null;
            if (path == null) continue;
            const path_s = std.mem.span(path);
            const leader = self.sessionLeader(path_s) orelse continue;
            if (leader != leader_pid) continue;
            var info: SessionInfo = .{ .uid = uid, .name = .{}, .path = .{} };
            if (!info.name.set(if (user != null) std.mem.span(user) else "")) return null;
            if (!info.path.set(path_s)) return null;
            return info;
        }
        return null;
    }

    /// Find the logind session by object path and return its uid/user name.
    pub fn lookupSession(self: *const Logind, wanted_path: []const u8) ?SessionInfo {
        const b = self.bus orelse return null;
        var reply: ?*c.sd_bus_message = null;
        if (c.sd_bus_call_method(
            b,
            LoginDest,
            ManagerPath,
            ManagerIface,
            "ListSessions",
            null,
            &reply,
            "",
        ) < 0 or reply == null) return null;
        defer _ = c.sd_bus_message_unref(reply);
        if (c.sd_bus_message_enter_container(reply, 'a', "(susso)") < 0) return null;
        defer _ = c.sd_bus_message_exit_container(reply);
        while (c.sd_bus_message_at_end(reply, 0) == 0) {
            var id: [*c]const u8 = null;
            var uid: u32 = 0;
            var user: [*c]const u8 = null;
            var seat: [*c]const u8 = null;
            var path: [*c]const u8 = null;
            if (c.sd_bus_message_read(reply, "(susso)", &id, &uid, &user, &seat, &path) < 0) return null;
            if (path == null) continue;
            if (!std.mem.eql(u8, std.mem.span(path), wanted_path)) continue;
            var info: SessionInfo = .{ .uid = uid, .name = .{}, .path = .{} };
            if (!info.name.set(if (user != null) std.mem.span(user) else "")) return null;
            if (!info.path.set(wanted_path)) return null;
            return info;
        }
        return null;
    }

    /// Best-effort `SetLockedHint` so `loginctl` reflects the console lock.
    pub fn setLockedHint(self: *const Logind, session_path: []const u8, locked: bool) void {
        const b = self.bus orelse return;
        var path_z: [path_cap + 1]u8 = undefined;
        if (session_path.len == 0 or session_path.len >= path_z.len) return;
        @memcpy(path_z[0..session_path.len], session_path);
        path_z[session_path.len] = 0;
        _ = c.sd_bus_call_method(
            b,
            LoginDest,
            @ptrCast(&path_z),
            SessionIface,
            "SetLockedHint",
            null,
            null,
            "b",
            @as(c_int, if (locked) 1 else 0),
        );
    }
};
