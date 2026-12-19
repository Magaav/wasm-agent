#!/usr/bin/env bash
# MORE REDS THAN A LANDING CAN MAKE IS "NOT JUDGED: ENVIRONMENT", AND NOTHING IS CONFIRMED ROW BY ROW (mission
# health-verdict-has-one-owner, 02/12).
#
# MEASURED 02/12: #315's health on a81b18c1 lost its binary mid-suite; 511 of 659 rows went red and health then
# confirmed all 511 ONE AT A TIME (~2 h), excusing every one as flaky. Above N reds (WA_HEALTH_ENV_MAX_REDS,
# default 25) the answer is about the machine, so it is written in the shared record as such, with the top first
# lines grouped, and the confirmation loop never starts.
#
# Real chain: scripts/factory-health.sh -> scripts/main-health.sh -> the fixture's scripts/fast.sh, which reports 30
# failed rows that share one first line (the shape a dead binary produces). The row seam (WA_HEALTH_ROW) is a stub
# that records being called: it must never be called.
#
#   bash scripts/test-health-environment-broken.sh
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
[ -f "$ROOT/scripts/factory-health.sh" ] || { echo "FAIL no scripts/factory-health.sh in this tree"; exit 1; }
command -v git >/dev/null 2>&1 || { echo "SKIP test-health-environment-broken: git is not on PATH"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "SKIP test-health-environment-broken: jq is not on PATH"; exit 0; }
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
work=$(TMPDIR=/tmp mktemp -d) || { echo "SKIP test-health-environment-broken: mktemp failed"; exit 0; }
trap 'rm -rf "$work"' EXIT
export HOME=$work/home WASM_AGENT_HOME=$work/node TMPDIR=$work/tmp
mkdir -p "$HOME" "$WASM_AGENT_HOME" "$TMPDIR" "$work/missions"
export WA_MISSIONS_ROOT=$work/missions WA_SUITE_LOCK=$work/missions/.suite.lock WA_BG_LANE=0 WA_MAIN_HEALTH_NICE=10
unset WA_HEALTH_MEASURE WA_BIN WA_FAST_ALLOW_STALE_BINARY WA_FAST_SKIP_BUILD WA_HEALTH_LAND
n=0
ok() { if eval "$1"; then n=$((n + 1)); echo "ok - $2"; else echo "FAIL $2"; echo "--- out"; tail -25 "$work/out" 2>/dev/null; exit 1; fi; }
g() { git -C "$REPO" -c user.name=t -c user.email=t@t "$@"; }
git init -q --bare "$work/origin.git" -b main
REPO=$work/canonical; git clone -q "$work/origin.git" "$REPO" 2>/dev/null
mkdir -p "$REPO/scripts"
cat > "$REPO/scripts/fast.sh" <<'STUB'
#!/usr/bin/env bash
# 30 rows, all red, all with the same first line: what a suite looks like when the binary it runs is gone.
set -uo pipefail
jq -n 'def rows: [range(0;30) | {name:("row" + (.|tostring)), status:"fail", first_error:"env: /home/x/build/target/tree-dead/release/wa: No such file or directory"}];
  {schema:1, env:{bin:"", commit:"", bin_sha256:""}, summary:{checks:30, passed:0, failed:30, skipped:0, ok:false, exit_code:1}, checks: rows}' > "$WA_FAST_RESULT"
exit 1
STUB
chmod +x "$REPO/scripts/fast.sh"; echo base > "$REPO/README"
g add -A; g commit -qm base; g push -q origin HEAD:main
tip=$(g rev-parse HEAD)
shared=$WA_MISSIONS_ROOT/main-health.json
# THE ROW SEAM: a stub that records every call. It must never run (no per-row confirmation loop).
cat > "$work/row" <<STUB
#!/usr/bin/env bash
echo "\$1 \$2 \$3" >> "$work/row-calls"
exit 1
STUB
chmod +x "$work/row"
WA_HEALTH_ROW=$work/row bash "$ROOT/scripts/factory-health.sh" --repo "$REPO" > "$work/out" 2>&1; rc=$?
ok '[ "$rc" = 2 ]' "nothing is judged, so the run exits 2 (got $rc)"
ok '[ -f "$shared" ]' 'the answer landed in the SHARED record'
ok '[ "$(jq -r .sha "$shared" 2>/dev/null)" = "$tip" ]' 'about the tip it measured'
ok '[ "$(jq -r .verdict "$shared" 2>/dev/null)" = "not judged" ]' 'its verdict is "not judged", not red'
ok '[ "$(jq -r .not_judged_because "$shared" 2>/dev/null)" = environment ]' 'and the reason names the environment'
ok '[ "$(jq -r .groups[0].count "$shared" 2>/dev/null)" = 30 ]' 'the first lines are grouped (30 rows under one line)'
ok '[ ! -e "$work/row-calls" ]' 'NOT ONE row was confirmed alone: there is no per-row loop'
ok 'grep -q "NOT JUDGED (environment)" "$work/out"' 'the run says "not judged: environment" out loud'
ok 'grep -q "30 rows failed" "$work/out"' 'and names how many rows failed'
ok '! grep -q "alone run" "$work/out" && ! grep -q "flaky (alone" "$work/out"' 'no confirmation was attempted, so nothing is called flaky'
# ---- THE OTHER SIDE (amendment 02/12 12:46Z): the binary is THERE and answers, and the rows still do not run alone.
# That is not a mass break about main either - it is a machine nothing can be judged on - so the verdict stays
# "not judged: environment", now with the reason that no mass break could be shown.
printf '#!/bin/sh\necho "wa 0.1.0 (fixture)"\n' > "$work/wa-stub"; chmod +x "$work/wa-stub"
{ echo '#!/usr/bin/env bash'
  echo '# the row declarations the alone runs look for'
  i=0; while [ $i -lt 30 ]; do echo "# check row$i"; i=$((i + 1)); done
  cat <<'BODY'
set -uo pipefail
# ALONE means what scripts/lib/health-row.sh sets (WA_FAST_ALONE=1), not any inherited selection file.
if [ "${WA_FAST_ALONE:-0}" = 1 ]; then
  # selected, and 0 rows run - the shape that used to read as green and then as "flaky"
  jq -n '{schema:1, env:{bin:"", commit:"", bin_sha256:""}, summary:{checks:0, passed:0, failed:0, skipped:0, ok:true, exit_code:0}, checks:[]}' > "$WA_FAST_RESULT"
  exit 0
fi
jq -n --arg bin "$WA_STUB" 'def rows: [range(0;30) | {name:("row" + (.|tostring)), section:"checks", status:"fail", first_error:"env: the binary went away"}];
  {schema:1, env:{bin:$bin, commit:"", bin_sha256:""}, summary:{checks:30, passed:0, failed:30, skipped:0, ok:false, exit_code:1}, checks: rows}' > "$WA_FAST_RESULT"
exit 1
BODY
} > "$REPO/scripts/fast.sh"
chmod +x "$REPO/scripts/fast.sh"
g add -A; g commit -qm 'thirty reds, alone runs that run nothing'; g push -q origin HEAD:main
tip2=$(g rev-parse HEAD)
WA_STUB=$work/wa-stub bash "$ROOT/scripts/factory-health.sh" --repo "$REPO" > "$work/out2" 2>&1; rc2=$?
ok '[ "$rc2" = 2 ]' "a binary that answers but rows that do not run alone is still not judged (rc $rc2)"
ok '[ "$(jq -r .sha "$shared" 2>/dev/null)" = "$tip2" ]' 'the record is about the new tip'
ok '[ "$(jq -r .verdict "$shared" 2>/dev/null)" = "not judged" ] && [ "$(jq -r .not_judged_because "$shared" 2>/dev/null)" = environment ]' 'verdict not judged, because environment'
ok 'jq -r .reason "$shared" 2>/dev/null | grep -q "no mass break could be shown"' 'and it says no mass break could be shown about main (the rows did not run)'
ok '[ ! -e "$work/row-calls" ]' 'and still not one row was confirmed alone'

# ---- ONE OF THREE (amendment 02/12 13:03Z): the binary answers, two sampled rows are green alone and one is red. ONE
# is not a mass break - it confirms nothing about main - so the verdict stays "not judged: environment", and the reason
# names the sampled rows that were green alone. (Two of three is the other side: see test-health-mass-red.sh.)
{ echo '#!/usr/bin/env bash'
  i=0; while [ $i -lt 30 ]; do echo "# check row$i"; i=$((i + 1)); done
  cat <<'BODY'
set -uo pipefail
# ALONE means what scripts/lib/health-row.sh sets (WA_FAST_ALONE=1), not any inherited selection file.
if [ "${WA_FAST_ALONE:-0}" = 1 ]; then
  n=$(cat "$WA_FAST_CHECKS")
  status=fail
  case " ${ALONE_GREEN:-} " in *" $n "*) status=pass ;; esac
  jq -n --arg n "$n" --arg s "$status" '{schema:1, env:{bin:"", commit:"", bin_sha256:""},
    summary:{checks:1, passed:0, failed:0, skipped:0, ok:($s == "pass"), exit_code:(if $s == "pass" then 0 else 1 end)},
    checks:[{name:$n, section:"checks", status:$s, first_error:"env: the binary went away"}]}' > "$WA_FAST_RESULT"
  [ "$status" = pass ] && exit 0
  exit 1
fi
jq -n --arg bin "$WA_STUB" 'def rows: [range(0;30) | {name:("row" + (.|tostring)), section:"checks", status:"fail", first_error:"env: the binary went away"}];
  {schema:1, env:{bin:$bin, commit:"", bin_sha256:""}, summary:{checks:30, passed:0, failed:30, skipped:0, ok:false, exit_code:1}, checks: rows}' > "$WA_FAST_RESULT"
exit 1
BODY
} > "$REPO/scripts/fast.sh"
chmod +x "$REPO/scripts/fast.sh"
g add -A; g commit -qm 'thirty reds, two of three samples green alone'; g push -q origin HEAD:main
tip3=$(g rev-parse HEAD)
ALONE_GREEN='row0 row15' WA_STUB=$work/wa-stub bash "$ROOT/scripts/factory-health.sh" --repo "$REPO" > "$work/out3" 2>&1; rc3=$?
ok '[ "$rc3" = 2 ]' "one of three red alone confirms nothing, so nothing is judged (rc $rc3)"
ok '[ "$(jq -r .sha "$shared" 2>/dev/null)" = "$tip3" ]' 'the record is about the new tip'
ok '[ "$(jq -r .verdict "$shared" 2>/dev/null)" = "not judged" ] && [ "$(jq -r .not_judged_because "$shared" 2>/dev/null)" = environment ]' 'verdict not judged, because environment'
ok 'jq -r .reason "$shared" 2>/dev/null | grep -q "no mass break could be shown"' 'and the reason says no mass break could be shown about main'
ok 'jq -r .reason "$shared" 2>/dev/null | grep -q "GREEN alone"' 'naming the sampled rows that were green alone'

echo "health environment broken: $n checks passed"
