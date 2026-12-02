#!/usr/bin/env bash
# A REAL MASS BREAK IS NOT "THE ENVIRONMENT", AND TWO OF THREE SAMPLES IS ENOUGH (amendment 02/12 12:46Z, 13:03Z).
#
# >25 reds could be the machine (a binary that went away) OR a landing that broke the kernel or the runner - and the
# second is main red with nobody saying so. So before the environment verdict, main-health asks the machine twice: is
# the binary this run measured still there and does it answer, and do the first, middle and last red rows still fail
# ALONE on this tree? TWO of the three red alone is a verdict about main (`mass red: N rows, k of 3 confirmed alone`),
# because one sampled row that is green alone is a load flake among hundreds of real reds - it must not turn a broken
# main into "environment". 0 or 1 of 3 confirms nothing (see test-health-environment-broken.sh for those).
#
# The row counts the alone runs too: three samples plus the ONE row factory-health bisects, never thirty.
#
#   bash scripts/test-health-mass-red.sh
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
[ -f "$ROOT/scripts/factory-health.sh" ] || { echo "FAIL no scripts/factory-health.sh in this tree"; exit 1; }
command -v git >/dev/null 2>&1 || { echo "SKIP test-health-mass-red: git is not on PATH"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "SKIP test-health-mass-red: jq is not on PATH"; exit 0; }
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
work=$(TMPDIR=/tmp mktemp -d) || { echo "SKIP test-health-mass-red: mktemp failed"; exit 0; }
trap 'rm -rf "$work"' EXIT
export HOME=$work/home WASM_AGENT_HOME=$work/node TMPDIR=$work/tmp
mkdir -p "$HOME" "$WASM_AGENT_HOME" "$TMPDIR" "$work/missions"
export WA_MISSIONS_ROOT=$work/missions WA_SUITE_LOCK=$work/missions/.suite.lock WA_BG_LANE=0 WA_MAIN_HEALTH_NICE=10
export WA_MAIN_HEALTH_ROOT=$work/mh
export STUB_BIN=$work/wa-stub ALONE_LOG=$work/alone.log
unset WA_HEALTH_MEASURE WA_HEALTH_ROW WA_HEALTH_LAND WA_BIN WA_FAST_ALLOW_STALE_BINARY WA_FAST_SKIP_BUILD
n=0
ok() { if eval "$1"; then n=$((n + 1)); echo "ok - $2"; else echo "FAIL $2"; echo "--- out"; tail -25 "$work/out" 2>/dev/null; echo "--- record"; head -20 "$WA_MISSIONS_ROOT/main-health.json" 2>/dev/null; exit 1; fi; }
g() { git -C "$REPO" -c user.name=t -c user.email=t@t "$@"; }
# A real binary that answers --version: the machine is fine, so the question is only about main.
printf '#!/bin/sh\necho "wa 0.1.0 (fixture)"\n' > "$STUB_BIN"; chmod +x "$STUB_BIN"
git init -q --bare "$work/origin.git" -b main
REPO=$work/canonical; git clone -q "$work/origin.git" "$REPO" 2>/dev/null
mkdir -p "$REPO/scripts"
{ echo '#!/usr/bin/env bash'
  echo '# 30 rows; the first, the middle and the last are the samples the mass-red check runs alone.'
  i=0; while [ $i -lt 30 ]; do echo "# check row$i"; i=$((i + 1)); done
  cat <<'BODY'
set -uo pipefail
# ALONE means what scripts/lib/health-row.sh sets (WA_FAST_ALONE=1), not any inherited selection file.
if [ "${WA_FAST_ALONE:-0}" = 1 ]; then
  n=$(cat "$WA_FAST_CHECKS")
  printf '%s\n' "$n" >> "$ALONE_LOG"
  # ALONE_GREEN names the sampled rows that happen to be GREEN alone (a load flake): the rest are really red.
  status=fail
  case " ${ALONE_GREEN:-} " in *" $n "*) status=pass ;; esac
  jq -n --arg n "$n" --arg s "$status" '{schema:1, env:{bin:"", commit:"", bin_sha256:""},
    summary:{checks:1, passed:0, failed:0, skipped:0, ok:false, exit_code:1},
    checks:[{name:$n, section:"checks", status:$s, first_error:"kernel: the runner cannot start (mass break)"}]}' > "$WA_FAST_RESULT"
  [ "$status" = pass ] && exit 0
  exit 1
fi
printf '%s\n' full >> "$ALONE_LOG"
jq -n --arg bin "$STUB_BIN" 'def rows: [range(0;30) | {name:("row" + (.|tostring)), section:"checks", status:"fail", first_error:"kernel: the runner cannot start (mass break)"}];
  {schema:1, env:{bin:$bin, commit:"", bin_sha256:""},
   summary:{checks:30, passed:0, failed:30, skipped:0, ok:false, exit_code:1}, checks: rows}' > "$WA_FAST_RESULT"
exit 1
BODY
} > "$REPO/scripts/fast.sh"
chmod +x "$REPO/scripts/fast.sh"; echo base > "$REPO/README"
g add -A; g commit -qm base; g push -q origin HEAD:main
shared=$WA_MISSIONS_ROOT/main-health.json
# A NEW TIP FOR EACH PHASE (a red verdict is final for its tip, so the next measurement needs one).
next_tip() { # <name>
  echo "$1" > "$REPO/$1"; g add -A; g commit -qm "$1"; g push -q origin HEAD:main; g rev-parse HEAD; }
run_phase() { # <alone-green rows>
  : > "$ALONE_LOG"
  ALONE_GREEN="$1" bash "$ROOT/scripts/factory-health.sh" --repo "$REPO" > "$work/out" 2>&1
  printf '%s' "$?"
}
# ---- phase 1: THREE OF THREE red alone -> RED (the 02/12 amendment's own shape)
tip=$(next_tip p1); rc=$(run_phase '')
ok '[ "$(jq -r .sha "$shared" 2>/dev/null)" = "$tip" ]' 'phase 1: the record is about the tip that was measured'
ok '[ "$(jq -r .verdict "$shared" 2>/dev/null)" = red ]' 'phase 1: 3 of 3 red alone is RED, not the environment'
ok 'jq -r .reason "$shared" 2>/dev/null | grep -q "mass red: 30 rows, 3 of 3 confirmed alone"' 'phase 1: the reason says mass red, the count, and 3 of 3'
ok '! jq -e ".not_judged_because == \"environment\"" "$shared" >/dev/null 2>&1' 'phase 1: nothing calls it the environment'
alone=$(sort -u "$ALONE_LOG" 2>/dev/null | grep -c '^row'); ok '[ "$alone" -le 3 ] && [ "$alone" -ge 1 ]' "phase 1: only the sampled rows ran alone ($alone distinct row(s), never 30)"
# ---- phase 2: TWO OF THREE red alone -> STILL RED (13:03Z: the middle row is a load flake)
tip=$(next_tip p2); rc=$(run_phase 'row15')
ok '[ "$(jq -r .verdict "$shared" 2>/dev/null)" = red ]' 'phase 2: one sampled row green alone (2 of 3 red) is still RED'
ok 'jq -r .reason "$shared" 2>/dev/null | grep -q "mass red: 30 rows, 2 of 3 confirmed alone"' 'phase 2: and the reason says 2 of 3'
ok '[ "$(jq -r ".mass_red.confirmed_alone | length" "$shared" 2>/dev/null)" = 2 ]' 'phase 2: the two rows that were red alone are named in the record'
alone=$(sort -u "$ALONE_LOG" 2>/dev/null | grep -c '^row'); ok '[ "$alone" -le 3 ]' "phase 2: still at most the three samples ($alone)"
ok 'grep -q "mass red: .*so only row" "$work/out"' 'phase 2: health says ONE row is bisected, and names it'
ok 'grep -qE "mass red: row[0-9]+ is not confirmed row by row" "$work/out"' 'phase 2: and that the others are not confirmed one by one'
rows_items=$(cut -f2 "$REPO/.git/wa-factory/items.tsv" 2>/dev/null | grep -cx 'main-red' || true)
ok '[ "$rows_items" -ge 1 ]' "phase 2: a row item exists for the bisect ($rows_items)"
ok '! cut -f2,3 "$REPO/.git/wa-factory/items.tsv" 2>/dev/null | grep -qE "flaky"' 'phase 2: no row was written down as flaky'
echo "health mass red: $n checks passed"
