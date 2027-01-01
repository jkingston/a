#!/usr/bin/env bash
# bootstrap-instance.sh — add the [a] repository to an existing Arch system.
#
# Run on the target instance (as root). It is machine-agnostic and safe to
# re-run. For a fresh install from the offline ISO use a-install instead.
#
# Steps:
#   1. obtain the repository public key (a-pubkey.asc: local file or fetched
#      from the release URL) and verify its fingerprint
#   2. pacman-key --init / --add / --lsign-key
#   3. write /etc/pacman.d/a.conf ([a] server) and Include it from
#      /etc/pacman.conf (idempotent; backs up pacman.conf before editing)
#   4. install a-meta (which pulls a-keyring, a, a-base and a-themes) with a
#      full system upgrade (pacman -Syu), or --no-upgrade for pacman -Sy + -S

set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

REPO_SLUG=${A_REPO:-jkingston/a}
REPO_URL=${A_REPO_URL:-${DISTRO_REPO_URL:-}}
KEY_SOURCE=${A_PUBKEY_FILE:-${DISTRO_PUBKEY_FILE:-}}
FINGERPRINT=${A_KEY_FINGERPRINT:-${DISTRO_KEY_FINGERPRINT:-}}
REPO_CONF=${A_REPO_CONF:-${DISTRO_PACMAN_DISTRO_CONF:-/etc/pacman.d/a.conf}}
PACMAN_CONF=${A_PACMAN_CONF:-${DISTRO_PACMAN_CONF:-/etc/pacman.conf}}
DRY_RUN=${DRY_RUN:-0}
ASSUME_YES=0
DO_INSTALL=1
FULL_UPGRADE=1

usage() {
	cat <<'EOF'
Usage: bootstrap-instance.sh [options]

Configure the [a] package repository and install a-meta on an existing Arch
Linux installation. Run as root.

Key selection (required):
  --key FILE|URL         public key of the repository signing key
                         (default: $A_PUBKEY_FILE, ci/keys/a-pubkey.asc, or
                         <repo-url>/a-pubkey.asc when fetching from the release)
  --fingerprint FPR      expected primary key fingerprint (required when the key
                         is fetched from a URL; default: $A_KEY_FINGERPRINT)

Repository:
  --repo OWNER/REPO      GitHub repository publishing the release assets
                         (default: $A_REPO or jkingston/a). The server URL is
                         https://github.com/OWNER/REPO/releases/latest/download
  --repo-url URL         repository base URL (default: $A_REPO_URL or the
                         GitHub Releases URL for --repo). GitHub Releases URLs
                         are used verbatim; other URLs get /$arch appended
                         unless they already contain $arch.

Actions:
  --no-install           only add the key and repository configuration
  --no-upgrade           use `pacman -Sy` + `pacman -S --needed` instead of a
                         full `pacman -Syu` (partial-upgrade risk; discouraged)
  --yes                  do not ask for confirmation
  --dry-run              print what would happen; make no changes
  -h, --help             show this help

Writes /etc/pacman.d/a.conf and appends
`Include = /etc/pacman.d/a.conf` to /etc/pacman.conf when no [a] section is
present. This script does not start a@tty1 or modify boot settings; see
a-doctor after installation.
EOF
}

while (($#)); do
	case $1 in
	-h | --help)
		usage
		exit 0
		;;
	--key)
		(($# >= 2)) || die "--key requires a value"
		KEY_SOURCE=$2
		shift 2
		;;
	--fingerprint)
		(($# >= 2)) || die "--fingerprint requires a value"
		FINGERPRINT=$2
		shift 2
		;;
	--repo)
		(($# >= 2)) || die "--repo requires a value"
		REPO_SLUG=$2
		REPO_URL=
		shift 2
		;;
	--repo-url)
		(($# >= 2)) || die "--repo-url requires a value"
		REPO_URL=$2
		shift 2
		;;
	--no-install)
		DO_INSTALL=0
		shift
		;;
	--no-upgrade)
		FULL_UPGRADE=0
		shift
		;;
	--yes)
		ASSUME_YES=1
		shift
		;;
	--dry-run)
		DRY_RUN=1
		shift
		;;
	*)
		die "unknown argument: $1 (try --help)"
		;;
	esac
done
export DRY_RUN

# --- preconditions -----------------------------------------------------------
if ((!DRY_RUN)); then
	((EUID == 0)) || die "must run as root (e.g. sudo $0 ...)"
	have pacman || die "pacman not found; this script is for Arch Linux instances"
	have pacman-key || die "pacman-key not found (install pacman)"
	[[ -f /etc/arch-release ]] || warn "/etc/arch-release not found; continuing on a non-Arch or derivative system"
fi

[[ $REPO_SLUG =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] ||
	die "invalid repository slug '$REPO_SLUG' (expected OWNER/REPO)"
if [[ -n $REPO_URL ]]; then
	REPO_URL=${REPO_URL%/}
else
	REPO_URL="https://github.com/${REPO_SLUG}/releases/latest/download"
fi
[[ $REPO_URL =~ ^https?:// || $REPO_URL =~ ^file:// ]] ||
	die "repository URL must start with http://, https:// or file:// (got '$REPO_URL')"

if [[ -z $KEY_SOURCE && -r "$SCRIPT_DIR/keys/a-pubkey.asc" ]]; then
	KEY_SOURCE="$SCRIPT_DIR/keys/a-pubkey.asc"
fi
if [[ -z $KEY_SOURCE ]]; then
	KEY_SOURCE="${REPO_URL}/a-pubkey.asc"
	log "no local public key configured; will fetch $KEY_SOURCE"
fi

WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/a-bootstrap.XXXXXX")
trap 'rm -rf -- "$WORK_DIR"' EXIT

# --- obtain and verify the key -------------------------------------------------
key_file=
key_from_url=0
if [[ $KEY_SOURCE =~ ^https?:// ]]; then
	key_from_url=1
	key_file="$WORK_DIR/a-pubkey.asc"
	require_cmds curl gpg
	log "downloading public key: $KEY_SOURCE"
	if [[ $KEY_SOURCE == https://* ]]; then
		run curl -fsSL --proto '=https' --tlsv1.2 -o "$key_file" "$KEY_SOURCE"
	else
		warn "fetching the repository key over plain HTTP is insecure: $KEY_SOURCE"
		run curl -fsSL --proto '=http,https' -o "$key_file" "$KEY_SOURCE"
	fi
elif [[ $KEY_SOURCE == file://* ]]; then
	key_file=${KEY_SOURCE#file://}
	[[ -r $key_file ]] || die "public key file not readable: $key_file (from $KEY_SOURCE)"
else
	[[ -r $KEY_SOURCE ]] || die "public key file not readable: $KEY_SOURCE"
	key_file=$KEY_SOURCE
fi

# In dry-run with a URL the key was not fetched; skip fingerprint verification
# unless a local key file is available.
if [[ -r $key_file ]]; then
	require_cmds gpg
	derived=$(
		gpg --batch --with-colons --show-keys "$key_file" 2>/dev/null |
			awk -F: '$1 == "fpr" { print $10; exit }'
	) || derived=
	[[ -n $derived ]] || die "no primary key fingerprint found in $key_file"
	if [[ -z $FINGERPRINT ]]; then
		if ((key_from_url)); then
			die "--fingerprint is required when the key is downloaded from a URL (got key $derived)"
		fi
		FINGERPRINT=$derived
		warn "no --fingerprint given; using fingerprint from local key file: $FINGERPRINT"
		warn "verify this fingerprint against the published value before continuing"
	elif [[ $FINGERPRINT != "$derived" ]]; then
		die "fingerprint mismatch: expected $FINGERPRINT, key file contains $derived"
	fi
else
	# dry-run with URL and no local key
	[[ -n $FINGERPRINT ]] || die "--fingerprint is required when the key is downloaded from a URL"
	warn "dry-run: key not downloaded; assuming its fingerprint is $FINGERPRINT"
fi

if ((!ASSUME_YES)) && ((!DRY_RUN)); then
	if [[ ! -t 0 ]]; then
		die "stdin is not a terminal; pass --yes to confirm non-interactively"
	fi
	printf 'Repository key fingerprint:\n  %s\n' "$FINGERPRINT"
	if [[ -r $key_file ]]; then
		gpg --batch --quiet --show-keys --with-fingerprint "$key_file" 2>/dev/null || true
	fi
	read -r -p "Trust this key for the [a] repository? [y/N] " reply
	[[ $reply == [yY] || $reply == [yY][eE][sS] ]] || die "aborted: key not trusted"
fi

# --- configure keyring and repository ------------------------------------------
log "importing and locally signing the repository key"
run pacman-key --init
run pacman-key --add "$key_file"
run pacman-key --lsign-key "$FINGERPRINT"

server_url=${REPO_URL%/}
# GitHub Releases serve assets at a flat URL and other release-style URLs have
# no arch directory; only generic repositories need /$arch appended.
if [[ $server_url == *'$arch'* || $server_url == */download ||
	$server_url =~ ^https://github\.com/[^/]+/[^/]+/releases/ ]]; then
	server=$server_url
else
	server="${server_url}/\$arch"
fi

repo_conf_content="# Managed by a bootstrap-instance.sh / a-install.
# Repository signing key: $FINGERPRINT
[a]
SigLevel = Required DatabaseOptional
Server = $server"

if ((DRY_RUN)); then
	printf '[dry-run] write %s:\n%s\n' "$REPO_CONF" "$repo_conf_content"
else
	install -d -m755 -- "$(dirname -- "$REPO_CONF")"
	printf '%s\n' "$repo_conf_content" >"$REPO_CONF"
	chmod 644 "$REPO_CONF"
	log "wrote $REPO_CONF"
fi

# Ensure pacman.conf includes the repo config (once).
need_include=1
if [[ -f $PACMAN_CONF ]]; then
	if grep -qE '^[[:space:]]*Include[[:space:]]*=[[:space:]]*/etc/pacman\.d/a\.conf([[:space:]]|$)' "$PACMAN_CONF"; then
		need_include=0
		log "$PACMAN_CONF already includes /etc/pacman.d/a.conf"
	elif grep -qE '^[[:space:]]*\[a\][[:space:]]*$' "$PACMAN_CONF"; then
		need_include=0
		warn "$PACMAN_CONF already defines [a] inline; leaving it untouched (check that it matches $REPO_CONF)"
	fi
fi
if ((need_include)); then
	if ((DRY_RUN)); then
		printf '[dry-run] append to %s: Include = /etc/pacman.d/a.conf\n' "$PACMAN_CONF"
	else
		[[ -f $PACMAN_CONF ]] || die "$PACMAN_CONF not found"
		backup="${PACMAN_CONF}.bak.$(date +%Y%m%d%H%M%S)"
		cp -a -- "$PACMAN_CONF" "$backup"
		log "backed up $PACMAN_CONF to $backup"
		{
			printf '\n# a package repository (see /etc/pacman.d/a.conf)\n'
			printf 'Include = /etc/pacman.d/a.conf\n'
		} >>"$PACMAN_CONF"
		log "appended Include = /etc/pacman.d/a.conf to $PACMAN_CONF"
	fi
fi

# --- install packages ------------------------------------------------------------
if ((DO_INSTALL)); then
	if ((FULL_UPGRADE)); then
		log "installing a-meta with a full upgrade"
		run pacman -Syu --needed --noconfirm a-meta
	else
		warn "--no-upgrade: using pacman -Sy + -S; partial upgrades are unsupported, prefer a full upgrade soon"
		run pacman -Sy --noconfirm
		run pacman -S --needed --noconfirm a-meta
	fi
fi

log "bootstrap complete"
cat >&2 <<'EOF'

Next steps:
  - a@tty1.service is installed by a-base as a root getty replacement: `a --login`
    spawns /bin/login on the VT and respawns the login prompt after logout. Do
    not add a legacy User= drop-in. Enable it with:
      systemctl disable getty@tty1.service && systemctl enable --now a@tty1.service
  - Run `a-doctor` to verify the installation.
  - Upgrade with `sudo pacman -Syu` (full upgrade; includes [a]).
EOF
