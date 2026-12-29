#!/usr/bin/env bash
# shellcheck disable=SC2034
# archiso profile for the distro offline installer image.
# Derived from archiso's releng profile (see the parameter docs in archiso's
# docs/README.profile.rst). This directory is copied to a scratch workdir by
# distro/ci/build-iso.sh, which injects the built offline repository into
# airootfs/usr/share/distro/repo/ before running mkarchiso.

iso_name="distro"
# Fixed volume label (<= 32 chars, A-Z0-9_) so offline tooling and the QEMU
# smoke test can reference it without parsing build output.
iso_label="DISTRO_LIVE"
iso_publisher="distro project"
iso_application="distro offline installer"
iso_version="${DISTRO_ISO_VERSION:-0.1.0}"
install_dir="arch"
buildmodes=('iso')
bootmodes=('bios.syslinux' 'uefi.systemd-boot')
pacman_conf="pacman.conf"
airootfs_image_type="squashfs"
# The offline repository inside airootfs consists of already-compressed zstd
# packages; use zstd at a moderate level instead of slow xz on incompressible
# data.
airootfs_image_tool_options=('-comp' 'zstd' '-Xcompression-level' '6' '-b' '1M')

file_permissions=(
  ["/etc/shadow"]="0:0:400"
  ["/usr/local/bin/distro-install"]="0:0:755"
  ["/usr/local/bin/distro-offline-repo"]="0:0:755"
)
