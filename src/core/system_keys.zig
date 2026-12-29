//! Default console hotkey actions for hardware keys (evdev codes).
//!
//! `a` intercepts brightness, keyboard-backlight, volume, microphone-mute
//! and media-transport keys before forwarding input to the PTY and runs the
//! corresponding `a-*` helper as the logged-in session user.

const std = @import("std");

pub const Action = enum {
    brightness_down,
    brightness_up,
    kbd_backlight_down,
    kbd_backlight_up,
    kbd_backlight_toggle,
    volume_down,
    volume_up,
    volume_mute,
    mic_mute,
    media_play_pause,
    media_play,
    media_pause,
    media_next,
    media_previous,
    media_stop,
};

pub const Invocation = struct {
    program: []const u8,
    args: []const []const u8,
    repeatable: bool,
};

const kbd_args_down = [_][]const u8{ "--keyboard", "down" };
const kbd_args_up = [_][]const u8{ "--keyboard", "up" };
const kbd_args_toggle = [_][]const u8{ "--keyboard", "toggle" };

/// Linux evdev key codes handled by default (no keyboard-layout mapping).
pub fn actionForEvdev(code: u32) ?Action {
    return switch (code) {
        224 => .brightness_down, // KEY_BRIGHTNESSDOWN
        225 => .brightness_up, // KEY_BRIGHTNESSUP
        229 => .kbd_backlight_down, // KEY_KBDILLUMDOWN
        230 => .kbd_backlight_up, // KEY_KBDILLUMUP
        228 => .kbd_backlight_toggle, // KEY_KBDILLUMTOGGLE
        114 => .volume_down, // KEY_VOLUMEDOWN
        115 => .volume_up, // KEY_VOLUMEUP
        113 => .volume_mute, // KEY_MUTE
        248 => .mic_mute, // KEY_MICMUTE
        164 => .media_play_pause, // KEY_PLAYPAUSE
        207 => .media_play, // KEY_PLAY
        119 => .media_pause, // KEY_PAUSE
        163 => .media_next, // KEY_NEXTSONG
        165 => .media_previous, // KEY_PREVIOUSSONG
        166 => .media_stop, // KEY_STOPCD
        else => null,
    };
}

pub fn isSystemKey(code: u32) bool {
    return actionForEvdev(code) != null;
}

/// Resolve the helper command for an action. Programs are absolute paths from
/// the installed `a-base` package.
pub fn invocation(action: Action) Invocation {
    return switch (action) {
        .brightness_down => .{ .program = "/usr/bin/a-brightness", .args = &.{"down"}, .repeatable = true },
        .brightness_up => .{ .program = "/usr/bin/a-brightness", .args = &.{"up"}, .repeatable = true },
        .kbd_backlight_down => .{ .program = "/usr/bin/a-led", .args = &kbd_args_down, .repeatable = true },
        .kbd_backlight_up => .{ .program = "/usr/bin/a-led", .args = &kbd_args_up, .repeatable = true },
        .kbd_backlight_toggle => .{ .program = "/usr/bin/a-led", .args = &kbd_args_toggle, .repeatable = false },
        .volume_down => .{ .program = "/usr/bin/a-volume", .args = &.{"down"}, .repeatable = true },
        .volume_up => .{ .program = "/usr/bin/a-volume", .args = &.{"up"}, .repeatable = true },
        .volume_mute => .{ .program = "/usr/bin/a-volume", .args = &.{"toggle-mute"}, .repeatable = false },
        .mic_mute => .{ .program = "/usr/bin/a-volume", .args = &.{"mic-mute"}, .repeatable = false },
        .media_play_pause => .{ .program = "/usr/bin/a-media", .args = &.{"play-pause"}, .repeatable = false },
        .media_play => .{ .program = "/usr/bin/a-media", .args = &.{"play"}, .repeatable = false },
        .media_pause => .{ .program = "/usr/bin/a-media", .args = &.{"pause"}, .repeatable = false },
        .media_next => .{ .program = "/usr/bin/a-media", .args = &.{"next"}, .repeatable = false },
        .media_previous => .{ .program = "/usr/bin/a-media", .args = &.{"previous"}, .repeatable = false },
        .media_stop => .{ .program = "/usr/bin/a-media", .args = &.{"stop"}, .repeatable = false },
    };
}

const testing = std.testing;

test "hardware key codes map to expected actions and helpers" {
    try testing.expectEqual(Action.brightness_down, actionForEvdev(224).?);
    try testing.expectEqual(Action.brightness_up, actionForEvdev(225).?);
    try testing.expectEqual(Action.kbd_backlight_toggle, actionForEvdev(228).?);
    try testing.expectEqual(Action.kbd_backlight_down, actionForEvdev(229).?);
    try testing.expectEqual(Action.kbd_backlight_up, actionForEvdev(230).?);
    try testing.expectEqual(Action.volume_mute, actionForEvdev(113).?);
    try testing.expectEqual(Action.volume_down, actionForEvdev(114).?);
    try testing.expectEqual(Action.volume_up, actionForEvdev(115).?);
    try testing.expectEqual(Action.mic_mute, actionForEvdev(248).?);
    try testing.expectEqual(Action.media_play_pause, actionForEvdev(164).?);
    try testing.expectEqual(Action.media_next, actionForEvdev(163).?);
    try testing.expectEqual(Action.media_previous, actionForEvdev(165).?);
    try testing.expect(actionForEvdev(30) == null); // KEY_A passes through

    try testing.expectEqualStrings("/usr/bin/a-brightness", invocation(.brightness_up).program);
    try testing.expectEqualStrings("up", invocation(.brightness_up).args[0]);
    try testing.expect(invocation(.brightness_up).repeatable);
    try testing.expectEqualStrings("--keyboard", invocation(.kbd_backlight_toggle).args[0]);
    try testing.expectEqualStrings("toggle", invocation(.kbd_backlight_toggle).args[1]);
    try testing.expect(!invocation(.kbd_backlight_toggle).repeatable);
    try testing.expectEqualStrings("--keyboard", invocation(.kbd_backlight_down).args[0]);
    try testing.expectEqualStrings("down", invocation(.kbd_backlight_down).args[1]);
    try testing.expectEqualStrings("--keyboard", invocation(.kbd_backlight_up).args[0]);
    try testing.expectEqualStrings("up", invocation(.kbd_backlight_up).args[1]);
    try testing.expectEqualStrings("mic-mute", invocation(.mic_mute).args[0]);
    try testing.expectEqualStrings("/usr/bin/a-media", invocation(.media_play_pause).program);
}
