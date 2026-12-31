#!/usr/bin/env bash
# scripts/no-progress-watchdog.sh: a command that keeps printing runs to its own exit code with its output passed
# through; one that goes silent is stopped (its whole group, even a child that ignores TERM), says where it stopped,
# and leaves an item. Seconds.
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
n=0; ok() { if eval "$1"; then n=$((n + 1)); echo "ok - $2"; else echo "FAIL $2"; cat "$T/out" 2>/dev/null; exit 1; fi; }
W() { WA_STALL_POLL_S=1 bash "$ROOT/scripts/no-progress-watchdog.sh" --items "$T/items" "$@"; }
W --name busy --seconds 2 -- bash -c 'for i in 1 2 3 4; do echo tick $i; sleep 1; done; exit 7' > "$T/out"; rc=$?
ok '[ "$rc" = 7 ] && [ "$(grep -c tick "$T/out")" = 4 ]' 'a command that keeps printing runs to its own exit, output passed through'
s=$(date +%s)
W --name rust-wait --seconds 2 -- bash -c 'echo "fast: rust - no crate touched"; (trap "" TERM; sleep 60) & echo $! > "'"$T"'/child"; sleep 60' > "$T/out"; rc=$?
e=$(( $(date +%s) - s ))
ok '[ "$rc" = 124 ] && grep -q "STALLED rust-wait: no progress for 2 s (no output, no CPU in its processes, no lock wait); last line: fast: rust - no crate touched" "$T/out"' 'a silent idle command is stopped and names the step and where it stopped (message moved by solo/stall-by-progress)'
ok '[ "$e" -lt 20 ]' "promptly (${e} s for a 2 s limit)"
ok '! kill -0 "$(cat "$T/child")" 2>/dev/null' 'its whole group goes, even a child that ignores TERM'
ok 'grep -qP "\tstalled\trust-wait\tfast: rust - no crate touched" "$T/items/items.tsv"' 'and it becomes a factory item'
# PROGRESS, NOT OUTPUT (Fable 01/12, law 7): silent work that burns CPU - a cold build, a buffered check pool - is not
# stalled; nor is a silent wait on a named lock (flock), which is said once and bounded by that lock's own wait.
W --name busy-silent --seconds 2 -- bash -c 'end=$(( $(date +%s) + 5 )); while [ $(date +%s) -lt $end ]; do :; done; exit 5' > "$T/out" 2>&1; rc=$?
ok '[ "$rc" = 5 ] && ! grep -q STALLED "$T/out"' 'a silent command burning CPU for 5 s under a 2 s limit runs to its own exit'
W --name grandchild --seconds 2 -- bash -c '(setsid bash -c "end=\$(( \$(date +%s) + 5 )); while [ \$(date +%s) -lt \$end ]; do :; done") ; exit 4' > "$T/out" 2>&1; rc=$?
ok '[ "$rc" = 4 ] && ! grep -q STALLED "$T/out"' 'CPU in a descendant that made its own session counts as progress'
# build-components.sh keeps a flock -o wrapper around the build. Only the inner flock is queued here.
exec 9> "$T/lock"; flock 9 || exit 1
sleep 6 & holder=$!; exec 9>&-  # only sleep keeps the lock; the watched tree must not inherit it
W --name lock-wait --seconds 2 -- flock -o "$T/.src.lock" flock -w 12 -o "$T/lock" bash -c 'exit 3' > "$T/out" 2>&1; rc=$?
wait "$holder"
ok '[ "$rc" = 3 ] && ! grep -q STALLED "$T/out" && [ "$(grep -c "waiting on a lock" "$T/out")" = 1 ] &&
    grep -Fq "watchdog: lock-wait waiting on a lock: flock -w 12 -o " "$T/out"' 'only the blocked waiter is named, once, and its wait is not a stall'
W --name lock-busy --seconds 2 -- flock -o "$T/.src.lock" bash -c 'while (( SECONDS < 5 )); do :; done; exit 6' > "$T/out" 2>&1; rc=$?
ok '[ "$rc" = 6 ] && ! grep -Eq "waiting on a lock|STALLED" "$T/out"' 'a lock owner with a busy silent child runs to its own exit without a wait notice'
W --name lock-idle --seconds 2 -- flock -o "$T/.src.lock" sleep 8 > "$T/out" 2>&1; rc=$?
ok '[ "$rc" = 124 ] && grep -q "STALLED lock-idle" "$T/out" && ! grep -q "waiting on a lock" "$T/out"' 'a lock owner with an idle child stalls rather than being excused as a waiter'
# Stopping the watchdog stops the group it started (01/12: an orphaned fast.sh outlived its watchdog).
WA_STALL_POLL_S=1 bash "$ROOT/scripts/no-progress-watchdog.sh" --items "$T/items" --name stopped --seconds 60 -- bash -c 'sleep 60 & echo $! > "'"$T"'/inner"; wait' > "$T/out" 2>&1 & wpid=$!
sleep 2; kill -TERM $wpid; wait $wpid; sleep 3
ok '! kill -0 "$(cat "$T/inner")" 2>/dev/null' 'a TERM to the watchdog stops the group it started'
echo "no-progress watchdog: $n checks passed"
