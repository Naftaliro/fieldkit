#!/usr/bin/env bash
# Installs what is needed to build and test the fieldkit image on Debian/Ubuntu.
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "Run as root: sudo bash $0"; exit 1; }
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends \
  grub-pc-bin grub-efi-amd64-bin grub2-common dosfstools mtools fdisk \
  unzip curl ca-certificates shellcheck \
  qemu-system-x86 ovmf netpbm podman
for c in shellcheck qemu-system-x86_64 grub-install mformat podman sfdisk mkfs.vfat; do
  printf '%-22s %s\n' "$c" "$(command -v "$c" || echo MISSING)"
done
