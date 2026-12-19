#!/usr/bin/env bash
# A LIVE RUN HOLDS ITS SCRATCH (mission a-live-run-holds-its-scratch, 03/12).
#
# One question decides who may delete a scratch directory: scripts/lib/scratch-home.sh, wa_scratch_live - a
# HELD flock, never a timestamp and never a pid. scripts/fast.sh's reclaim loop asks it and says what it left
# alone. A sweeper that answered that question its own way is how a live run loses the directory it measures
# from (and its pinned binary with it). Hermetic: no node, no cargo, no suite.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/scripts/lib/scratch-home.sh"
checks=0; failed=0
ok() { checks=$((checks + 1)); if [ "$1" = 1 ]; then printf '  ok   %s\n' "$2"; else failed=$((failed + 1)); printf '  FAIL %s%s\n' "$2" "${3:-}"; fi; }

root="$(wa_scratch_root wa-scratch-live)" || { echo "scratch-live: no scratch root"; exit 2; }
W="$(mktemp -d "$root/wa-scratch-live-XXXXXX")" || exit 2
holder_pid=''
cleanup() { [ -n "$holder_pid" ] && kill "$holder_pid" 2>/dev/null; rm -rf "$W"; }
trap cleanup EXIT INT TERM
hold() { ( exec 9>>"$1/lock"; flock -n 9 || exit 3; sleep 60 ) & holder_pid=$!; }
wait_held() { local i; for i in 1 2 3 4 5 6 7 8 9 10; do ( exec 9>>"$1/lock" && flock -n 9 ) 2>/dev/null || return 0; sleep 0.2; done; return 1; }

mkdir -p "$W/dead"; : > "$W/dead/lock"; printf '999999\n' > "$W/dead/pid"
if wa_scratch_live "$W/dead"; then ok 0 "a scratch with no holder is NOT live (it is reclaimable)"; else ok 1 "a scratch with no holder is not live (reclaimable)"; fi

mkdir -p "$W/live"; : > "$W/live/lock"; printf '%s\n' "$$" > "$W/live/pid"
hold "$W/live"; wait_held "$W/live"
if wa_scratch_live "$W/live"; then ok 1 "a scratch a live owner holds IS live"; else ok 0 "a scratch a live owner holds is live"; fi
sleep 1
if [ -d "$W/live" ]; then ok 1 "and it is still there a moment later"; else ok 0 "and it is still there a moment later"; fi
if wa_scratch_live "$W/live"; then ok 1 "the reclaim loop would leave it alone (wa_scratch_live says live)"; else ok 0 "the reclaim loop would leave it alone"; fi

kill "$holder_pid" 2>/dev/null; wait "$holder_pid" 2>/dev/null; holder_pid=''
for _ in 1 2 3 4 5 6 7 8 9 10; do wa_scratch_live "$W/live" || break; sleep 0.2; done
if wa_scratch_live "$W/live"; then ok 0 "a dead owner's scratch is NOT live (the kernel released the lock)"; else ok 1 "a dead owner's scratch is not live, so the next start may reclaim it"; fi

mkdir -p "$W/old"; : > "$W/old/lock"; printf '1\n' > "$W/old/pid"
touch -d '2001-01-01 00:00:00' "$W/old" "$W/old/lock" 2>/dev/null || touch -t 200101010000 "$W/old" 2>/dev/null
if wa_scratch_live "$W/old"; then ok 0 "an OLD but unheld scratch is not called live by its age"; else ok 1 "an old, unheld scratch is not live: age decides nothing"; fi
mkdir -p "$W/fresh"; : > "$W/fresh/lock"
hold "$W/fresh"; wait_held "$W/fresh"
if wa_scratch_live "$W/fresh"; then ok 1 "a BRAND NEW scratch that is held IS live: age decides nothing"; else ok 0 "a brand new held scratch is live"; fi
kill "$holder_pid" 2>/dev/null; wait "$holder_pid" 2>/dev/null; holder_pid=''

runner="$ROOT/scripts/fast.sh"
if grep -q 'wa_scratch_live "$stale"' "$runner"; then ok 1 "the reclaim loop asks wa_scratch_live"; else ok 0 "the reclaim loop asks wa_scratch_live"; fi
direct=$(grep -c 'flock -n 9' "$runner" 2>/dev/null || true)
if [ "${direct:-0}" -le 1 ]; then ok 1 "and no other sweep in the runner spells its own flock ($direct occurrence)"; else ok 0 "no other sweep spells its own flock" "${direct} occurrences"; fi
if grep -q 'bin_pinned' "$runner"; then ok 1 "the run records the pinned copy in its own row (bin_pinned=)"; else ok 0 "the run records bin_pinned="; fi
if grep -q 'bin_resolved:-$bin' "$runner"; then ok 1 "and records the RESOLVED binary as bin=, so a reader is not given a path inside the scratch"; else ok 0 "bin= is the resolved binary"; fi

printf 'scratch live: %d checks, %d failed\n' "$checks" "$failed"
[ "$failed" = 0 ] || exit 1
exit 0
