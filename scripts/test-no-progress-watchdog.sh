#!/usr/bin/env bash
# scripts/no-progress-watchdog.sh: a command that keeps printing runs to its own exit code with its output passed
# through; one that goes silent is stopped (its whole group, even a child that ignores TERM), says where it stopped,
# and leaves an item. Seconds.
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
n=0; ok() { if eval "$1"; then n=$((n + 1)); echo "ok - $2"; else echo "FAIL $2"; cat "$T/out" 2>/dev/null; exit 1; fi; }
W() { bash "$ROOT/scripts/no-progress-watchdog.sh" --items "$T/items" "$@"; }
W --name busy --seconds 2 -- bash -c 'for i in 1 2 3 4; do echo tick $i; sleep 1; done; exit 7' > "$T/out"; rc=$?
ok '[ "$rc" = 7 ] && [ "$(grep -c tick "$T/out")" = 4 ]' 'a command that keeps printing runs to its own exit, output passed through'
s=$(date +%s)
W --name rust-wait --seconds 2 -- bash -c 'echo "fast: rust - no crate touched"; (trap "" TERM; sleep 60) & echo $! > "'"$T"'/child"; sleep 60' > "$T/out"; rc=$?
e=$(( $(date +%s) - s ))
ok '[ "$rc" = 124 ] && grep -q "STALLED rust-wait: no output for 2 s; last line: fast: rust - no crate touched" "$T/out"' 'a silent command is stopped and names the step and where it stopped'
ok '[ "$e" -lt 20 ]' "promptly (${e} s for a 2 s limit)"
ok '! kill -0 "$(cat "$T/child")" 2>/dev/null' 'its whole group goes, even a child that ignores TERM'
ok 'grep -qP "\tstalled\trust-wait\tfast: rust - no crate touched" "$T/items/items.tsv"' 'and it becomes a factory item'
echo "no-progress watchdog: $n checks passed"
