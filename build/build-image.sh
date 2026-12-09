#!/usr/bin/env bash
# Builds the fieldkit USB stick.
#
#   sudo bash build/build-image.sh            build dist/fieldkit.img and dist/usb/
#   sudo bash build/build-image.sh --size 512 image size in MiB (default 960)
#
# Output:
#   dist/fieldkit.img   Raw disk image: one FAT32 partition, boots on UEFI and
#                       legacy BIOS. Write it to a stick with Rufus (DD mode),
#                       balenaEtcher, or dd.
#   dist/usb/           The same files as a folder. Copy its contents onto any
#                       FAT32 stick: that boots on UEFI machines (not legacy BIOS).
#
# Needs: grub-pc-bin grub-efi-amd64-bin dosfstools fdisk unzip curl
# (build/setup-build-host.sh installs them on Debian/Ubuntu, including WSL).

set -euo pipefail

MT_VERSION=9.10
MT_ZIP="mt86plus_${MT_VERSION}.binaries.zip"
MT_URL="https://www.memtest.org/download/v${MT_VERSION}/${MT_ZIP}"
MT_SHA256=a82fbb992639190fa489bf20b2aff79193616fa5ac4637efdc293f7d759f2a93
MT_TAG=${MT_VERSION//./}

SIZE_MB=960
while [ $# -gt 0 ]; do
  case $1 in
    --size) SIZE_MB=$2; shift ;;
    -h|--help) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown option: $1"; exit 1 ;;
  esac
  shift
done

[ "$(id -u)" = 0 ] || { echo "Run as root: sudo bash $0"; exit 1; }
for c in grub-install grub-mkstandalone mkfs.vfat sfdisk losetup unzip curl sha256sum; do
  command -v "$c" >/dev/null 2>&1 || { echo "Missing: $c (run build/setup-build-host.sh)"; exit 1; }
done

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
DIST=$REPO/dist
CACHE=$DIST/cache
# Work on a native Linux filesystem: loop devices on a Windows mount are unreliable.
WORK=$(mktemp -d /tmp/fieldkit-build.XXXXXX)
STAGE=$WORK/usb
MNT=$WORK/mnt
IMG=$WORK/fieldkit.img
LOOP=""

cleanup() {
  mountpoint -q "$MNT" 2>/dev/null && umount "$MNT"
  [ -n "$LOOP" ] && losetup -d "$LOOP" 2>/dev/null
  rm -rf "$WORK"
}
trap cleanup EXIT

step() { printf '\n== %s\n' "$1"; }

# ------------------------------------------------------------- memtest86+
step "Memtest86+ $MT_VERSION"
mkdir -p "$CACHE"
if [ ! -f "$CACHE/$MT_ZIP" ]; then
  curl -fsSL -o "$CACHE/$MT_ZIP" "$MT_URL"
fi
echo "$MT_SHA256  $CACHE/$MT_ZIP" | sha256sum -c - >/dev/null \
  || { echo "Checksum mismatch for $MT_ZIP. Delete it from $CACHE and retry."; exit 1; }
echo "  checksum ok"
unzip -q -o "$CACHE/$MT_ZIP" -d "$WORK/mt"

# ------------------------------------------------------------ stick files
step "Staging files"
mkdir -p "$STAGE/EFI/BOOT" "$STAGE/boot/grub" "$STAGE/boot/memtest" "$STAGE/toolkit" "$STAGE/reports"
cp "$WORK/mt/mt86p_${MT_TAG}_x86_64"  "$STAGE/boot/memtest/mt86plus.x64"
# ARM64 servers: no menu, the firmware starts the memory test directly.
cp "$WORK/mt/mt86p_${MT_TAG}_aarch64" "$STAGE/EFI/BOOT/BOOTAA64.EFI"
cp "$REPO/boot/grub.cfg" "$STAGE/boot/grub/grub.cfg"
# Marker the UEFI loader searches for to find this stick.
printf 'fieldkit\n' > "$STAGE/boot/grub/fieldkit.id"
cp -r "$REPO/toolkit/." "$STAGE/toolkit/"
cp "$REPO/boot/STICK-README.txt" "$STAGE/README.txt"
printf 'Reports written by the toolkit scripts land here.\r\n' > "$STAGE/reports/README.txt"
VERSION=$(cd "$REPO" && git describe --tags --always --dirty 2>/dev/null || echo dev)
printf 'fieldkit %s\r\nbuilt %s\r\nMemtest86+ %s\r\n' "$VERSION" "$(date -u '+%F %H:%M UTC')" "$MT_VERSION" > "$STAGE/VERSION.txt"

# UEFI loader: a self-contained GRUB that looks for this stick's menu file,
# so it works wherever the files are copied.
cat > "$WORK/embedded.cfg" <<'EOF'
search --no-floppy --file --set=root /boot/grub/fieldkit.id
set prefix=($root)/boot/grub
configfile /boot/grub/grub.cfg
EOF
grub-mkstandalone --format=x86_64-efi --output="$STAGE/EFI/BOOT/BOOTX64.EFI" \
  --modules="part_gpt part_msdos fat search search_fs_file configfile chain linux normal serial terminal halt reboot echo test efifwsetup" \
  --locales="" --fonts="" --themes="" \
  "boot/grub/grub.cfg=$WORK/embedded.cfg"

# ------------------------------------------------------------------ image
step "Disk image (${SIZE_MB} MiB)"
truncate -s "${SIZE_MB}M" "$IMG"
printf 'label: dos\nstart=2048, type=c, bootable\n' | sfdisk --quiet "$IMG"
LOOP=$(losetup --find --show --partscan "$IMG")
PART=${LOOP}p1
for _ in 1 2 3 4 5; do [ -b "$PART" ] && break; sleep 1; done
[ -b "$PART" ] || { echo "Partition device $PART did not appear."; exit 1; }
mkfs.vfat -F 32 -n FIELDKIT "$PART" >/dev/null
mkdir -p "$MNT"
mount -o utf8 "$PART" "$MNT"
cp -r "$STAGE/." "$MNT/"

# Legacy BIOS loader.
grub-install --target=i386-pc --boot-directory="$MNT/boot" --modules="part_msdos fat" \
  --locales="" --fonts="" --themes="" "$LOOP" 2>&1 | sed 's/^/  /'
sync
umount "$MNT"
losetup -d "$LOOP"; LOOP=""

# -------------------------------------------------------------- deliver
step "Writing dist/"
rm -rf "$DIST/usb"
mkdir -p "$DIST/usb"
cp -r "$STAGE/." "$DIST/usb/"
cp --sparse=always "$IMG" "$DIST/fieldkit.img"
(cd "$DIST" && rm -f fieldkit.img.zip && zip -q -9 fieldkit.img.zip fieldkit.img 2>/dev/null) || true
ls -l "$DIST" | sed 's/^/  /'
echo
echo "Done: $DIST/fieldkit.img"
