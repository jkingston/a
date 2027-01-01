#!/usr/bin/env bash
# build-iso.sh — build the local offline installer ISO (unpublished artifact).
#
# Pipeline:
#   1. build the a packages + signed repository (build-repo.sh)
#   2. stage an offline repository: built a packages + pinned AUR packages
#      (paru-bin, wifitui-bin) + the full dependency closure for a target
#      install (pacman -Syw --cachedir into a private cache), then repo-add --sign it
#   3. inject that repository into a scratch copy of distro/iso/airootfs at
#      /usr/share/a/repo/$arch, write the online repo URL and relax
#      signature policy only for --insecure dev builds
#   4. run mkarchiso (root/sudo required): squashfs + BIOS syslinux + UEFI
#      systemd-boot boot modes -> <out>/iso/a-<version>-<arch>.iso
#
# The ISO is a local build artifact: nothing here uploads or publishes it, and
# the GitHub release publisher refuses to include *.iso files.
#
# Signing: A_SIGN_KEY (or GPGKEY) is required for proper builds; it signs
# both the published repository and the offline repository embedded in the
# ISO. For local experiments without keys use --insecure (unsigned, and the
# live pacman config uses SigLevel = Optional TrustAll).

set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

REPO_ROOT=$(cd -- "$SCRIPT_DIR/../.." && pwd -P)
DISTRO_DIR="$REPO_ROOT/distro"

VERSION=${A_PKGVER:-${DISTRO_PKGVER:-0.1.0}}
ISO_VERSION=${A_ISO_VERSION:-${DISTRO_ISO_VERSION:-$VERSION}}
OUT_DIR=${A_OUT:-${DISTRO_OUT:-$SCRIPT_DIR/out}}
WORK_BASE=${A_ISO_WORK:-${DISTRO_ISO_WORK:-}}
ARCH=${A_ARCH:-${DISTRO_ARCH:-x86_64}}
ONLINE_REPO_URL=${A_ONLINE_REPO_URL:-${DISTRO_ONLINE_REPO_URL:-https://github.com/jkingston/a/releases/latest/download}}
SIGN_KEY=${A_SIGN_KEY:-${DISTRO_SIGN_KEY:-${GPGKEY:-}}}
PUBKEY_FILE=${A_PUBKEY_FILE:-${DISTRO_PUBKEY_FILE:-}}
KEY_FINGERPRINT=${A_KEY_FINGERPRINT:-${DISTRO_KEY_FINGERPRINT:-}}
MIRRORLIST=${A_MIRRORLIST:-${DISTRO_MIRRORLIST:-/etc/pacman.d/mirrorlist}}
DRY_RUN=${DRY_RUN:-0}
INSECURE=0
SKIP_REPO=0
KEEP_WORK=0
OFFLINE_REPO_DIR=${A_OFFLINE_REPO_DIR:-${DISTRO_OFFLINE_REPO_DIR:-}}
AUR_TMP=

# Target install closure. Must be a superset of what a-install selects
# (essential packages + auto microcode/firmware/driver packages + --firmware all).
# Keep in sync with a-install's select_packages().
CLOSURE_REQUIRED=(
  base
  linux
  mkinitcpio
  efibootmgr
  sudo
  networkmanager
  iwd
  openssh
  amd-ucode
  intel-ucode
  a-keyring
  a
  a-base
  a-themes
  a-meta
  base-devel
  git
  paru-bin
  wifitui-bin
  pipewire
  wireplumber
  pipewire-pulse
  pipewire-alsa
  alsa-utils
  alsa-ucm-conf
  playerctl
  tlp
  zram-generator
  btop
  tmux
  neovim
  ttf-cascadia-code-nerd
  ttf-cascadia-mono-nerd
  ttf-jetbrains-mono-nerd
  ttf-firacode-nerd
  ttf-nerd-fonts-symbols-mono
)
CLOSURE_OPTIONAL=(
  # linux-firmware is a meta package depending on the vendor split packages
  # (amd, amdgpu, atheros, broadcom, cirrus, intel, mediatek, nvidia, other,
  # radeon, realtek, ti). marvell is not part of the meta package.
  linux-firmware
  linux-firmware-marvell
  sof-firmware
)

usage() {
	cat <<'EOF'
Usage: build-iso.sh [options]

Builds the local offline installer ISO end to end (run on Arch Linux;
mkarchiso needs root, sudo is used when the caller is not root). The ISO is a
local artifact and is never uploaded or published.

Options:
  --version VER         package version for the repo build (default: $A_PKGVER or 0.1.0)
  --iso-version VER     ISO version string (default: $A_ISO_VERSION or --version)
  --out DIR             output root (default: $A_OUT or distro/ci/out)
  --work DIR            work root for ISO scratch files (default: <out>/iso-work)
  --arch ARCH           architecture (default: $A_ARCH or x86_64)
  --online-repo URL     online [a] URL written to the ISO/target config
                        (default: $A_ONLINE_REPO_URL or https://github.com/jkingston/a/releases/latest/download)
  --skip-repo           reuse an existing repository in <out>/repo/<arch>
  --offline-repo DIR    reuse an existing, already-assembled offline repo dir
                        (contains a.db* and all closure packages)
  --insecure            development build: unsigned repo, TrustAll in the live
                        pacman config (needs no key)
  --keep-work           keep the scratch work directory
  --dry-run             print planned commands without building anything
  -h, --help            show this help

Signing (unless --insecure):
  A_SIGN_KEY=<gpg key id>       signs repo databases with repo-add --sign --key
  A_PUBKEY_FILE=<key.asc>       public key for a-keyring (optional if the
                                 signing key is in the local GnuPG keyring)
  A_KEY_FINGERPRINT=<fpr>       optional expected fingerprint (checked)

Outputs:
  <out>/repo/<arch>/                       signed package repository (publishable)
  <out>/iso/a-<iso-version>-<arch>.iso     local installer ISO (not published)
  <out>/iso/a-<iso-version>-<arch>.iso.sha256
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
		[[ -f "$OFFLINE_REPO_DIR/a.db.tar.gz.sig" || -f "$OFFLINE_REPO_DIR/a.db.sig" ]] ||
			die "--offline-repo is not signature-signed and no A_SIGN_KEY is set (use --insecure for development builds)"
	else
		die "no signing key: set A_SIGN_KEY (or GPGKEY), or pass --insecure for an unsigned development ISO"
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
	if [[ -n ${AUR_TMP:-} && -d $AUR_TMP ]]; then
		rm -rf -- "$AUR_TMP" 2>/dev/null || true
	fi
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
		compgen -G "$PUBLISH_DIR/a.db*" >/dev/null || die "no existing repository database in $PUBLISH_DIR"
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
	log "building a packages and repository"
	"$SCRIPT_DIR/build-repo.sh" "${repo_args[@]}"
fi

# --- 2. offline repository with full install closure ---------------------------
# Verify a signed offline repository database/files (and our own a packages,
# when the matching files exist) against a keyring extracted from a-keyring.
verify_offline_repo() {
	local dir=$1 keyring=$2 pkg base rc=0
	verify_gpg_signed_files "$keyring" "$dir/a.db.tar.gz" "$dir/a.files.tar.gz" || rc=1
	for pkg in "$PUBLISH_DIR"/a-*.pkg.tar.zst; do
		[[ -e $pkg ]] || continue
		base=${pkg##*/}
		[[ -f "$dir/$base" ]] || continue
		verify_gpg_signed_files "$keyring" "$dir/$base" || rc=1
	done
	return "$rc"
}

# Build a prebuilt Broadcom `wl` module package against the exact kernel in
# the offline closure. This lets Broadcom/MacBook targets avoid installing the
# entire DKMS toolchain (gcc, linux-headers, dkms, ...) just to compile Wi-Fi.
build_broadcom_module() {
	local offline_dir=$1 closure_conf=$2 closure_db=$3 closure_cache=$4 closure_log=$5
	local need
	for need in gcc make ld pahole bsdtar; do
		have "$need" || die "building the prebuilt Broadcom module needs '$need' on the ISO build host"
	done

	local linux_pkg headers_pkg wl_pkg
	linux_pkg=$(compgen -G "$closure_cache/linux-[0-9]*.pkg.tar.zst" | head -n1 || true)
	[[ -n $linux_pkg ]] || die "closure cache has no linux package; cannot build prebuilt Broadcom module"
	local linux_fullver
	linux_fullver=$(bsdtar -xOf "$linux_pkg" .PKGINFO | awk -F' = ' '/^pkgver = /{print $2; exit}')
	[[ -n $linux_fullver ]] || die "cannot read linux package version"

	# Only headers + driver source are needed; --nodeps avoids pulling the
	# DKMS dependency tree into the download cache.
	run_root pacman -Syw --noconfirm --nodeps --config "$closure_conf" --dbpath "$closure_db" \
		--cachedir "$closure_cache" --logfile "$closure_log" linux-headers broadcom-wl-dkms >/dev/null
	headers_pkg=$(compgen -G "$closure_cache/linux-headers-${linux_fullver}-*.pkg.tar.zst" | head -n1 || true)
	wl_pkg=$(compgen -G "$closure_cache/broadcom-wl-dkms-[0-9]*.pkg.tar.zst" | head -n1 || true)
	[[ -n $headers_pkg ]] || die "linux-headers-${linux_fullver} not found in repo for prebuilt Broadcom module"
	[[ -n $wl_pkg ]] || die "broadcom-wl-dkms package not found in repo for prebuilt Broadcom module"

	local tmp
	tmp=$(mktemp -d "${WORK_DIR%/}/wlbuild.XXXXXX")
	mkdir -p "$tmp/headers" "$tmp/wl"
	bsdtar -xf "$headers_pkg" -C "$tmp/headers"
	bsdtar -xf "$wl_pkg" -C "$tmp/wl"

	local kver="" d
	for d in "$tmp/headers/usr/lib/modules"/*; do
		[[ -d $d ]] || continue
		kver=${d##*/}
		break
	done
	[[ -n $kver ]] || die "could not determine kernel release from linux-headers package"
	local build_dir="$tmp/headers/usr/lib/modules/$kver/build"
	[[ -d $build_dir ]] || die "kernel build tree missing in linux-headers package ($build_dir)"

	local wl_src="" s
	for s in "$tmp/wl/usr/src/broadcom-wl-"*; do
		[[ -d $s ]] || continue
		wl_src=$s
		break
	done
	[[ -n $wl_src ]] || die "broadcom-wl source tree missing in broadcom-wl-dkms package"
	local wl_fullver
	wl_fullver=$(bsdtar -xOf "$wl_pkg" .PKGINFO | awk -F' = ' '/^pkgver = /{print $2; exit}')
	[[ -n $wl_fullver ]] || die "cannot read broadcom-wl-dkms package version"
	local wl_ver=${wl_fullver%-*}
	local wl_obj="$tmp/wl/usr/lib/broadcom-wl-dkms/wlc_hybrid.o_shipped"
	[[ -f $wl_obj ]] || die "wlc_hybrid.o_shipped missing from broadcom-wl-dkms package"

	log "building prebuilt Broadcom wl module for kernel $kver"
	make -C "$build_dir" M="$wl_src" ldflags-y="$wl_obj" modules >"$tmp/build.log" 2>&1 || {
		tail -40 "$tmp/build.log" >&2 || true
		die "failed to build Broadcom wl module for kernel $kver"
	}
	[[ -f "$wl_src/wl.ko" ]] || die "Broadcom module build produced no wl.ko"

	local pkgroot="$tmp/pkg"
	mkdir -p "$pkgroot/usr/lib/modules/$kver/updates" \
		"$pkgroot/usr/lib/modprobe.d" \
		"$pkgroot/usr/share/licenses/a-broadcom-wl"
	install -m644 "$wl_src/wl.ko" "$pkgroot/usr/lib/modules/$kver/updates/wl.ko"
	install -m644 "$tmp/wl/usr/lib/modprobe.d/broadcom-wl-dkms.conf" \
		"$pkgroot/usr/lib/modprobe.d/a-broadcom-wl.conf"
	install -m644 "$tmp/wl/usr/share/licenses/broadcom-wl-dkms/LICENSE" \
		"$pkgroot/usr/share/licenses/a-broadcom-wl/LICENSE"

	local installed_size builddate pkgname
	pkgname="a-broadcom-wl"
	installed_size=$(find "$pkgroot" -type f -printf '%s\n' | awk '{s+=$1} END{print s+0}')
	builddate=$(date +%s)
	cat >"$pkgroot/.PKGINFO" <<EOF
pkgname = $pkgname
pkgbase = $pkgname
pkgver = $wl_fullver
pkgdesc = Prebuilt Broadcom wl module for kernel $kver
url = https://github.com/jkingston/a
builddate = $builddate
packager = a ISO build
size = $installed_size
arch = $ARCH
license = MIXED/Proprietary
depend = linux=$linux_fullver
EOF
	(
		cd "$pkgroot"
		bsdtar -czf .MTREE --format=mtree \
			--options='!all,use-set,type,uid,gid,mode,time,size,md5,sha256,link' \
			.PKGINFO usr
	)
	local pkg_out="$offline_dir/${pkgname}-${wl_fullver}-${ARCH}.pkg.tar.zst"
	(cd "$pkgroot" && bsdtar -caf "$pkg_out" .PKGINFO .MTREE usr)
	if ((!INSECURE)); then
		gpg --batch --yes --no-armor --local-user "$SIGN_KEY" --detach-sign \
			--output "${pkg_out}.sig" "$pkg_out" ||
			die "failed to sign prebuilt Broadcom module package"
	fi
	log "prebuilt Broadcom module: $(basename -- "$pkg_out") (wl $wl_ver for $kver)"
	rm -rf -- "$tmp"
}

# Build pinned AUR packages with their upstream PKGBUILDs (normal AUR
# workflow; no custom wrapper package) and put the signed results into the
# offline repo before the install closure is resolved.
build_aur_packages() {
	local offline_dir=$1
	if ((DRY_RUN)); then
		printf '[dry-run] build pinned AUR packages (paru-bin, wifitui-bin) and sign them -> %s\n' "$offline_dir"
		return 0
	fi
	[[ $ARCH == x86_64 ]] || die "bundled AUR packages currently require --arch x86_64"
	require_cmds git makepkg fakeroot gpg bsdtar

	local build_user=""
	if ((EUID == 0)); then
		if [[ -n ${SUDO_USER:-} && ${SUDO_USER:-} != root ]] && id "$SUDO_USER" >/dev/null 2>&1; then
			build_user=$SUDO_USER
		else
			local u
			for u in builder nobody; do
				if id "$u" >/dev/null 2>&1; then
					build_user=$u
					break
				fi
			done
		fi
		[[ -n $build_user ]] || die "building AUR packages as root needs an unprivileged user (builder or nobody)"
	fi

	AUR_TMP=$(mktemp -d "${TMPDIR:-/tmp}/a-aur.XXXXXX")
	local home="$AUR_TMP/home" srcdest="$AUR_TMP/src" pkgdest="$AUR_TMP/pkg"
	mkdir -p -- "$home" "$srcdest" "$pkgdest"
	if [[ -n $build_user ]]; then chown -R "$build_user" "$AUR_TMP"; fi

	# Pinned AUR PKGBUILD revisions; the PKGBUILDs pin upstream source hashes.
	local pkgs=(paru-bin wifitui-bin)
	local refs=(
		1f8f309d0a77ce6ff76d39900a0bc0a8b564cd71
		0151678af58292256816b569c5f0939ba30b5bbb
	)
	local i pkg ref dir
	for i in "${!pkgs[@]}"; do
		pkg=${pkgs[$i]}
		ref=${refs[$i]}
		dir="$AUR_TMP/$pkg"
		git clone --quiet "https://aur.archlinux.org/${pkg}.git" "$dir"
		git -C "$dir" checkout --quiet "$ref"
		if [[ -n $build_user ]]; then chown -R "$build_user" "$dir"; fi
		log "building AUR package $pkg"
		if [[ -n $build_user ]]; then
			command -v runuser >/dev/null 2>&1 || die "runuser is required to build AUR packages as $build_user"
			runuser -u "$build_user" -- env HOME="$home" SRCDEST="$srcdest" PKGDEST="$pkgdest" \
				bash -c 'cd "$1" || exit 1; shift; exec "$@"' _ "$dir" \
				makepkg --cleanbuild --nodeps --noconfirm --nocolor
		else
			(
				cd "$dir" || exit 1
				HOME="$home" SRCDEST="$srcdest" PKGDEST="$pkgdest" \
					makepkg --cleanbuild --nodeps --noconfirm --nocolor
			)
		fi
	done

	local p base matches
	for pkg in "${pkgs[@]}"; do
		matches=( "$pkgdest/${pkg}-"*.pkg.tar.zst )
		[[ -f ${matches[0]} ]] || die "AUR build produced no package for $pkg"
		for p in "${matches[@]}"; do
			base=${p##*/}
			cp -f -- "$p" "$offline_dir/$base"
			if ((!INSECURE)); then
				gpg --batch --yes --no-armor --local-user "$SIGN_KEY" --detach-sign \
					--output "$offline_dir/${base}.sig" "$offline_dir/$base" ||
					die "failed to sign AUR package $base"
			fi
		done
	done
	log "bundled AUR packages: ${pkgs[*]}"
}

prepare_offline_repo() {
	local offline_dir="$1"
	local closure_conf="$WORK_DIR/closure-pacman.conf"
	local closure_db="$WORK_DIR/pacman-db"
	local closure_cache="$WORK_DIR/pkgcache"
	local closure_log="$WORK_DIR/pacman.log"

	if [[ -n $OFFLINE_REPO_DIR ]]; then
		log "reusing existing offline repository: $OFFLINE_REPO_DIR"
		[[ -d $OFFLINE_REPO_DIR ]] || die "--offline-repo directory not found: $OFFLINE_REPO_DIR"
		compgen -G "$OFFLINE_REPO_DIR/a.db*" >/dev/null || die "--offline-repo has no a.db*: $OFFLINE_REPO_DIR"
		if ((!DRY_RUN)); then
			if ! compgen -G "$OFFLINE_REPO_DIR/*.pkg.tar.zst" >/dev/null; then
				die "--offline-repo contains no packages: $OFFLINE_REPO_DIR"
			fi
			if ((!INSECURE)); then
				# Validate a reused offline repository with the same signed
				# package/keyring requirements as a freshly assembled one.
				compgen -G "$OFFLINE_REPO_DIR/a.db.tar.gz.sig" >/dev/null ||
					die "--offline-repo database is not signed: $OFFLINE_REPO_DIR/a.db.tar.gz.sig"
				local pkg
				for pkg in "$OFFLINE_REPO_DIR"/*.pkg.tar.zst; do
					[[ -f "${pkg}.sig" ]] || die "offline package has no signature: ${pkg}.sig"
				done
				require_cmds bsdtar
				local keyring_pkg
				keyring_pkg=$(compgen -G "$OFFLINE_REPO_DIR/a-keyring-*.pkg.tar.zst" | head -n1 || true)
				[[ -n $keyring_pkg ]] || die "a-keyring package missing from $OFFLINE_REPO_DIR"
				grep -qx 'usr/share/pacman/keyrings/a.gpg' < <(bsdtar -tf "$keyring_pkg") ||
					die "a-keyring has no public key (placeholder build) in $OFFLINE_REPO_DIR"
				local reused_keyring="$WORK_DIR/reused-repo-a.gpg"
				extract_keyring_from_pkg "$keyring_pkg" "$reused_keyring" ||
					die "could not extract a.gpg from $keyring_pkg"
				verify_offline_repo "$OFFLINE_REPO_DIR" "$reused_keyring" ||
					die "reused offline repository signature verification failed under its embedded a-keyring"
			fi
		fi
		OFFLINE_SOURCE=$OFFLINE_REPO_DIR
		return 0
	fi

	OFFLINE_SOURCE="$offline_dir"
	if ((DRY_RUN)); then
		log "dry-run: would assemble offline repo at $offline_dir"
		printf '[dry-run] copy %s/*.pkg.tar.zst{,.sig} -> %s and repo-add (unsigned, for resolution)\n' "$PUBLISH_DIR" "$offline_dir"
		printf '[dry-run] build pinned AUR packages (paru-bin, wifitui-bin) and sign them -> %s\n' "$offline_dir"
		printf '[dry-run] pacman -Sy --dbpath %q --cachedir %q --config %q\n' "$closure_db" "$closure_cache" "$closure_conf"
		printf '[dry-run] pacman -Syw %s %s\n' "${CLOSURE_REQUIRED[*]}" "${CLOSURE_OPTIONAL[*]}"
		printf '[dry-run] repo-add %s a.db.tar.gz <all packages in %s>\n' \
			"$( ((INSECURE)) && echo '(unsigned)' || echo "--sign --key $SIGN_KEY" )" "$offline_dir"
		return 0
	fi

	require_cmds pacman repo-add
	[[ -r $MIRRORLIST ]] || die "mirrorlist not readable: $MIRRORLIST (needed to resolve Arch core/extra closure)"
	compgen -G "$PUBLISH_DIR/*.pkg.tar.zst" >/dev/null || die "no built packages in $PUBLISH_DIR"
	mkdir -p -- "$offline_dir" "$closure_db" "$closure_cache"
	local built_pkg base
	for built_pkg in "$PUBLISH_DIR"/*.pkg.tar.zst; do
		[[ -f $built_pkg ]] || continue
		base=${built_pkg##*/}
		# Debug packages are never installed by the target or live closure.
		[[ $base == *-debug-*.pkg.tar.zst ]] && continue
		cp -f -- "$built_pkg" "$offline_dir/$base"
		if [[ -f "${built_pkg}.sig" ]]; then cp -f -- "${built_pkg}.sig" "$offline_dir/${base}.sig"; fi
	done
	build_aur_packages "$offline_dir"
	if ((!INSECURE)); then
		for sig in "$offline_dir"/*.pkg.tar.zst; do
			[[ -f "${sig}.sig" ]] || die "built package has no signature: ${sig}.sig (rebuild the repo with A_SIGN_KEY)"
		done
		# The live keyring is populated from the a-keyring package; a
		# placeholder build (no public key) would make the signed live repo
		# unverifiable at boot.
		require_cmds bsdtar
		local keyring_pkg
		keyring_pkg=$(compgen -G "$offline_dir/a-keyring-*.pkg.tar.zst" | head -n1 || true)
		[[ -n $keyring_pkg ]] || die "a-keyring package missing from $offline_dir"
		grep -qx 'usr/share/pacman/keyrings/a.gpg' < <(bsdtar -tf "$keyring_pkg") ||
			die "a-keyring has no public key (placeholder build); rebuild the repo with A_SIGN_KEY or A_PUBKEY_FILE"
	fi

	# Initial unsigned DB so pacman can resolve our own packages as targets.
	(
		cd "$offline_dir"
		repo-add --nocolor a.db.tar.gz ./*.pkg.tar.zst
	) >/dev/null

	cat >"$closure_conf" <<EOF
[options]
Architecture = auto
SigLevel = Required DatabaseOptional

[a]
# The closure-resolution repo is local and still has an unsigned initial DB;
# package signatures are checked again when the live environment imports the
# final signed offline repo (keyring from a-keyring).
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
		if [[ $base == *-debug-*.pkg.tar.zst || $base == *-debug-*.pkg.tar.zst.sig ]]; then
			continue
		fi
		if [[ ! -e "$offline_dir/$base" ]]; then
			cp -f -- "$f" "$offline_dir/$base"
			((copied += 1))
		fi
	done
	log "closure added $copied cached files; offline repo now has $(find "$offline_dir" -maxdepth 1 -name '*.pkg.tar.zst' | wc -l | tr -d '[:space:]') packages"

	# Prebuilt Broadcom wl module (built in-repo against the exact closure
	# kernel) so Broadcom targets do not need the DKMS toolchain.
	build_broadcom_module "$offline_dir" "$closure_conf" "$closure_db" "$closure_cache" "$closure_log"

	# Final database (signed unless --insecure).
	rm -f -- "$offline_dir"/a.db* "$offline_dir"/a.files* "$offline_dir"/a.db.tar.gz.old
	local db_args=(--nocolor)
	if ((!INSECURE)); then
		db_args+=(--sign --key "$SIGN_KEY")
	fi
	(
		cd "$offline_dir"
		repo-add "${db_args[@]}" a.db.tar.gz ./*.pkg.tar.zst
	) >/dev/null
	if ((!INSECURE)); then
		[[ -f "$offline_dir/a.db.tar.gz.sig" ]] ||
			die "repo-add did not sign the offline repository (check A_SIGN_KEY / gpg-agent)"
		[[ -f "$offline_dir/a.db.sig" ]] || ln -sf a.db.tar.gz.sig "$offline_dir/a.db.sig"
		[[ -f "$offline_dir/a.files.tar.gz" ]] || die "repo-add did not produce a.files.tar.gz"
		if [[ ! -f "$offline_dir/a.files.tar.gz.sig" ]]; then
			gpg --batch --yes --no-armor --local-user "$SIGN_KEY" --detach-sign \
				--output "$offline_dir/a.files.tar.gz.sig" "$offline_dir/a.files.tar.gz" ||
				die "failed to sign offline a.files.tar.gz"
		fi
		[[ -f "$offline_dir/a.files.sig" ]] || ln -sf a.files.tar.gz.sig "$offline_dir/a.files.sig"
		# Verify that the signed offline DB/files and built packages really
		# match the keyring that will be installed by a-keyring in the live
		# environment (catches a stale/mismatched signing key).
		local offline_keyring="$WORK_DIR/offline-a.gpg"
		keyring_pkg=$(compgen -G "$offline_dir/a-keyring-*.pkg.tar.zst" | head -n1 || true)
		[[ -n $keyring_pkg ]] || die "a-keyring package missing from $offline_dir"
		extract_keyring_from_pkg "$keyring_pkg" "$offline_keyring" ||
			die "could not extract a.gpg from $keyring_pkg"
		verify_offline_repo "$offline_dir" "$offline_keyring" ||
			die "offline repository signature verification failed under its embedded a-keyring (check A_SIGN_KEY/A_PUBKEY_FILE)"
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
		printf '[dry-run] copy offline repo %s -> %s/airootfs/usr/share/a/repo/%s\n' "$OFFLINE_SOURCE" "$PROFILE" "$ARCH"
		printf '[dry-run] write %s/airootfs/etc/a/release.conf (A_ONLINE_REPO_URL=%s)\n' "$PROFILE" "$ONLINE_REPO_URL"
		printf '[dry-run] install mirrorlist %s -> %s/airootfs/etc/pacman.d/mirrorlist\n' "$MIRRORLIST" "$PROFILE"
		printf '[dry-run] sed iso_version="%s" in %s/profiledef.sh\n' "$ISO_VERSION" "$PROFILE"
		if ((INSECURE)); then
			printf '[dry-run] relax SigLevel to Optional TrustAll in live airootfs pacman configs\n'
		fi
		return 0
	fi

	cp -a -- "$DISTRO_DIR/iso/." "$PROFILE/"

	# Bake the build host's working Arch mirrorlist into the live image. The
	# profile ships no mirrorlist; without this the live/target copy is the
	# all-commented pacman-mirrorlist default and post-install `pacman -Sy`
	# fails with "no servers configured for repository".
	if [[ -r $MIRRORLIST ]]; then
		install -D -m644 -- "$MIRRORLIST" "$PROFILE/airootfs/etc/pacman.d/mirrorlist"
	fi

	# Offline repository baked into the live squashfs. The live pacman config
	# reaches it through /run/a-repo -> /usr/share/a/repo.
	local live_repo="$PROFILE/airootfs/usr/share/a/repo/$ARCH"
	rm -rf -- "$PROFILE/airootfs/usr/share/a/repo"
	mkdir -p -- "$live_repo"
	cp -a -- "$OFFLINE_SOURCE/." "$live_repo/"
	compgen -G "$live_repo/*.pkg.tar.zst" >/dev/null || die "offline repo is empty: $live_repo"

	# mkarchiso resolves build-time `file://` repo URLs on the build host
	# (pacman -r does not chroot local file paths), so point the profile's
	# build-time pacman.conf at the staged host copy of the offline repo.
	# The live environment's /etc/pacman.conf still uses /run/a-repo.
	live_repo_url="file://${live_repo}"
	sed -i -E "s|^Server = file:///usr/share/a/repo/\\\$arch\$|Server = ${live_repo_url}|" "$PROFILE/pacman.conf"

	# Release settings for the installer.
	mkdir -p -- "$PROFILE/airootfs/etc/a"
	cat >"$PROFILE/airootfs/etc/a/release.conf" <<EOF
# Written by distro/ci/build-iso.sh at image build time.
A_ONLINE_REPO_URL=$ONLINE_REPO_URL
EOF

	# Bake the ISO version into the copied profiledef (survives sudo env reset).
	sed -i -E "s|^iso_version=.*|iso_version=\"${ISO_VERSION}\"|" "$PROFILE/profiledef.sh"

	if ((INSECURE)); then
		sed -i -E 's|^SigLevel[[:space:]]*=.*|SigLevel = Optional TrustAll|' \
			"$PROFILE/airootfs/etc/pacman.conf" \
			"$PROFILE/airootfs/etc/pacman.d/a.conf"
	fi
}

stage_profile

# --- 4. mkarchiso ----------------------------------------------------------------
if ((DRY_RUN)); then
	printf '[dry-run] mkarchiso -v -w %q -o %q %q\n' "$WORK_DIR/mkarchiso" "$ISO_OUT_DIR" "$PROFILE"
	printf '[dry-run] expected output: %s/a-%s-%s.iso\n' "$ISO_OUT_DIR" "$ISO_VERSION" "$ARCH"
	log "dry-run complete; nothing was built"
	exit 0
fi

require_cmds mkarchiso xorriso
if ((EUID != 0)) && ! have sudo; then
	die "mkarchiso must run as root and sudo is not available"
fi

# mkarchiso installs packages through the system pacman cache. A previous
# build with the same version but different package content would leave
# stale packages there, which pacman then rejects as corrupted checksums.
# Drop our own packages and the bundled AUR packages so they are fetched
# fresh from the staged offline repository.
while IFS= read -r cache_dir; do
	[[ -n $cache_dir ]] || continue
	run_root sh -c '
		set -u
		for pat in "a-*.pkg.tar.zst" "paru-bin-*.pkg.tar.zst" "wifitui-bin-*.pkg.tar.zst"; do
			rm -f -- "$1"/$pat "$1"/$pat.sig
		done
	' sh "$cache_dir" || true
done < <(pacman-conf --config "$PROFILE/pacman.conf" CacheDir 2>/dev/null || printf '%s\n' /var/cache/pacman/pkg)

log "running mkarchiso (root required; this takes a while)"
run_root mkarchiso -v -w "$WORK_DIR/mkarchiso" -o "$ISO_OUT_DIR" "$PROFILE"

ISO_PATH="$ISO_OUT_DIR/a-${ISO_VERSION}-${ARCH}.iso"
[[ -f $ISO_PATH ]] || die "mkarchiso finished but $ISO_PATH was not produced"
(
	cd "$ISO_OUT_DIR"
	sha256sum "$(basename -- "$ISO_PATH")" >"$(basename -- "$ISO_PATH").sha256"
)
log "built ISO: $ISO_PATH ($(du -h -- "$ISO_PATH" | cut -f1))"
log "checksum:  $ISO_PATH.sha256"
log "test with: $SCRIPT_DIR/test-iso-qemu.sh --iso $ISO_PATH"
