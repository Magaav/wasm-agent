#!/usr/bin/env bash
# PIPED START: a piped `wa chat` -> its first line, five runs (scripts/test-piped-start.mjs prints each run's ms).
#
#   bash scripts/speed/probe-piped-start.sh --bin <wa> --root <tree> [--samples 5]
#
# The number left the suite on 30/11 (Fable: a suite row never asserts a duration); its 900 ms promise is
# scripts/lib/speed-stats.lua M.BOUNDS.piped_start. The row's own runs are the samples (it makes five).
set -uo pipefail
bin="" root=""
while [ $# -gt 0 ]; do
  case "$1" in
    --bin) bin=${2:?}; shift 2 ;; --root) root=${2:?}; shift 2 ;; --samples) shift 2 ;;
    *) echo "unavailable: unknown argument $1" >&2; exit 2 ;;
  esac
done
[ -x "$bin" ] || { echo "unavailable: no wa at $bin" >&2; exit 2; }
[ -f "$root/scripts/test-piped-start.mjs" ] || { echo "unavailable: no piped-start row in $root" >&2; exit 2; }
out=$(cd "$root" && WA_BIN="$bin" node scripts/test-piped-start.mjs 2>&1)
line=$(printf '%s\n' "$out" | grep -m1 -E '^ +first line: ')
[ -n "$line" ] || { echo "unavailable: the row printed no first-line times ($(printf '%s' "$out" | grep -m1 -E 'FAIL|SKIP' | cut -c1-160))" >&2; exit 2; }
i=0
for ms in $(printf '%s' "$line" | grep -oE '[0-9]+ ms' | cut -d' ' -f1); do i=$((i+1)); echo "sample $i $ms"; done
[ "$i" -gt 0 ] || { echo "unavailable: no samples in: $line" >&2; exit 2; }
