#!/usr/bin/env bash
# The narrowed fast-path run's row list (`scripts/lib/fast-rows.sh`): what `wa land` asks for, and what the
# runner refuses to give up.
#
# WHY A ROW FOR THIS. The narrowing is the one place a plan can make a green run mean LESS than a full one, so
# the three rules it must never break are proved here, on lists - no node, no cargo, no build, a second:
#
#   1. the always-on core rows run whatever the request says (the row-environment probe and the ten land
#      parts since 22/11: the one land row was 655 checks and 55 s, and no narrowed run could drop it);
#   2. a request naming a row this run cannot execute is a REFUSAL by name, never a silent omission - a plan
#      that asks for the wrong thing has to be fixed;
#   3. an empty request runs nothing, which is refused too (a plan that maps no row to a change must ask for
#      the whole suite, not for silence).
#
#   bash scripts/test-fast-rows.sh
set -uo pipefail
cd "$(dirname "$0")/.."
ROOT="$(pwd)"
. "$ROOT/scripts/lib/fast-rows.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
checks=0
ok() { checks=$((checks + 1)); }
fail() { echo "fast-rows FAILED: $*" >&2; exit 1; }

# EVERY CHECK ABOVE READS ITS LIST THROUGH A HERE-STRING (measured 19/11: under `set -o pipefail`, which
# this file sets, `printf ... | grep -q` is a RACE - grep exits at the first match, printf dies of SIGPIPE,
# and the pipeline reports failure, so a correct list was read as a missing row 4 times in 16 concurrent
# runs). The rule is the row library's own (scripts/lib/fast-rows.sh).
candidates="$WORK/candidates"
printf '%s\n' scripts/test-alpha.lua scripts/test-beta.lua \
  scripts/test-fast-row-environment.lua \
  scripts/test-land-plan.lua scripts/test-land-resume.lua scripts/test-land-sign.lua \
  scripts/test-land-review.lua scripts/test-land-rows.lua scripts/test-land-resume-19-11.lua \
  scripts/test-land-marks.lua scripts/test-land-release.lua scripts/test-land-gate-rows.lua \
  scripts/test-land-until.lua > "$candidates"

# ---- 1. the core rows are added, first, and only once ---------------------------------------------------
: > "$WORK/request-one"
printf '%s\n' scripts/test-alpha.lua > "$WORK/request-one"
out="$(wa_fast_row_filter "$candidates" "$WORK/request-one")" || fail "a valid request was refused"
first="$(printf '%s\n' "$out" | head -1)"
[ "$first" = scripts/test-fast-row-environment.lua ] || fail "the row-environment probe is not first: $out"
ok
# EVERY land part, because a narrowed run that lost one would go green saying less than a full run.
for row in scripts/test-land-plan.lua scripts/test-land-resume.lua scripts/test-land-sign.lua \
  scripts/test-land-review.lua scripts/test-land-rows.lua scripts/test-land-resume-19-11.lua \
  scripts/test-land-marks.lua scripts/test-land-release.lua scripts/test-land-gate-rows.lua \
  scripts/test-land-until.lua; do
  grep -qx "$row" <<< "$out" || fail "a land part is not in the narrowed run: $row ($out)"
done
ok
grep -qx scripts/test-alpha.lua <<< "$out" || fail "the requested row is missing: $out"
ok
[ "$(printf '%s\n' "$out" | grep -c .)" = 12 ] || fail "expected 12 rows (11 core + 1 requested), got: $out"
ok
# `test-beta.lua` was not asked for and is not core: it is NOT run, and the omission is the point.
grep -qx scripts/test-beta.lua <<< "$out" && fail "a row nobody asked for ran: $out"
ok

# ---- 2. a request that names a core row does not duplicate it -------------------------------------------
printf '%s\n' scripts/test-land-plan.lua scripts/test-alpha.lua > "$WORK/request-dup"
out="$(wa_fast_row_filter "$candidates" "$WORK/request-dup")" || fail "a request naming a core row was refused"
[ "$(printf '%s\n' "$out" | grep -c '^scripts/test-land-plan.lua$')" = 1 ] || fail "test-land-plan.lua appears twice: $out"
ok
[ "$(printf '%s\n' "$out" | grep -c .)" = 12 ] || fail "expected 12 unique rows, got: $out"
ok

# ---- 3. an unknown row is a refusal, by name ----------------------------------------------------------
printf '%s\n' scripts/test-nope.lua > "$WORK/request-bad"
err="$(wa_fast_row_filter "$candidates" "$WORK/request-bad" 2>&1 >/dev/null)"
status=$?
[ "$status" = 2 ] || fail "an unknown row was not refused (status $status)"
ok
grep -q 'fast_narrow:unknown_row: scripts/test-nope.lua' <<< "$err" || fail "the refusal does not name the row: $err"
ok

# ---- 4. an empty request is a refusal, not a green run of nothing --------------------------------------
: > "$WORK/request-empty"
err="$(wa_fast_row_filter "$candidates" "$WORK/request-empty" 2>&1 >/dev/null)"
status=$?
[ "$status" = 2 ] || fail "an empty request was not refused (status $status)"
ok
grep -q 'fast_narrow:empty_request' <<< "$err" || fail "the empty request refusal is not named: $err"
ok

# ---- 5. a missing list is a refusal too (a caller that lost its list must not run less) ----------------
err="$(wa_fast_row_filter "$WORK/does-not-exist" "$WORK/request-one" 2>&1 >/dev/null)"
status=$?
[ "$status" = 2 ] || fail "a missing candidate list was not refused (status $status)"
ok
grep -q 'fast_narrow:candidates_unreadable' <<< "$err" || fail "the missing list refusal is not named: $err"
ok

# ---- 6. the core rows are what the runner says they are, and they exist in this tree -------------------
core="$(wa_fast_core_rows)"
grep -qx scripts/test-fast-row-environment.lua <<< "$core" || fail "the probe row is no longer core"
ok
for row in scripts/test-land-plan.lua scripts/test-land-resume.lua scripts/test-land-sign.lua \
  scripts/test-land-review.lua scripts/test-land-rows.lua scripts/test-land-resume-19-11.lua \
  scripts/test-land-marks.lua scripts/test-land-release.lua scripts/test-land-gate-rows.lua \
  scripts/test-land-until.lua; do
  grep -qx "$row" <<< "$core" || fail "a land part is no longer a never-dropped row: $row"
done
ok
# ...AND THE LIST IS JUDGED AGAINST THE TREE, not against the ten names above: a row that dofiles the land
# harness IS part of the land row, so it must be never-dropped whatever it is called. A part added later
# and left out of the core list is a row a narrowed run silently skips. The land-quick parts dofile
# scripts/lib/land-quick.lua, which is the same fixtures with the quick row's scripted sentinel, health run
# and fast path (23/11): they are land rows and are judged here, not skipped by the name of the file they
# include.
parts=0
for row in scripts/test-*.lua; do
  grep -q -e 'scripts/lib/land-row.lua' -e 'scripts/lib/land-quick.lua' "$row" 2>/dev/null || continue
  parts=$((parts + 1))
  grep -qx "$row" <<< "$core" || fail "$row uses the land harness but is not a never-dropped row"
done
[ "$parts" -ge 10 ] || fail "only $parts row(s) use the land harness: the check above is vacuous"
ok
for row in $core; do
  [ -f "$ROOT/$row" ] || fail "a core row does not exist in this tree: $row"
done
ok
# ...and `scripts/fast.sh` really uses the filter (a lib nobody calls is a rule nobody enforces).
grep -q 'wa_fast_row_filter' "$ROOT/scripts/fast.sh" || fail "scripts/fast.sh does not use scripts/lib/fast-rows.sh"
ok
grep -q 'WA_FAST_ROWS' "$ROOT/scripts/fast.sh" || fail "scripts/fast.sh does not honour WA_FAST_ROWS"
ok


# ---- 7. the ONE row inventory: the rows this tree's fast path would run, and why a declared one is not a row
# `wa land` plans its requests from this list (lua/core/land.lua, M.row_inventory), so it has to be the runner's
# list and not a second opinion about it. cwd is the tree root here, as it is for scripts/fast.sh.
cand="$(wa_fast_row_candidates)"
grep -qx scripts/test-land-plan.lua <<< "$cand" || fail "the inventory does not list a row the fast path runs (test-land-plan.lua)"
ok
# The row that failed two landings: the file exists, the ledger declares it not run, so it is NOT a row this
# run can execute (fast_narrow:unknown_row, land-20261118T172243Z-666a59cf and land-20261118T173351Z-2a481142).
[ -f scripts/test-agent-benchmark-runtime-route.lua ] || fail "the row this check rests on is gone: scripts/test-agent-benchmark-runtime-route.lua"
ok
grep -qx scripts/test-agent-benchmark-runtime-route.lua <<< "$cand" && fail "the inventory lists a row scripts/fast-path.exclude declares not run"
ok
skips="$(wa_fast_row_skips)"
printf '%s\n' "$skips" | grep -q '^scripts/test-agent-benchmark-runtime-route.lua.\+' || fail "the skip list does not name the declared row"
ok
printf '%s\n' "$skips" | grep '^scripts/test-agent-benchmark-runtime-route.lua' | grep -q 'lua error' || fail "the skip list lost the reason the row is not run"
ok
# The two lists partition the tree: every candidate is a file, and no row is both.
while IFS= read -r row; do [ -z "$row" ] || [ -f "$row" ] || fail "a candidate row is not a file: $row"; done <<< "$cand"
ok
both="$(printf '%s\n' "$skips" | cut -f1 | grep -Fxf <(printf '%s\n' "$cand") || true)"
[ -z "$both" ] || fail "a row is both a candidate and declared not run: $both"
ok
# A request naming a declared row is refused by the name the landings met - so a plan must never ask, and
# the planner reads this same list instead of guessing (the check below is what makes that true).
printf '%s\n' "$cand" > "$WORK/candidates-real"
printf '%s\n' scripts/test-agent-benchmark-runtime-route.lua > "$WORK/request-declared"
err="$(wa_fast_row_filter "$WORK/candidates-real" "$WORK/request-declared" 2>&1 >/dev/null)"
status=$?
[ "$status" = 2 ] || fail "a declared-not-run row was not refused (status $status)"
ok
grep -q 'fast_narrow:unknown_row' <<< "$err" || fail "the refusal is not the one the landings met: $err"
ok
grep -q 'wa_fast_row_candidates' "$ROOT/scripts/fast.sh" || fail "scripts/fast.sh does not build its lua.list from wa_fast_row_candidates"
ok
grep -q 'wa_fast_row_candidates' "$ROOT/lua/core/land.lua" || fail "the planner does not read the runner's row inventory"
ok
# ...and no second copy of the rule survives: which rows exist (the glob minus scripts/fast-path.exclude)
copies="$(grep -rlF "s/^\\(scripts\\/test-" scripts 2>/dev/null | grep -v '^scripts/lib/fast-rows.sh$' || true)"
[ -z "$copies" ] || fail "a second copy of the row inventory lives in: $copies"
ok

# ---- 8. the WHOLE-TREE rows are never dropped, and the list keeps itself honest ------------------------
# 21/11: change/wa-fonts added a refusal code, its narrowed gate never ran scripts/test-refusal-contract.lua,
# and main was red from bfad4f8f for the next landings. A row whose verdict depends on files it does not
# name cannot be reached by path-based narrowing, so it must be a core row whatever the request says.
core="$(wa_fast_core_rows)"
grep -qx scripts/test-refusal-contract.lua <<< "$core" || fail "the refusal inventory row is not a never-dropped row: the 21/11 red is back"
ok
grep -qx scripts/test-tool-schema-fidelity.lua <<< "$core" || fail "the every-tool schema row is not a never-dropped row"
ok
grep -qx scripts/test-codemode-parity.lua <<< "$core" || fail "the catalogue-parity row is not a never-dropped row"
ok
# 24/11: every file under lua/ is judged by this row (a host.<name> the registry does not have is nil at
# runtime and the call skips its work - r4b's host.delete_file). The round that adds such a file is the
# round that can turn the row red, so a narrowing must never drop it.
grep -qx scripts/test-host-capability-names.lua <<< "$core" || fail "the host-capability-name row is not a never-dropped row: a round that writes a lua/ file would never run the row that judges it"
ok
# Every core row is a row this runner can execute (a misspelling here would silently drop the guarantee),
# measured against this tree's REAL row inventory (the list the landing planner draws from), not against
# the three-row fixture above: a request for one ordinary row still runs every never-dropped row.
probe_row="$(grep -vxF -f <(wa_fast_core_rows) <<< "$cand" | head -1)"
[ -n "$probe_row" ] || fail "this tree has no ordinary row to narrow to: the check below would be vacuous"
printf '%s\n' "$probe_row" > "$WORK/request-core"
narrowed="$(wa_fast_row_filter "$WORK/candidates-real" "$WORK/request-core" 2>/dev/null)" || fail "a request for $probe_row was refused"
while IFS= read -r row; do
  [ -z "$row" ] && continue
  grep -qxF "$row" <<< "$cand" || fail "a never-dropped row is not a row this run can execute: $row"
  # And it is never lost to a narrowing: a request for some other row still runs every core row.
  printf '%s\n' scripts/test-alpha.lua > "$WORK/request-core"
  # ...and narrowing to one ordinary row did not drop it.
  grep -qxF "$row" <<< "$narrowed" || fail "a narrowed run dropped a never-dropped row: $row"
done <<< "$core"
ok
# THE PAIRING, proved with the registry rather than by hand: a row that reads a path scripts/generators.txt
# declares as GENERATED depends on a generator's output, so it is a whole-tree row and must be core. This is
# what keeps the list honest when a generator is added later (scripts/regenerate.sh --outputs is the same
# list the landing reads).
outputs="$(bash "$ROOT/scripts/regenerate.sh" --outputs 2>/dev/null)"
[ -n "$outputs" ] || fail "scripts/regenerate.sh --outputs answers nothing: the pairing below would be vacuous"
ok
while IFS= read -r path; do
  [ -n "$path" ] || continue
  readers=$(grep -lF -- "$path" scripts/test-*.lua 2>/dev/null || true)
  [ -n "$readers" ] || fail "no row reads the generated $path: the generator has no check row"
  for row in $readers; do
    grep -qxF "$row" <<< "$core" \
      || fail "$row reads the generated $path but is not a never-dropped row (a round that regenerates it elsewhere would never run this row)"
  done
done <<< "$outputs"
ok
# "none" (30/11): an explicit request for no Lua row beyond the core ones - what a run that confirms one CHECK alone
# sends. An empty request is still refused (it would run nothing); "none" runs exactly the core rows.
printf 'none\n' > "$WORK/request-none"
only_core="$(wa_fast_row_filter "$WORK/candidates-real" "$WORK/request-none" 2>/dev/null)" || fail "a request of none was refused"
[ "$only_core" = "$core" ] || fail "a request of none did not run exactly the core rows: $only_core"
ok
# WA_FAST_ALONE=1 (30/11): a run that confirms one row alone gets that row and nothing else - no core rows.
alone_rows="$(WA_FAST_ALONE=1 wa_fast_row_filter "$WORK/candidates-real" "$WORK/request-none" 2>/dev/null)" || fail "an alone request of none was refused"
[ -z "$alone_rows" ] || fail "an alone request of none still ran rows: $alone_rows"
printf '%s\n' "$probe_row" > "$WORK/request-alone"
alone_one="$(WA_FAST_ALONE=1 wa_fast_row_filter "$WORK/candidates-real" "$WORK/request-alone" 2>/dev/null)" || fail "an alone request was refused"
[ "$alone_one" = "$probe_row" ] || fail "an alone request ran more than its row: $alone_one"
ok
# NAMED ROWS RUN EXACTLY THEIR NAMES (Fable 01/12 20:49Z): a branch whose diff makes required-rows answer WHOLE SUITE
# (exit 3) still widens a ship's run, but never a run about named rows alone (a confirmation, health's row_at, a rejudge).
mkdir -p "$WORK/wide/scripts"
printf '#!/usr/bin/env bash
printf "full\trust/wa-operations-runner/src/operations.rs\tno row list covers it\n"
echo "# WHOLE SUITE: rust/wa-operations-runner/src/operations.rs" >&2
exit 3
' > "$WORK/wide/scripts/required-rows.sh"
wide_status=0; wa_fast_required_or_alone "$WORK/wide" "$WORK/wide.rows" "$WORK/wide.why" || wide_status=$?
[ "$wide_status" = 3 ] || fail "a ship's run lost the whole-suite answer of its diff: exit $wide_status"
alone_status=0; WA_FAST_ALONE=1 wa_fast_required_or_alone "$WORK/wide" "$WORK/alone.rows" "$WORK/alone.why" || alone_status=$?
[ "$alone_status" = 0 ] && [ ! -s "$WORK/alone.rows" ] || fail "a run about named rows alone was widened by the diff: exit $alone_status, $(cat "$WORK/alone.rows")"
printf 'scripts/test-a.lua\nscripts/test-b.lua\n' > "$WORK/request-named"
named="$(wa_fast_row_merge "$WORK/request-named" "$WORK/alone.rows" 2>/dev/null)" || fail "the named request was refused after an alone answer"
[ "$named" = "$(printf 'scripts/test-a.lua\nscripts/test-b.lua')" ] || fail "a named run did not run exactly its names: $named"
ok
# ...and the path-level wa_fast_required_rows (required-rows.sh's own) is untouched: its callers still get their answer.
paths_report="$(wa_fast_required_rows lua/core/tools.lua 2>/dev/null)" || fail "wa_fast_required_rows lost its answer for one path"
printf '%s\n' "$paths_report" | grep -qE '^row	scripts/test-' || fail "wa_fast_required_rows no longer names a row for lua/core/tools.lua: $paths_report"
alone_paths="$(WA_FAST_ALONE=1 wa_fast_required_rows lua/core/tools.lua 2>/dev/null)" || fail "WA_FAST_ALONE broke the path-level answer"
[ "$alone_paths" = "$paths_report" ] || fail "WA_FAST_ALONE changed the path-level answer"
ok
# A CONFIRMATION RUNS IN PARALLEL, CAPPED AT 4 (Fable 01/12): never WA_FAST_JOBS=1, never more than 4 at once.
grep -q 'WA_FAST_ALONE=1 WA_FAST_JOBS=1' "$ROOT/scripts/ship-check.sh" && fail "ship-check's confirmation still runs one row at a time"
grep -qE 'confirm_jobs=.*\[ "\$confirm_jobs" -gt 4 \].*confirm_jobs=4' "$ROOT/scripts/ship-check.sh" || fail "ship-check's confirmation is not capped at 4 jobs"
ok
echo "fast-rows ok ($checks checks)"
