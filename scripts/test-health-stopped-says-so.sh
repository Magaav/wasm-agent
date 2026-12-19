#!/usr/bin/env bash
# A RUN THAT IS STOPPED SAYS SO IN THE SAME SHARED RECORD: {sha, verdict:"not judged", reason} (mission
# health-verdict-has-one-owner, 02/12).
#
# The guard and the status line read ONE file, so the one answer they cannot survive is silence: a measurement that
# is killed (a newer run stopping it, a unit restart, an operator) must leave a record that names ITS tip and says
# not judged with a reason - never the previous run's verdict pretending to be about this tip, and never nothing.
#
# The same run is also the check of the PIN: while it runs, its build dir carries a hold naming a live pid, which
# is what every deleter asks before deleting (scripts/lib/build-target.sh, wa_build_held).
#
#   bash scripts/test-health-stopped-says-so.sh
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
[ -f "$ROOT/scripts/main-health.sh" ] || { echo "FAIL no scripts/main-health.sh in this tree"; exit 1; }
command -v git >/dev/null 2>&1 || { echo "SKIP test-health-stopped-says-so: git is not on PATH"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "SKIP test-health-stopped-says-so: jq is not on PATH"; exit 0; }
# THE ENCLOSING RUN'S ENVIRONMENT IS NOT PART OF THIS FIXTURE (measured 02/12, stack-3b tip daca54b8c: this row was
# red on the tip that landed it and green alone). A landing runs a check with WA_FAST_CHECKS / WA_FAST_RESULT / WA_BIN
# EXPORTED (scripts/fast.sh reads them, and a prefix assignment stays in the environment of every child), so a fixture
# that branches on WA_FAST_CHECKS behaved as an alone run inside its own full run - 0 checks, "green". Same family as
# scripts/test-main-health.sh's note about WA_BIN. Cleared here; the values a fixture needs are set by its own calls.
unset WA_FAST_CHECKS WA_FAST_ROWS WA_FAST_RESULT WA_FAST_ALONE WA_FAST_JOBS WA_FAST_KEEP_LOGS \
      WA_FAST_ALLOW_STALE_BINARY WA_FAST_SKIP_BUILD WA_FAST_CHECK_SELECTION WA_FAST_IN_DOCKER \
      WA_BIN WA_TEST_ROOT GATE_ROOT
. "$ROOT/scripts/lib/git-env.sh"
git() { wa_git "$@"; }
work=$(TMPDIR=/tmp mktemp -d) || { echo "SKIP test-health-stopped-says-so: mktemp failed"; exit 0; }
trap '[ -n "${pid:-}" ] && kill -TERM -- "-$pid" 2>/dev/null; rm -rf "$work"' EXIT
export HOME=$work/home WASM_AGENT_HOME=$work/node TMPDIR=$work/tmp
mkdir -p "$HOME" "$WASM_AGENT_HOME" "$TMPDIR" "$work/missions"
export WA_MISSIONS_ROOT=$work/missions WA_SUITE_LOCK=$work/missions/.suite.lock WA_MAIN_HEALTH_NICE=10
export WA_MAIN_HEALTH_ROOT=$work/mh WA_STALL_S=600
unset WA_HEALTH_MEASURE WA_BIN WA_FAST_ALLOW_STALE_BINARY WA_FAST_SKIP_BUILD
n=0
ok() { if eval "$1"; then n=$((n + 1)); echo "ok - $2"; else echo "FAIL $2"; [ -f "$out" ] && { echo '--- record'; cat "$out"; }; exit 1; fi; }
g() { git -C "$REPO" -c user.name=t -c user.email=t@t "$@"; }
git init -q --bare "$work/origin.git" -b main
REPO=$work/canonical; git clone -q "$work/origin.git" "$REPO" 2>/dev/null
mkdir -p "$REPO/scripts"
cat > "$REPO/scripts/fast.sh" <<STUB
#!/usr/bin/env bash
# The suite never finishes: it says it started, then waits to be stopped.
set -uo pipefail
touch "$work/fast-started"
sleep 120
STUB
chmod +x "$REPO/scripts/fast.sh"; echo base > "$REPO/README"
g add -A; g commit -qm base; g push -q origin HEAD:main
tip=$(g rev-parse HEAD)
out=$WA_MISSIONS_ROOT/main-health.json
# ITS OWN SESSION (setsid), so the stop below reaches the whole run and not just the wrapper: a TERM that stops
# only main-health while its suite keeps sleeping is a stop bash runs the trap for AFTER the suite ends, which is
# not a stop at all.
setsid bash "$ROOT/scripts/main-health.sh" --repo "$REPO" --out "$out" > "$work/run.log" 2>&1 & pid=$!
# Wait for the suite to be running (the stub says so), then look at the PIN while the run owns it.
for i in $(seq 1 120); do [ -f "$work/fast-started" ] && break; sleep 1; done
ok '[ -f "$work/fast-started" ]' 'the fixture suite is running'
held=$(ls -d "$WASM_AGENT_HOME"/.wasm-agent/build/target/* 2>/dev/null | head -1)
ok '[ -n "$held" ] && ls "$held"/.wa-build.hold.d/* >/dev/null 2>&1' 'the run HOLDS its build dir while it runs (one entry per holder)'
ok 'for e in "$held"/.wa-build.hold.d/*; do grep -q "^pid=" "$e" && kill -0 "$(sed -n s/^pid=//p "$e")" 2>/dev/null || exit 1; done' 'and every entry names a pid that is alive'
kill -TERM -- "-$pid" 2>/dev/null
for i in $(seq 1 60); do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
wait "$pid" 2>/dev/null; rc=$?
ok '! kill -0 "$pid" 2>/dev/null' 'the run ended'
ok '[ -f "$out" ]' 'a stopped run writes the shared record instead of leaving silence'
ok '[ "$(jq -r .sha "$out" 2>/dev/null)" = "$tip" ]' 'the record names the tip it was measuring'
ok '[ "$(jq -r .verdict "$out" 2>/dev/null)" = "not judged" ]' 'and says "not judged"'
ok '[ "$(jq -r .not_judged_because "$out" 2>/dev/null)" = stopped ]' 'with the reason: stopped'
ok 'jq -r .reason "$out" 2>/dev/null | grep -q stopped' 'the reason is a sentence, not a code'
ok '! ls "$held"/.wa-build.hold.d/* >/dev/null 2>&1' 'and the hold went with the run (a stale hold pins nothing)'
echo "health stopped says so: $n checks passed"
