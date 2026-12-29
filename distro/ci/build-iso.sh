#!/usr/bin/env bash
# build-iso.sh — build the offline installer ISO.
#
# Pipeline:
#   1. build the distro packages + signed repository (build-repo.sh)
#   2. stage an offline repository: built distro packages + the full dependency
#      closure for a target install (pacman -Syw --cachedir into a private cache),
#      then repo-add --sign it
#   3. inject that repository into a scratch copy of distro/iso/airootfs at
#      /usr/share/distro/repo/$arch, write the online repo URL and relax
#      signature policy only for --insecure dev builds
#   4. run mkarchiso (root/sudo required): squashfs + BIOS syslinux + UEFI
#      systemd-boot boot modes -> <out>/iso/distro-<version>-<arch>.iso
#
# Signing: DISTRO_SIGN_KEY (or GPGKEY) is required for proper builds; it signs
# both the published repository and the offline repository embedded in the
# ISO. For local experiments without keys use --insecure (unsigned, and the
# live pacman config uses SigLevel = Optional TrustAll).

set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

REPO_ROOT=$(cd -- "$SCRIPT_DIR/../.." && pwd -P)
DISTRO_DIR="$REPO_ROOT/distro"

VERSION=${DISTRO_PKGVER:-0.1.0}
ISO_VERSION=${DISTRO_ISO_VERSION:-$VERSION}
OUT_DIR=${DISTRO_OUT:-$SCRIPT_DIR/out}
WORK_BASE=${DISTRO_ISO_WORK:-}
ARCH=${DISTRO_ARCH:-x86_64}
ONLINE_REPO_URL=${DISTRO_ONLINE_REPO_URL:-https://repo.example.invalid/distro}
SIGN_KEY=${DISTRO_SIGN_KEY:-${GPGKEY:-}}
PUBKEY_FILE=${DISTRO_PUBKEY_FILE:-}
KEY_FINGERPRINT=${DISTRO_KEY_FINGERPRINT:-}
MIRRORLIST=${DISTRO_MIRRORLIST:-/etc/pacman.d/mirrorlist}
DRY_RUN=${DRY_RUN:-0}
INSECURE=0
SKIP_REPO=0
KEEP_WORK=0
OFFLINE_REPO_DIR=${DISTRO_OFFLINE_REPO_DIR:-}

# Target install closure. Must be a superset of what distro-install selects
# (essential packages + auto microcode/firmware/driver packages + --firmware all).
# Keep in sync with distro-install's select_packages().
CLOSURE_REQUIRED=(
  base
  linux
  mkinitcpio
  efibootmgr
  sudo
  networkmanager
  iwd
  amd-ucode
  intel-ucode
  distro-keyring
  a
  distro-base
  distro-themes
  dkms
  linux-headers
)
CLOSURE_OPTIONAL=(
  broadcom-wl-dkms
  # linux-firmware is a meta package depending on the vendor split packages
  # (amd, amdgpu, atheros, broadcom, cirrus, intel, mediatek, nvidia, other,
  # radeon, realtek, ti). marvell is not part of the meta package.
  linux-firmware
  linux-firmware-marvell
)

usage() {
	cat <<'EOF'
Usage: build-iso.sh [options]

Builds the offline installer ISO end to end (run on Arch Linux; mkarchiso
needs root, sudo is used when the caller is not root).

Options:
  --version VER         package version for the repo build (default: $DISTRO_PKGVER or 0.1.0)
  --iso-version VER     ISO version string (default: $DISTRO_ISO_VERSION or --version)
  --out DIR             output root (default: $DISTRO_OUT or distro/ci/out)
  --work DIR            work root for ISO scratch files (default: <out>/iso-work)
  --arch ARCH           architecture (default: $DISTRO_ARCH or x86_64)
  --online-repo URL     online [distro] URL written to the ISO/target config
                        (default: $DISTRO_ONLINE_REPO_URL or https://repo.example.invalid/distro)
  --skip-repo           reuse an existing repository in <out>/repo/<arch>
  --offline-repo DIR    reuse an existing, already-assembled offline repo dir
                        (contains distro.db* and all closure packages)
  --insecure            development build: unsigned repo, TrustAll in the live
                        pacman config (needs no key)
  --keep-work           keep the scratch work directory
  --dry-run             print planned commands without building anything
  -h, --help            show this help

Signing (unless --insecure):
  DISTRO_SIGN_KEY=<gpg key id>   signs repo databases with repo-add --sign --key
  DISTRO_PUBKEY_FILE=<key.asc>   public key for distro-keyring (optional if the
                                 signing key is in the local GnuPG keyring)
  DISTRO_KEY_FINGERPRINT=<fpr>   optional expected fingerprint (checked)

Outputs:
  <out>/repo/<arch>/                         published signed repository
  <out>/iso/distro-<iso-version>-<arch>.iso  installer ISO
  <out>/iso/distro-<iso-version>-<arch>.iso.sha256
EOF
}

while (($#)); do
	case $1 in
	-h | --help)
		usage
		exit 0
		;;
	--version)
		(($# >= 2)) || die "--version requires a value"
		VERSION=$2
		shift 2
		;;
	--iso-version)
		(($# >= 2)) || die "--iso-version requires a value"
		ISO_VERSION=$2
		shift 2
		;;
	--out)
		(($# >= 2)) || die "--out requires a value"
		OUT_DIR=$2
		shift 2
		;;
	--work)
		(($# >= 2)) || die "--work requires a value"
		WORK_BASE=$2
		shift 2
		;;
	--arch)
		(($# >= 2)) || die "--arch requires a value"
		ARCH=$2
		shift 2
		;;
	--online-repo)
		(($# >= 2)) || die "--online-repo requires a value"
		ONLINE_REPO_URL=$2
		shift 2
		;;
	--skip-repo)
		SKIP_REPO=1
		shift
		;;
	--offline-repo)
		(($# >= 2)) || die "--offline-repo requires a value"
		OFFLINE_REPO_DIR=$2
		shift 2
		;;
	--insecure)
		INSECURE=1
		shift
		;;
	--keep-work)
		KEEP_WORK=1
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

[[ $VERSION =~ ^[0-9][0-9A-Za-z._+]*$ ]] || die "invalid --version '$VERSION'"
[[ $ISO_VERSION =~ ^[0-9A-Za-z._+-]+$ ]] || die "invalid --iso-version '$ISO_VERSION'"
[[ $ARCH =~ ^[a-z0-9_]+$ ]] || die "invalid --arch '$ARCH'"
[[ $ONLINE_REPO_URL =~ ^https?:// || $ONLINE_REPO_URL =~ ^file:// ]] ||
	die "--online-repo must start with http://, https:// or file:// (got '$ONLINE_REPO_URL')"
[[ $ONLINE_REPO_URL != *[[:space:]]* ]] ||
	die "--online-repo must not contain whitespace or newlines"

if ((!INSECURE)) && [[ -z $SIGN_KEY ]]; then
	if [[ -n $OFFLINE_REPO_DIR ]]; then
		[[ -f "$OFFLINE_REPO_DIR/distro.db.tar.gz.sig" || -f "$OFFLINE_REPO_DIR/distro.db.sig" ]] ||
			die "--offline-repo is not signature-signed and no DISTRO_SIGN_KEY is set (use --insecure for development builds)"
	else
		die "no signing key: set DISTRO_SIGN_KEY (or GPGKEY), or pass --insecure for an unsigned development ISO"
	fi
fi
if ((INSECURE)); then
	warn "--insecure: building an UNSIGNED development ISO (live config uses TrustAll); never distribute it"
fi

mkdir -p -- "$OUT_DIR"
OUT_DIR=$(cd -- "$OUT_DIR" && pwd -P)
safe_abs_dir "$OUT_DIR" || die "refusing to use unsafe output directory"
REPO_DIR="$OUT_DIR/repo"
PUBLISH_DIR="$REPO_DIR/$ARCH"
ISO_OUT_DIR="$OUT_DIR/iso"
[[ -n $WORK_BASE ]] || WORK_BASE="$OUT_DIR/iso-work"
mkdir -p -- "$WORK_BASE" "$ISO_OUT_DIR"
WORK_BASE=$(cd -- "$WORK_BASE" && pwd -P)
safe_abs_dir "$WORK_BASE" || die "refusing to use unsafe work directory"

WORK_DIR=$(mktemp -d "${WORK_BASE%/}/run.XXXXXX")
cleanup() {
	local rc=$?
	if ((KEEP_WORK)); then
		log "keeping work directory: $WORK_DIR"
	elif [[ -d $WORK_DIR ]]; then
		# The closure pacman db/cache and mkarchiso work dir contain root-owned
		# files when build-iso.sh runs as a regular user; fall back to sudo.
		rm -rf -- "$WORK_DIR" 2>/dev/null || true
		if [[ -e $WORK_DIR ]] && have sudo; then
			sudo rm -rf -- "$WORK_DIR" || warn "could not remove work directory: $WORK_DIR"
		fi
	fi
	return "$rc"
}
trap cleanup EXIT

# --- 1. packages + published repository ---------------------------------------
if ((SKIP_REPO)); then
	log "--skip-repo: reusing repository in $PUBLISH_DIR"
	if ((!DRY_RUN)); then
		compgen -G "$PUBLISH_DIR/distro.db*" >/dev/null || die "no existing repository database in $PUBLISH_DIR"
	fi
else
	repo_args=(--version "$VERSION" --out "$OUT_DIR" --arch "$ARCH")
	if ((INSECURE)); then
		repo_args+=(--insecure)
	else
		repo_args+=(--require-sign)
		[[ -n $SIGN_KEY ]] && repo_args+=(--sign-key "$SIGN_KEY")
		[[ -n $KEY_FINGERPRINT ]] && repo_args+=(--fingerprint "$KEY_FINGERPRINT")
	fi
	[[ -n $PUBKEY_FILE ]] && repo_args+=(--pubkey "$PUBKEY_FILE")
	((DRY_RUN)) && repo_args+=(--dry-run)
	log "building distro packages and repository"
	"$SCRIPT_DIR/build-repo.sh" "${repo_args[@]}"
fi

# --- 2. offline repository with full install closure ---------------------------
prepare_offline_repo() {
	local offline_dir="$1"
	local closure_conf="$WORK_DIR/closure-pacman.conf"
	local closure_db="$WORK_DIR/pacman-db"
	local closure_cache="$WORK_DIR/pkgcache"
	local closure_log="$WORK_DIR/pacman.log"

	if [[ -n $OFFLINE_REPO_DIR ]]; then
		log "reusing existing offline repository: $OFFLINE_REPO_DIR"
		[[ -d $OFFLINE_REPO_DIR ]] || die "--offline-repo directory not found: $OFFLINE_REPO_DIR"
		compgen -G "$OFFLINE_REPO_DIR/distro.db*" >/dev/null || die "--offline-repo has no distro.db*: $OFFLINE_REPO_DIR"
		if ((!DRY_RUN)); then
			if ! compgen -G "$OFFLINE_REPO_DIR/*.pkg.tar.zst" >/dev/null; then
				die "--offline-repo contains no packages: $OFFLINE_REPO_DIR"
			fi
			if ((!INSECURE)); then
				# Validate a reused offline repository with the same signed
				# package/keyring requirements as a freshly assembled one.
				compgen -G "$OFFLINE_REPO_DIR/distro.db.tar.gz.sig" >/dev/null ||
					die "--offline-repo database is not signed: $OFFLINE_REPO_DIR/distro.db.tar.gz.sig"
				local pkg
				for pkg in "$OFFLINE_REPO_DIR"/*.pkg.tar.zst; do
					[[ -f "${pkg}.sig" ]] || die "offline package has no signature: ${pkg}.sig"
				done
				require_cmds bsdtar
				local keyring_pkg
				keyring_pkg=$(compgen -G "$OFFLINE_REPO_DIR/distro-keyring-*.pkg.tar.zst" | head -n1 || true)
				[[ -n $keyring_pkg ]] || die "distro-keyring package missing from $OFFLINE_REPO_DIR"
				grep -qx 'usr/share/pacman/keyrings/distro.gpg' < <(bsdtar -tf "$keyring_pkg") ||
					die "distro-keyring has no public key (placeholder build) in $OFFLINE_REPO_DIR"
			fi
		fi
		OFFLINE_SOURCE=$OFFLINE_REPO_DIR
		return 0
	fi

	OFFLINE_SOURCE="$offline_dir"
	if ((DRY_RUN)); then
		log "dry-run: would assemble offline repo at $offline_dir"
		printf '[dry-run] copy %s/*.pkg.tar.zst{,.sig} -> %s and repo-add (unsigned, for resolution)\n' "$PUBLISH_DIR" "$offline_dir"
		printf '[dry-run] pacman -Sy --dbpath %q --cachedir %q --config %q\n' "$closure_db" "$closure_cache" "$closure_conf"
		printf '[dry-run] pacman -Syw %s %s\n' "${CLOSURE_REQUIRED[*]}" "${CLOSURE_OPTIONAL[*]}"
		printf '[dry-run] repo-add %s distro.db.tar.gz <all packages in %s>\n' \
			"$( ((INSECURE)) && echo '(unsigned)' || echo "--sign --key $SIGN_KEY" )" "$offline_dir"
		return 0
	fi

	require_cmds pacman repo-add
	[[ -r $MIRRORLIST ]] || die "mirrorlist not readable: $MIRRORLIST (needed to resolve Arch core/extra closure)"
	compgen -G "$PUBLISH_DIR/*.pkg.tar.zst" >/dev/null || die "no built packages in $PUBLISH_DIR"
	mkdir -p -- "$offline_dir" "$closure_db" "$closure_cache"
	cp -f -- "$PUBLISH_DIR"/*.pkg.tar.zst "$offline_dir/"
	# Package signatures are needed by pacman in the live environment (and
	# are embedded into the database entries by repo-add). A signed build must
	# have a .sig next to every built package.
	local sig
	for sig in "$PUBLISH_DIR"/*.pkg.tar.zst.sig; do
		[[ -e $sig ]] || continue
		cp -f -- "$sig" "$offline_dir/"
	done
	if ((!INSECURE)); then
		for sig in "$offline_dir"/*.pkg.tar.zst; do
			[[ -f "${sig}.sig" ]] || die "built package has no signature: ${sig}.sig (rebuild the repo with DISTRO_SIGN_KEY)"
		done
		# The live keyring is populated from the distro-keyring package; a
		# placeholder build (no public key) would make the signed live repo
		# unverifiable at boot.
		require_cmds bsdtar
		local keyring_pkg
		keyring_pkg=$(compgen -G "$offline_dir/distro-keyring-*.pkg.tar.zst" | head -n1 || true)
		[[ -n $keyring_pkg ]] || die "distro-keyring package missing from $offline_dir"
		grep -qx 'usr/share/pacman/keyrings/distro.gpg' < <(bsdtar -tf "$keyring_pkg") ||
			die "distro-keyring has no public key (placeholder build); rebuild the repo with DISTRO_SIGN_KEY or DISTRO_PUBKEY_FILE"
	fi

	# Initial unsigned DB so pacman can resolve our own packages as targets.
	(
		cd "$offline_dir"
		repo-add --nocolor distro.db.tar.gz ./*.pkg.tar.zst
	) >/dev/null

	cat >"$closure_conf" <<EOF
[options]
Architecture = auto
SigLevel = Required DatabaseOptional

[distro]
# The closure-resolution repo is local and still has an unsigned initial DB;
# package signatures are checked again when the live environment imports the
# final signed offline repo (keyring from distro-keyring).
SigLevel = Never
Server = file://$offline_dir

[core]
Include = $MIRRORLIST

[extra]
Include = $MIRRORLIST
EOF

	# pacman refuses -S/-Sy operations as an unprivileged user even with a
	# private --dbpath/--cachedir, so the closure resolution runs as root (via
	# sudo when needed). Paths are explicit, so sudo's env reset does not matter.
	log "resolving offline install closure into $closure_cache"
	run_root pacman -Sy --noconfirm --config "$closure_conf" --dbpath "$closure_db" \
		--cachedir "$closure_cache" --logfile "$closure_log" >/dev/null

	local selected=() missing_required=() pkg
	for pkg in "${CLOSURE_REQUIRED[@]}"; do
		if run_root pacman -Si --config "$closure_conf" --dbpath "$closure_db" "$pkg" >/dev/null 2>&1; then
			selected+=("$pkg")
		else
			missing_required+=("$pkg")
		fi
	done
	for pkg in "${CLOSURE_OPTIONAL[@]}"; do
		if run_root pacman -Si --config "$closure_conf" --dbpath "$closure_db" "$pkg" >/dev/null 2>&1; then
			selected+=("$pkg")
		else
			warn "optional closure package not available in configured repos: $pkg"
		fi
	done
	((${#missing_required[@]} == 0)) ||
		die "required closure packages not found in repositories: ${missing_required[*]}"

	log "downloading ${#selected[@]} packages and dependencies (pacman -Syw)"
	run_root pacman -Syw --noconfirm --config "$closure_conf" --dbpath "$closure_db" \
		--cachedir "$closure_cache" --logfile "$closure_log" "${selected[@]}"

	# Copy downloaded packages (+ their detached signatures) into the offline repo.
	local f base copied=0
	for f in "$closure_cache"/*.pkg.tar.zst "$closure_cache"/*.pkg.tar.zst.sig; do
		[[ -e $f ]] || continue
		base=${f##*/}
		if [[ ! -e "$offline_dir/$base" ]]; then
			cp -f -- "$f" "$offline_dir/$base"
			((copied += 1))
		fi
	done
	log "closure added $copied cached files; offline repo now has $(find "$offline_dir" -maxdepth 1 -name '*.pkg.tar.zst' | wc -l | tr -d '[:space:]') packages"

	# Final database (signed unless --insecure).
	rm -f -- "$offline_dir"/distro.db* "$offline_dir"/distro.files* "$offline_dir"/distro.db.tar.gz.old
	local db_args=(--nocolor)
	if ((!INSECURE)); then
		db_args+=(--sign --key "$SIGN_KEY")
	fi
	(
		cd "$offline_dir"
		repo-add "${db_args[@]}" distro.db.tar.gz ./*.pkg.tar.zst
	) >/dev/null
	if ((!INSECURE)); then
		[[ -f "$offline_dir/distro.db.tar.gz.sig" ]] ||
			die "repo-add did not sign the offline repository (check DISTRO_SIGN_KEY / gpg-agent)"
		[[ -f "$offline_dir/distro.db.sig" ]] || ln -sf distro.db.tar.gz.sig "$offline_dir/distro.db.sig"
	fi
}

OFFLINE_REPO="$WORK_DIR/offline-repo/$ARCH"
OFFLINE_SOURCE=
prepare_offline_repo "$OFFLINE_REPO"

# --- 3. stage archiso profile ---------------------------------------------------
PROFILE="$WORK_DIR/profile"

stage_profile() {
	if ((DRY_RUN)); then
		log "dry-run: would stage archiso profile at $PROFILE from $DISTRO_DIR/iso"
		printf '[dry-run] copy offline repo %s -> %s/airootfs/usr/share/distro/repo/%s\n' "$OFFLINE_SOURCE" "$PROFILE" "$ARCH"
		printf '[dry-run] write %s/airootfs/etc/distro/release.conf (DISTRO_ONLINE_REPO_URL=%s)\n' "$PROFILE" "$ONLINE_REPO_URL"
		printf '[dry-run] sed iso_version="%s" in %s/profiledef.sh\n' "$ISO_VERSION" "$PROFILE"
		if ((INSECURE)); then
			printf '[dry-run] relax SigLevel to Optional TrustAll in live airootfs pacman configs\n'
		fi
		return 0
	fi

	cp -a -- "$DISTRO_DIR/iso/." "$PROFILE/"

	# Offline repository baked into the live squashfs. The live pacman config
	# reaches it through /run/distro-repo -> /usr/share/distro/repo.
	local live_repo="$PROFILE/airootfs/usr/share/distro/repo/$ARCH"
	rm -rf -- "$PROFILE/airootfs/usr/share/distro/repo"
	mkdir -p -- "$live_repo"
	cp -a -- "$OFFLINE_SOURCE/." "$live_repo/"
	compgen -G "$live_repo/*.pkg.tar.zst" >/dev/null || die "offline repo is empty: $live_repo"

	# mkarchiso resolves build-time `file://` repo URLs on the build host
	# (pacman -r does not chroot local file paths), so point the profile's
	# build-time pacman.conf at the staged host copy of the offline repo.
	# The live environment's /etc/pacman.conf still uses /run/distro-repo.
	live_repo_url="file://${live_repo}"
	sed -i -E "s|^Server = file:///usr/share/distro/repo/\\\$arch\$|Server = ${live_repo_url}|" "$PROFILE/pacman.conf"

	# Release settings for the installer.
	cat >"$PROFILE/airootfs/etc/distro/release.conf" <<EOF
# Written by distro/ci/build-iso.sh at image build time.
DISTRO_ONLINE_REPO_URL=$ONLINE_REPO_URL
EOF

	# Bake the ISO version into the copied profiledef (survives sudo env reset).
	sed -i -E "s|^iso_version=.*|iso_version=\"${ISO_VERSION}\"|" "$PROFILE/profiledef.sh"

	if ((INSECURE)); then
		sed -i -E 's|^SigLevel[[:space:]]*=.*|SigLevel = Optional TrustAll|' \
			"$PROFILE/airootfs/etc/pacman.conf" \
			"$PROFILE/airootfs/etc/pacman.d/distro.conf"
	fi
}

stage_profile

# --- 4. mkarchiso ----------------------------------------------------------------
if ((DRY_RUN)); then
	printf '[dry-run] mkarchiso -v -w %q -o %q %q\n' "$WORK_DIR/mkarchiso" "$ISO_OUT_DIR" "$PROFILE"
	printf '[dry-run] expected output: %s/distro-%s-%s.iso\n' "$ISO_OUT_DIR" "$ISO_VERSION" "$ARCH"
	log "dry-run complete; nothing was built"
	exit 0
fi

require_cmds mkarchiso xorriso
if ((EUID != 0)) && ! have sudo; then
	die "mkarchiso must run as root and sudo is not available"
fi

log "running mkarchiso (root required; this takes a while)"
run_root mkarchiso -v -w "$WORK_DIR/mkarchiso" -o "$ISO_OUT_DIR" "$PROFILE"

ISO_PATH="$ISO_OUT_DIR/distro-${ISO_VERSION}-${ARCH}.iso"
[[ -f $ISO_PATH ]] || die "mkarchiso finished but $ISO_PATH was not produced"
(
	cd "$ISO_OUT_DIR"
	sha256sum "$(basename -- "$ISO_PATH")" >"$(basename -- "$ISO_PATH").sha256"
)
log "built ISO: $ISO_PATH ($(du -h -- "$ISO_PATH" | cut -f1))"
log "checksum:  $ISO_PATH.sha256"
log "test with: $SCRIPT_DIR/test-iso-qemu.sh --iso $ISO_PATH"
