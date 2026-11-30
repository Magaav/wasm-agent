#!/usr/bin/env bash
# scripts/live-home-guard.sh with a stand-in live home: a run process that opens a live store fails by name, one that
# opens only its scratch home does not, and a process left behind is reaped and reported, never failed. Seconds.
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
T=$(mktemp -d); trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$T"' EXIT
n=0; ok() { if eval "$1"; then n=$((n + 1)); echo "ok - $2"; else echo "FAIL $2"; cat "$T/out.txt" "$T/g/offenders.tsv" 2>/dev/null; exit 1; fi; }
export WA_LIVE_HOME="$T/live" WA_LIVE_GUARD_EVERY=0.2
mkdir -p "$T/live" "$T/run/home" "$T/live/build"; : > "$T/live/memory.db"; : > "$T/live/build/x.db"; : > "$T/run/home/memory.db"
G() { bash "$ROOT/scripts/live-home-guard.sh" "$@"; }
G watch "$T/run" "$T/g" & w=$!
# a row that keeps only its own store open, and one that reads a build-root file below the live home
RUN="$T/run" bash -c 'exec 3<"$RUN/home/memory.db" 4<"'"$T"'/live/build/x.db"; sleep 1.5' &
sleep 1.6
ok '[ ! -s "$T/g/offenders.tsv" ]' 'a row on its scratch home, reading below the live home, is not an offender'
RUN="$T/run" WASM_AGENT_HOME="$T/run/home" bash -c 'exec 3<"'"$T"'/live/memory.db"; sleep 1.5' &
mkdir -p "$T/live/lane"; : > "$T/live/lane/release.env"
RUN="$T/run" WASM_AGENT_HOME="$T/run/home" bash -c 'exec 4<"'"$T"'/live/lane/release.env"; sleep 1.5' &
sleep 1.2
RUN="$T/run" setsid bash -c 'sleep 30' & leaked=$!
sleep 0.5
G report "$T/run" "$T/g" > "$T/out.txt"; rc=$?
ok '[ "$rc" = 1 ] && grep -q "FAIL live-home-guard (exit 1): a row.s process opened the operator.s live store $T/live/memory.db" "$T/out.txt"' 'a row that opens the live store fails by name'
ok 'grep -q "its WASM_AGENT_HOME $T/run/home" "$T/out.txt"' 'naming the row by its scratch home'
ok 'grep -q "opened the operator.s live store $T/live/lane/release.env" "$T/out.txt"' 'a row that opens the release lane environment fails by name too'
ok 'grep -q "fast: LEAK pid $leaked " "$T/out.txt" && [ -s "$T/g/leaks.tsv" ]' 'a process left behind is reported as a leak'
ok '[ "$(grep -c "fast: LEAK" "$T/out.txt")" = 1 ] && ! grep -q "No such file" "$T/out.txt"' 'and only it: never the report'"'"'s own pipeline, never a pid already gone'
sleep 0.3
ok '! kill -0 "$leaked" 2>/dev/null' 'and stopped'
G watch "$T/run" "$T/g2" & w2=$!; sleep 0.3; rm -rf "$T/run"; sleep 0.6
ok '! kill -0 "$w2" 2>/dev/null' 'the watch ends with its run directory'
# fast.sh starts the watch OUTSIDE its job table: a bare `wait` in fast.sh (after the Rust crates) waits for every job,
# and the watch lives as long as the run - measured 30/11, the first full run under the guard hung there 50 min.
mkdir -p "$T/run3"
( bash -c '( WA_LIVE_GUARD_RUNNER=1 bash "$1" watch "$2" "$3" >/dev/null 2>&1 & ); wait; echo waited' _ "$ROOT/scripts/live-home-guard.sh" "$T/run3" "$T/g3" > "$T/w3" ) & s=$!
sleep 1.5; ok 'grep -q waited "$T/w3"' 'a bare wait in the runner returns with the watch running beside it'
ok 'grep -qF "( WA_LIVE_GUARD_RUNNER=1 bash \"\$ROOT/scripts/live-home-guard.sh\" watch" "$ROOT/scripts/fast.sh"' 'and fast.sh starts it that way'
bash "$ROOT/scripts/live-home-guard.sh" report "$T/run3" "$T/g3" >/dev/null; rm -rf "$T/run3"
echo "live home guard: $n checks passed"
