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

# Print the first primary-key fingerprint of an ASCII-armored or binary key.
key_primary_fingerprint() {
	local key=$1
	[[ -r $key ]] || return 1
	gpg --batch --with-colons --show-keys "$key" 2>/dev/null |
		awk -F: '$1 == "fpr" { print $10; exit }'
}

# Verify detached signatures for one or more files against a key file (ASCII
# armored public key or binary keyring emitted by a-keyring). Uses a throwaway
# GnuPG home so the caller's keyring is never touched.
verify_gpg_signed_files() {
	local key=$1
	shift
	[[ -r $key ]] || {
		warn "signature verification key not readable: $key"
		return 1
	}
	command -v gpg >/dev/null 2>&1 || {
		warn "gpg is required for signature verification"
		return 1
	}
	local gnupg
	gnupg=$(mktemp -d "${TMPDIR:-/tmp}/a-verify.XXXXXX") || return 1
	chmod 700 "$gnupg"
	if ! gpg --batch --quiet --homedir "$gnupg" --import "$key" >/dev/null 2>&1; then
		rm -rf -- "$gnupg"
		warn "could not import verification key: $key"
		return 1
	fi
	local f sig rc=0
	for f in "$@"; do
		sig="${f}.sig"
		if [[ ! -f $f || ! -f $sig ]]; then
			warn "missing signed file or signature: $f(.sig)"
			rc=1
			break
		fi
		if ! gpg --batch --quiet --homedir "$gnupg" --verify "$sig" "$f" >/dev/null 2>&1; then
			warn "signature verification failed: $(basename -- "$f")"
			rc=1
			break
		fi
	done
	rm -rf -- "$gnupg"
	return "$rc"
}

# Extract the a keyring from an a-keyring package into OUTPUT.
extract_keyring_from_pkg() {
	local pkg=$1 out=$2
	command -v bsdtar >/dev/null 2>&1 || {
		warn "bsdtar is required to inspect a-keyring package"
		return 1
	}
	bsdtar -xOf "$pkg" usr/share/pacman/keyrings/a.gpg >"$out" 2>/dev/null &&
		[[ -s $out ]]
}
