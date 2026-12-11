#!/usr/bin/env bash
# Builds gpustress and runs it on the CPU OpenCL driver (pocl): a clean run
# must pass, and a run with a planted fault must report wrong results.
#
#   bash tests/gpustress-test.sh
#
# This checks the test logic, not a GPU. Needs: gcc ocl-icd-opencl-dev pocl-opencl-icd

set -euo pipefail
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK=$(mktemp -d /tmp/fieldkit-gpustress.XXXXXX)
trap 'rm -rf "$WORK"' EXIT
gcc -O2 -Wall -Wextra -Werror -o "$WORK/gpustress" "$REPO/toolkit/gpustress/gpustress.c" -lOpenCL -lpthread -lm

rc=0; "$WORK/gpustress" --any-device -t 8 -m 2 -i 4 --status "$WORK/status.json" > "$WORK/clean.txt" || rc=$?
tail -n 2 "$WORK/clean.txt"
[ "$rc" = 0 ] || { echo "FAILED: clean run exited $rc"; exit 1; }
grep -q '"mem_verified": [1-9]' "$WORK/status.json" || { echo "FAILED: no memory was verified"; exit 1; }

rc=0; "$WORK/gpustress" --any-device -t 6 -m 2 -i 4 --inject > "$WORK/inject.txt" || rc=$?
tail -n 1 "$WORK/inject.txt"
[ "$rc" = 1 ] || { echo "FAILED: planted fault not reported (exit $rc)"; exit 1; }
grep -Eq 'mem [1-9][0-9]*, burn [1-9]' "$WORK/inject.txt" || { echo "FAILED: expected memory and burn errors"; exit 1; }
echo "ok: clean run passes, planted faults are caught"
