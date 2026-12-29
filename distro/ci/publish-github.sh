#!/usr/bin/env bash
# publish-github.sh — publish the signed [a] package repository to GitHub Releases.
#
# The release is created as a draft, assets are uploaded in a safe order
# (packages + signatures, files database, package database, public key), and
# only then is the draft published so /releases/latest/download flips
# atomically to a complete asset set. ISOs are local build artifacts and are
# never uploaded.
#
# Asset layout in the release (flat, served directly under
# https://github.com/OWNER/REPO/releases/latest/download):
#   a-*.pkg.tar.zst (+ .sig)   packages and detached signatures
#   a.files, a.files.tar.gz (+ .sig)  files database (materialized regular files)
#   a.db, a.db.tar.gz (+ .sig)        package database (uploaded last)
#   a-pubkey.asc               repository public key
#
# GitHub release assets are limited to 2 GiB per file.

set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

REPO=
TAG=
RELEASE_DIR="$SCRIPT_DIR/out/repo/x86_64"
NOTES_FILE=
PUBKEY_FILE=
DRY_RUN=0
RESUME=0
CARRY_PREV=0

usage() {
	cat <<'EOF'
Usage: publish-github.sh --repo OWNER/REPO --tag TAG [options]

Builds and publishes a GitHub Release containing the signed [a] package
repository, using the gh CLI. The release is created as a draft, assets are
uploaded packages -> files DB -> package DB -> public key, and the draft is
published only after every upload succeeds.

Required:
  --repo OWNER/REPO    GitHub repository that owns the release (no default)
  --tag TAG            Release tag / version (e.g. v0.1.0)

Options:
  --dir RELEASE_DIR    Directory containing the built repository
                       (default: distro/ci/out/repo/x86_64). a-pubkey.asc is
                       looked up in RELEASE_DIR, its parent (where build-repo.sh
                       writes it), or via --pubkey.
  --pubkey FILE        Explicit path to a-pubkey.asc
  --notes-file FILE    Release notes file (default: a short generated note)
  --carry-prev         Best-effort: download packages + signatures from the
                       most recent published (non-draft) release and upload
                       them too, so clients holding an old database do not 404
                       after /latest/download flips. Existing files win; ISOs
                       are never downloaded.
  --resume             If the tag already exists as a draft, upload missing
                       assets (with --clobber) and publish it. A published
                       release is never modified.
  --dry-run            Print the planned gh commands/assets; make no changes
                       and do not invoke gh.
  -h, --help           Show this help

Required assets in RELEASE_DIR:
  a-*.pkg.tar.zst and matching .sig files
  a.db, a.db.tar.gz, a.db.sig, a.db.tar.gz.sig
  a.files, a.files.tar.gz, a.files.sig, a.files.tar.gz.sig
  a-pubkey.asc (in RELEASE_DIR, parent dir, or --pubkey)

Symlinked aliases (a.db, a.files and their .sig files) are materialized into
regular files in a temporary staging directory before upload. Any *.iso or
*.iso.sha256 files in RELEASE_DIR are ignored with a warning and never uploaded.

Examples:
  bash distro/ci/publish-github.sh --repo jkingston/a --tag v0.1.0
  bash distro/ci/publish-github.sh --repo jkingston/a --tag v0.1.0 --dry-run
  bash distro/ci/publish-github.sh --repo jkingston/a --tag v0.1.0 --carry-prev
EOF
}

while (($#)); do
	case $1 in
	-h | --help)
		usage
		exit 0
		;;
	--repo)
		(($# >= 2)) || die "--repo requires a value"
		REPO=$2
		shift 2
		;;
	--tag)
		(($# >= 2)) || die "--tag requires a value"
		TAG=$2
		shift 2
		;;
	--dir)
		(($# >= 2)) || die "--dir requires a value"
		RELEASE_DIR=$2
		shift 2
		;;
	--pubkey)
		(($# >= 2)) || die "--pubkey requires a value"
		PUBKEY_FILE=$2
		shift 2
		;;
	--notes-file)
		(($# >= 2)) || die "--notes-file requires a value"
		NOTES_FILE=$2
		shift 2
		;;
	--carry-prev)
		CARRY_PREV=1
		shift
		;;
	--resume)
		RESUME=1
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

[[ -n $REPO ]] || die "--repo OWNER/REPO is required (e.g. --repo jkingston/a)"
[[ -n $TAG ]] || die "--tag TAG is required (e.g. --tag v0.1.0)"
[[ $REPO =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] ||
	die "invalid --repo '$REPO' (expected OWNER/REPO)"
[[ $TAG =~ ^[A-Za-z0-9._+-]+$ ]] ||
	die "invalid --tag '$TAG' (letters, digits, '.', '_', '+', '-' only)"
[[ -d $RELEASE_DIR ]] || die "release directory not found: $RELEASE_DIR"
RELEASE_DIR=$(cd -- "$RELEASE_DIR" && pwd -P)
if [[ -n $NOTES_FILE ]]; then
	[[ -r $NOTES_FILE ]] || die "notes file not readable: $NOTES_FILE"
fi

# Locate the public key: explicit flag, release dir, or parent build output.
if [[ -n $PUBKEY_FILE ]]; then
	[[ -r $PUBKEY_FILE ]] || die "public key not readable: $PUBKEY_FILE"
else
	for candidate in "$RELEASE_DIR/a-pubkey.asc" "$RELEASE_DIR/../a-pubkey.asc"; do
		if [[ -r $candidate ]]; then
			PUBKEY_FILE=$candidate
			break
		fi
	done
	[[ -n $PUBKEY_FILE ]] ||
		die "a-pubkey.asc not found in $RELEASE_DIR or its parent (pass --pubkey FILE)"
fi

# --- validate release assets ---------------------------------------------------
shopt -s nullglob
pkgs=("$RELEASE_DIR"/a-*.pkg.tar.zst)
shopt -u nullglob
((${#pkgs[@]} > 0)) || die "no a-*.pkg.tar.zst packages found in $RELEASE_DIR"
mapfile -t pkgs < <(printf '%s\n' "${pkgs[@]}" | LC_ALL=C sort)
for pkg in "${pkgs[@]}"; do
	b=${pkg##*/}
	[[ -f "${pkg}.sig" ]] || die "missing package signature: ${b}.sig"
done

required_assets=(
	a.db a.db.tar.gz a.db.sig a.db.tar.gz.sig
	a.files a.files.tar.gz a.files.sig a.files.tar.gz.sig
)
for name in "${required_assets[@]}"; do
	[[ -e "$RELEASE_DIR/$name" ]] || die "missing required repository asset: $name (in $RELEASE_DIR)"
done

# ISOs are local artifacts: filter them out loudly, never upload them.
isos=()
while IFS= read -r f; do
	if [[ -n $f ]]; then
		isos+=("$f")
	fi
done < <(find "$RELEASE_DIR" -maxdepth 1 \( -name '*.iso' -o -name '*.iso.*' \) -print | LC_ALL=C sort)
if ((${#isos[@]} > 0)); then
	for f in "${isos[@]}"; do
		warn "ignoring ISO asset ${f##*/}: ISOs are local-only and are never published"
	done
fi

STAGE_DIR=$(mktemp -d "${TMPDIR:-/tmp}/a-publish.XXXXXX")
cleanup() {
	rm -rf -- "$STAGE_DIR"
}
trap cleanup EXIT
ASSET_DIR="$STAGE_DIR/assets"
mkdir -p -- "$ASSET_DIR"

stage_asset() {
	local name=$1 src
	if [[ $name == a-pubkey.asc && -n $PUBKEY_FILE ]]; then
		src=$PUBKEY_FILE
	else
		src="$RELEASE_DIR/$name"
	fi
	[[ -e $src ]] || die "asset not found: $src"
	# -L dereferences symlinks (a.db, a.files, *.sig aliases) so the staged
	# upload is always a real regular file with the target's contents.
	cp -L -- "$src" "$ASSET_DIR/$name"
	[[ -f "$ASSET_DIR/$name" && ! -L "$ASSET_DIR/$name" ]] ||
		die "staged asset is not a regular file: $name"
}

for pkg in "${pkgs[@]}"; do
	b=${pkg##*/}
	stage_asset "$b"
	stage_asset "${b}.sig"
done
for name in "${required_assets[@]}"; do
	stage_asset "$name"
done
stage_asset a-pubkey.asc

# --- cryptographic verification before anything is uploaded --------------------
# Clients verify the DB/files/packages with the a-keyring package (and the
# bootstrap key a-pubkey.asc). Refuse to publish if either key does not match
# the signed assets.
require_cmds gpg bsdtar
keyring_tmp="$STAGE_DIR/a-keyring.gpg"
keyring_pkg=
for candidate in "$RELEASE_DIR"/a-keyring-*.pkg.tar.zst; do
	[[ -f $candidate ]] || continue
	keyring_pkg=$candidate
	break
done
[[ -n $keyring_pkg ]] || die "missing a-keyring package for signature verification"
extract_keyring_from_pkg "$keyring_pkg" "$keyring_tmp" ||
	die "could not extract usr/share/pacman/keyrings/a.gpg from $(basename -- "$keyring_pkg")"
verify_gpg_signed_files "$keyring_tmp" "$RELEASE_DIR/a.db.tar.gz" "$RELEASE_DIR/a.files.tar.gz" ||
	die "repository database/files are not signed by the key inside a-keyring"
verify_gpg_signed_files "$PUBKEY_FILE" "$RELEASE_DIR/a.db.tar.gz" "$RELEASE_DIR/a.files.tar.gz" "${pkgs[@]}" ||
	die "repository or package signatures do not verify under $(basename -- "$PUBKEY_FILE")"
log "signature verification passed for repository databases and ${#pkgs[@]} package(s)"

# --- optional carry-forward of previous release packages -----------------------
if ((CARRY_PREV)); then
	if ((DRY_RUN)); then
		printf '[dry-run] gh release list --repo %q --limit 100 --json tagName,isDraft\n' "$REPO"
		printf '[dry-run] gh release download <previous-tag> --repo %q --pattern %q --pattern %q\n' \
			"$REPO" '*.pkg.tar.zst' '*.pkg.tar.zst.sig'
		printf '[dry-run] include prior packages + .sig files not already present\n'
	else
		require_cmds gh
		prev_tag=$(gh release list --repo "$REPO" --limit 100 --json tagName,isDraft \
			--jq '[.[] | select(.isDraft | not)][0].tagName' 2>/dev/null || true)
		if [[ -z $prev_tag || $prev_tag == "$TAG" ]]; then
			warn "--carry-prev: no previous published release found; continuing without carry-forward"
		else
			carry_dir="$STAGE_DIR/carry"
			mkdir -p -- "$carry_dir"
			log "carrying forward packages from previous release $prev_tag"
			if gh release download "$prev_tag" --repo "$REPO" --dir "$carry_dir" \
				--pattern '*.pkg.tar.zst' --pattern '*.pkg.tar.zst.sig' 2>/dev/null; then
				carried_added=0
				while IFS= read -r f; do
					[[ -n $f ]] || continue
					b=${f##*/}
					[[ $b == *.iso ]] && continue
					if [[ -e "$ASSET_DIR/$b" ]]; then
						continue
					fi
					if [[ ! -f "${f}.sig" ]]; then
						warn "skipping carried package without signature: $b"
						continue
					fi
					cp -f -- "$f" "$ASSET_DIR/$b"
					cp -f -- "${f}.sig" "$ASSET_DIR/$b.sig"
					carried_added=$((carried_added + 1))
				done < <(find "$carry_dir" -maxdepth 1 -type f -name '*.pkg.tar.zst' | LC_ALL=C sort)
				log "carried forward $carried_added package(s) from $prev_tag"
			else
				warn "could not download packages from previous release $prev_tag; continuing without carry-forward"
			fi
		fi
	fi
fi

# --- build ordered upload lists -------------------------------------------------
pkg_files=()
while IFS= read -r f; do
	if [[ -n $f ]]; then
		pkg_files+=("$f")
	fi
done < <(find "$ASSET_DIR" -maxdepth 1 -type f -name '*.pkg.tar.zst' | LC_ALL=C sort)
((${#pkg_files[@]} > 0)) || die "no package assets staged"

pkg_assets=()
for f in "${pkg_files[@]}"; do
	b=${f##*/}
	[[ -f "$ASSET_DIR/$b.sig" ]] || die "missing package signature: ${b}.sig"
	pkg_assets+=("$b" "${b}.sig")
done
# Files DB first, then the package DB (with its signatures) last.
files_assets=(a.files.tar.gz a.files.tar.gz.sig a.files a.files.sig)
db_assets=(a.db.tar.gz a.db.tar.gz.sig a.db a.db.sig)
key_assets=(a-pubkey.asc)

assert_uploadable() {
	local a
	for a in "$@"; do
		if [[ $a == *.iso || $a == *.iso.* ]]; then
			die "refusing to upload local-only ISO asset: $a"
		fi
		[[ -f "$ASSET_DIR/$a" && ! -L "$ASSET_DIR/$a" ]] ||
			die "asset missing or not materialized: $a"
	done
}
assert_uploadable "${pkg_assets[@]}" "${files_assets[@]}" "${db_assets[@]}" "${key_assets[@]}"
desired_assets=("${pkg_assets[@]}" "${files_assets[@]}" "${db_assets[@]}" "${key_assets[@]}")

# --- dry run ---------------------------------------------------------------------
if ((DRY_RUN)); then
	log "dry-run: planned GitHub Release publication (gh will not be invoked)"
	if [[ -n $NOTES_FILE ]]; then
		printf '[dry-run] gh release create %q --repo %q --draft --title %q --notes-file %q\n' \
			"$TAG" "$REPO" "$TAG" "$NOTES_FILE"
	else
		printf '[dry-run] gh release create %q --repo %q --draft --title %q --notes %q\n' \
			"$TAG" "$REPO" "$TAG" "a package repository $TAG"
	fi
	printf '[dry-run] gh release upload %q --repo %q %s\n' "$TAG" "$REPO" "${pkg_assets[*]}"
	printf '[dry-run] gh release upload %q --repo %q %s\n' "$TAG" "$REPO" "${files_assets[*]}"
	printf '[dry-run] gh release upload %q --repo %q %s\n' "$TAG" "$REPO" "${db_assets[*]}"
	printf '[dry-run] gh release upload %q --repo %q %s\n' "$TAG" "$REPO" "${key_assets[*]}"
	printf '[dry-run] gh release edit %q --repo %q --draft=false\n' "$TAG" "$REPO"
	exit 0
fi

require_cmds gh

# --- create or resume draft release ---------------------------------------------
upload_extra=()
if gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1; then
	if ((!RESUME)); then
		die "release $TAG already exists in $REPO (use --resume for an existing draft, or choose a new --tag)"
	fi
	is_draft=$(gh release view "$TAG" --repo "$REPO" --json isDraft --jq '.isDraft' 2>/dev/null || true)
	[[ $is_draft == true ]] ||
		die "release $TAG in $REPO is already published; refusing to modify it"
	upload_extra=(--clobber)
	log "resuming existing draft release $TAG"
	# Remove assets from an earlier attempt with different filenames so the
	# published draft contains exactly the staged set.
	while IFS= read -r existing; do
		[[ -n $existing ]] || continue
		keep=0
		for want in "${desired_assets[@]}"; do
			if [[ $existing == "$want" ]]; then
				keep=1
				break
			fi
		done
		if ((!keep)); then
			log "removing stale draft asset: $existing"
			gh release delete-asset "$TAG" "$existing" --repo "$REPO" --yes
		fi
	done < <(gh release view "$TAG" --repo "$REPO" --json assets --jq '.assets[].name' 2>/dev/null || true)
else
	create_args=(release create "$TAG" --repo "$REPO" --draft --title "$TAG")
	if [[ -n $NOTES_FILE ]]; then
		create_args+=(--notes-file "$NOTES_FILE")
	else
		create_args+=(--notes "a package repository $TAG")
	fi
	log "creating draft release $TAG in $REPO"
	gh "${create_args[@]}"
fi

upload_group() {
	local -a paths=() gh_args=()
	local a
	for a in "$@"; do
		paths+=("$ASSET_DIR/$a")
	done
	gh_args=(release upload "$TAG" "${paths[@]}" --repo "$REPO")
	if ((${#upload_extra[@]} > 0)); then
		gh_args+=("${upload_extra[@]}")
	fi
	log "uploading: $*"
	gh "${gh_args[@]}"
}

# Upload order: packages + sigs, files DB, package DB + sigs, public key.
upload_group "${pkg_assets[@]}"
upload_group "${files_assets[@]}"
upload_group "${db_assets[@]}"
upload_group "${key_assets[@]}"

# Publish only after every asset is in place.
log "publishing release $TAG"
gh release edit "$TAG" --repo "$REPO" --draft=false

log "published $REPO release $TAG"
log "repository URL: https://github.com/$REPO/releases/latest/download"
