#!/usr/bin/env bash
# Boots the hardware-test live system from dist/fieldkit.img in QEMU, through
# the real boot menu, once with legacy BIOS and once with UEFI. The live system
# runs its unattended self-test (20 seconds of CPU load, GPU test when a GPU is
# there), saves a report to the stick and powers off.
#
#   sudo bash tests/live-test.sh            logs land in dist/live-test/
#
# Checks: the self-test ran and exited 0, and the report is on the stick.
# QEMU has no NVIDIA GPU, so this does not cover the driver or a real GPU run.
#
# Needs: qemu-system-x86 ovmf mtools

set -euo pipefail
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SRC=$REPO/dist/fieldkit.img
OUT=$REPO/dist/live-test
WORK=$(mktemp -d /var/tmp/fieldkit-live-test.XXXXXX)
trap 'rm -rf "$WORK"' EXIT
[ -f "$SRC" ] || { echo "Build the image first: sudo bash build/build-image.sh"; exit 1; }
mkdir -p "$OUT"

ACCEL=()
[ -w /dev/kvm ] && ACCEL=(-enable-kvm -cpu host)
FAILED=0

run() { # NAME then extra qemu args
  local name=$1 img=$WORK/$1.img log=$WORK/$1-serial.txt; shift
  echo "== $name"
  cp --sparse=always "$SRC" "$img"
  # Same stick, but the menu starts the serial-console live entry in self-test mode.
  mcopy -i "$img@@1M" ::boot/grub/grub.cfg "$WORK/$name-grub.cfg"
  sed -i -e 's/^set default=0/set default=3/' -e 's/^set timeout=5/set timeout=1/' \
         -e 's/consoleblank=0 quiet loglevel=3/consoleblank=0 fieldkit.selftest/' "$WORK/$name-grub.cfg"
  mcopy -o -i "$img@@1M" "$WORK/$name-grub.cfg" ::boot/grub/grub.cfg
  timeout 600 qemu-system-x86_64 "${ACCEL[@]}" -m 4096 -smp 4 -display none -vga std -no-reboot \
    -serial "file:$log" -device qemu-xhci -drive "if=none,id=stick,format=raw,file=$img" \
    -device usb-storage,drive=stick,bootindex=0 "$@" >/dev/null || echo "  QEMU did not power off by itself"
  tr -cd '[:print:]\n' < "$log" > "$OUT/$name-serial.txt"
  if grep -q 'FIELDKIT-SELFTEST exit=0' "$OUT/$name-serial.txt" \
     && mdir -i "$img@@1M" ::reports 2>/dev/null | grep -qi 'hwtest~1\|hwtest-status'; then
    echo "  ok: $(grep -o -m1 'RESULT: [A-Z]*' "$OUT/$name-serial.txt"), report saved to the stick"
    mtype -i "$img@@1M" ::reports/hwtest-status.txt | tail -n 1 | sed 's/^/  /'
  else
    echo "  FAILED, see $OUT/$name-serial.txt"; tail -n 15 "$OUT/$name-serial.txt" | sed 's/^/    /'
    FAILED=1
  fi
}

run bios
cp /usr/share/OVMF/OVMF_VARS_4M.fd "$WORK/vars.fd"
run uefi \
  -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
  -drive "if=pflash,format=raw,file=$WORK/vars.fd"
exit $FAILED
