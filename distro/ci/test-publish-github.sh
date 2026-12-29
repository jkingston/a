#!/usr/bin/env bash
# test-publish-github.sh — offline tests for publish-github.sh using a fake gh.
#
# Verifies:
#   - required flags/dirs
#   - dry-run prints the plan without invoking gh
#   - upload order: packages + sigs -> files DB -> package DB -> pubkey -> publish
#   - symlinked DB/files aliases are materialized into regular files
#   - ISOs in the release directory are warned about and never uploaded
#   - missing package signatures fail before any gh call
#   - existing releases fail cleanly without --resume; --resume only resumes drafts
#   - --carry-prev includes prior release packages/sigs but never ISOs

set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
PUBLISH="$SCRIPT_DIR/publish-github.sh"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/a-publish-test.XXXXXX")
trap 'rm -rf -- "$TMP"' EXIT

# Real throwaway signing key so the cryptographic pre-upload verification in
# publish-github.sh is exercised for real.
export GNUPGHOME="$TMP/gnupg"
mkdir -p "$GNUPGHOME"
chmod 700 "$GNUPGHOME"
cat >"$TMP/keyparams" <<'KEYPARAMS'
%no-protection
Key-Type: eddsa
Key-Curve: ed25519
Key-Usage: sign
Name-Real: a publish test
Name-Email: publish-test@example.invalid
Expire-Date: 0
%commit
KEYPARAMS
gpg --batch --quiet --homedir "$GNUPGHOME" --generate-key "$TMP/keyparams"
TEST_FPR=$(gpg --batch --with-colons --homedir "$GNUPGHOME" --list-keys |
	awk -F: '$1 == "fpr" { print $10; exit }')
TEST_PUBKEY="$TMP/test-pubkey.asc"
TEST_KEYRING="$TMP/test-keyring.gpg"
gpg --batch --homedir "$GNUPGHOME" --armor --export "$TEST_FPR" >"$TEST_PUBKEY"
gpg --batch --homedir "$GNUPGHOME" --export "$TEST_FPR" >"$TEST_KEYRING"
sign_file() {
	gpg --batch --quiet --yes --homedir "$GNUPGHOME" --detach-sign --output "$1.sig" "$1"
}

FAKEBIN="$TMP/bin"
mkdir -p "$FAKEBIN"
export FAKE_GH_LOG="$TMP/gh.log"
export FAKE_GH_EVENTS="$TMP/gh.events"
: >"$FAKE_GH_LOG"
: >"$FAKE_GH_EVENTS"

cat >"$FAKEBIN/gh" <<'FAKE_GH'
#!/usr/bin/env bash
set -Eeuo pipefail
printf '%s\n' "$*" >>"$FAKE_GH_LOG"
cmd=${1:-}
sub=${2:-}
case "$cmd/$sub" in
release/create)
	shift 2
	printf 'event create %s\n' "$*" >>"$FAKE_GH_EVENTS"
	;;
release/edit)
	shift 2
	printf 'event edit %s\n' "$*" >>"$FAKE_GH_EVENTS"
	;;
release/view)
	shift 2
	printf 'event view %s\n' "$*" >>"$FAKE_GH_EVENTS"
	if [[ ${FAKE_GH_RELEASE_EXISTS:-0} == 1 ]]; then
		if [[ " $* " == *" --json assets "* || " $* " == *" --json assets,"* ]]; then
			printf '%s\n' "${FAKE_GH_ASSETS:-}"
		elif [[ " $* " == *" --json isDraft "* || " $* " == *" --json isDraft,"* ]]; then
			printf '%s\n' "${FAKE_GH_IS_DRAFT:-true}"
		fi
		exit 0
	fi
	exit 1
	;;
release/delete-asset)
	shift 2
	printf 'event delete-asset %s\n' "$*" >>"$FAKE_GH_EVENTS"
	;;
release/list)
	shift 2
	printf 'event list %s\n' "$*" >>"$FAKE_GH_EVENTS"
	if [[ -n ${FAKE_GH_PREV_TAG:-} ]]; then
		printf '%s\n' "$FAKE_GH_PREV_TAG"
		exit 0
	fi
	exit 1
	;;
release/download)
	shift 2
	dir=.
	while (($#)); do
		case $1 in
		--repo)
			shift 2
			;;
		--dir)
			dir=$2
			shift 2
			;;
		--pattern)
			shift 2
			;;
		*)
			shift
			;;
		esac
	done
	printf 'event download %s\n' "$dir" >>"$FAKE_GH_EVENTS"
	[[ -n ${FAKE_GH_CARRY_DIR:-} && -d ${FAKE_GH_CARRY_DIR:-} ]] || exit 1
	cp -f -- "$FAKE_GH_CARRY_DIR"/* "$dir"/
	;;
release/upload)
	shift 2
	shift # tag
	files=()
	while (($#)); do
		case $1 in
		--repo)
			shift 2
			;;
		--*)
			shift
			;;
		*)
			files+=("$1")
			shift
			;;
		esac
	done
	for f in "${files[@]}"; do
		if [[ -L $f ]]; then
			kind=symlink
		elif [[ -f $f ]]; then
			kind=regular
		else
			kind=missing
		fi
		sum=-
		if [[ -f $f ]]; then
			if command -v sha256sum >/dev/null 2>&1; then
				sum=$(sha256sum "$f" | awk '{print $1}')
			else
				sum=$(shasum -a 256 "$f" | awk '{print $1}')
			fi
		fi
		printf 'event asset %s %s %s\n' "${f##*/}" "$kind" "$sum" >>"$FAKE_GH_EVENTS"
	done
	;;
*)
	printf 'fake gh: unsupported command: %s\n' "$*" >&2
	exit 2
	;;
esac
FAKE_GH
chmod +x "$FAKEBIN/gh"
export PATH="$FAKEBIN:$PATH"

PASS=0
FAIL=0
ok() {
	PASS=$((PASS + 1))
	printf '[ OK ] %s\n' "$*"
}
bad() {
	FAIL=$((FAIL + 1))
	printf '[FAIL] %s\n' "$*" >&2
}
check() {
	local desc=$1
	shift
	if "$@"; then ok "$desc"; else bad "$desc"; fi
}
reset_fake() {
	: >"$FAKE_GH_LOG"
	: >"$FAKE_GH_EVENTS"
	unset FAKE_GH_RELEASE_EXISTS FAKE_GH_IS_DRAFT FAKE_GH_PREV_TAG FAKE_GH_CARRY_DIR FAKE_GH_ASSETS
}

# Build a repository release fixture under <root>/repo/x86_64 with the public
# key in the parent directory (matching build-repo.sh output).
make_release() {
	local root=$1 dir
	dir="$root/repo/x86_64"
	mkdir -p "$dir" "$root/keyring-pkg/usr/share/pacman/keyrings"
	cp -f "$TEST_KEYRING" "$root/keyring-pkg/usr/share/pacman/keyrings/a.gpg"
	(cd "$root/keyring-pkg" && tar -cf "$dir/a-keyring-0.1.0-1-any.pkg.tar.zst" usr)
	printf 'pkg-a-0.1.0\n' >"$dir/a-0.1.0-1-x86_64.pkg.tar.zst"
	printf 'pkg-a-base-0.1.0\n' >"$dir/a-base-0.1.0-1-any.pkg.tar.zst"
	printf 'db-archive\n' >"$dir/a.db.tar.gz"
	ln -s a.db.tar.gz "$dir/a.db"
	printf 'files-archive\n' >"$dir/a.files.tar.gz"
	ln -s a.files.tar.gz "$dir/a.files"
	for f in "$dir/a-keyring-0.1.0-1-any.pkg.tar.zst" \
		"$dir/a-0.1.0-1-x86_64.pkg.tar.zst" \
		"$dir/a-base-0.1.0-1-any.pkg.tar.zst" \
		"$dir/a.db.tar.gz" "$dir/a.files.tar.gz"; do
		sign_file "$f"
	done
	ln -s a.db.tar.gz.sig "$dir/a.db.sig"
	ln -s a.files.tar.gz.sig "$dir/a.files.sig"
	cp -f "$TEST_PUBKEY" "$root/repo/a-pubkey.asc"
	# Local-only artifacts that must never be published.
	printf 'iso-bytes\n' >"$dir/a-0.1.0-1-x86_64.iso"
	printf 'iso-checksum\n' >"$dir/a-0.1.0-1-x86_64.iso.sha256"
}

event_line() {
	local pattern=$1
	grep -n -m1 "$pattern" "$FAKE_GH_EVENTS" | cut -d: -f1
}
event_count() {
	local pattern=$1
	grep -c "$pattern" "$FAKE_GH_EVENTS" || true
}

R1="$TMP/r1"
make_release "$R1"
DIR1="$R1/repo/x86_64"

# --- 1. required arguments -------------------------------------------------------
reset_fake
if "$PUBLISH" --tag v0.1.0 --dir "$DIR1" >/dev/null 2>&1; then
	bad "missing --repo should fail"
else
	ok "missing --repo fails"
fi
if "$PUBLISH" --repo owner/repo --dir "$DIR1" >/dev/null 2>&1; then
	bad "missing --tag should fail"
else
	ok "missing --tag fails"
fi

# --- 2. dry-run: plan only, no gh invocation -------------------------------------
reset_fake
if out=$("$PUBLISH" --repo owner/repo --tag v0.1.0 --dir "$DIR1" --dry-run 2>&1); then
	ok "dry-run exits 0"
else
	bad "dry-run failed: $out"
fi
check "dry-run does not invoke gh" test ! -s "$FAKE_GH_LOG"
check "dry-run warns about ISO asset" grep -q 'ignoring ISO asset' <<<"$out"
check "dry-run prints draft create plan" grep -q 'gh release create .* --draft ' <<<"$out"
check "dry-run prints publish edit plan" grep -q 'gh release edit .* --draft=false' <<<"$out"
if grep -qE '^\[dry-run\] gh release upload.*\.iso' <<<"$out"; then
	bad "dry-run plan lists an ISO upload"
else
	ok "dry-run plan excludes ISOs from uploads"
fi

# --- 3. real run: order, materialization, ISO filtering ---------------------------
reset_fake
if out=$("$PUBLISH" --repo owner/repo --tag v0.1.0 --dir "$DIR1" 2>&1); then
	ok "publish run exits 0"
else
	bad "publish run failed: $out"
fi
check "publish warns about ISO asset" grep -q 'ignoring ISO asset' <<<"$out"
create_line=$(grep -m1 'event create ' "$FAKE_GH_EVENTS" || true)
check "create is a draft for tag/repo" grep -q '^event create v0.1.0 --repo owner/repo --draft --title v0.1.0' <<<"$create_line"
check "edit publishes draft" grep -q '^event edit v0.1.0 --repo owner/repo --draft=false$' "$FAKE_GH_EVENTS"
create_idx=$(event_line 'event create ')
first_asset_idx=$(grep -n 'event asset ' "$FAKE_GH_EVENTS" | head -n1 | cut -d: -f1)
check "draft is created before any upload" test "$create_idx" -lt "$first_asset_idx"

edit_idx=$(event_line 'event edit ')
last_upload_idx=$(grep -n 'event asset ' "$FAKE_GH_EVENTS" | tail -n1 | cut -d: -f1)
check "publish (edit) happens after all uploads" test "$edit_idx" -gt "$last_upload_idx"

pkg_last=$(grep -n 'event asset a-.*\.pkg\.tar\.zst' "$FAKE_GH_EVENTS" | tail -n1 | cut -d: -f1)
files_first=$(grep -n 'event asset a\.files' "$FAKE_GH_EVENTS" | head -n1 | cut -d: -f1)
files_last=$(grep -n 'event asset a\.files' "$FAKE_GH_EVENTS" | tail -n1 | cut -d: -f1)
db_first=$(grep -n 'event asset a\.db' "$FAKE_GH_EVENTS" | head -n1 | cut -d: -f1)
key_idx=$(grep -n 'event asset a-pubkey\.asc' "$FAKE_GH_EVENTS" | head -n1 | cut -d: -f1)
if [[ -n $pkg_last && -n $files_first && $pkg_last -lt $files_first ]]; then
	ok "packages + sigs upload before files DB"
else
	bad "packages/sigs not before files DB (pkg_last=$pkg_last files_first=$files_first)"
fi
if [[ -n $files_last && -n $db_first && $files_last -lt $db_first ]]; then
	ok "files DB uploads before package DB"
else
	bad "files DB not before package DB (files_last=$files_last db_first=$db_first)"
fi
if [[ -n $db_first && -n $key_idx && $db_first -lt $key_idx ]]; then
	ok "package DB uploads before public key"
else
	bad "package DB not before public key"
fi
if grep -qE '^event asset .*\.iso' "$FAKE_GH_EVENTS"; then
	bad "ISO asset was uploaded"
else
	ok "ISO assets are never uploaded"
fi
check "all uploaded assets are regular files" bash -c '! grep "event asset " "$FAKE_GH_EVENTS" | grep -vq " regular "' 

# Symlink aliases must be materialized with the same bytes as their targets.
db_sha=$(awk '$1=="event" && $2=="asset" && $3=="a.db" {print $5}' "$FAKE_GH_EVENTS")
dbtar_sha=$(awk '$1=="event" && $2=="asset" && $3=="a.db.tar.gz" {print $5}' "$FAKE_GH_EVENTS")
files_sha=$(awk '$1=="event" && $2=="asset" && $3=="a.files" {print $5}' "$FAKE_GH_EVENTS")
filestar_sha=$(awk '$1=="event" && $2=="asset" && $3=="a.files.tar.gz" {print $5}' "$FAKE_GH_EVENTS")
if [[ -n $db_sha && $db_sha == "$dbtar_sha" && -n $files_sha && $files_sha == "$filestar_sha" ]]; then
	ok "a.db/a.files aliases are materialized copies of their tar.gz targets"
else
	bad "symlink materialization mismatch (a.db=$db_sha a.db.tar.gz=$dbtar_sha a.files=$files_sha a.files.tar.gz=$filestar_sha)"
fi
check "pubkey is uploaded last among assets" bash -c "grep -n 'event asset ' \"$FAKE_GH_EVENTS\" | tail -n1 | grep -q 'a-pubkey.asc'"

# --- 4. missing package signature fails before gh is called -----------------------
R2="$TMP/r2"
make_release "$R2"
rm -f "$R2/repo/x86_64/a-base-0.1.0-1-any.pkg.tar.zst.sig"
reset_fake
if "$PUBLISH" --repo owner/repo --tag v0.1.0 --dir "$R2/repo/x86_64" >/dev/null 2>&1; then
	bad "missing package signature should fail"
else
	ok "missing package signature fails"
fi
check "validation failure makes no gh calls" test ! -s "$FAKE_GH_LOG"

# Tampered database content must fail cryptographic verification before gh.
Rbad="$TMP/rbad"
make_release "$Rbad"
printf 'tampered\n' >>"$Rbad/repo/x86_64/a.db.tar.gz"
reset_fake
if out=$("$PUBLISH" --repo owner/repo --tag v0.1.0 --dir "$Rbad/repo/x86_64" 2>&1); then
	bad "tampered database should fail verification"
else
	ok "tampered database fails signature verification"
fi
check "tampered database reports signature failure" grep -q 'signature verification' <<<"$out"
check "tampered database makes no gh calls" test ! -s "$FAKE_GH_LOG"

# --- 5. existing release: fail cleanly; resume only drafts -------------------------
reset_fake
export FAKE_GH_RELEASE_EXISTS=1
export FAKE_GH_IS_DRAFT=true
if "$PUBLISH" --repo owner/repo --tag v0.1.0 --dir "$DIR1" >/dev/null 2>&1; then
	bad "existing release without --resume should fail"
else
	ok "existing release without --resume fails cleanly"
fi
check "no create/upload/edit on refused existing release" bash -c '! grep -Eq "event (create|edit|asset) " "$FAKE_GH_EVENTS"'

reset_fake
export FAKE_GH_RELEASE_EXISTS=1
export FAKE_GH_IS_DRAFT=false
if "$PUBLISH" --repo owner/repo --tag v0.1.0 --dir "$DIR1" --resume >/dev/null 2>&1; then
	bad "--resume on published release should fail"
else
	ok "--resume on published release fails"
fi
check "published release gets no uploads" bash -c '! grep -q "event asset " "$FAKE_GH_EVENTS"'

reset_fake
export FAKE_GH_RELEASE_EXISTS=1
export FAKE_GH_IS_DRAFT=true
export FAKE_GH_ASSETS=$'a-0.0.8-1-x86_64.pkg.tar.zst\na.db'
if out=$("$PUBLISH" --repo owner/repo --tag v0.1.0 --dir "$DIR1" --resume 2>&1); then
	ok "--resume on existing draft succeeds"
else
	bad "--resume on existing draft failed: $out"
fi
check "resume skips create" test "$(event_count 'event create ')" -eq 0
check "resume uploads with --clobber" grep -q -- '--clobber' "$FAKE_GH_LOG"
check "resume publishes draft" grep -q '^event edit v0.1.0 --repo owner/repo --draft=false$' "$FAKE_GH_EVENTS"
check "resume removes stale draft assets" grep -q '^event delete-asset v0.1.0 a-0\.0\.8-1-x86_64\.pkg\.tar\.zst --repo owner/repo --yes$' "$FAKE_GH_EVENTS"
check "resume keeps desired draft assets" bash -c '! grep -q "delete-asset v0.1.0 a\.db " "$FAKE_GH_EVENTS"'

# --- 6. carry-prev includes prior packages but never ISOs -------------------------
R3="$TMP/r3"
make_release "$R3"
CARRY="$TMP/carry"
mkdir -p "$CARRY"
printf 'old-pkg\n' >"$CARRY/a-0.0.9-1-x86_64.pkg.tar.zst"
printf 'old-sig\n' >"$CARRY/a-0.0.9-1-x86_64.pkg.tar.zst.sig"
printf 'old-iso\n' >"$CARRY/a-0.0.9-1-x86_64.iso"
printf 'old-db\n' >"$CARRY/a.db.tar.gz"
printf 'old-db-sig\n' >"$CARRY/a.db.tar.gz.sig"
reset_fake
export FAKE_GH_PREV_TAG=v0.0.9
export FAKE_GH_CARRY_DIR="$CARRY"
if out=$("$PUBLISH" --repo owner/repo --tag v0.1.0 --dir "$R3/repo/x86_64" --carry-prev 2>&1); then
	ok "--carry-prev run succeeds"
else
	bad "--carry-prev run failed: $out"
fi
check "carried package uploaded" grep -q '^event asset a-0\.0\.9-1-x86_64\.pkg\.tar\.zst regular ' "$FAKE_GH_EVENTS"
check "carried signature uploaded" grep -q '^event asset a-0\.0\.9-1-x86_64\.pkg\.tar\.zst\.sig regular ' "$FAKE_GH_EVENTS"
if grep -qE '^event asset .*\.iso' "$FAKE_GH_EVENTS"; then
	bad "carry-prev uploaded an ISO"
else
	ok "carry-prev never uploads ISOs"
fi
# The old DB assets downloaded into the carry dir must not be staged; only one
# a.db.tar.gz upload (the current release's) should appear.
if [[ $(grep -c '^event asset a\.db\.tar\.gz ' "$FAKE_GH_EVENTS" || true) -eq 1 ]]; then
	ok "carry-prev stages only current DB assets"
else
	bad "carry-prev staged unexpected DB assets"
fi
carry_pkg_idx=$(grep -n 'event asset a-0\.0\.9-1-x86_64\.pkg\.tar\.zst ' "$FAKE_GH_EVENTS" | cut -d: -f1)
carry_files_idx=$(grep -n 'event asset a\.files' "$FAKE_GH_EVENTS" | head -n1 | cut -d: -f1)
if [[ -n $carry_pkg_idx && $carry_pkg_idx -lt $carry_files_idx ]]; then
	ok "carried packages upload before DB files"
else
	bad "carried packages not before DB files"
fi

# --- summary ------------------------------------------------------------------------
printf '\npublish-github tests: %d passed, %d failed\n' "$PASS" "$FAIL"
if ((FAIL > 0)); then
	exit 1
fi
