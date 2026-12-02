#!/usr/bin/env bash
# THE RUN BESIDE A LANDING WRITES THE SHARED RECORD (mission health-verdict-has-one-owner, 02/12).
#
# MEASURED 02/12: ~/Work/missions/main-health.json was last written at 06:35 BRT (73f94e74). Four landings went by
# (#314-#317) and every one of them "started health beside the train" - but scripts/factory-health.sh passed
# `--out "$work/mh.json"`, a temp directory deleted with the run, so the shared record had NO writer and the guard
# (and the status line) read a stale file as if it were today's answer.
#
# This row runs the REAL chain on a fixture repo whose suite is one green row: factory-health -> main-health ->
# the fixture's scripts/fast.sh. What it asserts is the one fact the guard depends on: the verdict LANDED IN THE
# SHARED FILE, and the git dir kept no second copy of it.
#
#   bash scripts/test-health-shares-its-record.sh
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
script=$ROOT/scripts/factory-health.sh
[ -f "$script" ] || { echo "FAIL no scripts/factory-health.sh in this tree"; exit 1; }
command -v git >/dev/null 2>&1 || { echo "SKIP test-health-shares-its-record: git is not on PATH"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "SKIP test-health-shares-its-record: jq is not on PATH"; exit 0; }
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
work=$(TMPDIR=/tmp mktemp -d) || { echo "SKIP test-health-shares-its-record: mktemp failed"; exit 0; }
trap 'rm -rf "$work"' EXIT
# ITS OWN HOME, NODE ROOT, MISSIONS ROOT AND SUITE LOCK: this row writes a real record, and it must never be the
# operator's.
export HOME=$work/home WASM_AGENT_HOME=$work/node TMPDIR=$work/tmp
mkdir -p "$HOME" "$WASM_AGENT_HOME" "$TMPDIR" "$work/missions"
export WA_MISSIONS_ROOT=$work/missions WA_SUITE_LOCK=$work/missions/.suite.lock WA_BG_LANE=0 WA_MAIN_HEALTH_NICE=10
unset WA_HEALTH_MEASURE WA_HEALTH_ROW WA_HEALTH_LAND WA_BIN WA_FAST_ALLOW_STALE_BINARY WA_FAST_SKIP_BUILD
case "$work" in /home/*/.wasm-agent*|/tmp/*) ;; *)  echo "FAIL the fixture is inside the operator's node home: $work"; exit 1 ;; esac
n=0
ok() { if eval "$1"; then n=$((n + 1)); echo "ok - $2"; else echo "FAIL $2"; echo "--- out"; tail -20 "$work/out" 2>/dev/null; echo "--- health.log"; tail -10 "$REPO/.git/wa-factory/health.log" 2>/dev/null; exit 1; fi; }
g() { git -C "$REPO" -c user.name=t -c user.email=t@t "$@"; }
git init -q --bare "$work/origin.git" -b main
REPO=$work/canonical; git clone -q "$work/origin.git" "$REPO" 2>/dev/null
mkdir -p "$REPO/scripts"
cat > "$REPO/scripts/fast.sh" <<'STUB'
#!/usr/bin/env bash
# The one-row suite: green, so the run has nothing to confirm and the record is a verdict about the tip.
set -uo pipefail
printf '%s\n' "${WA_FAST_ROWS:-}" >> "${E2E_ROWS_FILE:-/dev/null}"
jq -n '{schema:1, env:{bin:"", commit:"", bin_sha256:""}, summary:{checks:1, passed:1, failed:0, skipped:0, ok:true, exit_code:0}, checks:[{name:"alpha", status:"pass", first_error:""}]}' > "$WA_FAST_RESULT"
STUB
chmod +x "$REPO/scripts/fast.sh"; echo base > "$REPO/README"
g add -A; g commit -qm base; g push -q origin HEAD:main
bash "$ROOT/scripts/factory-health.sh" --repo "$REPO" > "$work/out" 2>&1
tip=$(g rev-parse HEAD)
shared=$WA_MISSIONS_ROOT/main-health.json
ok '[ -f "$shared" ]' 'the verdict of the run beside the landing landed in the shared record'
ok '[ "$(jq -r .sha "$shared" 2>/dev/null)" = "$tip" ]' 'and it is about the tip the run measured'
ok '[ "$(jq -r .verdict "$shared" 2>/dev/null)" = green ]' 'its verdict is named in the record (green)'
ok '[ ! -e "$REPO/.git/wa-factory/health.json" ]' 'and the git dir holds no second verdict (one record, one writer)'
# A TIP ALREADY JUDGED IS NOT MEASURED AGAIN - which also proves the run reads its previous tip from that record.
# A SECOND RUN: the record it wrote is now the previous tip it reads (and it is done with this one).
bash "$ROOT/scripts/factory-health.sh" --repo "$REPO" >> "$work/out" 2>&1
ok 'grep -q "already measured" "$work/out"' 'the shared record is what the next run reads to know it is done'
# THE RECORD'S READERS, ONE OWNER PER QUESTION (02/12, from the stack-3b red at tip daca54b8c).
# every-proof's scripts/lib/base-verdict.sh asks scripts/lib/main-red-attribution.sh:wa_health_row_state last when it
# wants "is this row red on the base?". A record that is NOT A JUDGEMENT must answer unknown there - never red (which
# would excuse a prove's own red rows as main's) and never green (which would claim a row nothing looked at).
. "$ROOT/scripts/lib/main-red-attribution.sh"
# a real red verdict with this sha and one named row
jq -n --arg sha "$tip" '{schema:1, sha:$sha, at:"2026-12-02T00:00:00Z", ok:false, verdict:"red", failed:[{row:"alpha", first_lines:["boom"]}]}' > "$work/judged.json"
ok '[ "$(wa_health_row_state "$work/judged.json" "$tip" alpha)" = red ]' 'a red verdict names its row red on its commit'
ok '[ "$(wa_health_row_state "$work/judged.json" "$tip" beta)" = green ]' 'and a row it ran and did not fail is green'
# the same tip, NOT JUDGED
jq -n --arg sha "$tip" '{schema:1, sha:$sha, at:"2026-12-02T00:00:00Z", ok:false, verdict:"not judged", not_judged_because:"environment", reason:"environment: 30 of 30 rows failed", failed:[{row:"alpha", first_lines:["env: no such file"]}]}' > "$work/notjudged.json"
ok '[ "$(wa_health_row_state "$work/notjudged.json" "$tip" alpha)" = unknown ]' 'a not-judged record is not evidence that its rows are red on main'
ok '[ "$(wa_health_row_state "$work/notjudged.json" "$tip" beta)" = unknown ]' 'and is not evidence that any other row is green'

echo "health shares its record: $n checks passed"
