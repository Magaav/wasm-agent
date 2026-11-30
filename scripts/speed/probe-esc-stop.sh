#!/usr/bin/env bash
# ESC STOP: Esc -> a prompt that takes a key, in a pty, against the local fixture (no network).
#
#   bash scripts/speed/probe-esc-stop.sh --bin <wa> --root <tree> [--samples 5]
#
# WHY THE NUMBER LIVES HERE (Fable 30/11): scripts/test-esc-stops-pty.mjs asserted 300 ms inside the suite, and
# under health's background lane that wall-clock budget measured the scheduler - the row went red as "main's
# own" and blocked release. The row now asserts behaviour and order only; this probe takes the number where a
# number is taken honestly: median of N, load recorded, guarded above the ceiling, judged against its bound
# (scripts/lib/speed-stats.lua M.BOUNDS) and the best of the last ten.
#
# One sample = one run of the row's three quick legs (headers, stream, bash); the sample is the WORST leg's
# Esc -> usable prompt, because the promise is for every leg.
set -uo pipefail
bin="" root="" samples=5
while [ $# -gt 0 ]; do
  case "$1" in
    --bin) bin=${2:?}; shift 2 ;; --root) root=${2:?}; shift 2 ;; --samples) samples=${2:?}; shift 2 ;;
    *) echo "unavailable: unknown argument $1" >&2; exit 2 ;;
  esac
done
[ -x "$bin" ] || { echo "unavailable: no wa at $bin" >&2; exit 2; }
[ -f "$root/scripts/test-esc-stops-pty.mjs" ] || { echo "unavailable: no esc row in $root" >&2; exit 2; }
command -v tmux >/dev/null 2>&1 || { echo "unavailable: tmux is not on PATH" >&2; exit 2; }
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
for i in $(seq "$samples"); do
  : > "$work/s.jsonl"
  ( cd "$root" && WA_BIN="$bin" ESC_ONLY=headers,stream,bash ESC_SAMPLES="$work/s.jsonl" node scripts/test-esc-stops-pty.mjs ) > "$work/run.log" 2>&1
  rc=$?
  if [ "$rc" = 2 ]; then echo "unavailable: $(grep -m1 -E 'PRECONDITION|refused' "$work/run.log" | cut -c1-200)" >&2; exit 2; fi
  worst=$(jq -s '[.[].usableMs] | if length == 3 and all(. != null) then max else empty end' "$work/s.jsonl" 2>/dev/null)
  [ -n "$worst" ] || { echo "unavailable: run $i gave no usable prompt on every leg ($(grep -m1 '^FAIL' "$work/run.log" | cut -c1-160))" >&2; exit 2; }
  echo "sample $i $worst"
done
