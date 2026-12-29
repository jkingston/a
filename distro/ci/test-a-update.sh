#!/usr/bin/env bash
# test-a-update.sh — self-contained tests for distro/system/a-update.
#
# Uses fake pacman, sudo, checkupdates, date, df, systemctl and a-appearance
# binaries on a temporary PATH; no root, network or Arch host is required.
# Run with: bash distro/ci/test-a-update.sh

set -uo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/../.." && pwd -P)
UPDATE="$REPO_ROOT/distro/system/a-update"

if [[ ! -x $UPDATE ]]; then
	printf '[FAIL] a-update not executable: %s\n' "$UPDATE" >&2
	exit 1
fi

TMP=$(mktemp -d "${TMPDIR:-/tmp}/a-update-test.XXXXXX")
trap 'rm -rf -- "$TMP"' EXIT

FAKEBIN="$TMP/bin"
mkdir -p "$FAKEBIN"

cat >"$FAKEBIN/pacman" <<'EOF'
#!/usr/bin/env bash
echo "pacman $*" >>"$FAKE_LOG"
case " $* " in
*" -Q "*)
	pkg=
	prev=
	for arg in "$@"; do
		if [[ $prev == -Q ]]; then pkg=$arg; fi
		prev=$arg
	done
	line=$(awk -v p="$pkg" '$1 == p { print $1 " " $2; exit }' "$FAKE_STATE")
	[[ -n $line ]] || exit 1
	printf '%s\n' "$line"
	exit 0
	;;
*" -Sy "*)
	exit "${FAKE_RC_SY:-0}"
	;;
*" -Su "*)
	if [[ -n ${FAKE_NEW_A:-} || -n ${FAKE_NEW_THEMES:-} ]]; then
		awk -v a="${FAKE_NEW_A:-}" -v t="${FAKE_NEW_THEMES:-}" '
			$1 == "a" && a != "" { print "a " a; next }
			$1 == "a-themes" && t != "" { print "a-themes " t; next }
			{ print }
		' "$FAKE_STATE" >"$FAKE_STATE.tmp"
		mv "$FAKE_STATE.tmp" "$FAKE_STATE"
	fi
	exit "${FAKE_RC_SU:-0}"
	;;
esac
exit 0
EOF

cat >"$FAKEBIN/sudo" <<'EOF'
#!/usr/bin/env bash
echo "sudo $*" >>"$FAKE_LOG"
exec "$@"
EOF

cat >"$FAKEBIN/checkupdates" <<'EOF'
#!/usr/bin/env bash
echo "checkupdates $*" >>"$FAKE_LOG"
printf '%s\n' "a 0.1.0-1 -> 0.1.1-1"
printf '%s\n' "a-themes 0.2.0-1 -> 0.2.1-1"
EOF

cat >"$FAKEBIN/date" <<'EOF'
#!/usr/bin/env bash
echo "date $*" >>"$FAKE_LOG"
printf '%s\n' "${FAKE_DATE_EPOCH:-1767225600}"
EOF

cat >"$FAKEBIN/df" <<'EOF'
#!/usr/bin/env bash
echo "df $*" >>"$FAKE_LOG"
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf 'fakefs 1000000 1000 %s 1%% /\n' "${FAKE_DF_AVAIL:-900000}"
EOF

for cmd in systemctl a-appearance; do
	cat >"$FAKEBIN/$cmd" <<EOF
#!/usr/bin/env bash
echo "$cmd \$*" >>"\$FAKE_LOG"
exit 0
EOF
done
chmod +x "$FAKEBIN"/*

ORIG_PATH=$PATH
PASS=0
FAILS=0

pass() {
	printf '[ OK ] %s\n' "$*"
	PASS=$((PASS + 1))
}
fail() {
	printf '[FAIL] %s\n' "$*" >&2
	FAILS=$((FAILS + 1))
}
check() {
	# check <description> <command...>
	local desc=$1
	shift
	if "$@"; then
		pass "$desc"
	else
		fail "$desc"
	fi
}

LOG=
STATE=
ROOT_DIR=
FAKE_DATE_EPOCH=
FAKE_DF_AVAIL=
FAKE_NEW_A=
FAKE_NEW_THEMES=
FAKE_RC_SY=
FAKE_RC_SU=
EXTRA_ENV=()
OUT="$TMP/out"

reset_env() {
	LOG="$TMP/test.log"
	STATE="$TMP/state"
	ROOT_DIR="$TMP/root"
	: >"$LOG"
	printf 'a 0.1.0-1\n' >"$STATE"
	printf 'a-themes 0.2.0-1\n' >>"$STATE"
	rm -rf -- "$ROOT_DIR"
	mkdir -p "$ROOT_DIR/var/lib/pacman" "$ROOT_DIR/var/cache/pacman/pkg"
	FAKE_DATE_EPOCH=1767225600 # 2026-01-01
	FAKE_DF_AVAIL=900000
	FAKE_NEW_A=
	FAKE_NEW_THEMES=
	FAKE_RC_SY=
	FAKE_RC_SU=
	EXTRA_ENV=()
	: >"$OUT"
}

run_update() {
	env PATH="$FAKEBIN:$ORIG_PATH" \
		A_UPDATE_ROOT="$ROOT_DIR" \
		FAKE_LOG="$LOG" \
		FAKE_STATE="$STATE" \
		FAKE_DATE_EPOCH="$FAKE_DATE_EPOCH" \
		FAKE_DF_AVAIL="$FAKE_DF_AVAIL" \
		FAKE_NEW_A="$FAKE_NEW_A" \
		FAKE_NEW_THEMES="$FAKE_NEW_THEMES" \
		FAKE_RC_SY="$FAKE_RC_SY" \
		FAKE_RC_SU="$FAKE_RC_SU" \
		"${EXTRA_ENV[@]}" \
		"$UPDATE" "$@" >"$OUT" 2>&1
	RC=$?
}

out_has() { grep -qF -- "$1" "$OUT"; }
log_has() { grep -qE -- "$1" "$LOG"; }
log_lacks() { ! grep -qE -- "$1" "$LOG"; }
state_has() { grep -qF -- "$1" "$STATE"; }

# 1. --help
reset_env
run_update --help
check "--help exits 0 and prints usage" test "$RC" -eq 0
check "--help does not run pacman/sudo" log_lacks '^(pacman|sudo) '

# 2. --check is read-only: checkupdates only, no preflight, no pacman/sudo
reset_env
run_update --check
check "--check exits 0" test "$RC" -eq 0
check "--check shows checkupdates output" out_has "a 0.1.0-1 -> 0.1.1-1"
check "--check runs checkupdates" log_has '^checkupdates'
check "--check never runs pacman, sudo, date or df" log_lacks '^(pacman|sudo|date|df) '

# 3. keyring-first order, full -Su, argument pass-through, -Syu dropped,
#    --yes adds --noconfirm to both steps.
reset_env
run_update --yes -Syu --print --ignore foo
check "upgrade exits 0" test "$RC" -eq 0
sy_line=$(grep '^pacman -Sy ' "$LOG" | head -n1)
su_line=$(grep '^pacman -Su ' "$LOG" | head -n1)
check "first upgrade step is pacman -Sy" test -n "$sy_line"
check "second upgrade step is pacman -Su" test -n "$su_line"
check "-Sy installs archlinux-keyring and a-keyring with --needed" \
	bash -c '[[ $1 == *"--needed archlinux-keyring a-keyring"* ]]' _ "$sy_line"
check "-Sy gets --noconfirm and passed-through args" \
	bash -c '[[ $1 == *"--noconfirm"* && $1 == *"--print"* && $1 == *"--ignore foo"* ]]' _ "$sy_line"
check "-Su gets --noconfirm and passed-through args" \
	bash -c '[[ $1 == *"--noconfirm"* && $1 == *"--print"* && $1 == *"--ignore foo"* ]]' _ "$su_line"
check "-Su does not carry the keyring package list" \
	bash -c '[[ $1 != *"archlinux-keyring"* && $1 != *"a-keyring"* ]]' _ "$su_line"
check "redundant -Syu was dropped" \
	bash -c '[[ $1 != *"-Syu"* && $2 != *"-Syu"* ]]' _ "$sy_line" "$su_line"
sy_n=$(grep -n '^pacman -Sy ' "$LOG" | head -n1 | cut -d: -f1)
su_n=$(grep -n '^pacman -Su ' "$LOG" | head -n1 | cut -d: -f1)
check "keyring sync runs before full upgrade" test "$sy_n" -lt "$su_n"
check "exactly one -Sy and one -Su call" test "$(grep -c '^pacman -S[yu] ' "$LOG")" -eq 2

# 4. Version-change notices; never auto-runs systemctl or a-appearance.
reset_env
FAKE_NEW_A=0.1.1-1
FAKE_NEW_THEMES=0.2.1-1
run_update
check "upgrade with changed versions exits 0" test "$RC" -eq 0
check "a update notice printed" out_has "package a changed"
check "a notice tells user to restart console sessions" \
	bash -c 'grep -qF "Restart console sessions" "$1" && grep -qF "systemctl restart a@tty1" "$1"' _ "$OUT"
check "a-themes update notice printed" out_has "package a-themes changed"
check "a-themes notice tells user to run a-appearance apply" \
	bash -c 'grep -qF "a-appearance apply" "$1"' _ "$OUT"
check "state now has upgraded a" state_has "a 0.1.1-1"
check "state now has upgraded a-themes" state_has "a-themes 0.2.1-1"
check "a-update never runs systemctl or a-appearance automatically" log_lacks '^(systemctl|a-appearance) '

# 5. No notices when versions are unchanged.
reset_env
run_update
check "unchanged upgrade exits 0" test "$RC" -eq 0
check "no a notice without a version change" bash -c '! grep -qF "package a changed" "$1"' _ "$OUT"
check "no a-themes notice without a version change" bash -c '! grep -qF "package a-themes changed" "$1"' _ "$OUT"

# 6. Preflight: stale pacman database lock fails before pacman runs.
reset_env
touch "$ROOT_DIR/var/lib/pacman/db.lck"
run_update
check "stale db.lck fails" test "$RC" -ne 0
check "stale db.lck error names the lock" out_has "db.lck"
check "stale db.lck error explains override/remove" out_has "remove it"
check "stale db.lck aborts before pacman/sudo" log_lacks '^(pacman|sudo) '

# 7. Preflight: insufficient cache free space fails before pacman runs.
reset_env
FAKE_DF_AVAIL=1024
EXTRA_ENV=(A_UPDATE_MIN_FREE_MB=512)
run_update
check "low free space fails" test "$RC" -ne 0
check "low free space error mentions space" out_has "insufficient free space"
check "space check uses df -Pk" log_has '^df .*-Pk'
check "low free space aborts before pacman/sudo" log_lacks '^(pacman|sudo) '

# 8. Preflight: clock before 2020 fails; A_UPDATE_SKIP_PREFLIGHT=1 bypasses.
reset_env
FAKE_DATE_EPOCH=1000000000
run_update --print
check "pre-2020 clock fails" test "$RC" -ne 0
check "pre-2020 clock error mentions clock" out_has "clock"
check "pre-2020 clock aborts before pacman/sudo" log_lacks '^(pacman|sudo) '

reset_env
FAKE_DATE_EPOCH=1000000000
EXTRA_ENV=(A_UPDATE_SKIP_PREFLIGHT=1)
run_update --print
check "A_UPDATE_SKIP_PREFLIGHT=1 bypasses preflight" test "$RC" -eq 0
check "skip-preflight still runs keyring sync and full upgrade" \
	bash -c 'grep -q "^pacman -Sy " "$1" && grep -q "^pacman -Su " "$1"' _ "$LOG"

# 9. Non-root uses sudo; root calls pacman directly.
reset_env
run_update
check "upgrade via privilege wrapper exits 0" test "$RC" -eq 0
if ((EUID != 0)); then
	check "non-root uses sudo for -Sy" log_has '^sudo pacman -Sy '
	check "non-root uses sudo for -Su" log_has '^sudo pacman -Su( |$)'
	check "non-root upgrades only through sudo (one sudo per step)" \
		test "$(grep -c '^sudo pacman -S[yu]' "$LOG")" -eq 2
else
	pass "running as root: verifying direct pacman path"
	check "root runs pacman -Sy directly" log_has '^pacman -Sy '
	check "root runs pacman -Su directly" log_has '^pacman -Su( |$)'
	check "root does not invoke sudo" log_lacks '^sudo '
fi

# 10. Failure of keyring sync aborts before full upgrade and propagates rc.
reset_env
FAKE_RC_SY=7
run_update
check "keyring sync failure exits with pacman rc" test "$RC" -eq 7
check "keyring sync failure skips -Su" log_lacks '^pacman -Su '
check "keyring sync failure reports error" out_has "keyring/repository sync failed"

# 11. Failure of full upgrade propagates rc and prints no update notices.
reset_env
FAKE_RC_SU=9
FAKE_NEW_A=0.1.1-1
run_update
check "full upgrade failure exits with pacman rc" test "$RC" -eq 9
check "full upgrade failure reports error" out_has "full upgrade failed"
check "full upgrade failure prints no a notice" bash -c '! grep -qF "package a changed" "$1"' _ "$OUT"

printf '\n%d passed, %d failed\n' "$PASS" "$FAILS"
((FAILS == 0))
