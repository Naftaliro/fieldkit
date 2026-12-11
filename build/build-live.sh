#!/usr/bin/env bash
# Builds the live Linux system that the stick boots for hardware stress tests.
#
#   sudo bash build/build-live.sh
#
# Output in dist/live/:
#   vmlinuz, initrd.img       Debian kernel and initramfs (live-boot)
#   filesystem.squashfs       the system: stress-ng, gpustress, hwtest, monitoring
#                             tools and two NVIDIA drivers
#   live-version.txt          what went in
#
# build/build-image.sh runs this when dist/live/ is missing and puts the files
# on the stick. Run it by hand to rebuild after changing live/, toolkit/hwtest/
# or toolkit/gpustress/.
#
# Two NVIDIA drivers go in, and the stick picks one at boot from the cards it
# finds (live/rootfs/usr/local/sbin/fieldkit-nvidia-setup):
#   current  open kernel modules: GTX 16xx, RTX 20xx and newer
#   legacy   580 branch, proprietary modules: GTX 9xx/10xx, Quadro P-series, Titan V
# Their packages are unpacked with tar; NVIDIA's installer script is never run.
#
# Needs: debootstrap squashfs-tools zstd curl (build/setup-build-host.sh).

set -euo pipefail

SUITE=trixie
MIRROR=http://deb.debian.org/debian
NV_URL=https://download.nvidia.com/XFree86/Linux-x86_64
NV_CURRENT=620.73.04
NV_CURRENT_SHA256=b5f2e2d5da8435b32539304015b89bf7eb22fe0aec8cd6905b7a6e8a9f9b8f1b
NV_LEGACY=580.196.11
NV_LEGACY_SHA256=ffc99e852d31cc0d01d246a35374c8ff18035b4adb328ead4cd06ef878dac57e

# Packages the live system cannot do without, and ones it can.
PKG_CORE="linux-image-amd64 live-boot live-boot-initramfs-tools initramfs-tools zstd
  systemd-sysv systemd-resolved udev kmod dbus iproute2 iputils-ping openssh-server openssh-client
  python3 stress-ng lm-sensors dmidecode pciutils usbutils smartmontools nvme-cli
  ocl-icd-libopencl1 libssl3t64 less nano procps psmisc dosfstools curl ca-certificates ethtool"
PKG_OPTIONAL="ipmitool btop nvtop tmux memtester numactl lshw firmware-realtek"

[ "$(id -u)" = 0 ] || { echo "Run as root: sudo bash $0"; exit 1; }
for c in debootstrap mksquashfs zstd curl sha256sum tar; do
  command -v "$c" >/dev/null 2>&1 || { echo "Missing: $c (run build/setup-build-host.sh)"; exit 1; }
done

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
DIST=$REPO/dist
CACHE=$DIST/cache
OUT=$DIST/live
# A native Linux filesystem with a few GB free: not tmpfs, not a Windows mount.
WORK=${FIELDKIT_WORK:-/var/tmp/fieldkit-live}
ROOT=$WORK/root
BUILDER=$WORK/builder
NV=$WORK/nvidia

step() { printf '\n== %s\n' "$1"; }

unmount_all() {
  local m
  for m in "$BUILDER/proc" "$BUILDER/sys" "$BUILDER" "$ROOT/proc" "$ROOT/sys"; do
    mountpoint -q "$m" 2>/dev/null && umount -l "$m"
  done
  return 0
}
remove_work() {
  unmount_all
  if findmnt -rn -o TARGET | grep -q "^$WORK/"; then
    echo "Something is still mounted under $WORK: not deleting it."; return 1
  fi
  rm -rf --one-file-system "$WORK"
}
trap unmount_all EXIT

# Run a command inside a root tree, with a clean environment.
in_root() {
  local root=$1; shift
  chroot "$root" /usr/bin/env -i HOME=/root TERM=dumb LC_ALL=C DEBIAN_FRONTEND=noninteractive \
    PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin "$@"
}
# Copy a text file from the repo, without Windows line endings.
put() { # SRC DEST MODE
  mkdir -p "$(dirname "$2")"
  sed 's/\r$//' "$1" > "$2"
  chmod "$3" "$2"
}

remove_work
mkdir -p "$WORK" "$CACHE/debs" "$NV"

# --------------------------------------------------------- NVIDIA packages
step "NVIDIA drivers $NV_CURRENT and $NV_LEGACY"
fetch_nv() { # VERSION SHA256
  local f="NVIDIA-Linux-x86_64-$1.run" skip
  [ -f "$CACHE/$f" ] || { curl -fSL --progress-bar -o "$CACHE/$f.part" "$NV_URL/$1/$f"; mv "$CACHE/$f.part" "$CACHE/$f"; }
  echo "$2  $CACHE/$f" | sha256sum -c - >/dev/null \
    || { echo "Checksum mismatch for $f. Delete it from $CACHE and retry."; exit 1; }
  # The package is a shell header followed by a zstd-compressed tar.
  skip=$(head -n 20 "$CACHE/$f" | sed -n 's/^skip=\([0-9]*\)$/\1/p')
  [ -n "$skip" ] || { echo "Unexpected package layout in $f."; exit 1; }
  mkdir -p "$NV/$1"
  tail -n +"$skip" "$CACHE/$f" | zstd -d | tar -x --no-same-owner -C "$NV/$1"
  echo "  $1 checksum ok, unpacked"
}
fetch_nv "$NV_CURRENT" "$NV_CURRENT_SHA256"
fetch_nv "$NV_LEGACY" "$NV_LEGACY_SHA256"

# ------------------------------------------------------------ base system
step "Debian $SUITE base system"
debootstrap --variant=minbase --arch=amd64 --components=main,contrib,non-free-firmware \
  --cache-dir="$CACHE/debs" "$SUITE" "$ROOT" "$MIRROR" > "$WORK/debootstrap.log" 2>&1 \
  || { tail -n 30 "$WORK/debootstrap.log"; exit 1; }
mount -t proc proc "$ROOT/proc"
mount -t sysfs -o ro sysfs "$ROOT/sys"
printf '#!/bin/sh\nexit 101\n' > "$ROOT/usr/sbin/policy-rc.d"; chmod 755 "$ROOT/usr/sbin/policy-rc.d"
printf 'deb %s %s main contrib non-free-firmware\n' "$MIRROR" "$SUITE" > "$ROOT/etc/apt/sources.list"
mkdir -p "$ROOT/etc/initramfs-tools/conf.d"
printf 'COMPRESS=zstd\n' > "$ROOT/etc/initramfs-tools/conf.d/fieldkit.conf"
in_root "$ROOT" apt-get update -qq
# shellcheck disable=SC2086
in_root "$ROOT" apt-get install -y -qq --no-install-recommends $PKG_CORE > "$WORK/apt.log" 2>&1 \
  || { tail -n 40 "$WORK/apt.log"; exit 1; }
for p in $PKG_OPTIONAL; do
  in_root "$ROOT" apt-get install -y -qq --no-install-recommends "$p" >> "$WORK/apt.log" 2>&1 \
    || echo "  optional package not installed: $p"
done
KVER=$(ls "$ROOT/lib/modules" | sort -V | tail -n 1)
echo "  kernel $KVER"

# ------------------------------------------------- modules and gpustress
step "Building NVIDIA kernel modules and gpustress"
mkdir -p "$BUILDER" "$WORK/b-upper" "$WORK/b-work"
mount -t overlay overlay -o "lowerdir=$ROOT,upperdir=$WORK/b-upper,workdir=$WORK/b-work" "$BUILDER"
mount -t proc proc "$BUILDER/proc"
mount -t sysfs -o ro sysfs "$BUILDER/sys"
in_root "$BUILDER" apt-get install -y -qq --no-install-recommends build-essential "linux-headers-$KVER" \
  ocl-icd-opencl-dev > "$WORK/apt-builder.log" 2>&1 || { tail -n 40 "$WORK/apt-builder.log"; exit 1; }
mkdir -p "$BUILDER/build"
sed 's/\r$//' "$REPO/toolkit/gpustress/gpustress.c" > "$BUILDER/build/gpustress.c"
in_root "$BUILDER" gcc -O2 -Wall -o /build/gpustress /build/gpustress.c -lOpenCL -lpthread -lm
build_modules() { # VERSION SOURCE_DIR
  cp -r "$NV/$1/$2" "$BUILDER/build/nv-$1"
  in_root "$BUILDER" make -C "/build/nv-$1" -j"$(nproc)" KERNEL_UNAME="$KVER" \
    NV_EXCLUDE_KERNEL_MODULES="nvidia-drm nvidia-modeset nvidia-peermem" modules > "$WORK/modules-$1.log" 2>&1 \
    || { tail -n 40 "$WORK/modules-$1.log"; exit 1; }
  in_root "$BUILDER" strip --strip-debug "/build/nv-$1/nvidia.ko" "/build/nv-$1/nvidia-uvm.ko"
  echo "  $1 ($2) built"
}
build_modules "$NV_CURRENT" kernel-open
build_modules "$NV_LEGACY" kernel

# ------------------------------------------------------------ NVIDIA files
step "Installing the drivers"
install_nv() { # VERSION ROLE MODULES
  local v=$1 src=$NV/$1 dst=$ROOT/opt/nvidia/$1 f
  mkdir -p "$dst/bin" "$dst/lib" "$dst/modules" "$dst/firmware"
  for f in nvidia-smi nvidia-modprobe nvidia-debugdump nvidia-bug-report.sh; do
    install -m 755 "$src/$f" "$dst/bin/$f"
  done
  for f in libnvidia-ml.so.$v libnvidia-opencl.so.$v libnvidia-nvvm.so.$v libnvidia-nvvm70.so.4 \
           libnvidia-ptxjitcompiler.so.$v libnvidia-tileiras.so.$v libcuda.so.$v; do
    [ -f "$src/$f" ] && install -m 644 "$src/$f" "$dst/lib/$f"
  done
  ldconfig -n "$dst/lib"                       # the .so.1 style links
  cp "$src"/firmware/* "$dst/firmware/"
  cp "$BUILDER/build/nv-$v/nvidia.ko" "$BUILDER/build/nv-$v/nvidia-uvm.ko" "$dst/modules/"
  cp "$src/supported-gpus/supported-gpus.json" "$src/LICENSE" "$dst/"
  printf '{"version": "%s", "role": "%s", "branch": "%s", "modules": "%s"}\n' "$v" "$2" "${v%%.*}" "$3" > "$dst/meta.json"
  echo "  $v ($2): $(du -sh "$dst" | cut -f1)"
}
install_nv "$NV_CURRENT" current open
install_nv "$NV_LEGACY" legacy closed
install -m 755 "$BUILDER/build/gpustress" "$ROOT/usr/local/bin/gpustress"
umount "$BUILDER/proc" "$BUILDER/sys" "$BUILDER"

# ---------------------------------------------------------- fieldkit files
step "Configuring"
(cd "$REPO/live/rootfs" && find . -type f) | while read -r f; do
  put "$REPO/live/rootfs/$f" "$ROOT/$f" 644
done
chmod 755 "$ROOT/usr/local/sbin/fieldkit-nvidia-setup"
put "$REPO/toolkit/hwtest/hwtest.py" "$ROOT/usr/local/bin/hwtest" 755
echo fieldkit > "$ROOT/etc/hostname"
printf '127.0.0.1 localhost fieldkit\n::1 localhost\n' > "$ROOT/etc/hosts"
: > "$ROOT/etc/fstab"
: > "$ROOT/etc/machine-id"
mkdir -p "$ROOT/etc/systemd/journald.conf.d"
printf '[Journal]\nStorage=volatile\nRuntimeMaxUse=64M\n' > "$ROOT/etc/systemd/journald.conf.d/fieldkit.conf"
in_root "$ROOT" systemctl -q enable systemd-networkd systemd-resolved fieldkit-nvidia fieldkit-selftest
in_root "$ROOT" systemctl -q disable ssh
in_root "$ROOT" systemctl -q mask systemd-networkd-wait-online.service
rm -f "$ROOT"/etc/ssh/ssh_host_*                # made on the machine when SSH is turned on
VERSION=$(cd "$REPO" && git describe --tags --always --dirty 2>/dev/null || echo dev)
cat > "$WORK/live-version.txt" <<EOF
fieldkit live system $VERSION, built $(date -u '+%F %H:%M UTC')
Debian $SUITE, kernel $KVER
NVIDIA driver $NV_CURRENT (open modules) and $NV_LEGACY (legacy cards)
EOF
cp "$WORK/live-version.txt" "$ROOT/etc/fieldkit-version"

in_root "$ROOT" update-initramfs -u -k "$KVER" > "$WORK/initramfs.log" 2>&1 || { tail -n 30 "$WORK/initramfs.log"; exit 1; }

# Slim down.
in_root "$ROOT" apt-get clean
rm -f "$ROOT/usr/sbin/policy-rc.d"
rm -rf "$ROOT"/var/lib/apt/lists/* "$ROOT"/var/cache/apt/*.bin "$ROOT"/usr/share/man/* "$ROOT"/usr/share/info/* \
       "$ROOT"/var/log/*.log "$ROOT"/tmp/*
find "$ROOT/usr/share/doc" -type f ! -name 'copyright*' -delete
find "$ROOT/usr/share/locale" -mindepth 1 -maxdepth 1 ! -name 'en*' -exec rm -rf {} +
ln -sf /run/systemd/resolve/stub-resolv.conf "$ROOT/etc/resolv.conf"
umount "$ROOT/proc" "$ROOT/sys"

# ------------------------------------------------------------------ output
step "Packing"
rm -rf "$OUT"; mkdir -p "$OUT"
cp "$ROOT/boot/vmlinuz-$KVER" "$OUT/vmlinuz"
cp "$ROOT/boot/initrd.img-$KVER" "$OUT/initrd.img"
mksquashfs "$ROOT" "$WORK/filesystem.squashfs" -comp xz -b 1M -Xbcj x86 -noappend -no-progress -e boot \
  > "$WORK/squashfs.log"
cp "$WORK/filesystem.squashfs" "$WORK/live-version.txt" "$OUT/"
ls -l "$OUT" | sed 's/^/  /'
remove_work
echo
echo "Done: $OUT"
