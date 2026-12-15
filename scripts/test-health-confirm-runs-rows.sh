#!/usr/bin/env bash
# FACTORY HEALTH'S CONFIRM MUST RUN THE RED ROWS ALONE, AND SAY SO IN COUNTS (mission health-confirm-runs-rows, 14/12).
#
# MEASURED 14/12 on avell: every confirm logged "<row>: flaky (alone 0/0)" and the tip "0 blocking green", while
# main-health.json stayed red - so the door said "main is red", wa factory status said green, and the cut's keep read
# "0/0" as a 0-row confirm. Two causes, both proved here, in seconds, with fixtures (no suite, no node):
#   1. "alone a/b" was two EXIT CODES (0 = green, b copied a), not green/ran - so every flaky line read as a hole,
#      and nothing ever told the one record (main-health.json) that the red rows were green alone;
#   2. (amendment 14/12 23:07Z) the alone runner answered green for a row that passed inside a fast run that FAILED
#      (fast's own guard: its row-environment probe never ran, because an alone run drops the core rows).
# What must hold: a row is green alone only when the row passed AND fast's own verdict is ok; the log says
# "green alone g/r" in counts; a confirm that ran nothing is unjudged and blocking; when EVERY red row is green
# alone the record writer (scripts/main-health.sh) turns the record green, and only then; a 0/0 never does.
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
unset WA_FAST_CHECKS WA_FAST_ROWS WA_FAST_RESULT WA_FAST_ALONE WA_FAST_JOBS WA_HEALTH_MEASURE WA_HEALTH_ROW WA_HEALTH_LAND WA_BIN
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
n=0
ok() { if eval "$1"; then n=$((n + 1)); echo "ok - $2"; else echo "FAIL $2"; echo "--- health.log"; tail -30 "$REPO/.git/wa-factory/health.log" 2>/dev/null; exit 1; fi; }
g() { git -C "$REPO" -c user.name=t -c user.email=t@t "$@"; }
git init -q --bare "$T/origin.git" -b main
REPO="$T/canonical"; git clone -q "$T/origin.git" "$REPO" 2>/dev/null
export WA_BG_LANE=0 WA_MISSIONS_ROOT="$T/missions" WA_HEALTH_REPO="$REPO" T REPO
mkdir -p "$WA_MISSIONS_ROOT" "$REPO/scripts"
shared="$WA_MISSIONS_ROOT/main-health.json"
ITEMS="$REPO/.git/wa-factory"

# ---- 1. THE RUNNER: scripts/lib/health-row.sh against a stub fast.sh (the real lib, no WA_HEALTH_ROW seam) ----
# The stub records what it was asked, and answers by $T/mode: pass-ok | pass-failed | absent | fail.
cat > "$REPO/scripts/fast.sh" <<'STUB'
#!/usr/bin/env bash
# check rowA bash scripts/rowA.sh
{ echo "rows: $(tr '\n' ' ' < "$WA_FAST_ROWS")"; echo "checks: $(tr '\n' ' ' < "$WA_FAST_CHECKS")"; } > "$T/asked"
mode=$(cat "$T/mode")
case "$mode" in
  pass-ok)     jq -n '{summary:{ok:true, checks:2, failed:0, verdict:"fast path ok"}, checks:[{name:"rowA", status:"pass"}]}' ;;
  pass-failed) jq -n '{summary:{ok:false, checks:2, failed:0, verdict:"fast path FAILED (1 of 2 checks, 0 skipped, 113s)"}, checks:[{name:"rowA", status:"pass"}]}' ;;
  absent)      jq -n '{summary:{ok:false, checks:1, failed:0}, checks:[{name:"other", status:"pass"}]}' ;;
  fail)        jq -n '{summary:{ok:false, checks:1, failed:1}, checks:[{name:"rowA", status:"fail"}]}' ;;
esac > "$WA_FAST_RESULT"
STUB
echo "-- probe" > "$REPO/scripts/test-fast-row-environment.lua"
echo base > "$REPO/README"; g add -A; g commit -qm base; g push -q origin HEAD:main
sha=$(g rev-parse HEAD)
. "$ROOT/scripts/lib/health-row.sh"
W="$T/w"; mkdir -p "$W"
at() { echo "$1" > "$T/mode"; health_row_at "$REPO" "$T/tree" "$W" "$T/row.log" "$sha" checks rowA; }
at pass-ok; rc=$?
ok '[ "$rc" = 0 ]' "a row that passed in a fast run that is ok is green alone (rc $rc)"
ok 'grep -q "rows: scripts/test-fast-row-environment.lua" "$T/asked" && grep -q "checks: rowA" "$T/asked"' "the alone run names fast's row-environment probe with the row, so fast can certify itself ($(head -1 "$T/asked"))"
at pass-failed; rc=$?
ok '[ "$rc" = 5 ]' "a row that passed inside a fast run that FAILED is NOT green: not judged, rc 5 (the 14/12 23:07Z re-judge) (rc $rc)"
ok 'grep -q "fast path FAILED" "$W/row.why"' "and the runner keeps fast's own verdict line as the reason"
at absent; rc=$?
ok '[ "$rc" = 4 ]' "a row the alone run did not run is rc 4, never green (rc $rc)"
at fail; rc=$?
ok '[ "$rc" = 1 ]' "a row that failed alone is red (rc $rc)"
# The queue's re-judge reads green / red / unjudged: a passed row in a FAILED fast run is unjudged there too.
echo pass-failed > "$T/mode"
bash "$ROOT/scripts/factory-health-row.sh" --repo "$REPO" checks rowA "$sha" >/dev/null 2>&1; rc=$?
ok '[ "$rc" = 2 ] && grep -q "re-judge rowA at ${sha:0:12}: unjudged" "$ITEMS/health.log"' "factory-health-row.sh answers unjudged (2), never green, for that run (rc $rc)"
echo pass-ok > "$T/mode"
bash "$ROOT/scripts/factory-health-row.sh" --repo "$REPO" checks rowA "$sha" >/dev/null 2>&1; rc=$?
ok '[ "$rc" = 0 ] && grep -q "re-judge rowA at ${sha:0:12}: green" "$ITEMS/health.log"' "and green (0) only for a certified run (rc $rc)"
git -C "$REPO" worktree remove --force "$T/tree" >/dev/null 2>&1; git -C "$REPO" worktree remove --force "$ITEMS/health-tree" >/dev/null 2>&1
: > "$ITEMS/health.log"

# ---- 2. FACTORY HEALTH, end to end through its seams: the log, the phases and the ONE record ----
# The measure seam writes the verdict the way main-health.sh does (verdict red, counts, failed rows) from $T/reds.
cat > "$T/measure" <<'EOF'
#!/usr/bin/env bash
rows=$(awk -F'\t' 'NF { printf "%s{\"row\":\"%s\",\"section\":\"%s\",\"first_lines\":[\"x\"]}", (n++ ? "," : ""), $1, $2 }' "$T/reds")
jq -n --arg sha "$1" --argjson f "[$rows]" '{schema:1, sha:$sha, at:"2026-12-14T00:00:00Z", ok:($f|length==0),
  verdict:(if ($f|length)==0 then "green" else "red" end), counts:{checks:10, failed:($f|length)}, failed:$f}' > "$3"
jq '{sha, failed: [.failed[] | {row, section}]}' "$3" > "$2"
EOF
# The row seam answers each call with the next exit code of $T/rc.<row> (a list), then 0.
cat > "$T/row" <<'EOF'
#!/usr/bin/env bash
f="$T/rc.$3"; seq=$(cat "$f" 2>/dev/null); first=${seq%% *}; rest=${seq#"$first"}; echo "${rest# }" > "$f"
exit "${first:-0}"
EOF
chmod +x "$T/measure" "$T/row"
export WA_HEALTH_MEASURE="$T/measure" WA_HEALTH_ROW="$T/row" WA_HEALTH_LAND=/bin/false
H() { bash "$ROOT/scripts/factory-health.sh" --repo "$REPO" > "$T/out" 2>&1; }
step() { echo "$1" > "$REPO/$1"; g add -A; g commit -qm "$1"; g push -q origin HEAD:main; tip=$(g rev-parse HEAD); }
judged() { grep "factory-health: ${tip:0:12} judged:" "$ITEMS/health.log" | tail -1; }
green_rec() { [ "$(jq -r .verdict "$shared")" = green ] && [ "$(jq -r .ok "$shared")" = true ] && [ "$(jq -r .sha "$shared")" = "$tip" ]; }

step t1; printf 'rowx\tchecks\n' > "$T/reds"; echo 0 > "$T/rc.rowx"; H
ok 'grep -q "rowx: flaky (green alone 1/1), not acted on" "$ITEMS/health.log"' "a red row green alone on its first run says it in counts: green alone 1/1 (never 'alone 0/0')"
ok '! grep -q "flaky (alone " "$ITEMS/health.log"' "and the exit-code shape 'alone a/b' is gone"
ok 'judged | grep -q "1 flaky, 0 blocking green"' "the tip is judged green with the flaky row named ($(judged))"
ok 'green_rec' "the ONE record turns green for it ($(jq -c '{verdict, ok}' "$shared"))"
ok '[ "$(jq -c "[.confirmed_alone.rows[] | [.row, .green, .ran]]" "$shared")" = "[[\"rowx\",1,1]]" ] && [ "$(jq -r .full_run.verdict "$shared")" = red ]' "the record carries the confirmation (rowx 1/1) and that the full run was red"
ok '[ "$(jq -r ".counts.failed, (.failed | length)" "$shared" | tr "\n" " ")" = "1 1 " ]' "and keeps the full run's own facts: counts and failed rows are not rewritten"
ok 'grep -q "${tip:0:12} phases: .*confirm [0-9]*s (1 alone run(s)), bisect" "$ITEMS/health.log"' "the phases say 1 alone run, the real count"
ok 'grep -qP "\trequested\t$tip\t" "$ITEMS/artifacts.tsv"' "and the tip is requested from the release lane"

step t2; echo "1 0" > "$T/rc.rowx"; H
ok 'grep -q "rowx: flaky (green alone 1/2)" "$ITEMS/health.log" && green_rec' "red then green alone is green alone 1/2, and the record turns green"
ok 'grep -q "${tip:0:12} phases: .*(2 alone run(s)), bisect" "$ITEMS/health.log"' "and the phases count both runs"

step t3; echo 4 > "$T/rc.rowx"; H
ok 'judged | grep -q "1 blocking green" && ! grep -q "rowx: flaky" <(grep -A99 "measuring ${tip:0:12}" "$ITEMS/health.log")' "a confirm that ran 0 rows is not flaky: it blocks ($(judged))"
ok '[ "$(jq -r .verdict "$shared")" = red ] && [ "$(jq -r ".confirmed_alone // empty" "$shared")" = "" ]' "and the record stays red, with no confirmation in it"
ok '! grep -qP "\trequested\t$tip\t" "$ITEMS/artifacts.tsv"' "and nothing is requested for a release"
ok 'grep -q "${tip:0:12} phases: .*(0 alone run(s)), bisect [0-9]*s, 1 alone run(s) judged nothing" "$ITEMS/health.log"' "the phases say 0 alone runs and 1 that judged nothing - never '1 alone run(s)'"

step t4; echo 5 > "$T/rc.rowx"; H
ok 'judged | grep -q "1 blocking green" && grep -q "passed alone at ${tip:0:12} but the fast run that measured it FAILED" "$ITEMS/health.log"' "a row that passed in a FAILED fast run blocks, and says why"
ok '[ "$(jq -r .verdict "$shared")" = red ]' "and the record stays red"

step t5; printf 'rowx\tchecks\nrowy\tchecks\n' > "$T/reds"; echo 0 > "$T/rc.rowx"; echo 4 > "$T/rc.rowy"; H
ok 'judged | grep -q "1 flaky, 1 blocking green" && [ "$(jq -r .verdict "$shared")" = red ]' "one row green alone and one unconfirmed: blocking, and the record stays red (no partial green)"

# ---- 3. THE RECORD'S WRITER refuses anything less than a confirmation that ran, for every red row ----
rec() { jq -n --arg sha "$1" "$2" > "$T/rec.json"; }
cf() { printf '%b' "$1" > "$T/cf.tsv"; }
MH() { bash "$ROOT/scripts/main-health.sh" --out "$T/rec.json" --sha "${1:-$S}" --confirmed-alone "$T/cf.tsv" 2> "$T/mh.err"; }
S=$(printf 'c%.0s' $(seq 40))
RED='{sha:$sha, verdict:"red", ok:false, counts:{failed:2}, failed:[{row:"a"},{row:"b"}]}'
refused() { local before; before=$(sha256sum < "$T/rec.json"); MH "$@"; local rc=$?; [ "$rc" = 2 ] && [ "$before" = "$(sha256sum < "$T/rec.json")" ]; }
rec "$S" "$RED"; cf 'a\t0\t0\nb\t1\t1\n'
ok 'refused && grep -q "refused(unconfirmed: a has no alone confirmation that ran" "$T/mh.err"' "a 0/0 confirmation is refused and the record is untouched ($(cat "$T/mh.err"))"
cf 'a\t1\t0\nb\t1\t1\n'; ok 'refused' "green with ran 0 is refused"
cf 'a\t0\t2\nb\t1\t1\n'; ok 'refused' "0 green of 2 runs (red twice) is refused"
cf 'b\t1\t1\n'; ok 'refused && grep -q "unconfirmed: a" "$T/mh.err"' "a red row with no confirmation at all is refused"
cf 'a\t1\t1\nb\t1\t2\n'
ok 'refused "$(printf "d%.0s" $(seq 40))" && grep -q "record_other_commit" "$T/mh.err"' "a confirmation about another commit is refused"
rec "$S" '{sha:$sha, verdict:"red", ok:false, failed:[{row:"a"},{row:"b"}], mass_red:{rows:30}}'
ok 'refused && grep -q mass_red "$T/mh.err"' "a mass red is never turned green row by row"
rec "$S" '{sha:$sha, verdict:"not judged", ok:false, failed:[{row:"a"},{row:"b"}]}'
ok 'refused && grep -q record_not_red "$T/mh.err"' "a record that is not judged is never turned green"
rec "$S" "$RED"; MH; rc=$?
ok '[ "$rc" = 0 ] && [ "$(jq -r ".verdict, .ok, .counts.failed, .full_run.failed" "$T/rec.json" | tr "\n" " ")" = "green true 2 2 " ]' "every red row green alone (b>0): the record is green, its full-run facts kept (rc $rc)"
line=$(bash "$ROOT/scripts/main-health.sh" --line --record "$T/rec.json")   # RED by age: the fixture has no .at
ok 'grep -q "green (2 full-run red(s) confirmed green alone)" <<< "$line"' "and its own health line says how it is green"

echo "health confirm runs rows: $n checks passed"
