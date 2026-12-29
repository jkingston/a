#!/usr/bin/env bash
# build-repo.sh — build the a packages and publish a pacman repository.
#
# Pipeline:
#   1. stage each package's source tarball from the monorepo working tree
#      (uncommitted changes included; no git history required)
#   2. build with a clean devtools chroot when `pkgctl` is available
#      (--mode chroot), otherwise with local `makepkg --nodeps` (--mode local)
#   3. optional namcap report
#   4. assemble $OUT/repo/$arch, repo-add [--sign], publish public key
#
# Signing: A_SIGN_KEY (or GPGKEY) selects the GnuPG key for
# `repo-add --sign --key`. Without it the repository is built UNSIGNED with a
# warning (pass --require-sign to make that an error, as CI should).
#
# Local mode requires makepkg (base-devel) and the packages' makedepends to be
# installed on the host; dependency resolution is skipped because a packages
# depend on each other (a -> a-base -> a-themes) and are not in the official
# repos. Prefer --mode chroot on an Arch build host.

set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

REPO_ROOT=$(cd -- "$SCRIPT_DIR/../.." && pwd -P)
DISTRO_DIR="$REPO_ROOT/distro"

PKGVER=${A_PKGVER:-${DISTRO_PKGVER:-0.1.0}}
PKGREL=${A_PKGREL:-${DISTRO_PKGREL:-1}}
OUT_DIR=${A_OUT:-${DISTRO_OUT:-$SCRIPT_DIR/out}}
ARCH=${A_ARCH:-${DISTRO_ARCH:-x86_64}}
MODE=${A_BUILD_MODE:-${DISTRO_BUILD_MODE:-auto}}
SIGN_KEY=${A_SIGN_KEY:-${DISTRO_SIGN_KEY:-${GPGKEY:-}}}
PUBKEY_FILE=${A_PUBKEY_FILE:-${DISTRO_PUBKEY_FILE:-}}
KEY_FINGERPRINT=${A_KEY_FINGERPRINT:-${DISTRO_KEY_FINGERPRINT:-}}
REVOKED_FILE=${A_REVOKED_FILE:-${DISTRO_REVOKED_FILE:-}}
DRY_RUN=${DRY_RUN:-0}
INSECURE=0
REQUIRE_SIGN=0
KEEP_WORK=0
RUN_NAMCAP=1

ALL_PACKAGES=(a-keyring a a-base a-themes a-meta)
PACKAGES=("${ALL_PACKAGES[@]}")

usage() {
	cat <<'EOF'
Usage: build-repo.sh [options]

Builds the a packages in dependency order and publishes a pacman
repository under <out>/repo/<arch>/ (database name: a).

Options:
  --version VER        package version (default: $A_PKGVER or 0.1.0)
  --pkgrel N           package release number (default: $A_PKGREL or 1)
  --out DIR            output root (default: $A_OUT or distro/ci/out)
  --arch ARCH          target architecture (default: $A_ARCH or x86_64)
  --mode MODE          auto | chroot | local   (default: $A_BUILD_MODE or auto)
                         auto: chroot via pkgctl when available, else local
  --only LIST          comma-separated subset of packages to build
  --sign-key KEYID     GnuPG key for repo-add --sign (default: $A_SIGN_KEY / $GPGKEY)
  --pubkey FILE        public key to stage in a-keyring (default: $A_PUBKEY_FILE
                       or distro/ci/keys/a-pubkey.asc)
  --fingerprint FPR    expected primary key fingerprint (default: $A_KEY_FINGERPRINT)
  --require-sign       fail when no signing key is available
  --insecure           build an unsigned repo even if a signing key is configured
  --no-namcap          skip the namcap report
  --keep-work          keep the temporary staging/build directory
  --dry-run            print the commands without building anything
  -h, --help           show this help

Environment: A_PKGVER, A_PKGREL, A_OUT, A_ARCH,
A_BUILD_MODE, A_SIGN_KEY, A_PUBKEY_FILE,
A_KEY_FINGERPRINT, A_REVOKED_FILE, A_USE_CHROOT, PKGCTL_BUILD_ARGS, DRY_RUN.

Outputs:
  <out>/repo/<arch>/a.db.tar.gz (+ .sig when signed, a.files*)
  <out>/repo/<arch>/*.pkg.tar.zst (+ .sig when signed)
  <out>/repo/a-pubkey.asc               (when a public key is known)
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
		PKGVER=$2
		shift 2
		;;
	--pkgrel)
		(($# >= 2)) || die "--pkgrel requires a value"
		PKGREL=$2
		shift 2
		;;
	--out)
		(($# >= 2)) || die "--out requires a value"
		OUT_DIR=$2
		shift 2
		;;
	--arch)
		(($# >= 2)) || die "--arch requires a value"
		ARCH=$2
		shift 2
		;;
	--mode)
		(($# >= 2)) || die "--mode requires a value"
		MODE=$2
		shift 2
		;;
	--only)
		(($# >= 2)) || die "--only requires a package list"
		IFS=',' read -r -a requested <<<"$2"
		PACKAGES=()
		for pkg in "${ALL_PACKAGES[@]}"; do
			for want in "${requested[@]}"; do
				[[ $pkg == "$want" ]] && PACKAGES+=("$pkg")
			done
		done
		((${#PACKAGES[@]} > 0)) || die "--only matched no packages (known: ${ALL_PACKAGES[*]})"
		shift 2
		;;
	--sign-key)
		(($# >= 2)) || die "--sign-key requires a value"
		SIGN_KEY=$2
		shift 2
		;;
	--pubkey)
		(($# >= 2)) || die "--pubkey requires a value"
		PUBKEY_FILE=$2
		shift 2
		;;
	--fingerprint)
		(($# >= 2)) || die "--fingerprint requires a value"
		KEY_FINGERPRINT=$2
		shift 2
		;;
	--require-sign)
		REQUIRE_SIGN=1
		shift
		;;
	--insecure)
		INSECURE=1
		shift
		;;
	--no-namcap)
		RUN_NAMCAP=0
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

[[ $PKGVER =~ ^[0-9][0-9A-Za-z._+]*$ ]] || die "invalid version '$PKGVER' (no hyphens/whitespace; e.g. 0.1.0)"
[[ $PKGREL =~ ^[1-9][0-9]*$ ]] || die "invalid pkgrel '$PKGREL' (positive integer)"
[[ $ARCH =~ ^[a-z0-9_]+$ ]] || die "invalid architecture '$ARCH'"
case $MODE in
auto | chroot | local) ;;
*) die "invalid --mode '$MODE' (auto, chroot or local)" ;;
esac

if ((INSECURE)); then
	SIGN_KEY=
fi
if ((REQUIRE_SIGN)) && [[ -z $SIGN_KEY ]]; then
	die "--require-sign given but no signing key (set A_SIGN_KEY or pass --sign-key)"
fi

if [[ $MODE == auto ]]; then
	if [[ ${A_USE_CHROOT:-${DISTRO_USE_CHROOT:-1}} != 0 ]] && have pkgctl; then
		MODE=chroot
	else
		MODE=local
	fi
fi

if [[ $MODE == chroot ]]; then
	require_cmds pkgctl
	log "build mode: chroot (pkgctl); the clean chroot needs network repos for makedepends"
else
	require_cmds makepkg tar sed
	if ! ((DRY_RUN)) && ((EUID == 0)); then
		die "makepkg refuses to run as root; run as an unprivileged user or use --mode chroot"
	fi
	log "build mode: local (makepkg --nodeps); host must provide makedepends (zig, mise, ncurses, gnupg, fakeroot)"
fi
if [[ -n $SIGN_KEY ]]; then
	require_cmds repo-add gpg
else
	warn "no signing key configured (A_SIGN_KEY / --sign-key); repository database will be UNSIGNED"
fi
if ! have namcap && ((RUN_NAMCAP)); then
	warn "namcap not installed; skipping package lint report (install namcap / pacman-contrib)"
	RUN_NAMCAP=0
fi

# --- paths -----------------------------------------------------------------
mkdir -p -- "$OUT_DIR"
OUT_DIR=$(cd -- "$OUT_DIR" && pwd -P)
safe_abs_dir "$OUT_DIR" || die "refusing to use unsafe output directory '$OUT_DIR'"
REPO_DIR="$OUT_DIR/repo"
PUBLISH_DIR="$REPO_DIR/$ARCH"
ARTIFACTS_DIR="$OUT_DIR/artifacts/$ARCH"

WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/a-repo.XXXXXX")
cleanup() {
	if ((KEEP_WORK)); then
		log "keeping work directory: $WORK_DIR"
	else
		rm -rf -- "$WORK_DIR"
	fi
}
trap cleanup EXIT

# --- public key / fingerprint ------------------------------------------------
if [[ -n $REVOKED_FILE ]]; then
	[[ -r $REVOKED_FILE ]] || die "revoked fingerprints file not readable: $REVOKED_FILE"
fi
work_pubkey=
if [[ -n $PUBKEY_FILE ]]; then
	[[ -r $PUBKEY_FILE ]] || die "public key file not readable: $PUBKEY_FILE"
	work_pubkey=$PUBKEY_FILE
elif [[ -n $SIGN_KEY ]] && have gpg &&
	gpg --batch --yes --armor --export "$SIGN_KEY" >"$WORK_DIR/a-pubkey.asc" 2>/dev/null &&
	[[ -s "$WORK_DIR/a-pubkey.asc" ]]; then
	# An explicit signing key wins over a possibly-stale checked-in key file.
	work_pubkey="$WORK_DIR/a-pubkey.asc"
	log "exported public key for '$SIGN_KEY' from local GnuPG keyring"
elif [[ -r "$DISTRO_DIR/ci/keys/a-pubkey.asc" ]]; then
	work_pubkey="$DISTRO_DIR/ci/keys/a-pubkey.asc"
elif [[ -n $SIGN_KEY ]]; then
	warn "could not export a public key for '$SIGN_KEY' and no ci/keys/a-pubkey.asc is present; a-keyring will be a placeholder"
fi
if [[ -n $work_pubkey ]] && have gpg; then
	derived=$(
		gpg --batch --with-colons --show-keys "$work_pubkey" 2>/dev/null |
			awk -F: '$1 == "fpr" { print $10; exit }'
	) || derived=
	if [[ -z $KEY_FINGERPRINT ]]; then
		KEY_FINGERPRINT=$derived
	elif [[ -n $derived && $derived != "$KEY_FINGERPRINT" ]]; then
		die "public key fingerprint $derived does not match expected $KEY_FINGERPRINT"
	fi
fi
if [[ -n $SIGN_KEY && -n $work_pubkey ]] && have gpg; then
	signer_primary=$(
		gpg --batch --with-colons --list-keys "$SIGN_KEY" 2>/dev/null |
			awk -F: '$1 == "fpr" { print $10; exit }'
	) || signer_primary=
	pubkey_primary=$(
		gpg --batch --with-colons --show-keys "$work_pubkey" 2>/dev/null |
			awk -F: '$1 == "fpr" { print $10; exit }'
	) || pubkey_primary=
	if [[ -z $signer_primary || -z $pubkey_primary ]]; then
		die "cannot resolve signing key '$SIGN_KEY' or public key '$work_pubkey' in GnuPG"
	elif [[ $signer_primary != "$pubkey_primary" ]]; then
		die "public key (primary $pubkey_primary) does not match signing key '$SIGN_KEY' (primary $signer_primary)"
	fi
fi
if [[ -z $work_pubkey ]]; then
	warn "no public key available (set A_PUBKEY_FILE, place distro/ci/keys/a-pubkey.asc, or configure A_SIGN_KEY)"
fi

# --- staging ----------------------------------------------------------------
# Stage <pkg> into $WORK_DIR/stage/<pkg>: PKGBUILD, *.install and a generated
# <pkg>-<ver>.tar.gz whose content layout is described in each PKGBUILD.
stage_package() {
	local pkg=$1
	local pkg_src="$DISTRO_DIR/packages/$pkg"
	local stage="$WORK_DIR/stage/$pkg"
	local tarroot="$WORK_DIR/tarroot/${pkg}-${PKGVER}"
	local tarball="${pkg}-${PKGVER}.tar.gz"
	local f base

	[[ -f "$pkg_src/PKGBUILD" ]] || die "missing $pkg_src/PKGBUILD"
	rm -rf -- "$stage" "$tarroot"
	mkdir -p -- "$stage"

	cp -- "$pkg_src/PKGBUILD" "$stage/PKGBUILD"
	# Bake the resolved version into the staged copy (literal defaults keep
	# makepkg/pkgctl version parsing simple and work in clean chroots).
	sed -i -E \
		-e "s/A_PKGVER:-[^}]*/A_PKGVER:-${PKGVER}/" \
		-e "s/A_PKGREL:-[^}]*/A_PKGREL:-${PKGREL}/" \
		"$stage/PKGBUILD"
	for f in "$pkg_src"/*.install; do
		[[ -e $f ]] && cp -- "$f" "$stage/"
	done

	if [[ $pkg == a-meta ]]; then
		# Metadata-only package: valid empty source tree, no payload.
		mkdir -p -- "$tarroot"
	else
		mkdir -p -- "$tarroot/packaging"
		for f in "$pkg_src"/*; do
			[[ -e $f ]] || continue
			base=${f##*/}
			[[ $base == PKGBUILD || $base == *.install ]] && continue
			cp -a -- "$f" "$tarroot/packaging/"
		done

		case $pkg in
		a-keyring)
			cp -- "$tarroot/packaging/README" "$tarroot/README"
			if [[ -n $work_pubkey ]]; then
				cp -- "$work_pubkey" "$tarroot/a-pubkey.asc"
			fi
			if [[ -n $REVOKED_FILE ]]; then
				cp -- "$REVOKED_FILE" "$tarroot/a-revoked"
			fi
			;;
		a)
			# Monorepo build inputs (see build.zig / mise.toml at the repo root).
			for f in build.zig build.zig.zon mise.toml src docs README.md; do
				[[ -e "$REPO_ROOT/$f" ]] && cp -a -- "$REPO_ROOT/$f" "$tarroot/$f"
			done
			for f in "$REPO_ROOT"/LICENSE*; do
				[[ -e $f ]] && cp -a -- "$f" "$tarroot/"
			done
			;;
		a-base)
			cp -a -- "$DISTRO_DIR/system" "$tarroot/system"
			;;
		a-themes)
			if [[ -d "$DISTRO_DIR/themes" ]]; then
				cp -a -- "$DISTRO_DIR/themes" "$tarroot/themes"
			fi
			if [[ -d "$DISTRO_DIR/appearance" ]]; then
				mkdir -p -- "$tarroot/appearance"
				tar -C "$DISTRO_DIR/appearance" \
					--exclude=zig-out --exclude=.zig-cache --exclude=zig-cache \
					-cf - . | tar -C "$tarroot/appearance" -xf -
			fi
			# mise-pinned Zig fallback (same as the `a` package).
			[[ -e "$REPO_ROOT/mise.toml" ]] && cp -a -- "$REPO_ROOT/mise.toml" "$tarroot/mise.toml"
			;;
		*)
			die "no staging rule for package '$pkg'"
			;;
		esac
	fi

	COPYFILE_DISABLE=1 tar -C "$WORK_DIR/tarroot" -czf "$stage/$tarball" "${pkg}-${PKGVER}"
}

# --- build loop ---------------------------------------------------------------
reset_dir "$ARTIFACTS_DIR"
chroot_install_files=()

log "version ${PKGVER}-${PKGREL}, arch ${ARCH}, packages: ${PACKAGES[*]}"
if ((DRY_RUN)); then
	log "dry-run: no packages will be built or published"
	for pkg in "${PACKAGES[@]}"; do
		printf '[dry-run] stage %s -> tar %s-%s.tar.gz\n' "$pkg" "$pkg" "$PKGVER"
		if [[ $MODE == chroot ]]; then
			printf '[dry-run] (cd <stage>/%s && pkgctl build --clean --nocheck --arch %s' "$pkg" "$ARCH"
			for f in "${chroot_install_files[@]}"; do printf ' -I %q' "$f"; done
			printf ')\n'
		else
			printf '[dry-run] (cd <stage>/%s && makepkg --force --cleanbuild --nodeps --noconfirm --nocolor)\n' "$pkg"
		fi
	done
	printf '[dry-run] publish -> %s\n' "$PUBLISH_DIR"
	if [[ -n $SIGN_KEY ]]; then
		printf '[dry-run] gpg --batch --yes --no-armor --local-user %q --detach-sign --output <pkg>.sig <pkg>\n' "$SIGN_KEY"
		printf '[dry-run] (cd %q && repo-add --nocolor --sign --key %q a.db.tar.gz *.pkg.tar.zst)\n' "$PUBLISH_DIR" "$SIGN_KEY"
	else
		printf '[dry-run] (cd %q && repo-add --nocolor a.db.tar.gz *.pkg.tar.zst)\n' "$PUBLISH_DIR"
	fi
	if [[ -n $work_pubkey ]]; then
		printf '[dry-run] copy %s -> %s/a-pubkey.asc\n' "$work_pubkey" "$REPO_DIR"
	fi
	exit 0
fi

for pkg in "${PACKAGES[@]}"; do
	log "staging $pkg"
	stage_package "$pkg"
	stage="$WORK_DIR/stage/$pkg"

	if [[ $MODE == chroot ]]; then
		args=(build --clean --nocheck --arch "$ARCH")
		for f in "${chroot_install_files[@]}"; do
			args+=(-I "$f")
		done
		log "building $pkg in clean chroot (pkgctl ${args[*]})"
		(
			cd "$stage"
			# shellcheck disable=SC2086
			pkgctl "${args[@]}" ${PKGCTL_BUILD_ARGS:-}
		) || die "pkgctl build failed for $pkg (chroot needs network repos for makedepends; for local iteration use --mode local)"
	else
		log "building $pkg with local makepkg (--nodeps)"
		(
			cd "$stage"
			A_PKGVER="$PKGVER" A_PKGREL="$PKGREL" PKGEXT=.pkg.tar.zst \
				makepkg --force --cleanbuild --nodeps --noconfirm --nocolor
		) || die "makepkg failed for $pkg (are makedepends and runtime deps installed?)"
	fi

	mapfile -t built < <(find "$stage" -maxdepth 1 -type f -name '*.pkg.tar.zst' | LC_ALL=C sort)
	((${#built[@]} > 0)) || die "no package file produced for $pkg"
	cp -f -- "${built[@]}" "$ARTIFACTS_DIR/"

	if ((RUN_NAMCAP)) && have namcap; then
		log "namcap report for $pkg (informational)"
		{
			namcap "$stage/PKGBUILD" || true
			for f in "${built[@]}"; do namcap "$f" || true; done
		} | sed "s/^/  namcap[$pkg]: /" >&2
	fi

	if [[ $MODE == chroot ]]; then
		chroot_install_files+=("${built[0]}")
	fi
	log "built $pkg: $(printf '%s ' "${built[@]##*/}")"
done

# --- publish -----------------------------------------------------------------
shopt -s nullglob
built_pkgs=("$ARTIFACTS_DIR"/*.pkg.tar.zst)
shopt -u nullglob
((${#built_pkgs[@]} > 0)) || die "no packages were built"

# Detached package signatures: pacman's SigLevel = Required DatabaseOptional
# (used by the live/target a.conf) verifies both the database and each
# package, so sign every built package when a signing key is configured.
if [[ -n $SIGN_KEY ]]; then
	log "signing package files with ${KEY_FINGERPRINT:-$SIGN_KEY}"
	for f in "${built_pkgs[@]}"; do
		rm -f -- "${f}.sig"
		gpg --batch --yes --no-armor --local-user "$SIGN_KEY" --detach-sign \
			--output "${f}.sig" "$f" ||
			die "failed to sign package $(basename -- "$f")"
	done
fi

reset_dir "$PUBLISH_DIR"
cp -f -- "${built_pkgs[@]}" "$PUBLISH_DIR/"
if [[ -n $SIGN_KEY ]]; then
	for f in "${built_pkgs[@]}"; do
		cp -f -- "${f}.sig" "$PUBLISH_DIR/"
	done
fi

repo_add_args=(--nocolor)
if [[ -n $SIGN_KEY ]]; then
	repo_add_args+=(--sign --key "$SIGN_KEY")
fi
log "creating repository database a.db.tar.gz"
(
	cd "$PUBLISH_DIR"
	repo-add "${repo_add_args[@]}" a.db.tar.gz ./*.pkg.tar.zst
)

[[ -e "$PUBLISH_DIR/a.db" || -L "$PUBLISH_DIR/a.db" ]] || ln -sf a.db.tar.gz "$PUBLISH_DIR/a.db"
[[ -e "$PUBLISH_DIR/a.files" || -L "$PUBLISH_DIR/a.files" ]] || ln -sf a.files.tar.gz "$PUBLISH_DIR/a.files"
if [[ -n $SIGN_KEY ]]; then
	[[ -f "$PUBLISH_DIR/a.db.tar.gz.sig" ]] ||
		die "repo-add did not produce a.db.tar.gz.sig (check the GnuPG key and pinentry)"
	[[ -e "$PUBLISH_DIR/a.db.sig" || -L "$PUBLISH_DIR/a.db.sig" ]] || ln -sf a.db.tar.gz.sig "$PUBLISH_DIR/a.db.sig"
	[[ -f "$PUBLISH_DIR/a.files.tar.gz" ]] || die "repo-add did not produce a.files.tar.gz"
	if [[ ! -f "$PUBLISH_DIR/a.files.tar.gz.sig" ]]; then
		gpg --batch --yes --no-armor --local-user "$SIGN_KEY" --detach-sign \
			--output "$PUBLISH_DIR/a.files.tar.gz.sig" "$PUBLISH_DIR/a.files.tar.gz" ||
			die "failed to sign a.files.tar.gz"
	fi
	[[ -e "$PUBLISH_DIR/a.files.sig" || -L "$PUBLISH_DIR/a.files.sig" ]] || ln -sf a.files.tar.gz.sig "$PUBLISH_DIR/a.files.sig"
	for f in "$PUBLISH_DIR"/*.pkg.tar.zst; do
		[[ -f "${f}.sig" ]] || die "missing package signature: ${f}.sig"
	done
else
	rm -f -- "$PUBLISH_DIR/a.db.tar.gz.sig" "$PUBLISH_DIR/a.db.sig" \
		"$PUBLISH_DIR/a.files.tar.gz.sig" "$PUBLISH_DIR/a.files.sig"
fi

if [[ -n $work_pubkey ]]; then
	cp -f -- "$work_pubkey" "$REPO_DIR/a-pubkey.asc"
fi

log "published repository: $PUBLISH_DIR"
log "packages: $(printf '%s ' "${built_pkgs[@]##*/}")"
if [[ -n $SIGN_KEY ]]; then
	log "database signed with key: ${KEY_FINGERPRINT:-$SIGN_KEY}"
else
	warn "published repository is UNSIGNED (development only)"
fi
if [[ -n $KEY_FINGERPRINT ]]; then
	log "public key fingerprint: $KEY_FINGERPRINT"
fi
