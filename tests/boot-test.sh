#!/usr/bin/env bash
# Boots dist/fieldkit.img in QEMU as a USB stick, once with legacy BIOS and
# once with UEFI, and saves a screenshot of each after the menu has timed out.
#
#   bash tests/boot-test.sh [seconds-to-wait]      screenshots land in dist/boot-test/
#
# Needs: qemu-system-x86 ovmf netpbm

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

shot() { # NAME then extra qemu args
  local name=$1; shift
  echo "== $name"
  { sleep "$WAIT"; echo "screendump $WORK/$name.ppm"; sleep 2; echo quit; } |
    qemu-system-x86_64 "${ACCEL[@]}" -m 1024 -display none -vga std -monitor stdio \
      -serial "file:$WORK/$name-serial.txt" \
      -device qemu-xhci -drive "if=none,id=stick,format=raw,snapshot=on,file=$WORK/stick.img" \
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
