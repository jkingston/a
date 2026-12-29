#!/bin/sh
# Shared helpers for a-brightness, a-led and a-volume.
# This file is sourced, not executed. Installed at /usr/lib/a/logind.sh.
#
# Brightness/LED writes go through systemd-logind's Session.SetBrightness
# D-Bus method, which lets an unprivileged process in the active local session
# change backlight/LED raw values without setuid helpers, udev rules or
# per-keyboard daemons:
#
#   org.freedesktop.login1 /org/freedesktop/login1/session/self
#     org.freedesktop.login1.Session.SetBrightness(s subsystem, s name, u raw)
#
# Test hooks (all optional; legacy DISTRO_* names are accepted as fallbacks):
#   A_SYSFS_ROOT      sysfs root (default: /sys)
#   A_BUSCTL          busctl binary (default: busctl)
#   A_SESSION_PATH    override the logind session object path
#   A_DRY_RUN=1       print the busctl call instead of invoking it

a_sysfs_root() {
	printf '%s\n' "${A_SYSFS_ROOT:-${DISTRO_SYSFS_ROOT:-/sys}}"
}

# List device directory names of a class (backlight, leds), sorted.
a_list_class() {
	_class=$1
	_root=$(a_sysfs_root)
	for _d in "$_root/class/$_class"/*; do
		[ -d "$_d" ] || continue
		printf '%s\n' "${_d##*/}"
	done | LC_ALL=C sort
}

# Read an attribute of a class device. Prints the value without newline handling.
a_read_sysfs() {
	_class=$1 _name=$2 _attr=$3
	_root=$(a_sysfs_root)
	cat "$_root/class/$_class/$_name/$_attr"
}

a_is_uint() {
	case "${1:-}" in
		'' | *[!0-9]*) return 1 ;;
		*) return 0 ;;
	esac
}

a_logind_session_path() {
	_session_path=${A_SESSION_PATH:-${DISTRO_SESSION_PATH:-}}
	if [ -n "${_session_path}" ]; then
		printf '%s\n' "${_session_path}"
	elif [ -n "${XDG_SESSION_ID:-}" ]; then
		printf '/org/freedesktop/login1/session/%s\n' "${XDG_SESSION_ID}"
	else
		printf '%s\n' '/org/freedesktop/login1/session/self'
	fi
}

# logind_set_brightness SUBSYSTEM NAME RAW
# SUBSYSTEM: "backlight" or "leds"; RAW: absolute value in 0..max_brightness.
logind_set_brightness() {
	_subsystem=${1:-} _name=${2:-} _raw=${3:-}
	_self=${0##*/}

	case "$_subsystem" in
	backlight | leds) ;;
	*)
		printf '%s: unsupported logind brightness subsystem "%s" (use backlight or leds)\n' \
			"$_self" "$_subsystem" >&2
		return 2
		;;
	esac
	if [ -z "$_name" ]; then
		printf '%s: missing device name for subsystem %s\n' "$_self" "$_subsystem" >&2
		return 2
	fi
	if ! a_is_uint "$_raw"; then
		printf '%s: invalid raw brightness "%s" (expected an unsigned integer)\n' \
			"$_self" "$_raw" >&2
		return 2
	fi

	_session=$(a_logind_session_path)
	_busctl=${A_BUSCTL:-${DISTRO_BUSCTL:-busctl}}
	_dry_run=${A_DRY_RUN:-${DISTRO_DRY_RUN:-0}}

	if [ "$_dry_run" = "1" ]; then
		printf '[dry-run] %s --system call org.freedesktop.login1 %s org.freedesktop.login1.Session SetBrightness ssu %s %s %s\n' \
			"$_busctl" "$_session" "$_subsystem" "$_name" "$_raw"
		return 0
	fi

	if ! command -v "$_busctl" >/dev/null 2>&1; then
		printf '%s: "%s" not found; systemd (busctl) is required to set brightness through logind\n' \
			"$_self" "$_busctl" >&2
		return 1
	fi

	_errfile=$(mktemp "${TMPDIR:-/tmp}/a-logind.XXXXXX" 2>/dev/null) || _errfile=
	if [ -z "$_errfile" ]; then
		printf '%s: cannot create a temporary file for busctl diagnostics\n' "$_self" >&2
		return 1
	fi

	if ! "$_busctl" --system call org.freedesktop.login1 "$_session" \
		org.freedesktop.login1.Session SetBrightness ssu \
		"$_subsystem" "$_name" "$_raw" >/dev/null 2>"$_errfile"; then
		printf '%s: logind SetBrightness(%s, %s, %s) failed; nothing was changed\n' \
			"$_self" "$_subsystem" "$_name" "$_raw" >&2
		if [ -s "$_errfile" ]; then
			sed 's/^/  busctl: /' "$_errfile" >&2 || true
		fi
		printf '%s: hint: run inside an active local logind session (XDG_SESSION_ID set), or set A_SESSION_PATH; fallback is an error by design (no direct sysfs writes)\n' \
			"$_self" >&2
		rm -f -- "$_errfile"
		return 1
	fi

	rm -f -- "$_errfile"
	return 0
}

# a_pct_to_raw PERCENT MAX -> rounded raw value
a_pct_to_raw() {
	printf '%s\n' "$((($2 * $1 + 50) / 100))"
}

# a_raw_to_pct RAW MAX -> rounded percentage
a_raw_to_pct() {
	printf '%s\n' "$((($1 * 100 + $2 / 2) / $2))"
}
