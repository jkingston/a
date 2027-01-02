#!/usr/bin/env bash
# test-iso-qemu.sh — no-network offline install smoke test in QEMU.
#
# What it does (on an Arch host with qemu, edk2-ovmf, xorriso, archiso):
#   1. uses --iso FILE (or builds one with build-iso.sh when omitted)
#   2. extracts vmlinuz + initramfs from the ISO and boots them under OVMF
#      (UEFI, so /sys/firmware/efi exists and systemd-boot can be installed)
#      with `-nic none` (no network device at all) and serial console output
#   3. logs into the live environment over ttyS0 (auto-login drop-in shipped in
#      the live airootfs; only active when console=ttyS0 is on the kernel cmdline)
#   4. runs `a-install --yes --disk /dev/vda ...` unattended against a
#      scratch disk, so the offline repo, pacstrap, keyring and package closure
#      are exercised end to end
#   5. verifies the target from the live environment:
#        arch-chroot /target a-doctor
#        arch-chroot /target systemctl is-enabled a@tty1.service
#        arch-chroot /target pacman -Q a a-base a-themes a-keyring a-meta
#        no legacy User= drop-in, loader entry and target pacman repo config exist
#   6. powers the guest off and reports PASS/FAIL with the serial log path
#
# Direct kernel boot with `archisodevice=/dev/sr0` finds the ISO attached as a
# CD-ROM. Boot is UEFI/OVMF; set OVMF_CODE / OVMF_VARS if auto-detection fails.

set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

ISO=${A_ISO:-}
OUT_DIR=${A_OUT:-$SCRIPT_DIR/out}
WORK_ROOT=${A_QEMU_WORK:-$OUT_DIR/qemu-smoke}
DISK_SIZE=${A_QEMU_DISK_SIZE:-16G}
MEM_MB=${A_QEMU_MEM:-4096}
CPUS=${A_QEMU_CPUS:-2}
ACCEL=${A_QEMU_ACCEL:-auto}
BOOT_TIMEOUT=${A_QEMU_BOOT_TIMEOUT:-600}
INSTALL_TIMEOUT=${A_QEMU_INSTALL_TIMEOUT:-3600}
VERIFY_TIMEOUT=${A_QEMU_VERIFY_TIMEOUT:-600}
GUEST_USER=${A_QEMU_USER:-tester}
GUEST_PASSWORD=${A_QEMU_PASSWORD:-tester}
GUEST_HOST=${A_QEMU_HOSTNAME:-a-qemu}
ZRAM=0
ENCRYPT=0
KEEP=0
DRY_RUN=${DRY_RUN:-0}
OVMF_CODE=${OVMF_CODE:-}
OVMF_VARS=${OVMF_VARS:-}

usage() {
	cat <<'EOF'
Usage: test-iso-qemu.sh [options]

Automated offline-install smoke test of the live ISO in QEMU with no network
device. Requires: qemu-system-x86_64, edk2-ovmf, xorriso, archiso (for
build-iso.sh unless --iso is given), plus KVM for reasonable speed.

Options:
  --iso FILE           ISO to test (default: $A_ISO, otherwise build one
                       with distro/ci/build-iso.sh)
  --work DIR           scratch dir (default: $A_QEMU_WORK or <out>/qemu-smoke)
  --disk-size SIZE     qcow/raw virtual disk size (default: 16G)
  --mem MB             guest RAM in MiB (default: 4096)
  --cpus N             guest vCPUs (default: 2)
  --accel auto|kvm|tcg KVM acceleration (default: auto: kvm when /dev/kvm is writable)
  --boot-timeout SEC   live shell ready timeout (default: 600)
  --install-timeout SEC  a-install timeout (default: 3600)
  --user NAME          user created in the guest (default: tester)
  --password PASS      its password (default: tester)
  --hostname NAME      guest hostname (default: a-qemu)
  --zram               install with a-install --zram and verify zram setup
  --encrypt            install with a-install --encrypt (LUKS2 root) and verify it
  --keep               keep the scratch disk and logs
  --dry-run            print the plan and QEMU invocation only
  -h, --help           show this help

Environment: A_ISO, A_QEMU_*, OVMF_CODE, OVMF_VARS, DRY_RUN.
Result: exit 0 on PASS, 1 on any failure. Serial console log is kept at
<work>/run-*/serial.log (or printed on failure with --keep absent it is copied
next to the work root as last-serial.log).
EOF
}

while (($#)); do
	case $1 in
	-h | --help)
		usage
		exit 0
		;;
	--iso)
		(($# >= 2)) || die "--iso requires a value"
		ISO=$2
		shift 2
		;;
	--work)
		(($# >= 2)) || die "--work requires a value"
		WORK_ROOT=$2
		shift 2
		;;
	--disk-size)
		(($# >= 2)) || die "--disk-size requires a value"
		DISK_SIZE=$2
		shift 2
		;;
	--mem)
		(($# >= 2)) || die "--mem requires a value"
		MEM_MB=$2
		shift 2
		;;
	--cpus)
		(($# >= 2)) || die "--cpus requires a value"
		CPUS=$2
		shift 2
		;;
	--accel)
		(($# >= 2)) || die "--accel requires a value"
		ACCEL=$2
		shift 2
		;;
	--boot-timeout)
		(($# >= 2)) || die "--boot-timeout requires a value"
		BOOT_TIMEOUT=$2
		shift 2
		;;
	--install-timeout)
		(($# >= 2)) || die "--install-timeout requires a value"
		INSTALL_TIMEOUT=$2
		shift 2
		;;
	--user)
		(($# >= 2)) || die "--user requires a value"
		GUEST_USER=$2
		shift 2
		;;
	--password)
		(($# >= 2)) || die "--password requires a value"
		GUEST_PASSWORD=$2
		shift 2
		;;
	--hostname)
		(($# >= 2)) || die "--hostname requires a value"
		GUEST_HOST=$2
		shift 2
		;;
	--zram)
		ZRAM=1
		shift
		;;
	--encrypt)
		ENCRYPT=1
		shift
		;;
	--keep)
		KEEP=1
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

for n in BOOT_TIMEOUT INSTALL_TIMEOUT VERIFY_TIMEOUT MEM_MB CPUS; do
	[[ ${!n} =~ ^[0-9]+$ ]] || die "invalid numeric value for $n: ${!n}"
done
[[ $DISK_SIZE =~ ^[0-9]+[GM]$ ]] || die "invalid --disk-size '$DISK_SIZE' (e.g. 16G)"
[[ $GUEST_USER =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "invalid --user '$GUEST_USER'"
case $ACCEL in
auto | kvm | tcg) ;;
*) die "invalid --accel '$ACCEL' (auto, kvm or tcg)" ;;
esac

# --- locate OVMF -----------------------------------------------------------------
find_ovmf() {
	local dir code vars base
	if [[ -n $OVMF_CODE || -n $OVMF_VARS ]]; then
		[[ -r $OVMF_CODE && -r $OVMF_VARS ]] ||
			die "OVMF_CODE and OVMF_VARS must both point to readable files"
		OVMF_CODE_FILE=$OVMF_CODE
		OVMF_VARS_FILE=$OVMF_VARS
		return 0
	fi
	for dir in /usr/share/edk2/x64 /usr/share/edk2-ovmf/x64 /usr/share/OVMF; do
		for base in OVMF_CODE.4m.fd OVMF_CODE.fd OVMF_CODE.secboot.fd; do
			code="$dir/$base"
			[[ -r $code ]] || continue
			vars="$dir/OVMF_VARS${base#OVMF_CODE}"
			if [[ ! -r $vars ]]; then
				vars="$dir/OVMF_VARS.fd"
			fi
			if [[ -r $vars ]]; then
				OVMF_CODE_FILE=$code
				OVMF_VARS_FILE=$vars
				return 0
			fi
		done
	done
	return 1
}

if ((!DRY_RUN)); then
	require_cmds qemu-system-x86_64 xorriso truncate
	find_ovmf || die "OVMF firmware not found (install edk2-ovmf or set OVMF_CODE/OVMF_VARS)"
fi

accel=$ACCEL
if [[ $accel == auto ]]; then
	if [[ -w /dev/kvm ]]; then accel=kvm; else accel=tcg; fi
fi

# --- ISO ---------------------------------------------------------------------------
if [[ -z $ISO ]]; then
	if ((DRY_RUN)); then
		printf '[dry-run] %q --out %q\n' "$SCRIPT_DIR/build-iso.sh" "$OUT_DIR"
		ISO="$OUT_DIR/iso/a-0.1.0-x86_64.iso"
	else
		log "no --iso given; building one with build-iso.sh"
		"$SCRIPT_DIR/build-iso.sh" --out "$OUT_DIR"
		ISO=$(find "$OUT_DIR/iso" -maxdepth 1 -type f -name 'a-*.iso' | LC_ALL=C sort | tail -n1)
		[[ -n $ISO ]] || die "build-iso.sh did not produce an ISO in $OUT_DIR/iso"
	fi
fi
if ((!DRY_RUN)); then
	[[ -r $ISO ]] || die "ISO not readable: $ISO"
fi

mkdir -p -- "$WORK_ROOT"
WORK_ROOT=$(cd -- "$WORK_ROOT" && pwd -P)
RUN_DIR=$(mktemp -d "${WORK_ROOT%/}/run.XXXXXX")
SERIAL_LOG="$RUN_DIR/serial.log"
DISK_IMG="$RUN_DIR/disk.raw"
VARS_IMG="$RUN_DIR/OVMF_VARS.fd"
LAST_LOG="$WORK_ROOT/last-serial.log"

QEMU_PID=
QEMU_IN_FD=
QEMU_OUT_FD=

cleanup() {
	local rc=$?
	if [[ -n $QEMU_PID ]] && kill -0 "$QEMU_PID" 2>/dev/null; then
		kill "$QEMU_PID" 2>/dev/null || true
		wait "$QEMU_PID" 2>/dev/null || true
	fi
	if ((!KEEP)) && [[ -f $SERIAL_LOG ]]; then
		cp -f -- "$SERIAL_LOG" "$LAST_LOG" 2>/dev/null || true
	fi
	if ((!KEEP)); then
		rm -rf -- "$RUN_DIR"
	fi
	return "$rc"
}
trap cleanup EXIT

# --- guest command line ------------------------------------------------------------
printf -v GUEST_HOST_Q '%q' "$GUEST_HOST"
printf -v GUEST_USER_Q '%q' "$GUEST_USER"
printf -v GUEST_PASSWORD_Q '%q' "$GUEST_PASSWORD"
INSTALL_CMD="a-install --yes --disk /dev/vda --target /target --hostname $GUEST_HOST_Q --user $GUEST_USER_Q --password $GUEST_PASSWORD_Q"
((ZRAM)) && INSTALL_CMD+=" --zram"
((ENCRYPT)) && INSTALL_CMD+=" --encrypt"
# a-install unmounts the target on success, so remount the root partition
# (GPT layout: p1 ESP, p2 root) before inspecting the installed system.
# a@tty1 uses the login-prompt getty replacement, so no legacy User= drop-in
# may exist.
if ((ENCRYPT)); then
	ROOT_MOUNT="printf '%s' $GUEST_PASSWORD_Q | cryptsetup open --key-file - /dev/vda2 target-root && mount /dev/mapper/target-root /target"
	EXTRA_VERIFY_CMD="arch-chroot /target pacman -Q cryptsetup && grep -q 'x-initrd.attach' /target/etc/crypttab && grep -q 'password-cache=yes' /target/etc/crypttab && grep -q 'sd-encrypt' /target/etc/mkinitcpio.conf.d/10-a-boot.conf && grep -qx 'A_LOGIN_USER=$GUEST_USER' /target/etc/a/session.conf && grep -q 'root=/dev/mapper/a-root' /target/boot/loader/entries/arch.conf && grep -Eq '^UUID=.*[[:space:]]/[[:space:]]' /target/etc/fstab && test -x /target/usr/bin/a-user && cryptsetup luksDump --dump-json-metadata /dev/vda2 | grep -q 'type.*a-user'"
else
	ROOT_MOUNT="mount /dev/vda2 /target"
	EXTRA_VERIFY_CMD="grep -qx 'A_LOGIN_USER=$GUEST_USER' /target/etc/a/session.conf && ! grep -q 'root=/dev/mapper/a-root' /target/boot/loader/entries/arch.conf && grep -Eq '^UUID=.*[[:space:]]/[[:space:]]' /target/etc/fstab"
fi
VERIFY_CMD="pacman -Sy --noconfirm >/dev/null && pacman -Si a-broadcom-wl >/dev/null && mkdir -p /target /target/boot && $ROOT_MOUNT && mount /dev/vda1 /target/boot && arch-chroot /target a-doctor && arch-chroot /target systemctl is-enabled a@tty1.service && arch-chroot /target pacman -Q a a-base a-themes a-splash a-keyring a-meta openssh plymouth base-devel git paru-bin wifitui-bin btop tmux neovim ttf-cascadia-code-nerd ttf-cascadia-mono-nerd ttf-jetbrains-mono-nerd ttf-firacode-nerd ttf-nerd-fonts-symbols-mono && test -x /target/usr/bin/paru && test -x /target/usr/bin/wifitui && test -x /target/usr/bin/ssh && test -x /target/usr/bin/sshd && test -x /target/usr/bin/ssh-keygen && arch-chroot /target ssh -V 2>&1 | grep -q '^OpenSSH_' && arch-chroot /target systemctl is-enabled sshd.service 2>&1 | grep -qx disabled && test -x /target/usr/bin/a-laptop-status && test -x /target/usr/bin/a-user && test ! -e /target/usr/bin/a-update && test -f /target/usr/share/a/tmux.conf && test -f /target/etc/skel/.config/tmux/tmux.conf && grep -q a-laptop-status /target/usr/share/a/tmux.conf && grep -q '^set -g mouse on$' /target/usr/share/a/tmux.conf && grep -q '^set -g visual-bell on$' /target/usr/share/a/tmux.conf"
VERIFY_CMD2="test -f /target/home/$GUEST_USER/.config/tmux/tmux.conf && test -f /target/usr/share/a/shell/a.bash && test -f /target/usr/share/a/shell/a.zsh && test -f /target/usr/share/a/shell/a.fish && test -f /target/etc/profile.d/a-shell-integration.sh && test -f /target/etc/profile.d/a-tmux.sh && test -f /target/etc/fish/conf.d/a.fish && grep -qF /usr/share/a/shell/a.bash /target/home/$GUEST_USER/.bashrc && arch-chroot /target a --print-terminfo | grep -q '^xterm-ghostty|' && test -f /target/home/$GUEST_USER/.config/a/config.toml && test ! -e /target/usr/bin/a-aur && arch-chroot /target a-laptop-status --help >/dev/null && arch-chroot /target a-user --help >/dev/null && arch-chroot /target paru --version >/dev/null && arch-chroot /target wifitui --version >/dev/null && test -f /target/usr/share/a/themes/solarized-dark.toml && grep -q CaskaydiaCove /target/usr/share/a/config.toml && grep -q solarized-dark /target/usr/share/a/config.toml && test -f /target/usr/share/fonts/TTF/CaskaydiaCoveNerdFontMono-Regular.ttf && test ! -e /target/usr/share/fonts/TTF/CaskaydiaCoveNerdFont-Regular.ttf && test ! -e /target/etc/systemd/system/a@tty1.service.d/10-user.conf && test -f /target/boot/loader/entries/arch.conf"
VERIFY_CMD3="grep -q '^\\[a\\]' /target/etc/pacman.d/a.conf && grep -q '^Server = ' /target/etc/pacman.d/a.conf && grep -Eq '^[[:space:]]*Server[[:space:]]*=' /target/etc/pacman.d/mirrorlist && ! find /target/var/cache/pacman/pkg -mindepth 1 -print -quit 2>/dev/null | grep -q . && test ! -e /target/usr/share/man/man1/a.1 && stat -c %a /target/etc/pacman.d/gnupg | grep -qx 755 && grep -qx 'timeout 0' /target/boot/loader/loader.conf && grep -qx 'editor no' /target/boot/loader/loader.conf && test -s /target/etc/machine-id && test -L /target/etc/systemd/system/systemd-firstboot.service && find /target/var/cache/fontconfig -type f -print -quit 2>/dev/null | grep -q . && test -f /target/etc/pam.d/a-login && test -f /target/etc/pam.d/a-lock && test -f /target/usr/lib/sysusers.d/a-greeter.conf && arch-chroot /target id -u a-greeter >/dev/null && grep -q 'system-auth' /target/etc/pam.d/a-login && grep -q 'system-auth' /target/etc/pam.d/a-lock && grep -qE '^ExecStart=.*--broker.*--vt=%I' /target/usr/lib/systemd/system/a@.service && grep -q systemd-user-sessions /target/usr/lib/systemd/system/a@.service && grep -q plymouth-start /target/usr/lib/systemd/system/a@.service && ! grep -q plymouth-quit-wait /target/usr/lib/systemd/system/a@.service && test -f /target/usr/lib/systemd/system/systemd-user-sessions.service.d/10-a-no-network.conf && ! grep -Eq '^After=.*network\.target' /target/usr/lib/systemd/system/systemd-user-sessions.service.d/10-a-no-network.conf && grep -q '^HOOKS=.*plymouth' /target/etc/mkinitcpio.conf.d/10-a-boot.conf && test -f /target/usr/share/plymouth/themes/a/a.plymouth && test -f /target/usr/share/plymouth/themes/a-solarized-dark-prompt/a-solarized-dark-prompt.plymouth && test -f /target/usr/share/a/splash/catalog.tsv && grep -q '^Theme=a$' /target/etc/plymouth/plymouthd.conf && grep -q 'Type=notify' /target/usr/lib/systemd/system/a@.service.d/10-splash.conf && grep -q 'splash loglevel=3 vt.global_cursor_default=0' /target/boot/loader/entries/arch.conf"

if ((ZRAM)); then
	VERIFY_CMD3+=" && arch-chroot /target pacman -Q zram-generator && grep -qx '\[zram0\]' /target/etc/systemd/zram-generator.conf && grep -qx 'zram-size = min(ram / 2, 4096)' /target/etc/systemd/zram-generator.conf && grep -qx 'compression-algorithm = zstd' /target/etc/systemd/zram-generator.conf && grep -qx 'vm.swappiness = 180' /target/etc/sysctl.d/99-zram.conf && grep -q ' zswap.enabled=0$' /target/boot/loader/entries/arch.conf"
else
	VERIFY_CMD3+=" && ! arch-chroot /target pacman -Q zram-generator >/dev/null 2>&1 && test ! -e /target/etc/systemd/zram-generator.conf && ! grep -q 'zswap.enabled=0' /target/boot/loader/entries/arch.conf"
fi

EXTRA_VERIFY_CMD+=" && arch-chroot /target env -i PATH=/usr/bin:/bin A_STATUS_SYSFS=/nonexistent A_STATUS_NET_DIR=/nonexistent A_STATUS_PROFILE= A_STATUS_PLATFORM_PROFILE=/nonexistent A_STATUS_TLP_LAST_PWR=/nonexistent a-laptop-status --tmux >/dev/null"

KERNEL_APPEND="archisobasedir=arch archisodevice=/dev/sr0 console=tty0 console=ttyS0,115200 rd.neednet=0"

if ((DRY_RUN)); then
	log "dry-run: smoke test plan"
	printf '[dry-run] extract kernel+initramfs from %s (xorriso -osirrox on -indev ... -extract /arch/boot/x86_64/...)\n' "$ISO"
	printf '[dry-run] create scratch disk %s (%s) and OVMF vars copy\n' "$DISK_IMG" "$DISK_SIZE"
	printf '[dry-run] qemu-system-x86_64 -machine q35 -accel %s -smp %s -m %s -drive file=%q,format=raw,if=virtio \\\n' "$accel" "$CPUS" "$MEM_MB" "$DISK_IMG"
	printf '    -drive if=pflash,format=raw,readonly=on,file=%q -drive if=pflash,format=raw,file=%q \\\n' "${OVMF_CODE_FILE:-<auto OVMF_CODE>}" "${VARS_IMG}"
	printf '    -cdrom %q -boot d -nic none -display none -monitor none -serial stdio -no-reboot \\\n' "$ISO"
	printf '    -kernel %q -initrd %q -append %q\n' "$RUN_DIR/vmlinuz-linux" "$RUN_DIR/initramfs-linux.img" "$KERNEL_APPEND"
	printf '[dry-run] guest (serial ttyS0): %s\n' "$INSTALL_CMD"
	printf '[dry-run] guest verify: %s && %s && %s\n' "$VERIFY_CMD" "$VERIFY_CMD2" "$VERIFY_CMD3"
	log "dry-run complete; nothing was booted"
	exit 0
fi

# --- extract boot files ------------------------------------------------------------
log "extracting kernel and initramfs from $ISO"
xorriso -osirrox on -indev "$ISO" \
	-extract /arch/boot/x86_64/vmlinuz-linux "$RUN_DIR/vmlinuz-linux" \
	-extract /arch/boot/x86_64/initramfs-linux.img "$RUN_DIR/initramfs-linux.img" \
	>/dev/null 2>"$RUN_DIR/xorriso.log" || {
	cat "$RUN_DIR/xorriso.log" >&2
	die "could not extract /arch/boot/x86_64/{vmlinuz-linux,initramfs-linux.img} from $ISO"
}
[[ -s $RUN_DIR/vmlinuz-linux && -s $RUN_DIR/initramfs-linux.img ]] || die "extracted boot files are empty"

truncate -s "$DISK_SIZE" "$DISK_IMG"
cp -f -- "$OVMF_VARS_FILE" "$VARS_IMG"
chmod u+w "$VARS_IMG"

: >"$SERIAL_LOG"

# --- start QEMU with serial on a coprocess ------------------------------------------
log "booting ISO in QEMU (accel=$accel, disk=$DISK_IMG, no network device)"
if ((MEM_MB < 2048)); then
	warn "guest RAM ${MEM_MB} MiB is low for squashfs + pacstrap; 4096 MiB recommended"
fi

cpu_args=(-cpu max)
if [[ $accel == kvm ]]; then
	cpu_args=(-cpu host)
fi

export KERNEL_APPEND DISK_IMG VARS_IMG OVMF_CODE_FILE ISO
coproc QEMU_PROC {
	exec qemu-system-x86_64 \
		-name a-iso-smoke \
		-machine q35 \
		-accel "$accel" \
		"${cpu_args[@]}" \
		-smp "$CPUS" \
		-m "$MEM_MB" \
		-drive "file=$DISK_IMG,format=raw,if=virtio,cache=unsafe" \
		-drive "if=pflash,format=raw,readonly=on,file=$OVMF_CODE_FILE" \
		-drive "if=pflash,format=raw,file=$VARS_IMG" \
		-cdrom "$ISO" \
		-boot d \
		-nic none \
		-display none \
		-monitor none \
		-serial stdio \
		-no-reboot \
		-kernel "$RUN_DIR/vmlinuz-linux" \
		-initrd "$RUN_DIR/initramfs-linux.img" \
		-append "$KERNEL_APPEND" 2>&1
}
QEMU_PID=$QEMU_PROC_PID
QEMU_IN_FD=${QEMU_PROC[1]}
QEMU_OUT_FD=${QEMU_PROC[0]}

MARKER_LINE=

guest_send() {
	printf '%s\r' "$1" >&"$QEMU_IN_FD"
}

# Wait until a line containing $1 appears in serial output (within $2 seconds).
wait_for_marker() {
	local pattern=$1 timeout=$2 deadline line clean rc
	deadline=$((SECONDS + timeout))
	MARKER_LINE=
	while ((SECONDS < deadline)); do
		if IFS= read -r -t 2 line <&"$QEMU_OUT_FD"; then
			printf '%s\n' "$line" >>"$SERIAL_LOG"
			clean=${line//$'\r'/}
			if [[ $clean == *"$pattern"* ]]; then
				MARKER_LINE=$clean
				return 0
			fi
		else
			rc=$?
			if ((rc <= 128)); then
				return 1 # EOF: QEMU exited
			fi
			if ! kill -0 "$QEMU_PID" 2>/dev/null; then
				return 1
			fi
		fi
	done
	return 1
}

dump_log_tail() {
	echo "----- serial.log tail -----" >&2
	tail -n "${1:-60}" "$SERIAL_LOG" >&2 || true
	echo "---------------------------" >&2
}

# Send a shell command plus a completion marker that is not a substring of the
# echoed input (the marker is built from two adjacent quoted strings so the
# echoed command line cannot match the output pattern).
run_guest_cmd() {
	local cmd=$1 timeout=$2 wrapped rc
	wrapped="${cmd} ; __a_rc=\$?; printf '\\n__A_%s_%s__\\n' DONE \"\$__a_rc\""
	if ! guest_send "$wrapped"; then
		warn "failed to write to QEMU serial (did QEMU exit?)"
		return 1
	fi
	if ! wait_for_marker '__A_DONE_' "$timeout"; then
		warn "timed out after ${timeout}s waiting for guest command to finish"
		dump_log_tail 80
		return 1
	fi
	rc=${MARKER_LINE##*__A_DONE_}
	rc=${rc%%__*}
	[[ $rc =~ ^[0-9]+$ ]] || rc=1
	return "$rc"
}

# --- wait for the live shell on ttyS0 ------------------------------------------------
log "waiting for live shell on ttyS0 (boot timeout ${BOOT_TIMEOUT}s)"
shell_ready=0
boot_deadline=$((SECONDS + BOOT_TIMEOUT))
while ((SECONDS < boot_deadline)); do
	# Split the marker in the typed input so only real output matches.
	if guest_send 'echo "__A_SMOKE_""READY__"'; then
		if wait_for_marker '__A_SMOKE_READY__' 8; then
			shell_ready=1
			break
		fi
	fi
	if ! kill -0 "$QEMU_PID" 2>/dev/null; then
		break
	fi
done
if ((!shell_ready)); then
	dump_log_tail 100
	die "live environment shell did not come up on ttyS0 within ${BOOT_TIMEOUT}s"
fi
log "live shell is ready"

# --- offline install -------------------------------------------------------------------
log "running offline install in guest (timeout ${INSTALL_TIMEOUT}s; this dominates runtime)"
rc=0
run_guest_cmd "$INSTALL_CMD" "$INSTALL_TIMEOUT" || rc=$?
if ((rc != 0)); then
	dump_log_tail 120
	die "a-install failed inside the guest (rc=$rc); serial log copied to $LAST_LOG"
fi
log "a-install finished successfully"

# --- verify target ---------------------------------------------------------------------
log "verifying installed target in guest (a-doctor, services, packages, boot files)"
rc=0
for verify_cmd in "$VERIFY_CMD" "$VERIFY_CMD2" "$VERIFY_CMD3"; do
	run_guest_cmd "$verify_cmd" "$VERIFY_TIMEOUT" || { rc=$?; break; }
done
if ((rc == 0)); then
	run_guest_cmd "$EXTRA_VERIFY_CMD" "$VERIFY_TIMEOUT" || rc=$?
fi
if ((rc != 0)); then
	dump_log_tail 120
	die "target verification failed inside the guest (rc=$rc); serial log copied to $LAST_LOG"
fi
log "target verification passed"

# --- shut down ---------------------------------------------------------------------------
guest_send 'sync; poweroff -f' || true
eval "exec ${QEMU_IN_FD}>&-" 2>/dev/null || true
QEMU_IN_FD=
for _ in $(seq 1 30); do
	if ! kill -0 "$QEMU_PID" 2>/dev/null; then
		break
	fi
	sleep 1
done
if kill -0 "$QEMU_PID" 2>/dev/null; then
	kill "$QEMU_PID" 2>/dev/null || true
fi
wait "$QEMU_PID" 2>/dev/null || true
QEMU_PID=

log "PASS: offline install smoke test succeeded"
log "serial log: $( ((KEEP)) && echo "$SERIAL_LOG" || echo "$LAST_LOG" )"
