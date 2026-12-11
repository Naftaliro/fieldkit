#!/usr/bin/env bash
# Boots dist/fieldkit.img in QEMU as a USB stick, once with legacy BIOS and
# once with UEFI, and saves a screenshot of each after the menu has timed out.
#
#   bash tests/boot-test.sh [seconds-to-wait [seconds-for-live]]   screenshots land in dist/boot-test/
#
# When the image has the live system, a third screenshot shows its test menu.
#
# Needs: qemu-system-x86 ovmf netpbm mtools

set -euo pipefail
WAIT=${1:-25}
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SRC=$REPO/dist/fieldkit.img
OUT=$REPO/dist/boot-test
WORK=$(mktemp -d /tmp/fieldkit-boot.XXXXXX)
trap 'rm -rf "$WORK"' EXIT
[ -f "$SRC" ] || { echo "Build the image first: sudo bash build/build-image.sh"; exit 1; }
mkdir -p "$OUT"
cp --sparse=always "$SRC" "$WORK/stick.img"

ACCEL=()
[ -w /dev/kvm ] && ACCEL=(-enable-kvm -cpu host)

STICK=$WORK/stick.img
MEM=1024
shot() { # NAME then extra qemu args
  local name=$1; shift
  echo "== $name"
  { sleep "$WAIT"; echo "screendump $WORK/$name.ppm"; sleep 2; echo quit; } |
    qemu-system-x86_64 "${ACCEL[@]}" -m "$MEM" -display none -vga std -monitor stdio \
      -serial "file:$WORK/$name-serial.txt" \
      -device qemu-xhci -drive "if=none,id=stick,format=raw,snapshot=on,file=$STICK" \
      -device usb-storage,drive=stick,bootindex=0 "$@" >/dev/null
  pnmtopng "$WORK/$name.ppm" > "$OUT/$name.png" 2>/dev/null
  tr -cd '[:print:]\n' < "$WORK/$name-serial.txt" | grep -v '^\s*$' | tail -n 5 > "$OUT/$name-serial.txt" || true
  echo "  $OUT/$name.png"
}

shot bios
cp /usr/share/OVMF/OVMF_VARS_4M.fd "$WORK/vars.fd"
shot uefi \
  -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
  -drive "if=pflash,format=raw,file=$WORK/vars.fd"

# The hardware-test live system, when the image has it: same stick with the
# live entry as the default, screenshot of its menu.
if mdir -i "$SRC@@1M" ::live/vmlinuz >/dev/null 2>&1; then
  STICK=$WORK/live.img; MEM=4096; WAIT=${2:-75}
  cp --sparse=always "$SRC" "$STICK"
  mcopy -i "$STICK@@1M" ::boot/grub/grub.cfg "$WORK/grub.cfg"
  sed -i -e 's/^set default=0/set default=2/' -e 's/^set timeout=5/set timeout=1/' "$WORK/grub.cfg"
  mcopy -o -i "$STICK@@1M" "$WORK/grub.cfg" ::boot/grub/grub.cfg
  cp /usr/share/OVMF/OVMF_VARS_4M.fd "$WORK/vars-live.fd"
  shot uefi-live \
    -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
    -drive "if=pflash,format=raw,file=$WORK/vars-live.fd"
fi
