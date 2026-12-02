#!/usr/bin/env bash
# HEALTH ANSWERS "IS THIS ROW RED ON THE BASE?" (mission every-proof-leaves-a-record, amendment 02/12 15:31Z).
#
# THE DEFECT THIS ROW EXISTS FOR, measured (the union's full prove, 0bb467b5d + main e0fcfb45): the branch ADDS
# scripts/lib/recorded-readers.sh, the check `fast-rows` is red on it, the prove re-runs that row on a base tree of its
# own, the re-run says red too - and the ship files it "already red on main, not this branch's", so a RED branch is
# PROVEN GREEN. Health's own run of that commit says `fast-rows` = pass.
#
# Step 0 (base-rerun-sees-the-branch) then found the real cause, and this row holds all of it:
#   * the base re-run was made WA_FAST_ALONE=1, and under ALONE the runner adds no core rows - so a row that asserts
#     what the runner adds (fast-rows, land-rows) is red on EVERY commit, base included;
#   * attribution compared the row NAME, never the reason, so two different failures with one name were "the same";
#   * health's record is ONE file, so a record about another commit was "no verdict" at best.
#
#   1. the reader: health's own result file, then its log, then the machine's record - and `unknown` is never `yes`;
#   2. health answers -> NO base re-run happens, and the row is never filed as main's;
#   3. no health verdict -> the re-run happens in a clean tree of the base commit that cannot see the branch, in the
#      SAME MODE the branch ran in (never ALONE) and in its own build directory, and a row it cannot reproduce is
#      CHARGED here, never filed as main's;
#   4. the same row name red on both trees for a DIFFERENT reason is the branch's red; the same words on both is
#      still main's own.
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
# GIT'S REDIRECT IS NOT THIS ROW'S (measured 02/12 in stack-3b, and the incident scripts/lib/git-env.sh was written for):
# a suite started from a git hook exports GIT_DIR/GIT_WORK_TREE to every child, so the fixture repositories below resolved
# to the OUTER checkout instead of their own scratch directory: ship-check read its base as the suite's origin/main
# (075a9be5), the health record's sha no longer matched, and this row failed with "no health verdict ... cannot make a
# worktree of 075a9be" while it passed by hand. Every git command in this file runs after the clear.
. "$ROOT/scripts/lib/git-env.sh"
wa_git_isolate
. "$ROOT/scripts/lib/main-red-attribution.sh"
. "$ROOT/scripts/lib/base-verdict.sh"
work=$(mktemp -d "${TMPDIR:-/tmp}/wa-base-verdict-XXXXXX") || { echo 'base-verdict: no scratch directory' >&2; exit 1; }
trap 'rm -rf "$work"' EXIT
checks=0
ok() { if [ "$2" = 1 ]; then checks=$((checks + 1)); echo "ok - $1"; else echo "FAIL - $1${3:+: $3}"; exit 1; fi; }

# ---- 1. the reader ---------------------------------------------------------------------------------------------
health="$work/health"; mkdir -p "$health"
export WA_MAIN_HEALTH_ROOT="$health"
export WA_MAIN_HEALTH="$work/record.json"
sha=0123456789abcdef0123456789abcdef01234567
printf '%s' '{"summary":{"ok":true},"checks":[{"name":"fast-rows","section":"checks","status":"pass"},{"name":"nodes-probe-real","section":"checks","status":"fail"}]}' > "$health/fast-result-0123456789ab.json"
ok 'health result: a row it passed is green' "$([ "$(wa_base_verdict "$sha" fast-rows)" = green ] && echo 1 || echo 0)" "$(wa_base_verdict "$sha" fast-rows)"
ok 'health result: a row it failed is red' "$([ "$(wa_base_verdict "$sha" nodes-probe-real)" = red ] && echo 1 || echo 0)" "$(wa_base_verdict "$sha" nodes-probe-real)"
ok 'health result: a row it never ran is unknown' "$([ "$(wa_base_verdict "$sha" not-a-row)" = unknown ] && echo 1 || echo 0)"
ok 'health result: it has a verdict for that commit' "$(wa_base_has_verdict "$sha" && echo 1 || echo 0)"
ok 'health result: another commit is not a verdict for this one' "$(wa_base_has_verdict 9999999999999999999999999999999999999999 && echo 0 || echo 1)"

rm -f "$health/fast-result-0123456789ab.json"
printf 'fast: fast-rows ok (49166ms)\nfast path ok (666 checks, 1 skipped, 1166s)\n' > "$health/fast-0123456789ab.log"
ok 'health log: a row named ok is green' "$([ "$(wa_base_verdict "$sha" fast-rows)" = green ] && echo 1 || echo 0)" "$(wa_base_verdict "$sha" fast-rows)"
# AMEND 3 (02/12 15:49Z): not failing is not the same as green - the log must NAME the row.
ok 'health log: a row it never names is unknown, not green' "$([ "$(wa_base_verdict "$sha" some-other-row)" = unknown ] && echo 1 || echo 0)" "$(wa_base_verdict "$sha" some-other-row)"
printf 'FAIL fast-rows (exit 1): a second copy of the row inventory\nfast path FAILED (666 checks, 1 failed, 1166s)\n' > "$health/fast-0123456789ab.log"
ok 'health log: a row it FAILED is red' "$([ "$(wa_base_verdict "$sha" fast-rows)" = red ] && echo 1 || echo 0)" "$(wa_base_verdict "$sha" fast-rows)"
printf 'fast: fast-rows ok (49166ms)\n' > "$health/fast-0123456789ab.log"
ok 'health log: a log that never finished says nothing about any row' "$([ "$(wa_base_verdict "$sha" fast-rows)" = unknown ] && [ "$(wa_base_has_verdict "$sha" && echo yes || echo no)" = no ] && echo 1 || echo 0)"
rm -f "$health/fast-0123456789ab.log"

printf '%s' "{\"sha\":\"$sha\",\"ok\":true}" > "$work/record.json"
ok 'the machine record: ok true is green for every row' "$([ "$(wa_base_verdict "$sha" anything)" = green ] && echo 1 || echo 0)"
printf '%s' "{\"sha\":\"$sha\",\"ok\":false,\"failed\":[{\"row\":\"fast-rows\"}]}" > "$work/record.json"
ok 'the machine record: a failed row is red' "$([ "$(wa_base_verdict "$sha" fast-rows)" = red ] && echo 1 || echo 0)"
ok 'the machine record: a row it did not fail is green' "$([ "$(wa_base_verdict "$sha" other-row)" = green ] && echo 1 || echo 0)"
printf '%s' '{"sha":"ffffffffffffffffffffffffffffffffffffffff","ok":true}' > "$work/record.json"
ok 'a STALE record is no verdict (one file, one commit - step 0)' "$(wa_base_has_verdict "$sha" && echo 0 || echo 1)"
rm -f "$work/record.json"

# ---- the fixture -----------------------------------------------------------------------------------------------
fixture() { # <dir>
  local dir=$1
  mkdir -p "$dir/scripts/lib" "$dir/lua/core"
  git -C "$dir" init -q -b main
  git -C "$dir" config user.name 'base-verdict fixture'
  git -C "$dir" config user.email 'base-verdict@localhost'
  # THE REAL SHIP CHECK AND WHAT IT SOURCES, so the row judges the file that ships and not a copy of its logic.
  cp "$ROOT/scripts/ship-check.sh" "$dir/scripts/"
  cp "$ROOT/scripts/required-rows.sh" "$dir/scripts/" 2>/dev/null || true
  cp "$ROOT/scripts/lib/main-red-attribution.sh" "$ROOT/scripts/lib/base-verdict.sh" "$ROOT/scripts/lib/fast-rows.sh" "$dir/scripts/lib/"
  cp "$ROOT/scripts/lib/ship-select.mjs" "$ROOT/scripts/lib/rust-reach.mjs" "$dir/scripts/lib/" 2>/dev/null || true
  # ONE CHECK, `fast-rows`, that models the three shapes step 0 measured.
  cat > "$dir/scripts/fast.sh" <<'FAST'
#!/usr/bin/env bash
result=${WA_FAST_RESULT:-/dev/null}
# pwd, because the case below judges the BASE re-run's line and not the here round's (Fable 02/12 17:57Z)
[ -n "${STUB_ENV_LOG:-}" ] && printf 'pwd=%s\talone=%s\ttarget=%s\n' "$PWD" "${WA_FAST_ALONE:-unset}" "${CARGO_TARGET_DIR:-unset}" >> "$STUB_ENV_LOG"
reason=""
# the BRANCH's reason: a second copy of the row inventory is in the tree this run is in
if [ -f scripts/lib/recorded-readers.sh ]; then reason='a second copy of the row inventory lives in: scripts/lib/recorded-readers.sh'; fi
# the ALONE reason: under WA_FAST_ALONE the runner adds no core rows, so this row fails on EVERY commit
if [ "${WA_FAST_ALONE:-0}" = 1 ]; then reason="${reason:+$reason / }the row-environment probe is not first: scripts/test-alpha.lua"; fi
# a base's OWN red, with the same name (different words) or the same words
if [ -z "$reason" ] && [ -n "${STUB_BASE_RED_REASON:-}" ]; then reason=$STUB_BASE_RED_REASON; fi
if [ -z "$reason" ] && [ -n "${STUB_SAME_REASON:-}" ]; then reason='a second copy of the row inventory lives in: scripts/lib/recorded-readers.sh'; fi
# A FLAKE, NOT A FAILURE: red on the first run here, green on the re-run (amendment 02/12 15:49Z's second half).
if [ -n "${STUB_COUNT_FILE:-}" ]; then
  n=0; [ -f "$STUB_COUNT_FILE" ] && n=$(cat "$STUB_COUNT_FILE")
  n=$((n + 1)); printf '%s' "$n" > "$STUB_COUNT_FILE"
  if [ "${STUB_FLAKY_ON_RERUN:-0}" = 1 ] && [ "$n" -gt 1 ]; then reason=""; fi
fi
# A BASE RED WITH NO FIRST LINE AT ALL (amendment 02/12 15:49Z, amend 2): an empty reason cannot be compared.
if [ -z "$reason" ] && [ "${STUB_NO_BASE_REASON:-0}" = 1 ] && [ ! -f scripts/lib/recorded-readers.sh ]; then reason=' '; fi
if [ -n "$reason" ]; then
  [ "$reason" = ' ' ] && reason=''
  printf '{"schema":1,"runner":"scripts/fast.sh","env":{"commit":"fixture"},"summary":{"checks":1,"passed":0,"failed":1,"skipped":0,"ok":false,"verdict":"fast path","exit_code":1,"elapsed_seconds":1},"checks":[{"name":"fast-rows","section":"checks","status":"fail","ms":1,"environment":false,"first_error":"%s"}]}' "$reason" > "$result"
  if [ -n "${WA_SHIP_FAILED:-}" ]; then printf 'checks\tfast-rows\n' >> "$WA_SHIP_FAILED"; fi
  echo "FAIL fast-rows (exit 1): $reason"; echo 'fast path FAILED (1 checks, 1 failed, 1s)'; exit 1
fi
printf '{"schema":1,"runner":"scripts/fast.sh","env":{"commit":"fixture"},"summary":{"checks":1,"passed":1,"failed":0,"skipped":0,"ok":true,"verdict":"fast path","exit_code":0,"elapsed_seconds":1},"checks":[{"name":"fast-rows","section":"checks","status":"pass","ms":1,"environment":false,"first_error":""}]}' > "$result"
echo 'fast: fast-rows ok (1ms)'; echo 'fast path ok (1 checks, 0 skipped, 1s)'; exit 0
FAST
  chmod +x "$dir/scripts/fast.sh"
  printf '#!/usr/bin/env bash\nshift 3\nexec "$@"\n' > "$dir/scripts/no-progress-watchdog.sh"
  chmod +x "$dir/scripts/no-progress-watchdog.sh"
  printf 'local x = 1\n' > "$dir/lua/core/x.lua"
  git -C "$dir" add -A
  git -C "$dir" commit -q -m 'base'
  # A REMOTE-TRACKING BASE, which is what scripts/ship-check.sh means by main (WA_SHIP_BASE defaults to origin/main).
  git -C "$dir" update-ref refs/remotes/origin/main refs/heads/main
  # THE BRANCH: it adds the file the check trips over.
  git -C "$dir" checkout -q -b change/adds-the-file
  printf '# a second copy of the row inventory, added by the branch\n' > "$dir/scripts/lib/recorded-readers.sh"
  git -C "$dir" add -A
  git -C "$dir" commit -q -m 'the branch adds a file the check trips over'
}

# run_ship <dir> <health root> -> the ship check's exit code; its output is left in $work/out
run_ship() {
  local dir=$1 hroot=$2
  mkdir -p "$hroot"
  # WHAT "MAIN" MEANS HERE IS THE FIXTURE'S OWN origin/main, NEVER THE CALLER'S (Fable 02/12 17:44Z). MEASURED in the
  # stack's proof: the prover exports WA_SHIP_BASE=<the real main sha> for its own ship check, this row inherited it and
  # ship-check then looked for health's verdict on a commit this fixture never had - "no health verdict for 075a9be:
  # re-running them on 075a9be ... cannot make a worktree", on a row that passed by hand. The rest of the ship's own
  # environment is the caller's too: WA_SHIP_RESULT/WA_SHIP_FAILED/WA_SHIP_PHASES are the CALLER's files and this row
  # must not write into them. Its base and its health record are both the fixture's (the scratch it was given).
  ( cd "$dir" && env -u WA_SHIP_RESULT -u WA_SHIP_FAILED -u WA_SHIP_PHASES -u WA_SHIP_DIFF_BASE \
      -u WA_MISSIONS_ROOT -u WA_FAST_FAILED_DIR -u WA_PROOF_RECORDS \
      WA_SHIP_BASE=origin/main \
      WA_MAIN_HEALTH_ROOT="$hroot" WA_MAIN_HEALTH="$hroot/record.json" \
      WASM_AGENT_LUA_ROOT="$dir" \
      timeout 300 bash scripts/ship-check.sh ) > "$work/out" 2>&1
  printf '%s' "$?"
}
main_red_rows() {
  local file="$1/.git/wa-factory/items.tsv" n
  [ -f "$file" ] || { echo 0; return 0; }
  n=$(grep -c $'\tmain-red\t' "$file" 2>/dev/null || true)
  echo "${n:-0}"
}

# 2. HEALTH ANSWERS: no base re-run, and the row is never filed as main's.
dir="$work/fixture-health"; fixture "$dir"
mkdir -p "$work/health2"
printf '%s' '{"sha":"'"$(git -C "$dir" rev-parse main)"'","ok":true}' > "$work/health2/record.json"
code=$(run_ship "$dir" "$work/health2")
ok 'with a health verdict for the base, the ship check does not go green' "$([ "$code" != 0 ] && echo 1 || echo 0)" "exit $code: $(tail -3 "$work/out")"
ok '...it is a VERDICT (exit 1): red twice here, the branch own (amendment 15:49Z)' "$([ "$code" = 1 ] && grep -q 'red twice here' "$work/out" && echo 1 || echo 0)" "exit $code: $(tail -3 "$work/out")"
ok '...it says health answered, and that nothing was re-run' "$(grep -q 'health has graded' "$work/out" && ! grep -q 're-running them on' "$work/out" && echo 1 || echo 0)" "$(cat "$work/out")"
ok '...and it never files the row as main own red' "$([ "$(main_red_rows "$dir")" = 0 ] && echo 1 || echo 0)" "$(cat "$dir/.git/wa-factory/items.tsv" 2>/dev/null)"
ok '...the row is named as the branch to answer' "$(grep -q 'fast-rows' "$work/out" && echo 1 || echo 0)" "$(cat "$work/out")"

# 3. NO HEALTH VERDICT: the re-run happens in a clean tree of the base commit, so a row it cannot reproduce is CHARGED.
dir2="$work/fixture-rerun"; fixture "$dir2"
code2=$(run_ship "$dir2" "$work/health3-empty")
ok 'with no health verdict, the row is re-run on the base' "$(grep -q 'no health verdict' "$work/out" && grep -q 're-running them on' "$work/out" && echo 1 || echo 0)" "$(cat "$work/out")"
ok '...a clean base tree does not see the branch file, so the row is not main own red' "$([ "$(main_red_rows "$dir2")" = 0 ] && echo 1 || echo 0)" "$(cat "$dir2/.git/wa-factory/items.tsv" 2>/dev/null)"
ok '...and the ship check does not go green' "$([ "$code2" != 0 ] && echo 1 || echo 0)" "exit $code2: $(tail -3 "$work/out")"

# 4. THE MODE (step 0's 2b-i/ii): never ALONE, and in its own build directory.
dir3="$work/fixture-mode"; fixture "$dir3"
export STUB_ENV_LOG="$work/base-env.log"; : > "$STUB_ENV_LOG"
code3=$(run_ship "$dir3" "$work/health4-empty")
# ONLY THE BASE RE-RUN'S LINE IS THIS CASE'S SUBJECT (Fable 02/12 17:57Z). The stub is invoked twice: the here round
# runs in THIS tree and inherits the caller's environment - under the prover that is no CARGO_TARGET_DIR at all, so
# "target=unset" on that line is the caller's fact and not a defect - and the base re-run runs in ship-check's own
# worktree of the base commit. This row passed by hand because the operator's CARGO_TARGET_DIR leaked into the here line,
# and went red in the proof on it. The base line is the one whose pwd is not this fixture.
base_lines=$(awk -F'\t' -v d="pwd=$dir3" '$1 != d' "$STUB_ENV_LOG")
ok 'the base re-run ran, and its own line is what is judged here' "$([ -n "$base_lines" ] && echo 1 || echo 0)" "$(tr '\n' '|' < "$STUB_ENV_LOG")"
ok 'the base re-run is never WA_FAST_ALONE (a row red only for the mode is not main red)' "$(! grep -q 'alone=1' <<<"$base_lines" && echo 1 || echo 0)" "$base_lines"
ok '...and it builds in its own directory, never the caller one' "$(! grep -q 'target=unset' <<<"$base_lines" && echo 1 || echo 0)" "$base_lines"
ok '...so the branch row is charged, and still never main own red' "$([ "$code3" != 0 ] && [ "$(main_red_rows "$dir3")" = 0 ] && echo 1 || echo 0)" "exit $code3, main-red=$(main_red_rows "$dir3")"
unset STUB_ENV_LOG

# 5. NEVER BY NAME ALONE (the amendment's row 1): the same name red on both trees for DIFFERENT reasons is the branch's.
dir4="$work/fixture-different"; fixture "$dir4"
export STUB_BASE_RED_REASON='main own copy of the row inventory, in another file'
code4=$(run_ship "$dir4" "$work/health5-empty")
unset STUB_BASE_RED_REASON
ok 'a row red here and on the base for a DIFFERENT reason is the branch red' "$([ "$code4" != 0 ] && grep -q 'for a different reason' "$work/out" && echo 1 || echo 0)" "$(tail -4 "$work/out")"
ok '...and it is not written as main own red' "$([ "$(main_red_rows "$dir4")" = 0 ] && echo 1 || echo 0)" "$(cat "$dir4/.git/wa-factory/items.tsv" 2>/dev/null)"

# 6. The other side, so the rule is not a blanket refusal: the same words on both trees is still main's own.
dir5="$work/fixture-same-reason"; fixture "$dir5"
export STUB_SAME_REASON=1
code5=$(run_ship "$dir5" "$work/health6-empty")
unset STUB_SAME_REASON
ok 'the same failure on both trees is still main own (excused, and the prove may be green)' "$([ "$code5" = 0 ] && [ "$(main_red_rows "$dir5")" = 1 ] && echo 1 || echo 0)" "exit $code5, main-red=$(main_red_rows "$dir5"): $(tail -3 "$work/out")"

# 7. AMEND 1 (02/12 15:49Z): health green + red here ENDS IN A VERDICT, not "not judged".
#    7a. red again on the re-run here -> exit 1, RED, named.
dir6="$work/fixture-health-red"; fixture "$dir6"
mkdir -p "$work/health7"
printf '%s' '{"sha":"'"$(git -C "$dir6" rev-parse main)"'","ok":true}' > "$work/health7/record.json"
code6=$(run_ship "$dir6" "$work/health7")
ok 'health green + red here, red again -> a VERDICT: exit 1, not a machine death' "$([ "$code6" = 1 ] && echo 1 || echo 0)" "exit $code6: $(tail -3 "$work/out")"
ok '...the row is named as the branch own, red twice here' "$(grep -q 'red twice here' "$work/out" && echo 1 || echo 0)" "$(tail -4 "$work/out")"
ok '...and it is still never filed as main own red' "$([ "$(main_red_rows "$dir6")" = 0 ] && echo 1 || echo 0)" "$(cat "$dir6/.git/wa-factory/items.tsv" 2>/dev/null)"
#    7b. green on the re-run here -> flaky: recorded with both lines, and the proof goes on.
dir7="$work/fixture-health-flaky"; fixture "$dir7"
mkdir -p "$work/health8"
printf '%s' '{"sha":"'"$(git -C "$dir7" rev-parse main)"'","ok":true}' > "$work/health8/record.json"
export STUB_COUNT_FILE="$work/confirm-count"; : > "$STUB_COUNT_FILE"
export STUB_FLAKY_ON_RERUN=1
code7=$(run_ship "$dir7" "$work/health8")
unset STUB_FLAKY_ON_RERUN STUB_COUNT_FILE
ok 'health green + red here, green on the re-run -> flaky, and the proof goes on' "$([ "$code7" = 0 ] && echo 1 || echo 0)" "exit $code7: $(tail -3 "$work/out")"
ok '...recorded as flaky with the row (and here2 green, which is what the prove rule reads)' \
  "$(grep -q $'\tflaky\tfast-rows\t' "$dir7/.git/wa-factory/items.tsv" && grep -q 'here2 green' "$dir7/.git/wa-factory/items.tsv" && echo 1 || echo 0)" \
  "$(cat "$dir7/.git/wa-factory/items.tsv" 2>/dev/null)"
ok '...and the ship check says so by name' "$(grep -q 'flaky, not charged' "$work/out" && echo 1 || echo 0)" "$(tail -2 "$work/out")"

# 8. AMEND 2 (02/12 15:49Z): an empty reason is not the same reason.
dir8="$work/fixture-no-reason"; fixture "$dir8"
export STUB_NO_BASE_REASON=1
code8=$(run_ship "$dir8" "$work/health9-empty")
unset STUB_NO_BASE_REASON
ok 'a base red with NO first line cannot be called the same failure: the row is the branch own' "$([ "$code8" != 0 ] && echo 1 || echo 0)" "exit $code8: $(tail -4 "$work/out")"
ok '...it says one side recorded no first line' "$(grep -q 'one side recorded no first line' "$work/out" && echo 1 || echo 0)" "$(tail -4 "$work/out")"
ok '...and it is not written as main own red' "$([ "$(main_red_rows "$dir8")" = 0 ] && echo 1 || echo 0)" "$(cat "$dir8/.git/wa-factory/items.tsv" 2>/dev/null)"

# 9. AMEND 3 (02/12 15:49Z): the log fallback is not green for a row health never ran.
rm -rf "$work/healthlog"; mkdir -p "$work/healthlog"
printf 'fast: other-check ok (12ms)\nfast path ok (666 checks, 1 skipped, 1166s)\n' > "$work/healthlog/fast-0123456789ab.log"
export WA_MAIN_HEALTH_ROOT="$work/healthlog"
export WA_MAIN_HEALTH="$work/healthlog/none.json"
unknown_state=$(wa_base_verdict 0123456789abcdef fast-rows)
ok 'a row the health log never names is UNKNOWN, not green' "$([ "$unknown_state" = unknown ] && echo 1 || echo 0)" "$unknown_state"
named_state=$(wa_base_verdict 0123456789abcdef other-check)
ok '...and a row it DOES name stays green' "$([ "$named_state" = green ] && echo 1 || echo 0)" "$named_state"
# and through the ship check: the unknown row is not excused, and the proof still ends in a verdict.
dir9="$work/fixture-log-unknown"; fixture "$dir9"
mkdir -p "$work/health10"
printf 'fast: other-check ok (12ms)\nfast path ok (666 checks, 1 skipped, 1166s)\n' > "$work/health10/fast-$(git -C "$dir9" rev-parse main | cut -c1-12).log"
code9=$(run_ship "$dir9" "$work/health10")
ok 'a row health never ran is not excused: the ship check does not go green' "$([ "$code9" != 0 ] && echo 1 || echo 0)" "exit $code9: $(tail -3 "$work/out")"
ok '...and it is not filed as main own red either' "$([ "$(main_red_rows "$dir9")" = 0 ] && echo 1 || echo 0)" "$(cat "$dir9/.git/wa-factory/items.tsv" 2>/dev/null)"

rm -rf "$work"
trap - EXIT
echo "base verdict: $checks checks passed"
