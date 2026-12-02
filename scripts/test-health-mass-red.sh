#!/usr/bin/env bash
# A REAL MASS BREAK IS NOT "THE ENVIRONMENT" (amendment 02/12 12:46Z, item 3).
#
# >25 reds could be the machine (a binary that went away) OR a landing that broke the kernel or the runner - and the
# second is main red with nobody saying so. So before the environment verdict, main-health asks the machine twice: is
# the binary this run measured still there and does it answer, and do THREE of the red rows (first, middle, last) still
# fail ALONE on this tree? Three rows that RAN and are red are a verdict about main: `verdict: red`, reason "mass red:
# N rows, 3 of 3 confirmed alone", and the culprit is bisected on ONE of them - not on all N.
#
# Here the binary answers --version, 30 rows fail, and the alone runs really fail (rc 1, the row ran). The row also
# counts the alone runs: they must be the three samples plus the one row factory-health bisects, never thirty.
#
#   bash scripts/test-health-mass-red.sh
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
[ -f "$ROOT/scripts/factory-health.sh" ] || { echo "FAIL no scripts/factory-health.sh in this tree"; exit 1; }
command -v git >/dev/null 2>&1 || { echo "SKIP test-health-mass-red: git is not on PATH"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "SKIP test-health-mass-red: jq is not on PATH"; exit 0; }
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
ok() { if eval "$1"; then n=$((n + 1)); echo "ok - $2"; else echo "FAIL $2"; echo "--- out"; tail -30 "$work/out" 2>/dev/null; echo "--- record"; cat "$WA_MISSIONS_ROOT/main-health.json" 2>/dev/null | head -30; exit 1; fi; }
g() { git -C "$REPO" -c user.name=t -c user.email=t@t "$@"; }
# A real binary that answers --version: the machine is fine, so the question is only about main.
printf '#!/bin/sh\necho "wa 0.1.0 (fixture)"\n' > "$STUB_BIN"; chmod +x "$STUB_BIN"
git init -q --bare "$work/origin.git" -b main
REPO=$work/canonical; git clone -q "$work/origin.git" "$REPO" 2>/dev/null
mkdir -p "$REPO/scripts"
{ echo '#!/usr/bin/env bash'
  echo '# 30 rows; the first, the middle and the last are run alone by the mass-red check.'
  i=0; while [ $i -lt 30 ]; do echo "# check row$i"; i=$((i + 1)); done
  cat <<'BODY'
set -uo pipefail
if [ -n "${WA_FAST_CHECKS:-}" ]; then
  n=$(cat "$WA_FAST_CHECKS")
  printf '%s\n' "$n" >> "$ALONE_LOG"
  jq -n --arg n "$n" '{schema:1, env:{bin:"", commit:"", bin_sha256:""},
    summary:{checks:1, passed:0, failed:1, skipped:0, ok:false, exit_code:1},
    checks:[{name:$n, section:"checks", status:"fail", first_error:"kernel: the runner cannot start (mass break)"}]}' > "$WA_FAST_RESULT"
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
tip=$(g rev-parse HEAD)
bash "$ROOT/scripts/factory-health.sh" --repo "$REPO" > "$work/out" 2>&1; rc=$?
shared=$WA_MISSIONS_ROOT/main-health.json
ok '[ "$(jq -r .sha "$shared" 2>/dev/null)" = "$tip" ]' 'the record is about the tip that was measured'
ok '[ "$(jq -r .verdict "$shared" 2>/dev/null)" = red ]' '30 rows with the binary answering and three of them red alone is RED, not the environment'
ok 'jq -r .reason "$shared" 2>/dev/null | grep -q "mass red: 30 rows, 3 of 3 confirmed alone"' 'and the reason says mass red, with the count and the confirmation'
ok '[ "$(jq -r ".mass_red.confirmed_alone | length" "$shared" 2>/dev/null)" = 3 ]' 'the three rows that were run alone are named in the record'
ok '! jq -e ".not_judged_because == \"environment\"" "$shared" >/dev/null 2>&1' 'nothing calls it the environment'
ok 'grep -q "mass red: .*so only row" "$work/out"' 'health says ONE row is bisected, and names it'
ok 'grep -qE "mass red: row[0-9]+ is not confirmed row by row" "$work/out"' 'and that the others are not confirmed one by one'
ok '[ ! -e "$REPO/.git/wa-factory/health.json" ]' 'one record, one writer: no second verdict in the git dir'
# THE COUNT IS THE POINT: three samples (first, middle, last) plus the ONE row factory-health bisects. Thirty would
# be the loop of 02/12.
alone=$(sort -u "$ALONE_LOG" 2>/dev/null | grep -c '^row')
ok '[ "$alone" -le 3 ] && [ "$alone" -ge 1 ]' "only the sampled rows were run alone ($alone distinct row(s), never 30)"
# ONE row item, never thirty: `main-red` names the row the bisect works on; `stuck` is the factory's own state for the
# tip. A row that was merely not confirmed produces NO item at all.
rows_items=$(cut -f2 "$REPO/.git/wa-factory/items.tsv" 2>/dev/null | grep -cx 'main-red' || true)
ok '[ "$rows_items" = 1 ]' "one row item, about one row ($rows_items main-red item(s))"
ok '! cut -f2,3 "$REPO/.git/wa-factory/items.tsv" 2>/dev/null | grep -qE "flaky|unjudged"' 'no row was written down as flaky or unjudged'
echo "health mass red: $n checks passed"
