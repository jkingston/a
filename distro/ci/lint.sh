#!/usr/bin/env bash
# lint.sh — static checks for the a layer. Runs anywhere with bash;
# ShellCheck, tic and basic unit/profile checks run when those tools exist.

set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
DISTRO_DIR=$(cd -- "$SCRIPT_DIR/.." && pwd -P)
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

FAIL=0
TMP=$(mktemp -d "${TMPDIR:-/tmp}/a-lint.XXXXXX")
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
	"$DISTRO_DIR"/system/a-logind.sh
	"$DISTRO_DIR"/system/a-brightness
	"$DISTRO_DIR"/system/a-led
	"$DISTRO_DIR"/system/a-volume
	"$DISTRO_DIR"/system/a-media
	"$DISTRO_DIR"/system/a-laptop-status
	"$DISTRO_DIR"/system/a-doctor
	"$DISTRO_DIR"/system/a-passwd
	"$DISTRO_DIR"/system/a-user
	"$DISTRO_DIR"/packages/a-splash/a-splash-sync
	"$DISTRO_DIR"/packages/*/*.install
	"$DISTRO_DIR"/packages/a/shell/a.bash
	"$DISTRO_DIR"/packages/a/shell/a-shell-integration.sh
	"$DISTRO_DIR"/packages/a/shell/a-tmux.sh
)
pkgbuilds=("$DISTRO_DIR"/packages/*/PKGBUILD)
terminfo="$DISTRO_DIR/packages/a/xterm-ghostty.terminfo"
shell_integration_dir="$DISTRO_DIR/packages/a/shell"

# Files owned by the packaging/system agents; they must exist by integration
# so their syntax is actually checked and PKGBUILDs stage the expected payloads.
required_integration_files=(
	packages/a/PKGBUILD
	packages/a/tmux.conf
	packages/a/shell/a.bash
	packages/a/shell/a.zsh
	packages/a/shell/a.fish
	packages/a/shell/a-shell-integration.sh
	packages/a/shell/fish-a.fish
	packages/a/shell/a-tmux.sh
	packages/a-keyring/PKGBUILD
	packages/a-keyring/a-keyring.install
	packages/a-base/PKGBUILD
	packages/a-base/a-base.install
	packages/a-themes/PKGBUILD
	packages/a-splash/PKGBUILD
	packages/a-meta/PKGBUILD
	system/a-doctor
	system/a-media
	system/a-laptop-status
	system/a-logind.sh
	system/a-session-guard
	system/a-passwd
	system/a-user
	system/pam.d/a-login
	system/pam.d/a-lock
	packages/a-base/sysusers.d/a-greeter.conf
	system/systemd-user-sessions.service.d/10-a-no-network.conf
)
for rel in "${required_integration_files[@]}"; do
	if [[ -f "$DISTRO_DIR/$rel" ]]; then
		pass "integration file $rel"
	else
		fail "missing integration file $rel"
	fi
done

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

# --- shell integration (zsh/fish syntax + OSC 133/7 marker checks) --------------
if have zsh; then
	if zsh -n "$shell_integration_dir/a.zsh" 2>"$TMP/err"; then
		pass "zsh -n shell/a.zsh"
	else
		fail "zsh -n shell/a.zsh: $(cat "$TMP/err")"
	fi
else
	skip "zsh not installed"
fi
if have fish; then
	for f in "$shell_integration_dir/a.fish" "$shell_integration_dir/fish-a.fish"; do
		if fish -n "$f" 2>"$TMP/err"; then
			pass "fish -n ${f#"$DISTRO_DIR"/}"
		else
			fail "fish -n ${f#"$DISTRO_DIR"/}: $(cat "$TMP/err")"
		fi
	done
else
	skip "fish not installed"
fi
for f in "$shell_integration_dir"/a.bash "$shell_integration_dir"/a.zsh; do
	if grep -q '133;A' "$f" && grep -q '133;B' "$f" &&
		grep -q '133;C' "$f" && grep -q '133;D' "$f" &&
		grep -q ']7;file://' "$f"; then
		pass "shell integration ${f##*/} emits OSC 133 A/B/C/D and OSC 7"
	else
		fail "shell integration ${f##*/} missing OSC 133/7 marks"
	fi
done
# Fish >= 4 emits OSC 133 prompt marks natively; the integration only adds
# OSC 7 and the window title.
if grep -q ']7;file://' "$shell_integration_dir/a.fish" &&
	grep -q '__a_cwd_title' "$shell_integration_dir/a.fish" &&
	! grep -q '133;' "$shell_integration_dir/a.fish"; then
	pass "fish integration emits OSC 7/title and relies on native OSC 133"
else
	fail "fish integration must emit only OSC 7/title (fish >= 4 supplies OSC 133)"
fi
if grep -q 'tmux new-session -A' "$shell_integration_dir/a-tmux.sh" &&
	grep -q 'SSH_CONNECTION' "$shell_integration_dir/a-tmux.sh" &&
	grep -q 'A_NO_TMUX' "$shell_integration_dir/a-tmux.sh" &&
	grep -q 'TMUX-' "$shell_integration_dir/a-tmux.sh" &&
	grep -q 'xterm-ghostty' "$shell_integration_dir/a-tmux.sh" &&
	grep -q 'etc/profile.d/a-tmux.sh' "$DISTRO_DIR/packages/a/PKGBUILD"; then
	pass "console tmux loop hook is guarded and installed via /etc/profile.d"
else
	fail "console tmux loop hook missing guards, loop or package install"
fi
if grep -q '^set -g detach-on-destroy off' "$DISTRO_DIR/packages/a/tmux.conf" &&
	grep -q 'source-file -q ~/.config/tmux/a-theme.conf' "$DISTRO_DIR/packages/a/tmux.conf"; then
	pass "default tmux.conf switches on session destroy and keeps the theme fragment"
else
	fail "default tmux.conf missing detach-on-destroy off or theme source"
fi

# --- terminfo -------------------------------------------------------------------
if [[ -f $terminfo ]] && have tic; then
	mkdir -p "$TMP/terminfo"
	if tic -x -o "$TMP/terminfo" "$terminfo" 2>"$TMP/err"; then
		pass "tic -x xterm-ghostty.terminfo"
		if have infocmp; then
			out=$(infocmp -x -A "$TMP/terminfo" xterm-ghostty 2>/dev/null || true)
			for cap in 'Ms=' 'setrgbf=' 'setrgbb=' 'Sync=' 'kxIN=' 'kxOUT=' 'colors#' \
				'kbs=\177' 'Se=\E[0 q' 'Ss=\E[%p1%d q' 'kmous=\E[<' \
				'XM=' 'xm=' 'Smulx=' 'Smol=' 'Rmol=' 'Setulc=' 'fullkbd' 'Tc'; do
				if [[ $out == *"$cap"* ]]; then
					pass "xterm-ghostty capability $cap"
				else
					fail "xterm-ghostty compiled entry lacks $cap"
				fi
			done
		fi
	else
		fail "tic failed on xterm-ghostty.terminfo: $(cat "$TMP/err")"
	fi
else
	skip "tic or xterm-ghostty.terminfo not available"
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
	airootfs/etc/pacman.d/a.conf
	airootfs/etc/pacman.d/a-online.conf
	airootfs/etc/a/release.conf
	airootfs/etc/hostname
	airootfs/etc/mkinitcpio.conf.d/archiso.conf
	airootfs/usr/local/bin/a-install
	airootfs/usr/local/bin/a-offline-repo
	airootfs/etc/systemd/system/a-live-init.service
	airootfs/etc/tmpfiles.d/a-repo.conf
	airootfs/usr/share/a/target-pacman.conf
	efiboot/loader/loader.conf
	efiboot/loader/entries/01-a-linux.conf
	syslinux/syslinux.cfg
)
for rel in "${required_profile_files[@]}"; do
	if [[ -e "$ISO_DIR/$rel" ]]; then
		pass "iso file $rel"
	else
		fail "missing iso file $rel"
	fi
done

for rel in airootfs/usr/local/bin/a-install airootfs/usr/local/bin/a-offline-repo; do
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
		[[ ${iso_name:-} == a ]] || fail "profiledef.sh: iso_name must be a"
		[[ -n ${iso_label:-} ]] || fail "profiledef.sh: iso_label empty"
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
	for need in mkinitcpio mkinitcpio-archiso syslinux linux \
		a-keyring networkmanager iwd arch-install-scripts; do
		if grep -qx "$need" <<<"$pkgs"; then
			pass "packages.x86_64 contains $need"
		else
			fail "packages.x86_64 lacks required package: $need"
		fi
	done
	# Live ISO must not carry the DKMS toolchain, the full a desktop stack or
	# non-GPU firmware splits; those belong in the target offline repo only.
	for unwanted in a a-base a-themes a-meta dkms linux-headers broadcom-wl-dkms \
		linux-firmware-atheros linux-firmware-broadcom linux-firmware-cirrus \
		linux-firmware-marvell linux-firmware-mediatek linux-firmware-other \
		linux-firmware-realtek linux-firmware-ti; do
		if grep -qx "$unwanted" <<<"$pkgs"; then
			fail "packages.x86_64 still contains live-unneeded package: $unwanted"
		else
			pass "packages.x86_64 omits live-unneeded $unwanted"
		fi
	done
	for need in linux-firmware-amd linux-firmware-amdgpu linux-firmware-intel \
		linux-firmware-nvidia linux-firmware-radeon; do
		if grep -qx "$need" <<<"$pkgs"; then
			pass "packages.x86_64 contains GPU firmware $need"
		else
			fail "packages.x86_64 lacks GPU firmware: $need"
		fi
	done
fi

# live pacman.conf must reach the offline repo via /etc/pacman.d/a.conf and
# a.conf must use file:///run/a-repo/$arch.
if grep -q '^Include = /etc/pacman.d/a.conf$' "$ISO_DIR/airootfs/etc/pacman.conf" &&
	grep -q '^\[a\]$' "$ISO_DIR/airootfs/etc/pacman.d/a.conf" &&
	grep -q 'file:///run/a-repo/\$arch' "$ISO_DIR/airootfs/etc/pacman.d/a.conf"; then
	pass "live pacman.conf -> a.conf -> /run/a-repo/\$arch"
else
	fail "live pacman.conf / a.conf repo wiring mismatch"
fi
if grep -q '^\[a\]$' "$ISO_DIR/pacman.conf" &&
	grep -q 'file:///usr/share/a/repo/\$arch' "$ISO_DIR/pacman.conf"; then
	pass "build-time pacman.conf -> [a] /usr/share/a/repo/\$arch"
else
	fail "build-time pacman.conf does not point at [a] /usr/share/a/repo/\$arch"
fi
if grep -q '^Include = /etc/pacman.d/a.conf$' "$ISO_DIR/airootfs/usr/share/a/target-pacman.conf"; then
	pass "target-pacman.conf includes /etc/pacman.d/a.conf"
else
	fail "target-pacman.conf does not include /etc/pacman.d/a.conf"
fi
if [[ -L $ISO_DIR/airootfs/etc/systemd/system/multi-user.target.wants/a-live-init.service ]] &&
	[[ $(readlink "$ISO_DIR/airootfs/etc/systemd/system/multi-user.target.wants/a-live-init.service") == /etc/systemd/system/a-live-init.service ]]; then
	pass "a-live-init.service enabled in live airootfs"
else
	fail "a-live-init.service is not enabled (symlink missing or wrong target)"
fi
if grep -q '^ExecStart=/usr/local/bin/a-offline-repo setup$' "$ISO_DIR/airootfs/etc/systemd/system/a-live-init.service"; then
	pass "a-live-init.service runs a-offline-repo setup"
else
	fail "a-live-init.service ExecStart does not run /usr/local/bin/a-offline-repo setup"
fi
if grep -q '^L+ /run/a-repo ' "$ISO_DIR/airootfs/etc/tmpfiles.d/a-repo.conf" &&
	grep -q '/usr/share/a/repo$' "$ISO_DIR/airootfs/etc/tmpfiles.d/a-repo.conf"; then
	pass "tmpfiles.d exposes /run/a-repo -> /usr/share/a/repo"
else
	fail "tmpfiles.d/a-repo.conf wiring mismatch"
fi
if grep -q '^default 01-a-linux\.conf$' "$ISO_DIR/efiboot/loader/loader.conf"; then
	pass "EFI loader default points at 01-a-linux.conf"
else
	fail "EFI loader.conf does not default to 01-a-linux.conf"
fi
if [[ -f "$DISTRO_DIR/packages/a/tmux.conf" ]] &&
	grep -q 'a-laptop-status' "$DISTRO_DIR/packages/a/tmux.conf" &&
	grep -q 'source-file -q ~/.config/tmux/a-theme.conf' "$DISTRO_DIR/packages/a/tmux.conf"; then
	pass "default tmux.conf uses a-laptop-status and sources the theme fragment"
else
	fail "default tmux.conf missing status helper or theme fragment source"
fi
if [[ -f "$DISTRO_DIR/packages/a/tmux.conf" ]] &&
	grep -q 'set -s set-clipboard on' "$DISTRO_DIR/packages/a/tmux.conf" &&
	grep -q 'terminal-features.*xterm-ghostty:.*clipboard' "$DISTRO_DIR/packages/a/tmux.conf"; then
	pass "default tmux.conf enables the xterm-ghostty clipboard feature and set-clipboard on"
else
	fail "default tmux.conf missing xterm-ghostty terminal features or set-clipboard on"
fi
if grep -q '^set -g allow-passthrough on$' "$DISTRO_DIR/packages/a/tmux.conf" &&
	grep -q '^set -s input-buffer-size 67108864$' "$DISTRO_DIR/packages/a/tmux.conf" &&
	grep -q 'terminal-features.*:kittygraphics' "$DISTRO_DIR/packages/a/tmux.conf" &&
	grep -q '^kitty_storage_limit_mb = 32$' "$DISTRO_DIR/packages/a/config.toml" &&
	grep -q '^kitty_file_media = true$' "$DISTRO_DIR/packages/a/config.toml"; then
	pass "tmux Kitty image bridge, 3.9 feature, 32 MiB image limit and file media configured"
else
	fail "tmux Kitty image bridge, image limit or file media missing"
fi
if grep -q '^set -g mouse on$' "$DISTRO_DIR/packages/a/tmux.conf" &&
	grep -q '^set -g monitor-bell on$' "$DISTRO_DIR/packages/a/tmux.conf" &&
	grep -q '^set -g bell-action any$' "$DISTRO_DIR/packages/a/tmux.conf" &&
	grep -q '^set -g visual-bell on$' "$DISTRO_DIR/packages/a/tmux.conf" &&
	grep -q 'window_bell_flag' "$DISTRO_DIR/packages/a/tmux.conf" &&
	grep -q 'window_bell_flag' "$DISTRO_DIR/themes/templates/tmux/a-theme.conf.tmpl" &&
	grep -q 'MouseUp1Control0' "$DISTRO_DIR/packages/a/tmux.conf" &&
	grep -q 'MouseUp1Control4' "$DISTRO_DIR/packages/a/tmux.conf" &&
	grep -q 'MouseUp1StatusRight' "$DISTRO_DIR/packages/a/tmux.conf" &&
	grep -q 'range=control|4' "$DISTRO_DIR/themes/templates/tmux/a-theme.conf.tmpl" &&
	grep -q 'range=control|3' "$DISTRO_DIR/themes/templates/tmux/a-theme.conf.tmpl" &&
	grep -q -- '--details' "$DISTRO_DIR/system/a-laptop-status" &&
	grep -q -- '--pick' "$DISTRO_DIR/system/a-laptop-status"; then
	pass "tmux mouse, bells, status click ranges and helper detail/picker views configured"
else
	fail "tmux mouse/bell/status click configuration or helper views missing"
fi
if ! grep -qE '^bind(-key)? [GB]([[:space:]]|$)' "$DISTRO_DIR/packages/a/tmux.conf"; then
	pass "default tmux.conf adds no extra key bindings"
else
	fail "default tmux.conf should not add extra key bindings"
fi
if grep -q '^set -g @a_bg black$' "$DISTRO_DIR/packages/a/tmux.conf" &&
	grep -q 'pane-mode-changed.*cursor-colour' "$DISTRO_DIR/packages/a/tmux.conf" &&
	grep -q 'WheelUpPane.*set -pF cursor-colour' "$DISTRO_DIR/packages/a/tmux.conf" &&
	grep -q 'WheelDownPane.*set -pF cursor-colour' "$DISTRO_DIR/packages/a/tmux.conf" &&
	grep -qF "set -g @a_bg '{{bg}}'" "$DISTRO_DIR/themes/templates/tmux/a-theme.conf.tmpl"; then
	pass "tmux hides the pinned copy-mode cursor while scrolling history"
else
	fail "tmux copy-mode cursor hiding or theme background hook missing"
fi
# OpenSSH plumbing: must be in a-install's plan, the ISO closure and a-meta.
if grep -qE '^[[:space:]]*local -a required_pkgs=\(.*[[:space:]]openssh([[:space:]]|\))' \
	"$ISO_DIR/airootfs/usr/local/bin/a-install"; then
	pass "a-install required_pkgs includes openssh"
else
	fail "a-install required_pkgs lacks openssh"
fi
if grep -qE '^[[:space:]]*openssh[[:space:]]*$' \
	< <(sed -n '/^CLOSURE_REQUIRED=(/,/^)/p' "$SCRIPT_DIR/build-iso.sh"); then
	pass "build-iso.sh CLOSURE_REQUIRED includes openssh"
else
	fail "build-iso.sh CLOSURE_REQUIRED lacks openssh"
fi
if grep -qE "^[[:space:]]*'openssh'[[:space:]]*$" \
	< <(sed -n '/^depends=(/,/^)/p' "$DISTRO_DIR/packages/a-meta/PKGBUILD"); then
	pass "a-meta depends includes openssh"
else
	fail "a-meta depends lacks openssh"
fi
if [[ ! -e "$DISTRO_DIR/system/a-update" && ! -e "$SCRIPT_DIR/test-a-update.sh" ]]; then
	pass "custom a-update wrapper and tests removed (vanilla pacman)"
else
	fail "custom a-update wrapper or tests still present"
fi
if grep -q -- '--zram)' "$ISO_DIR/airootfs/usr/local/bin/a-install" &&
	grep -q 'zram-generator.conf' "$ISO_DIR/airootfs/usr/local/bin/a-install" &&
	grep -qE '^[[:space:]]*zram-generator[[:space:]]*$' \
		<(sed -n '/^CLOSURE_REQUIRED=(/,/^)/p' "$SCRIPT_DIR/build-iso.sh"); then
	pass "installer --zram option, zram-generator config and ISO closure present"
else
	fail "zram installer option or closure missing"
fi
if grep -q '^set -g history-limit 100000$' "$DISTRO_DIR/packages/a/tmux.conf" &&
	grep -q '^limit = 100000' "$DISTRO_DIR/packages/a/config.toml"; then
	pass "large lazy scrollback defaults configured for a and tmux"
else
	fail "large scrollback defaults missing"
fi
if grep -q '^fast_tmux_status()' "$DISTRO_DIR/system/a-laptop-status" &&
	grep -q -- '--rescan no' "$DISTRO_DIR/system/a-laptop-status"; then
	pass "a-laptop-status has no-scan fast tmux path"
else
	fail "a-laptop-status fast tmux/no-scan path missing"
fi
shopt -s nullglob
presets=("$DISTRO_DIR"/system/*.preset)
shopt -u nullglob
if ((${#presets[@]} > 0)) && grep -qsE '^[[:space:]]*enable[[:space:]]+a@tty1\.service([[:space:]]|$)' "${presets[@]}"; then
	pass "systemd preset enables a@tty1.service"
else
	fail "no systemd preset enables a@tty1.service"
fi
if ((${#presets[@]} > 0)) && grep -qsE '^[[:space:]]*disable[[:space:]]+sshd\.service([[:space:]]|$)' "${presets[@]}"; then
	pass "systemd preset keeps sshd.service disabled"
else
	fail "no systemd preset explicitly disables sshd.service"
fi

# --- a-appearance compile/tests (when a compatible Zig is available) ----------------
zig_cmd=()
if command -v mise >/dev/null 2>&1; then
	zig_cmd=(mise exec -- zig)
elif command -v zig >/dev/null 2>&1; then
	zig_v=$(zig version 2>/dev/null || true)
	if [[ $zig_v == 0.17.* ]]; then zig_cmd=(zig); fi
fi
if ((${#zig_cmd[@]} > 0)); then
	if (cd "$DISTRO_DIR/appearance" && "${zig_cmd[@]}" build test >"$TMP/err" 2>&1); then
		pass "a-appearance builds and tests (${zig_cmd[*]})"
	else
		fail "a-appearance build/test failed:"
		sed 's/^/    /' "$TMP/err" >&2
	fi
else
	skip "no compatible zig/mise for a-appearance build check"
fi
if [[ ! -f "$DISTRO_DIR/packages/a-themes/PKGBUILD" ]] ||
	grep -q '^arch=('"'"'any'"'"')' "$DISTRO_DIR/packages/a-themes/PKGBUILD"; then
	fail "a-themes PKGBUILD must not declare arch=('any') (it ships a compiled binary)"
fi
if [[ ! -f "$DISTRO_DIR/packages/a-meta/PKGBUILD" ]] ||
	! grep -q "^arch=('any')" "$DISTRO_DIR/packages/a-meta/PKGBUILD"; then
	fail "a-meta PKGBUILD must declare arch=('any')"
fi
for zig_pkg in a a-themes; do
	if ! grep -q -- '-Dcpu=baseline' "$DISTRO_DIR/packages/$zig_pkg/PKGBUILD"; then
		fail "$zig_pkg PKGBUILD must build Zig code with -Dcpu=baseline (never the host CPU)"
	fi
done
pass "Zig packages build for the baseline CPU"

# --- repo-add / keyring placeholder guard ------------------------------------------
if [[ -n $(find "$DISTRO_DIR" -type f \( -name '*.key' -o -name '*.sec' -o -name 'private*.asc' -o -name 'secring*' \) -print -quit) ]]; then
	fail "possible private key material in distro/ (never commit private keys)"
else
	pass "no private key material found in distro/"
fi

# --- legacy installed-name guard ---------------------------------------------------
# Installed paths, package names, repo names, live helper names and old
# DISTRO_* environment variables are rejected.
legacy_re='(/usr/share/distro\b|/usr/lib/distro\b|/etc/distro\b|/run/distro-repo\b|/usr/share/distro-keyring\b|/usr/share/pacman/keyrings/distro\b|/etc/pacman\.d/distro\b|/usr/bin/distro-|/usr/local/bin/distro-|\bdistro\.db\b|\bdistro\.files\b|\bdistro\.conf\b|\bdistro\.gpg\b|\bdistro\.preset\b|\bdistro-online\.conf\b|\bdistro-(base|themes|keyring|appearance|install|offline-repo|live-init|update|doctor|logind|brightness|led|volume|repo)\b|\[distro\])'
legacy_roots=(
	"$SCRIPT_DIR"
	"$DISTRO_DIR/iso"
	"$DISTRO_DIR/system"
	"$DISTRO_DIR/packages"
	"$DISTRO_DIR/themes"
	"$DISTRO_DIR/appearance/src"
)
if [[ -f "$DISTRO_DIR/appearance/build.zig" ]]; then
	legacy_roots+=("$DISTRO_DIR/appearance/build.zig")
fi
legacy_hits=
for root in "${legacy_roots[@]}"; do
	[[ -e $root ]] || continue
	if [[ -f $root ]]; then
		hits=$(grep -nIH -E "$legacy_re" -- "$root" 2>/dev/null || true)
	else
		hits=$(grep -nIHr -E "$legacy_re" \
			--exclude=lint.sh \
			--exclude-dir=out \
			--exclude-dir=.zig-cache \
			--exclude-dir=zig-cache \
			--exclude-dir=zig-out \
			-- "$root" 2>/dev/null || true)
	fi
	if [[ -n $hits ]]; then
		legacy_hits+="$hits"$'\n'
	fi
done
if [[ -n $legacy_hits ]]; then
	fail "legacy installed names or DISTRO_* env vars remain (use a-*/[a]/* and A_* only):"
	printf '%s' "$legacy_hits" | sed 's/^/    /' >&2
else
	pass "no legacy installed names in scripts/ISO/packages/system"
fi

# --- script self-tests -------------------------------------------------------------
for test_name in test-publish-github.sh test-system-helpers.sh test-shell-integration.sh; do
	test_path="$SCRIPT_DIR/$test_name"
	if [[ ! -f $test_path ]]; then
		if [[ $test_name == test-system-helpers.sh ]]; then
			skip "$test_name not present"
		else
			fail "missing test script $test_name"
		fi
		continue
	fi
	if bash "$test_path" >"$TMP/$test_name.out" 2>&1; then
		pass "ran $test_name"
	else
		fail "$test_name failed:"
		sed 's/^/    /' "$TMP/$test_name.out" >&2
	fi
done

if ((FAIL > 0)); then
	printf '\nlint: %d failure(s)\n' "$FAIL" >&2
	exit 1
fi
printf '\nlint: all checks passed\n'
