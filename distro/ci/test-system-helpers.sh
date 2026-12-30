#!/usr/bin/env bash
# Offline tests for a-brightness, a-led, a-volume, a-media and a-laptop-status
# (fake sysfs and backends; no system bus, audio daemon, player or NetworkManager
# required).

set -u

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
DISTRO_DIR=$(cd -- "$SCRIPT_DIR/.." && pwd -P)
SYS="$DISTRO_DIR/system"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/a-helper-test.XXXXXX")
trap 'rm -rf -- "$TMP"' EXIT
mkdir -p "$TMP/sys/class/backlight/apple_backlight" \
	"$TMP/sys/class/leds/smc::kbd_backlight" \
	"$TMP/sys/class/leds/input3::capslock" \
	"$TMP/bin" "$TMP/run"

passed=0
failed=0
ok() {
	passed=$((passed + 1))
	printf 'ok %d - %s\n' "$passed" "$1"
}
fail() {
	failed=$((failed + 1))
	printf 'not ok %d - %s\n' "$failed" "$1" >&2
}
assert_eq() {
	local got=$1 want=$2 name=$3
	if [[ $got == "$want" ]]; then
		ok "$name"
	else
		fail "$name (got: '$got', want: '$want')"
	fi
}
assert_contains() {
	local hay=$1 needle=$2 name=$3
	if [[ $hay == *"$needle"* ]]; then
		ok "$name"
	else
		fail "$name (missing '$needle' in: '$hay')"
	fi
}

# --- fake sysfs -------------------------------------------------------------
printf '700\n' >"$TMP/sys/class/backlight/apple_backlight/max_brightness"
printf '350\n' >"$TMP/sys/class/backlight/apple_backlight/brightness"
printf '255\n' >"$TMP/sys/class/leds/smc::kbd_backlight/max_brightness"
printf '0\n' >"$TMP/sys/class/leds/smc::kbd_backlight/brightness"
printf '1\n' >"$TMP/sys/class/leds/input3::capslock/max_brightness"
printf '0\n' >"$TMP/sys/class/leds/input3::capslock/brightness"

base_env=(
	"A_SYSFS_ROOT=$TMP/sys"
	"A_DRY_RUN=1"
	"A_SESSION_PATH=/org/freedesktop/login1/session/_1"
	"PATH=$PATH"
)

# --- a-brightness -----------------------------------------------------------
out=$(env -i "${base_env[@]}" "$SYS/a-brightness" up 10)
assert_contains "$out" "SetBrightness ssu backlight apple_backlight 420" "brightness up uses selected device and rounded raw value"
out=$(env -i "${base_env[@]}" "$SYS/a-brightness" down)
assert_contains "$out" "SetBrightness ssu backlight apple_backlight 315" "brightness down default 5% step"
out=$(env -i "${base_env[@]}" "$SYS/a-brightness" set 100)
assert_contains "$out" "SetBrightness ssu backlight apple_backlight 700" "brightness set 100% clamps to max"
out=$(env -i "${base_env[@]}" "$SYS/a-brightness" get)
assert_eq "$out" "apple_backlight: 50% (350/700)" "brightness get reports raw values"

# --- a-led: keyboard backlight selection and toggle -------------------------
out=$(env -i "${base_env[@]}" "$SYS/a-led" --keyboard up)
assert_contains "$out" "SetBrightness ssu leds smc::kbd_backlight 25" "a-led --keyboard selects kbd backlight and steps 10%"
out=$(env -i "${base_env[@]}" "$SYS/a-led" --keyboard toggle)
assert_contains "$out" "SetBrightness ssu leds smc::kbd_backlight 255" "a-led --keyboard toggle turns an off LED on to max"
printf '255\n' >"$TMP/sys/class/leds/smc::kbd_backlight/brightness"
out=$(env -i "${base_env[@]}" "$SYS/a-led" --keyboard toggle)
assert_contains "$out" "SetBrightness ssu leds smc::kbd_backlight 0" "a-led --keyboard toggle turns a lit LED off"
out=$(env -i "${base_env[@]}" "$SYS/a-led" --keyboard get)
assert_eq "$out" "smc::kbd_backlight: 100% (255/255)" "a-led --keyboard get reports keyboard backlight"
if env -i "${base_env[@]}" "$SYS/a-led" set 50 >/dev/null 2>"$TMP/err"; then
	fail "a-led without selection rejects multiple LEDs"
else
	assert_contains "$(cat "$TMP/err")" "multiple LED devices" "a-led without selection rejects multiple LEDs"
fi
# -d explicitly overrides --keyboard
out=$(env -i "${base_env[@]}" "$SYS/a-led" --keyboard -d input3::capslock get)
assert_eq "$out" "input3::capslock: 0% (0/1)" "a-led -d overrides --keyboard"

# --- a-volume: fake wpctl/pactl/amixer --------------------------------------
cat >"$TMP/bin/wpctl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$LOG"
case "$1" in
get-volume) printf 'Volume: 0.40\n' ;;
esac
EOF
cat >"$TMP/bin/pactl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$LOG"
case "$*" in
*get-sink-volume*) printf 'Volume: front-left: 40000 /  40%% / -23.82 dB\n' ;;
*get-sink-mute*) printf 'Mute: no\n' ;;
esac
EOF
cat >"$TMP/bin/amixer" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$LOG"
case "$*" in
*sget*Master*) printf '  Front Left: Playback 100 [40%%] [-20.00dB] [on]\n' ;;
esac
EOF
chmod +x "$TMP/bin/wpctl" "$TMP/bin/pactl" "$TMP/bin/amixer"
LOG="$TMP/volume.log"

env LOG="$TMP/volume.log" PATH="$TMP/bin:$PATH" A_VOLUME_BACKEND=wpctl "$SYS/a-volume" up 7 >/dev/null
assert_contains "$(cat "$LOG")" "set-volume @DEFAULT_AUDIO_SINK@ 7%+" "a-volume wpctl up increases default sink"
: >"$LOG"
env LOG="$TMP/volume.log" PATH="$TMP/bin:$PATH" A_VOLUME_BACKEND=wpctl "$SYS/a-volume" mic-mute >/dev/null
assert_contains "$(cat "$LOG")" "set-mute @DEFAULT_AUDIO_SOURCE@ toggle" "a-volume wpctl mic-mute toggles default source"
: >"$LOG"
env LOG="$TMP/volume.log" PATH="$TMP/bin:$PATH" A_VOLUME_BACKEND=pactl "$SYS/a-volume" toggle-mute >/dev/null
assert_contains "$(cat "$LOG")" "set-sink-mute @DEFAULT_SINK@ toggle" "a-volume pactl toggle-mute toggles default sink"
: >"$LOG"
env LOG="$TMP/volume.log" PATH="$TMP/bin:$PATH" A_VOLUME_BACKEND=pactl "$SYS/a-volume" mic-mute >/dev/null
assert_contains "$(cat "$LOG")" "set-source-mute @DEFAULT_SOURCE@ toggle" "a-volume pactl mic-mute toggles default source"
: >"$LOG"
env LOG="$TMP/volume.log" PATH="$TMP/bin:$PATH" A_VOLUME_BACKEND=amixer "$SYS/a-volume" mic-mute >/dev/null
assert_contains "$(cat "$LOG")" "-D default sset Capture toggle" "a-volume amixer mic-mute toggles Capture"

# --- a-media: playerctl and busctl fallback ---------------------------------
cat >"$TMP/bin/playerctl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$LOG"
exit 0
EOF
cat >"$TMP/bin/busctl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$LOG"
case "$*" in
*--list*) printf 'org.mpris.MediaPlayer2.vlc 123 vlc user sessions active\norg.freedesktop.DBus 1 dbus user sessions active\n' ;;
esac
exit 0
EOF
chmod +x "$TMP/bin/playerctl" "$TMP/bin/busctl"
LOG="$TMP/media.log"
: >"$LOG"
env LOG="$TMP/media.log" PATH="$TMP/bin:$PATH" A_MEDIA_BACKEND=playerctl "$SYS/a-media" toggle
assert_eq "$(cat "$LOG")" "play-pause" "a-media maps toggle to playerctl play-pause"
: >"$LOG"
env LOG="$TMP/media.log" PATH="$TMP/bin:$PATH" A_MEDIA_BACKEND=playerctl A_MEDIA_PLAYER=spotify "$SYS/a-media" next
assert_eq "$(cat "$LOG")" "--player=spotify next" "a-media honors A_MEDIA_PLAYER"
: >"$LOG"
env LOG="$TMP/media.log" PATH="$TMP/bin:$PATH" A_MEDIA_BACKEND=busctl DBUS_SESSION_BUS_ADDRESS=unix:path=/tmp/fake "$SYS/a-media" play-pause
assert_contains "$(cat "$LOG")" "--user --list --no-legend" "a-media busctl fallback enumerates user MPRIS services"
assert_contains "$(cat "$LOG")" "call org.mpris.MediaPlayer2.vlc /org/mpris/MediaPlayer2 org.mpris.MediaPlayer2.Player PlayPause" "a-media busctl fallback calls PlayPause on the first player"
# No player => non-zero.
cat >"$TMP/bin/busctl" <<'EOF'
#!/bin/sh
case "$*" in
*--list*) printf 'org.freedesktop.DBus 1 dbus user sessions active\n' ;;
esac
exit 0
EOF
chmod +x "$TMP/bin/busctl"
if env LOG="$TMP/media.log" PATH="$TMP/bin:$PATH" A_MEDIA_BACKEND=busctl DBUS_SESSION_BUS_ADDRESS=unix:path=/tmp/fake "$SYS/a-media" next >/dev/null 2>"$TMP/err"; then
	fail "a-media fails cleanly with no MPRIS player"
else
	assert_contains "$(cat "$TMP/err")" "no MPRIS media player" "a-media fails cleanly with no MPRIS player"
fi

# --- a-laptop-status --------------------------------------------------------
mkdir -p "$TMP/status-sys/BAT0" "$TMP/status-class/platform-profile-0" "$TMP/status-bin"
printf 'Battery\n' >"$TMP/status-sys/BAT0/type"
printf '78\n' >"$TMP/status-sys/BAT0/capacity"
printf 'Discharging\n' >"$TMP/status-sys/BAT0/status"
mkdir -p "$TMP/status-empty-sys"
cat >"$TMP/status-bin/nmcli" <<'EOF'
#!/bin/sh
printf '%s\n' "${FAKE_NMCLI_OUT-*:72}"
EOF
chmod +x "$TMP/status-bin/nmcli"
status_env=(
	"PATH=$TMP/status-bin:/usr/bin:/bin"
	"A_STATUS_SYSFS=$TMP/status-sys"
	"A_STATUS_NMCLI=$TMP/status-bin/nmcli"
	"A_STATUS_PLATFORM_PROFILE=/nonexistent"
	"A_STATUS_PLATFORM_PROFILE_DIR=$TMP/status-class"
	"A_STATUS_POWERPROFILES=/nonexistent"
	"A_STATUS_PROFILE=balanced"
)
out=$(env -i "${status_env[@]}" "$SYS/a-laptop-status")
assert_eq "$out" "󰖩  󰂁 78%" "a-laptop-status healthy hides balanced profile and SSID"
out=$(env -i "${status_env[@]}" FAKE_NMCLI_OUT='*:30' \
	A_STATUS_BATTERY=9 A_STATUS_BATTERY_STATUS=Discharging A_STATUS_PROFILE=power-saver \
	"$SYS/a-laptop-status")
assert_eq "$out" "󰤯  󰁺 9%  󰌪" "a-laptop-status low + weak Wi-Fi + power-saver is icon-only"
out=$(env -i "${status_env[@]}" FAKE_NMCLI_OUT='' \
	A_STATUS_BATTERY=64 A_STATUS_BATTERY_STATUS=Charging A_STATUS_PROFILE=performance \
	"$SYS/a-laptop-status")
assert_eq "$out" "󰂄 64%  󰓅" "a-laptop-status charging + performance is icon-only"
out=$(env -i "${status_env[@]}" FAKE_NMCLI_OUT='' A_STATUS_SYSFS="$TMP/status-empty-sys" \
	"$SYS/a-laptop-status")
assert_eq "$out" "" "a-laptop-status emits nothing without battery/Wi-Fi/profile"
printf 'low-power\n' >"$TMP/status-class/platform-profile-0/profile"
out=$(env -i "${status_env[@]}" FAKE_NMCLI_OUT='' A_STATUS_PROFILE= \
	"$SYS/a-laptop-status")
assert_eq "$out" "󰂁 78%  󰌪" "a-laptop-status reads class platform profile and maps low-power to leaf"
rm -f "$TMP/status-class/platform-profile-0/profile"
out=$(env -i "${status_env[@]}" FAKE_NMCLI_OUT='*:72' A_STATUS_PROFILE=balanced \
	"$SYS/a-laptop-status")
assert_eq "$out" "󰖩  󰂁 78%" "a-laptop-status reads battery sysfs"
# Explicit tmux colors (as passed by the generated theme fragment).
out=$(env -i "${status_env[@]}" FAKE_NMCLI_OUT='' A_STATUS_PROFILE= \
	A_STATUS_PLATFORM_PROFILE=/nonexistent "$SYS/a-laptop-status" --tmux \
	--base '#93a1a1' --accent '#4fa8e0' --ok '#b6c94a' --warn '#e0b23a' \
	--err '#ff7268' --info '#59b7ea')
assert_eq "$out" '#[fg=#b6c94a]󰂁 78%#[fg=#93a1a1]' "a-laptop-status --tmux wraps colored battery and resets to base"

printf '\n%d passed, %d failed\n' "$passed" "$failed"
((failed == 0))
