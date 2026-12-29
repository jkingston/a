#!/usr/bin/env bash
# lint.sh — static checks for the distro layer. Runs anywhere with bash;
# ShellCheck, tic and basic unit/profile checks run when those tools exist.

set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
DISTRO_DIR=$(cd -- "$SCRIPT_DIR/.." && pwd -P)
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

FAIL=0
TMP=$(mktemp -d "${TMPDIR:-/tmp}/distro-lint.XXXXXX")
trap 'rm -rf -- "$TMP"' EXIT

pass() { printf '[ OK ] %s\n' "$*"; }
fail() {
	printf '[FAIL] %s\n' "$*" >&2
	FAIL=$((FAIL + 1))
}
skip() { printf '[SKIP] %s\n' "$*"; }

# Collect shell files.
shell_files=(
	"$SCRIPT_DIR"/*.sh
	"$SCRIPT_DIR"/lib/*.sh
	"$DISTRO_DIR"/iso/profiledef.sh
	"$DISTRO_DIR"/iso/airootfs/usr/local/bin/*
	"$DISTRO_DIR"/system/a-session-guard
	"$DISTRO_DIR"/system/distro-logind.sh
	"$DISTRO_DIR"/system/distro-brightness
	"$DISTRO_DIR"/system/distro-led
	"$DISTRO_DIR"/system/distro-volume
	"$DISTRO_DIR"/system/distro-update
	"$DISTRO_DIR"/system/distro-doctor
	"$DISTRO_DIR"/packages/*/*.install
)
pkgbuilds=("$DISTRO_DIR"/packages/*/PKGBUILD)
terminfo="$DISTRO_DIR/packages/a/xterm-a.terminfo"

# --- shell syntax + shellcheck per dialect -------------------------------------
shell_dialect() {
	case $(head -n1 "$1" 2>/dev/null || true) in
	'#!/bin/sh' | *' sh') printf 'sh\n' ;;
	*) printf 'bash\n' ;;
	esac
}
for f in "${shell_files[@]}" "${pkgbuilds[@]}"; do
	[[ -f $f ]] || continue
	dialect=$(shell_dialect "$f")
	# PKGBUILDs and .install files have no shebang; makepkg always runs them with bash.
	if [[ $f == *PKGBUILD || $f == *.install ]]; then dialect=bash; fi
	if [[ $dialect == sh ]]; then
		checker=false
		if command -v sh >/dev/null 2>&1; then checker=true; fi
		if $checker && sh -n "$f" 2>"$TMP/err"; then
			pass "sh -n ${f#"$DISTRO_DIR"/}"
		else
			fail "sh -n ${f#"$DISTRO_DIR"/}: $(cat "$TMP/err")"
		fi
	else
		if bash -n "$f" 2>"$TMP/err"; then
			pass "bash -n ${f#"$DISTRO_DIR"/}"
		else
			fail "bash -n ${f#"$DISTRO_DIR"/}: $(cat "$TMP/err")"
		fi
	fi
done

if have shellcheck; then
	for f in "${shell_files[@]}" "${pkgbuilds[@]}"; do
		[[ -f $f ]] || continue
		dialect=$(shell_dialect "$f")
		if [[ $f == *PKGBUILD || $f == *.install ]]; then dialect=bash; fi
		# PKGBUILDs: makepkg runtime variables/functions are not visible to shellcheck.
		if [[ $f == *PKGBUILD ]]; then
			if shellcheck --shell="$dialect" --external-sources --severity=warning \
				-e SC2034,SC2154,SC1091 "$f" >"$TMP/err" 2>&1; then
				pass "shellcheck ${f#"$DISTRO_DIR"/}"
			else
				fail "shellcheck ${f#"$DISTRO_DIR"/}"
				sed 's/^/    /' "$TMP/err" >&2
			fi
		else
			if shellcheck --shell="$dialect" --external-sources --severity=warning "$f" >"$TMP/err" 2>&1; then
				pass "shellcheck ${f#"$DISTRO_DIR"/}"
			else
				fail "shellcheck ${f#"$DISTRO_DIR"/}"
				sed 's/^/    /' "$TMP/err" >&2
			fi
		fi
	done
else
	skip "shellcheck not installed"
fi

# --- terminfo -------------------------------------------------------------------
if [[ -f $terminfo ]] && have tic; then
	mkdir -p "$TMP/terminfo"
	if tic -x -o "$TMP/terminfo" "$terminfo" 2>"$TMP/err"; then
		pass "tic -x xterm-a.terminfo"
		if have infocmp; then
			out=$(infocmp -x -A "$TMP/terminfo" xterm-a 2>/dev/null || true)
			for cap in 'Ms=' 'setrgbf=' 'setrgbb=' 'Sync=' 'kxIN=' 'kxOUT=' 'colors#'; do
				if [[ $out == *"$cap"* ]]; then
					pass "xterm-a capability $cap"
				else
					fail "xterm-a compiled entry lacks $cap"
				fi
			done
		fi
	else
		fail "tic failed on xterm-a.terminfo: $(cat "$TMP/err")"
	fi
else
	skip "tic or xterm-a.terminfo not available"
fi

# --- systemd unit sanity (basic INI structure; systemd-analyze when available) ---
for unit in "$DISTRO_DIR"/system/*.service "$DISTRO_DIR"/system/*.preset \
	"$DISTRO_DIR"/iso/airootfs/etc/systemd/system/*.service \
	"$DISTRO_DIR"/iso/airootfs/etc/systemd/system/*.d/*.conf; do
	[[ -f $unit ]] || continue
	case $unit in
	*.service)
		if grep -q '^\[Unit\]$' "$unit" && grep -q '^\[Service\]$' "$unit"; then
			pass "unit sections ${unit#"$DISTRO_DIR"/}"
		else
			fail "unit missing [Unit]/[Service] section: ${unit#"$DISTRO_DIR"/}"
		fi
		;;
	*.conf)
		if grep -q '^\[Service\]$' "$unit"; then
			pass "drop-in [Service] ${unit#"$DISTRO_DIR"/}"
		else
			fail "drop-in missing [Service]: ${unit#"$DISTRO_DIR"/}"
		fi
		;;
	*.preset)
		bad_preset=$(grep -Ev '^[[:space:]]*(#|$)' "$unit" | grep -Ev '^[[:space:]]*(enable|disable|mask|unmask|ignore|revert)[[:space:]]+[^[:space:]]+' || true)
		if [[ -n $bad_preset ]]; then
			fail "preset has invalid directive: ${unit#"$DISTRO_DIR"/}: $bad_preset"
		else
			pass "preset directives ${unit#"$DISTRO_DIR"/}"
		fi
		;;
	esac
done

# --- archiso profile consistency ---------------------------------------------------
ISO_DIR="$DISTRO_DIR/iso"
profile="$ISO_DIR/profiledef.sh"
required_profile_files=(
	profiledef.sh packages.x86_64 pacman.conf
	airootfs/etc/pacman.conf
	airootfs/etc/pacman.d/distro.conf
	airootfs/etc/mkinitcpio.conf.d/archiso.conf
	airootfs/usr/local/bin/distro-install
	airootfs/usr/local/bin/distro-offline-repo
	airootfs/etc/systemd/system/distro-live-init.service
	airootfs/etc/tmpfiles.d/distro-repo.conf
	airootfs/usr/share/distro/target-pacman.conf
	efiboot/loader/loader.conf
	syslinux/syslinux.cfg
)
for rel in "${required_profile_files[@]}"; do
	if [[ -e "$ISO_DIR/$rel" ]]; then
		pass "iso file $rel"
	else
		fail "missing iso file $rel"
	fi
done

for rel in airootfs/usr/local/bin/distro-install airootfs/usr/local/bin/distro-offline-repo; do
	if [[ -x $ISO_DIR/$rel ]]; then
		pass "executable iso helper $rel"
	else
		fail "iso helper not executable: $rel (chmod +x)"
	fi
done

if [[ -f $profile ]]; then
	# mkarchiso declares this associative array before sourcing profiledef.sh;
	# replicate that here so `file_permissions=([...]=...)` assigns correctly.
	declare -A file_permissions=()
	declare -a bootmodes=()
	# shellcheck disable=SC1090
	if source "$profile"; then
		pass "profiledef.sh sources cleanly"
		[[ -n ${iso_name:-} && -n ${iso_label:-} ]] || fail "profiledef.sh: iso_name/iso_label empty"
		(( ${#iso_label} <= 32 )) || fail "profiledef.sh: iso_label longer than 32 chars"
		[[ $iso_label =~ ^[A-Za-z0-9_]+$ ]] || fail "profiledef.sh: iso_label must be A-Za-z0-9_"
		for mode in "${bootmodes[@]}"; do
			case $mode in
			bios.syslinux) [[ -d $ISO_DIR/syslinux ]] || fail "bootmode $mode but no syslinux/ dir" ;;
			uefi.systemd-boot) [[ -f $ISO_DIR/efiboot/loader/loader.conf ]] || fail "bootmode $mode but no efiboot loader.conf" ;;
			esac
		done
		[[ ${pacman_conf:-} == pacman.conf && -f $ISO_DIR/pacman.conf ]] || fail "profiledef.sh: pacman_conf missing"
		[[ ${install_dir:-} =~ ^[a-z0-9]+$ ]] || fail "profiledef.sh: install_dir must be [a-z0-9]+"
		for fp in "${!file_permissions[@]}"; do
			[[ -e "$ISO_DIR/airootfs$fp" ]] || fail "file_permissions path missing in airootfs: $fp"
		done
	else
		fail "profiledef.sh failed to source"
	fi
fi

if [[ -L "$ISO_DIR/airootfs/etc/systemd/system/systemd-firstboot.service" ]] &&
	[[ "$(readlink "$ISO_DIR/airootfs/etc/systemd/system/systemd-firstboot.service")" == /dev/null ]]; then
	pass "live environment masks systemd-firstboot (unattended console)"
else
	fail "live environment should mask systemd-firstboot.service"
fi

if grep -Eq '^HOOKS=.*\barchiso\b' "$ISO_DIR/airootfs/etc/mkinitcpio.conf.d/archiso.conf" 2>/dev/null; then
	pass "live initramfs includes the archiso hook"
else
	fail "live initramfs mkinitcpio drop-in lacks the archiso hook"
fi

if [[ -f $ISO_DIR/packages.x86_64 ]]; then
	pkgs=$(sed -e 's/#.*//' -e 's/[[:space:]]//g' "$ISO_DIR/packages.x86_64" | sed '/^$/d')
	for need in mkinitcpio mkinitcpio-archiso syslinux linux a distro-base distro-keyring networkmanager iwd arch-install-scripts; do
		if grep -qx "$need" <<<"$pkgs"; then
			pass "packages.x86_64 contains $need"
		else
			fail "packages.x86_64 lacks required package: $need"
		fi
	done
	# The live env needs both a UEFI loader (systemd) and BIOS loader (syslinux),
	# and all four distro packages so [distro] resolves them for mkarchiso.
	grep -qx distro-themes <<<"$pkgs" || fail "packages.x86_64 lacks distro-themes"
	# Broadcom driver + build prerequisites for the live environment.
	for need in broadcom-wl-dkms linux-headers dkms; do
		grep -qx "$need" <<<"$pkgs" || fail "packages.x86_64 lacks $need"
	done
fi

# live pacman.conf must reach the offline repo via /etc/pacman.d/distro.conf and
# distro.conf must use file:///run/distro-repo/$arch.
if grep -q '^Include = /etc/pacman.d/distro.conf$' "$ISO_DIR/airootfs/etc/pacman.conf" &&
	grep -q 'file:///run/distro-repo/\$arch' "$ISO_DIR/airootfs/etc/pacman.d/distro.conf"; then
	pass "live pacman.conf -> distro.conf -> /run/distro-repo/\$arch"
else
	fail "live pacman.conf / distro.conf repo wiring mismatch"
fi
if grep -q 'file:///usr/share/distro/repo/\$arch' "$ISO_DIR/pacman.conf"; then
	pass "build-time pacman.conf -> /usr/share/distro/repo/\$arch"
else
	fail "build-time pacman.conf does not point at /usr/share/distro/repo/\$arch"
fi
if [[ -L $ISO_DIR/airootfs/etc/systemd/system/multi-user.target.wants/distro-live-init.service ]]; then
	pass "distro-live-init.service enabled in live airootfs"
else
	fail "distro-live-init.service is not enabled (symlink missing)"
fi

# --- distro-appearance compile/tests (when a compatible Zig is available) -----------
zig_cmd=()
if command -v mise >/dev/null 2>&1; then
	zig_cmd=(mise exec -- zig)
elif command -v zig >/dev/null 2>&1; then
	zig_v=$(zig version 2>/dev/null || true)
	if [[ $zig_v == 0.17.* ]]; then zig_cmd=(zig); fi
fi
if ((${#zig_cmd[@]} > 0)); then
	if (cd "$DISTRO_DIR/appearance" && "${zig_cmd[@]}" build test >"$TMP/err" 2>&1); then
		pass "distro-appearance builds and tests (${zig_cmd[*]})"
	else
		fail "distro-appearance build/test failed:"
		sed 's/^/    /' "$TMP/err" >&2
	fi
	if [[ ! -f "$DISTRO_DIR/packages/distro-themes/PKGBUILD" ]] ||
		grep -q '^arch=('"'"'any'"'"')' "$DISTRO_DIR/packages/distro-themes/PKGBUILD"; then
		fail "distro-themes PKGBUILD must not declare arch=('any') (it ships a compiled binary)"
	fi
else
	skip "no compatible zig/mise for distro-appearance build check"
fi

# --- repo-add / keyring placeholder guard ------------------------------------------
if [[ -n $(find "$DISTRO_DIR" -type f \( -name '*.key' -o -name '*.sec' -o -name 'private*.asc' -o -name 'secring*' \) -print -quit) ]]; then
	fail "possible private key material in distro/ (never commit private keys)"
else
	pass "no private key material found in distro/"
fi

if ((FAIL > 0)); then
	printf '\nlint: %d failure(s)\n' "$FAIL" >&2
	exit 1
fi
printf '\nlint: all checks passed\n'
