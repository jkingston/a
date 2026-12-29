# shellcheck shell=bash
# Shared helpers for distro/ci/*.sh. Source this file; do not execute it.
# Callers set `set -Eeuo pipefail` and are expected to run under bash >= 4.4.

log() {
	printf '[%s] %s\n' "${0##*/}" "$*" >&2
}

warn() {
	printf '[%s] warning: %s\n' "${0##*/}" "$*" >&2
}

die() {
	printf '[%s] error: %s\n' "${0##*/}" "$*" >&2
	exit 1
}

have() {
	command -v "$1" >/dev/null 2>&1
}

# Execute a command, or only print it when DRY_RUN=1.
run() {
	if ((${DRY_RUN:-0})); then
		printf '[dry-run]'
		printf ' %q' "$@"
		printf '\n'
	else
		"$@"
	fi
}

# Run a command as root: directly when already root, otherwise via sudo.
run_root() {
	if ((${DRY_RUN:-0})); then
		printf '[dry-run]'
		printf ' %q' "$@"
		printf '\n'
		return 0
	fi
	if ((EUID == 0)); then
		"$@"
	elif have sudo; then
		sudo "$@"
	else
		die "root privileges required (or install sudo): $*"
	fi
}

# True when $1 is an absolute path that is not "/" (guard for rm -rf).
safe_abs_dir() {
	local d=${1:-}
	[[ -n $d && $d == /* && $d != "/" && $d != "/." && $d != "/.." && $d != *"/../"* && $d != *"/.." ]]
}

# Reset a directory owned by the build (contents only), refusing unsafe paths.
reset_dir() {
	local d=$1
	safe_abs_dir "$d" || die "refusing to reset unsafe directory: '$d'"
	if ((${DRY_RUN:-0})); then
		printf '[dry-run] rm -rf %q && mkdir -p %q\n' "$d" "$d"
		return 0
	fi
	rm -rf -- "$d"
	mkdir -p -- "$d"
}

require_cmds() {
	local missing=() c
	for c in "$@"; do
		have "$c" || missing+=("$c")
	done
	if ((${#missing[@]} == 0)); then
		return 0
	fi
	if ((${DRY_RUN:-0})); then
		warn "missing tools (required for a real run): ${missing[*]}"
		return 0
	fi
	die "missing required tools: ${missing[*]}"
}
