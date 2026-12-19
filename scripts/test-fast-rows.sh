#!/usr/bin/env bash
# The narrowed fast-path run's row list (`scripts/lib/fast-rows.sh`): what `wa land` asks for, and what the
# runner refuses to give up.
#
# WHY A ROW FOR THIS. The narrowing is the one place a plan can make a green run mean LESS than a full one, so
# the three rules it must never break are proved here, on lists - no node, no cargo, no build, a second:
#
#   1. the always-on core rows run whatever the request says (the row-environment probe and the land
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
# A RUN OF NAMED ROWS ALONE (WA_FAST_ALONE=1: health's row_at, scripts/precheck.sh) exports the switch to its checks, and
# this row judges the filter's DEFAULT answer: inherited, it read as "the core rows were dropped" (measured 10/12, the
# precheck: "the row-environment probe is not first"). The cases below that test the switch set it themselves.
unset WA_FAST_ALONE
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
  scripts/test-land-marks.lua scripts/test-land-release.lua \
  scripts/test-land-release-mixed.lua scripts/test-land-release-unknown.lua scripts/test-land-release-e2e.lua \
  scripts/test-land-gate-rows.lua \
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
  scripts/test-land-marks.lua scripts/test-land-release.lua \
  scripts/test-land-release-mixed.lua scripts/test-land-release-unknown.lua scripts/test-land-release-e2e.lua \
  scripts/test-land-gate-rows.lua \
  scripts/test-land-until.lua; do
  grep -qx "$row" <<< "$out" || fail "a land part is not in the narrowed run: $row ($out)"
done
ok
grep -qx scripts/test-alpha.lua <<< "$out" || fail "the requested row is missing: $out"
ok
[ "$(printf '%s\n' "$out" | grep -c .)" = 15 ] || fail "expected 15 rows (14 core + 1 requested), got: $out"
ok
# `test-beta.lua` was not asked for and is not core: it is NOT run, and the omission is the point.
grep -qx scripts/test-beta.lua <<< "$out" && fail "a row nobody asked for ran: $out"
ok

# ---- 2. a request that names a core row does not duplicate it -------------------------------------------
printf '%s\n' scripts/test-land-plan.lua scripts/test-alpha.lua > "$WORK/request-dup"
out="$(wa_fast_row_filter "$candidates" "$WORK/request-dup")" || fail "a request naming a core row was refused"
[ "$(printf '%s\n' "$out" | grep -c '^scripts/test-land-plan.lua$')" = 1 ] || fail "test-land-plan.lua appears twice: $out"
ok
[ "$(printf '%s\n' "$out" | grep -c .)" = 15 ] || fail "expected 15 unique rows, got: $out"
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
  scripts/test-land-marks.lua scripts/test-land-release.lua \
  scripts/test-land-release-mixed.lua scripts/test-land-release-unknown.lua scripts/test-land-release-e2e.lua \
  scripts/test-land-gate-rows.lua \
  scripts/test-land-until.lua; do
  grep -qx "$row" <<< "$core" || fail "a land part is no longer a never-dropped row: $row"
done
ok
# ...AND THE LIST IS JUDGED AGAINST THE TREE, not against the names above: a row that dofiles the land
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
# subagent redesign step 8, THE ONE-CAPABILITY GATE: the row reads the tree with git ls-files and fails when any
# file under lua/ or rust/ names an internal of the subagent module, so the round that WRITES such a reference is
# the round that can turn it red - and no path rule maps that edit to this row (the 21/11 shape: main red in a row
# the round did not run). It is a never-dropped row, named here so deleting the entry fails a check by name.
grep -qx scripts/test-subagent-single-module.lua <<< "$core" || fail "the single-module gate row is not a never-dropped row: a round that names a module internal in lua/ would never run the row that refuses it"
ok
# ...AND IT SURVIVES THE NARROWING THE RUNNER ITSELF BUILDS, which is the thing that was missing: the entry above is
# a list, and a list nobody applies is still a hole. A change that touched ONE lua/ file derives its rows from the
# path rules (wa_fast_required_rows - the answer scripts/required-rows.sh prints, which scripts/fast.sh merges into
# the request), and the run the runner builds from that answer carries the gate row whatever the rules said.
# Measured 12/12 on this tree: lua/core/agent_control.lua derives 2 rows, NEITHER of them this one, and the narrowed
# run is 36 rows (34 core + 2).
lua_only="$(wa_fast_required_rows lua/core/agent_control.lua 2>/dev/null | awk -F'\t' '$1 == "row" { print $2 }')"
[ -n "$lua_only" ] || fail "a change to lua/core/agent_control.lua derives no row: the Lua-only narrowing below would be vacuous"
ok
printf '%s\n' "$lua_only" > "$WORK/request-lua-only"
lua_only_run="$(wa_fast_row_filter "$WORK/candidates-real" "$WORK/request-lua-only" 2>/dev/null)" || fail "the rows a Lua-only change derives were refused by the runner: $lua_only"
ok
grep -qx scripts/test-subagent-single-module.lua <<< "$lua_only_run" || fail "a run narrowed to a Lua-only change does not run the single-module gate row: $(printf '%s' "$lua_only_run" | tr '\n' ' ')"
ok
# ...and it really is NARROWED (the assertion above is not green because nothing narrowed): fewer rows than the
# inventory.
[ "$(printf '%s\n' "$lua_only_run" | grep -c .)" -lt "$(printf '%s\n' "$cand" | grep -c .)" ] || fail "the Lua-only run is not narrower than the inventory: the check above proves nothing"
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
# ---- 9. THE CHECKS ARE ROWS TOO (mission contract-checks-are-rows, 02/12) -------------------------------
# A narrowed run executes a CHECK only when the diff reaches the files it tests (scripts/lib/fast-rows.sh,
# wa_fast_check_map) - and the named core always. The cost this closes is measured: on the door proofs of 01/12
# `landing-queue` alone took 530-657 s in 13 of 15 of them (713 s was that run's whole path), for a ship that had
# changed ONE Lua path, because its test file MENTIONS that path.
ENTRY="scripts/landing-""queue.mjs"
QUEUE_CHECKS='landing-queue queue-journal queue-submit queue-policy queue-approval queue-resume queue-order queue-door queue-rework queue-pin sqlite-lease'
ran_of() { awk -F"$(printf '\t')" '$1 == "run" { print $2 }' <<< "$1"; }
skipped_of() { awk -F"$(printf '\t')" '$1 == "skip" { print $2 }' <<< "$1"; }
# THE CHECKS THAT DRIVE THE BINARY are read from the runner, and the one a whole-suite proof skipped
# (health reverted console-stream for it twice on 13/12) is among them (scripts/ship-check.sh runs them in a whole-suite proof of a compiled change).
binary_checks="$(wa_fast_binary_checks)"
grep -qx piped-start <<< "$binary_checks" || fail "wa_fast_binary_checks lost piped-start (it drives the binary: WA_BIN=\"\$bin\" check piped-start)"
grep -qx run-live-pty <<< "$binary_checks" || fail "wa_fast_binary_checks lost run-live-pty"
grep -qx release-tree <<< "$binary_checks" && fail "wa_fast_binary_checks names release-tree, which never starts wa"
ok
core_checks="$(wa_fast_core_checks)"
[ -n "$core_checks" ] || fail "wa_fast_core_checks names nothing: the never-dropped core of the checks is empty"
for name in prompt-docs instructions fast-binary scratch-home features-registry; do
  grep -qxF -- "$name" <<< "$core_checks" || fail "the never-dropped core of the checks lost $name"
done
ok
# every core check is a check the runner really has (a misspelling here would silently drop the guarantee), and
# every ruled one too: read out of scripts/fast.sh, not trusted from the list.
while IFS= read -r name; do
  [ -n "$name" ] || continue
  [ -n "$(wa_fast_check_script "$name")" ] || fail "a never-dropped check is not a check of scripts/fast.sh: $name"
done <<< "$core_checks"
ok
while IFS= read -r name; do
  [ -n "$name" ] || continue
  [ -n "$(wa_fast_check_script "$name")" ] || fail "a ruled check is not a check of scripts/fast.sh: $name"
done <<< "$(wa_fast_ruled_checks)"
ok
# THE TWO LISTS DO NOT OVERLAP, AND TOGETHER WITH THE REMAINDER THEY ARE THE RUNNER: every check of scripts/fast.sh
# is core, or ruled, or named by wa_fast_unruled_checks (which is what fast.sh runs whatever the diff says). A check
# in both lists would be run and skipped by two answers at once.
both="$(printf '%s\n' "$core_checks" | grep -xFf <(wa_fast_ruled_checks) || true)"
[ -z "$both" ] || fail "a check is both core and ruled: $both"
ok
[ -n "$(wa_fast_unruled_checks)" ] || fail "every check of the runner is ruled: the remainder is empty, so this list is not being derived"
ok

# The same specifier in different directories is not the same dependency.
# Keep breadth-first order across files, deduplicate on resolved paths, and stop at hop three.
mkdir -p "$WORK/imports/left" "$WORK/imports/right"
(
  cd "$WORK/imports" || exit 1
  echo "import './child'; require('../shared'); import 'node:fs'" > left/main
  echo 'export {x} from "./child"; import("../shared"); import "./absent"' > right/main
  echo "import '../second'" > left/child
  echo "import '../left/child'" > right/child
  echo "import './third'" > second
  echo "import './fourth'" > third
  touch shared fourth
  wa_fast_check_imports left/main missing right/main
) > "$WORK/imports.out" || fail 'import scan failed'
printf '%s\n' left/child shared right/child second third > "$WORK/imports.expected"
diff -u "$WORK/imports.expected" "$WORK/imports.out" || fail 'wrong import order, base or depth'
ok
# A failed scan must not leave a valid-looking snapshot that authorizes skips.
if ( wa_fast_check_imports() { return 2; }; wa_fast_check_snapshot ) > "$WORK/incomplete"; then
  fail 'dependency scan failure allowed a narrowed plan'
fi
ok


# 1. THE PLAN OF A 1-PATH LUA SHIP HAS NO landing-queue AND NO queue-* CHECK.
# All of these diffs are questions about the same tree. Compare the public
# single-query entry once, then reuse its production discovery for the batch.
snapshot=$(wa_fast_check_snapshot) || fail "could not capture the check dependencies"
plan_lua="$(wa_fast_check_decisions "$snapshot" lua/core/agent.lua)" || fail "a narrowed plan for one Lua path was refused"
[ "$plan_lua" = "$(wa_fast_checks_for lua/core/agent.lua)" ] || fail "batch and single-check decisions differ"

# Missing dependencies must widen only the affected question. A damaged snapshot
# must not be taken for a complete plan by the public entry or path reachability.
partial_status=0
wa_fast_check_decisions "${snapshot%end}" lua/core/agent.lua >/dev/null || partial_status=$?
[ "$partial_status" = 2 ] || fail "partial dependency snapshot accepted"
ok
removed="scripts/deleted-fixture-$$.mjs"
[ ! -e "$removed" ] || fail "deletion fixture exists"
removed_plan=$(wa_fast_check_decisions "$snapshot" "$removed") || fail "deleted script refused"
for name in $(awk -F'|' '$1 == "group" { q=($2=="@queue-code") } q && $1 == "check" { print $2 }' <<< "$snapshot"); do
  awk -F'\t' -v n="$name" '$1=="run" && $2==n && $4=="fallback" {found=1} END{exit !found}' <<< "$removed_plan" || fail "deleted script did not widen $name"
done
grep -q $'\tfallback$' <<< "$removed_plan" || fail "no fallback was exercised"
[ "$(wa_fast_check_decisions "$snapshot" lua/core/agent.lua)" = "$plan_lua" ] || fail "a deletion leaked into the next query"
ok
ran_lua="$(ran_of "$plan_lua")"
queue_ran="$(grep -xE 'landing-queue|queue-[a-z-]+' <<< "$ran_lua" || true)"
[ -z "$queue_ran" ] || fail "the plan of a 1-path Lua ship still runs a queue check: $queue_ran"
ok
# ...and the omission is a DECISION, printed with its reason, not a name that fell out of the list.
for name in $QUEUE_CHECKS; do
  grep -qxF -- "$name" <<< "$(skipped_of "$plan_lua")" || fail "$name is neither run nor skip in a 1-path Lua plan: its answer is silent"
done
ok
# The core is in that plan, whole: a narrowed run that lost one of them would go green saying less.
for name in $core_checks; do
  grep -qxF -- "$name" <<< "$ran_lua" || fail "the plan of a 1-path Lua ship drops the never-dropped check $name"
done
ok

# 2. THE PLAN OF A SHIP THAT TOUCHES THE QUEUE HAS ALL OF THEM - the door, its modules, what they import, what the
# queue's own code and these checks SPAWN, and the paths the queue itself calls the landing path (amendment 02/12
# 10:04Z: scripts/ship-check.sh and scripts/lib/landing-baseline.mjs are the two the rule had to borrow from
# scripts/landing-queue.mjs, which owns them).
# THE PATHS ARE SPELLED IN TWO PARTS: a test file that names a path becomes a "user" of it for
# scripts/required-rows.sh (its naming rule), which would change that path's own answer while proving this one.
for path in "scripts/landing-""queue.mjs" "scripts/lib/landing-""queue.mjs" \
            "scripts/lib/""door-slots.mjs" "scripts/lib/deploy-""gate.mjs" "scripts/lib/sqlite-""lease.mjs" \
            "scripts/ship-""check.sh" "scripts/lib/landing-""baseline.mjs" "scripts/""gate-lane.mjs" \
            "scripts/""queue.mjs" "scripts/no-progress-""watchdog.sh" "scripts/lib/low-""priority.sh" \
            "scripts/fast.sh" "scripts/lib/fast-""rows.sh" "scripts/lib/ship-""select.mjs"; do
  plan="$(wa_fast_check_decisions "$snapshot" "$path")" || fail "the check selection for $path was refused"
  for name in $QUEUE_CHECKS; do
    grep -qxF -- "$name" <<< "$(ran_of "$plan")" || fail "a change to $path does not run $name"
  done
done
ok
# A QUEUE MODULE IS REACHED BY THE CHECKS THAT IMPORT IT, and that is the derived answer, not the whole group: the
# queue's own list (QUEUE_CODE) does not carry scripts/lib/queue/*.mjs - they are the checks' own fixtures - so the
# event is judged by the check whose script imports it (scripts/test-queue-pin.mjs imports steps.mjs).
mod="scripts/lib/""queue/steps.mjs"
mod_ran="$(ran_of "$(wa_fast_check_decisions "$snapshot" "$mod")")"
grep -qxF queue-pin <<< "$mod_ran" || fail "a change to $mod does not run the check that imports it: $mod_ran"
[ "$(grep -c '^queue-' <<< "$mod_ran")" -ge 1 ] || fail "a change to $mod ran no queue check at all"
[ "$(grep -c '^queue-' <<< "$mod_ran")" -lt 11 ] || fail "a change to $mod ran the whole group: the per-check import reach is gone"
ok
# EACH CHECK IS ITS OWN ROW: the round that changed one check's script runs THAT check, and does not drag the
# whole area with it (queue-pin's script changed -> queue-pin, and not landing-queue beside it).
plan_one_check="$(wa_fast_check_decisions "$snapshot" scripts/test-queue-pin.mjs)" || fail "the check selection for one check script was refused"
[ "$(ran_of "$plan_one_check" | grep -c '^queue-')" = 1 ] || fail "a changed check script ran more than its own check: $(ran_of "$plan_one_check" | tr '\n' ' ')"
grep -qxF queue-pin <<< "$(ran_of "$plan_one_check")" || fail "a changed check script did not run its own check"
ok

# 3. A FULL RUN EXECUTES EVERY ONE OF THEM, and the core is in EVERY plan. The guard the runner ships
# (scripts/fast.sh, read out of it) is what decides: `skip` in the selection is the ONLY thing that drops a check,
# so with no selection at all - a full run, a named-rows-alone run, a diff that could not be read - every check runs.
guard="$(awk '/WA_FAST_CHECK_SELECTION:-\}/ { on = 1 } on { print } on && /^  fi$/ { exit }' "$ROOT/scripts/fast.sh")"
[ -n "$guard" ] || fail "scripts/fast.sh has no check-selection guard: the table above is a rule nobody enforces"
guard_says() { # <name> -> run | dropped, from the SHIPPED guard
  local name="$1" out
  out=$( eval "$guard"; printf '__RUN__' )
  case "$out" in *__RUN__*) printf 'run\n' ;; *) printf 'dropped\n' ;; esac
}
printf 'skip\tqueue-pin\tnot reached\nrun\tlanding-queue\treached\n' > "$WORK/checks.selected"
WA_FAST_CHECK_SELECTION="$WORK/checks.selected"
[ "$(guard_says queue-pin)" = dropped ] || fail "the shipped guard did not drop a check the selection skips"
ok
[ "$(guard_says landing-queue)" = run ] || fail "the shipped guard dropped a check the selection runs"
ok
[ "$(guard_says session-park)" = run ] || fail "the shipped guard dropped a check the selection does not name: an unruled check must run"
ok
unset WA_FAST_CHECK_SELECTION
[ "$(guard_says queue-pin)" = run ] || fail "the shipped guard narrowed a FULL run: with no selection every check runs"
ok
# ...and the core is in every plan that exists: a document, a Lua path, a queue path, and a check's own script.
for path in docs/HOST.md lua/core/agent.lua "$ENTRY" "scripts/test-queue-""pin.mjs"; do
  plan="$(wa_fast_check_decisions "$snapshot" "$path")" || fail "the check selection for $path was refused"
  for name in $core_checks; do
    grep -qxF -- "$name" <<< "$(ran_of "$plan")" || fail "the plan for $path drops the never-dropped check $name"
  done
done
ok
# An empty question is not an empty answer: no path is a REFUSAL (exit 2), and a caller treats it as the whole run.
wa_fast_checks_for >/dev/null 2>&1; status=$?
[ "$status" = 2 ] || fail "a path-less check selection answered instead of refusing (exit $status)"
ok
# THE ONE TABLE, TWO READERS: the runner asks it, and the ship's selector asks it - a second copy of "which checks a
# change reaches" would let the plan and the run disagree.
grep -q 'WA_FAST_CHECK_SELECTION' "$ROOT/scripts/fast.sh" || fail "scripts/fast.sh does not consult the check rules"
grep -q 'wa_fast_checks_for' "$ROOT/scripts/lib/ship-select.mjs" || fail "the ship's selector does not ask the runner's check rules"
grep -q 'wa_fast_check_map' "$ROOT/scripts/lib/ship-select.mjs" || fail "the ship's selector names no table: it would keep a second copy"
ok
# ...and the rule stays DERIVED where it can be: a module the queue's own entry point imports reaches the checks
# that judge it, without any rule naming that module (the queue entry imports the deploy-gate helper; the rule never lists it).
imported="$(wa_fast_check_imports "$ENTRY")"
first_import="$(printf '%s\n' "$imported" | head -1)"
[ -n "$first_import" ] || fail "$ENTRY imports nothing: the closure assertion below would be vacuous"
grep -qF -- "$first_import" <<< "$(wa_fast_check_map)" && fail "$first_import is listed in the rule: it is an import, and a list of imports drifts"
import_ran="$(ran_of "$(wa_fast_check_decisions "$snapshot" "$first_import")")"
for name in $QUEUE_CHECKS; do
  grep -qxF -- "$name" <<< "$import_ran" || fail "an imported module ($first_import) no longer reaches $name"
done
ok
# 2c. A RULE THAT CANNOT BE ANSWERED RUNS ITS CHECKS (amendment 02/12 10:04Z: fail-safe is right). The queue's own
# list is asked of the queue; in a tree where that question cannot be answered - no queue code, an old checkout - the
# group must RUN, because a narrowing may not turn an unreadable rule into a silent drop.
mkdir -p "$WORK/nolanding/scripts/lib"
cp "$ROOT/scripts/fast.sh" "$WORK/nolanding/scripts/fast.sh"
( cd "$WORK/nolanding" && . "$ROOT/scripts/lib/fast-rows.sh" && wa_fast_checks_for scripts/ship-check.sh ) > "$WORK/nolanding.out" 2>/dev/null \
  || fail "a tree without the queue's code refused to answer at all"
for name in $QUEUE_CHECKS; do
  grep -qxF -- "$name" <<< "$(ran_of "$(cat "$WORK/nolanding.out")")" \
    || fail "with the queue's list unreadable the group did not run: $name is not in the answer"
done
ok
# ...and the FAIL-SAFE IS NOT THE UNRUNNABLE CHECK: a ruled name this tree's runner does not have yet is skipped by
# the list, never an error (amendment 02/12 10:04Z: `lander-fast-forwards-behind` is ruled here before its check line
# exists, so whichever of the two ships lands second needs no edit), and the map still carries it so the moment the
# runner has the check it is ruled. Both facts are asserted: the name is IN the map, and OUT of the ruled list here.
grep -qF 'lander-fast-forwards-behind' <<< "$(wa_fast_check_map)" \
  || fail "the queue group lost lander-fast-forwards-behind: a tree that has the check would not rule it"
if [ -z "$(wa_fast_check_script lander-fast-forwards-behind)" ]; then
  grep -qxF lander-fast-forwards-behind <<< "$(wa_fast_ruled_checks)" \
    && fail "a ruled name scripts/fast.sh does not have was listed as a check: a tree without it would refuse its own rows"
fi
ok

# 2b. THE SHIP'S OWN PLAN SAYS THE SAME THING (scripts/lib/ship-select.mjs, the line `ship-check --plan` prints):
# one Lua path plans no queue check, and a ship that touches the queue plans all eleven. This is the assertion the
# mission measures on a landing: the selector kept its own naming rule for every other check and asks the runner's
# table for these, so the plan and the run cannot disagree.
QSEL="$(printf "'%s'," $QUEUE_CHECKS)"
QSEL="[${QSEL%,}]"
node --input-type=module -e "
  import {select} from './scripts/lib/ship-select.mjs';
  import fs from 'node:fs';
  const fastText = fs.readFileSync('scripts/fast.sh', 'utf8');
  const pick = changed => select({fastText, changed, read: p => fs.readFileSync(p, 'utf8')}).names;
  const queue = $QSEL;
  const one = pick(['lua/core/agent.lua']);
  const strays = queue.filter(n => one.includes(n));
  if (strays.length) { console.error('a 1-path Lua ship still plans: ' + strays.join(', ')); process.exit(1); }
  const touched = pick([process.argv[1]]);
  const lost = queue.filter(n => !touched.includes(n));
  if (lost.length) { console.error('a ship touching the queue does not plan: ' + lost.join(', ')); process.exit(1); }
" "$ENTRY" || fail "ship selector disagrees with the queue plan"
ok
# ---- 10. A ROW THE CHANGE DELETED IS DROPPED, NOT REFUSED (measured 11/12) ------------------------------
# The plan is DERIVED from a change's paths, and every table it derives from can outlive a file: a row this change
# deleted is still in factory/module-map.json and in the base, and scripts/fast-path.exclude can still name it.
# Requesting either is a run that executes NOTHING - measured on the orchestration-routing pair: under the engine
# (factory/engine-selects = 1) module row-orchestration-routing named its own check, that check is the row the
# ledger declares not run, and the proof refused with 'fast_narrow:unknown_row ... nothing ran' - so a dead row
# could not be deleted at all. The rule: what this run cannot execute is DROPPED BY NAME (wa_fast_plan_drop_reason
# for a plan, wa_fast_row_filter for a request), while a row that EXISTS and cannot run is still REFUSED.
FIX="$WORK/fixture-tree"
mkdir -p "$FIX/scripts"
( cd "$FIX" && git init -q . \
  && printf 'print(1)\n' > scripts/test-alive.lua \
  && printf 'print(1)\n' > scripts/test-declared.lua \
  && printf 'print(1)\n' > scripts/test-gone.lua \
  && printf 'scripts/test-declared.lua  # lua error: a row the ledger declares not run\n' > scripts/fast-path.exclude \
  && git add -A && git -c user.email=t@t -c user.name=t commit -qm base ) || fail "the fixture tree could not be made"
fix_base="$( cd "$FIX" && git rev-parse HEAD )"
( cd "$FIX" && git rm -q scripts/test-gone.lua && git -c user.email=t@t -c user.name=t commit -qm 'delete a dead row' ) \
  || fail "the fixture deletion could not be committed"
fix_cand="$( cd "$FIX" && wa_fast_row_candidates )"
printf '%s\n' "$fix_cand" > "$WORK/fix.cand"
grep -qx scripts/test-alive.lua <<< "$fix_cand" || fail "the fixture inventory lost its runnable row: $fix_cand"
grep -qx scripts/test-declared.lua <<< "$fix_cand" && fail "the fixture inventory lists the row it declares not run"
ok
# THE RULE ITSELF: what a plan may not ask for, and the reason it gives by name.
why_gone="$( cd "$FIX" && WA_FAST_BASE="$fix_base" && export WA_FAST_BASE && wa_fast_plan_drop_reason scripts/test-gone.lua )" \
  || fail "a row this change deleted is not read as deleted (a plan would request it)"
grep -q 'deleted it' <<< "$why_gone" || fail "the deletion reason does not say the change deleted it: $why_gone"
ok
why_declared="$( cd "$FIX" && wa_fast_plan_drop_reason scripts/test-declared.lua )" || fail "an existing row the runner declares not run is not a drop"
grep -q 'fast-path.exclude' <<< "$why_declared" || fail "the drop of a declared row does not name scripts/fast-path.exclude: $why_declared"
ok
( cd "$FIX" && wa_fast_plan_drop_reason scripts/test-alive.lua ) && fail "a row this run can execute was dropped by the plan rule"
( cd "$FIX" && wa_fast_plan_drop_reason scripts/test-nope.lua ) >/dev/null || fail "a row in no base and not in the tree is not a drop"
( cd "$FIX" && wa_fast_plan_drop_reason fast ) && fail "a check name was treated as a row path by the plan rule"
ok
# ...AND THE RUNNER: a request naming the deleted row is DROPPED BY NAME and runs (exit 0) - not 'nothing ran'.
printf '%s\n' scripts/test-gone.lua > "$WORK/request-gone"
gone_status=0
gone_out="$( cd "$FIX" && WA_FAST_BASE="$fix_base" && export WA_FAST_BASE && wa_fast_row_filter "$WORK/fix.cand" "$WORK/request-gone" 2> "$WORK/gone.err" )" || gone_status=$?
[ "$gone_status" = 0 ] || fail "a request naming a row this change deleted was refused (exit $gone_status): $(cat "$WORK/gone.err")"
[ -z "$gone_out" ] || fail "a deleted row was still run: $gone_out"
grep -q 'fast_narrow:dropped_deleted: scripts/test-gone.lua' "$WORK/gone.err" || fail "the drop does not name the row and the fact: $(cat "$WORK/gone.err")"
ok
# AN EMPTY PLAN AFTER DROPPING IS A GOVERNED ANSWER: the names, the reason, and what is left (the core rows).
grep -q 'fast_narrow:empty_plan_after_drop' "$WORK/gone.err" || fail "a plan emptied by the drop says nothing about it: $(cat "$WORK/gone.err")"
ok
# ...AND A ROW THAT EXISTS AND CANNOT RUN STILL REFUSES, by the name the landings met.
printf '%s\n' scripts/test-declared.lua > "$WORK/request-declared-fix"
declared_status=0
declared_err="$( cd "$FIX" && wa_fast_row_filter "$WORK/fix.cand" "$WORK/request-declared-fix" 2>&1 >/dev/null )" || declared_status=$?
[ "$declared_status" = 2 ] || fail "a request for an existing row declared not run was not refused (exit $declared_status)"
grep -q 'fast_narrow:unknown_row: scripts/test-declared.lua' <<< "$declared_err" || fail "the refusal does not name the row: $declared_err"
ok
# ...AND SO DOES A NAME THAT IS IN NO BASE AT ALL (a typo is not a deletion).
printf '%s\n' scripts/test-nope.lua > "$WORK/request-nope-fix"
nope_status=0
nope_err="$( cd "$FIX" && WA_FAST_BASE="$fix_base" && export WA_FAST_BASE && wa_fast_row_filter "$WORK/fix.cand" "$WORK/request-nope-fix" 2>&1 >/dev/null )" || nope_status=$?
[ "$nope_status" = 2 ] || fail "a request naming a row that never existed was not refused (exit $nope_status)"
grep -q 'fast_narrow:unknown_row: scripts/test-nope.lua' <<< "$nope_err" || fail "the refusal of a name in no base does not name it: $nope_err"
ok
# ---- 11. A NEVER-DROPPED ROW CANNOT BE EXCLUDED OR DELETED IN SILENCE -----------------------------------
# The gate row's verdict is over EVERY file under lua/ and rust/, so a narrowed run that LOST it would go green
# saying less than a full one - the 21/11 shape, from the other side. Two ways to lose such a row are invisible to
# every path rule: the runner declares it not run (scripts/fast-path.exclude), or the change DELETES it (the file is
# gone and the core list still names it). Both were silent before: wa_fast_row_filter added the core rows it found in
# the candidate list and skipped the rest without a word. They are a REFUSAL BY NAME now, and this is what holds the
# runner to it - a fixture tree whose only rows are the gate row and one ordinary row, so the answer is the core
# list's own and not a hand-written stand-in.
GATE=scripts/test-subagent-single-module.lua
GATE_FIX="$WORK/gate-fix"
mkdir -p "$GATE_FIX/scripts"
( cd "$GATE_FIX" && git init -q . \
  && printf 'print(1)\n' > "$GATE" \
  && printf 'print(1)\n' > scripts/test-alpha.lua \
  && git add -A && git -c user.email=t@t -c user.name=t commit -qm base ) || fail "the gate fixture tree could not be made"
gate_base="$( cd "$GATE_FIX" && git rev-parse HEAD )"
gate_cand="$( cd "$GATE_FIX" && wa_fast_row_candidates )"
printf '%s\n' "$gate_cand" > "$WORK/gate.cand"
grep -qx "$GATE" <<< "$gate_cand" || fail "the fixture inventory lost the gate row: both refusals below would be vacuous"
ok
# CONTROL: a tree that HAS the row runs it, and is not refused - so a refusal below is about the exclusion or the
# deletion and never about the fixture.
printf 'none\n' > "$WORK/request-none-gate"
gate_have="$( cd "$GATE_FIX" && wa_fast_row_filter "$WORK/gate.cand" "$WORK/request-none-gate" 2>&1 )" || fail "a tree that has the gate row was refused: $gate_have"
grep -qx "$GATE" <<< "$gate_have" || fail "the gate row is not run in a tree that has it: $gate_have"
ok
# 1. EXCLUDED: the row is in the tree and declared not run, so every later narrowed run would go green without it.
printf '%s  # a row someone declared not run\n' "$GATE" > "$GATE_FIX/scripts/fast-path.exclude"
# The inventory the runner builds is the glob MINUS that file (wa_fast_row_candidates), so this is what a run in this
# tree would carry into its filter - and the row is gone from it.
gate_cand_ex="$( cd "$GATE_FIX" && wa_fast_row_candidates )"
grep -qx "$GATE" <<< "$gate_cand_ex" && fail "the fixture inventory still lists a row scripts/fast-path.exclude declares not run: $gate_cand_ex"
printf '%s\n' "$gate_cand_ex" > "$WORK/gate-excluded.cand"
gate_ex_status=0
gate_ex_err="$( cd "$GATE_FIX" && wa_fast_row_filter "$WORK/gate-excluded.cand" "$WORK/request-none-gate" 2>&1 >/dev/null )" || gate_ex_status=$?
[ "$gate_ex_status" = 2 ] || fail "the single-module gate row could be EXCLUDED in silence (exit $gate_ex_status)"
ok
grep -q 'fast_narrow:core_row_excluded: scripts/test-subagent-single-module.lua' <<< "$gate_ex_err" || fail "the exclusion is refused without naming the row: $gate_ex_err"
grep -q 'fast-path.exclude' <<< "$gate_ex_err" || fail "the exclusion refusal does not say which file declares it: $gate_ex_err"
ok
# 2. DELETED: the file is gone and the base proves the change removed it.
( cd "$GATE_FIX" && rm -f scripts/fast-path.exclude && git rm -q "$GATE" \
  && git -c user.email=t@t -c user.name=t commit -qm 'delete the gate row' ) || fail "the fixture deletion could not be committed"
gate_cand_gone="$( cd "$GATE_FIX" && wa_fast_row_candidates )"
printf '%s\n' "$gate_cand_gone" > "$WORK/gate-gone.cand"
gate_del_status=0
gate_del_err="$( cd "$GATE_FIX" && WA_FAST_BASE="$gate_base" && export WA_FAST_BASE && wa_fast_row_filter "$WORK/gate-gone.cand" "$WORK/request-none-gate" 2>&1 >/dev/null )" || gate_del_status=$?
[ "$gate_del_status" = 2 ] || fail "the single-module gate row could be DELETED in silence (exit $gate_del_status)"
ok
grep -q 'fast_narrow:core_row_deleted: scripts/test-subagent-single-module.lua' <<< "$gate_del_err" || fail "the deletion is refused without naming the row: $gate_del_err"
grep -q 'never-dropped row' <<< "$gate_del_err" || fail "the deletion refusal does not say the row was never-dropped: $gate_del_err"
ok
# THE PLAN DERIVATION USES THE ONE RULE (scripts/required-rows.sh): a lib nobody calls is a rule nobody enforces.
grep -q 'wa_fast_plan_drop_reason' "$ROOT/scripts/required-rows.sh" || fail "scripts/required-rows.sh does not apply the drop rule a plan needs"
ok
# ---- item 15: a CHECK NAME in WA_FAST_ROWS is a check, not an unknown row (factory-boring, measured 13-14/12) -------
runner="$WORK/runner.sh"
printf '%s\n' 'check fast-rows bash scripts/test-fast-rows.sh' 'WA_BIN="$bin" check memory-setup-once bash scripts/test-memory-setup-once.sh' \
  '  check_alone pty-load bash scripts/test-pty-load.sh' '# check not-a-check bash scripts/test-nope.sh' > "$runner"
wa_fast_request_split fast-rows "$runner" "$WORK/r.rows" "$WORK/r.checks" || fail "a check name could not be split"
[ "$(cat "$WORK/r.checks")" = fast-rows ] && [ ! -s "$WORK/r.rows" ] || fail "a bare check name is not a check: rows=$(cat "$WORK/r.rows") checks=$(cat "$WORK/r.checks")"
ok
wa_fast_request_split 'scripts/test-alpha.lua, memory-setup-once scripts/test-pty-load.sh' "$runner" "$WORK/r.rows" "$WORK/r.checks"
[ "$(cat "$WORK/r.rows")" = scripts/test-alpha.lua ] || fail "the Lua row of a mixed request is lost: $(cat "$WORK/r.rows")"
[ "$(tr '\n' ' ' < "$WORK/r.checks")" = 'memory-setup-once pty-load ' ] || fail "an env-prefixed check or a check named by its script is lost: $(cat "$WORK/r.checks")"
ok
# A row's or check's own path is a NAME even though it is a file (measured on this branch: WA_FAST_ROWS=scripts/test-fast-rows.sh
# was read as a request file, its bash lines as row names, and the run widened to the whole suite).
wa_fast_request_split scripts/test-pty-load.sh "$runner" "$WORK/r.rows" "$WORK/r.checks"
[ "$(cat "$WORK/r.checks")" = pty-load ] && [ ! -s "$WORK/r.rows" ] || fail "a check's script path alone is not that check: rows=$(head -3 "$WORK/r.rows")"
ok
printf '%s\n' fast-rows scripts/test-beta.lua > "$WORK/r.file"
wa_fast_request_split "$WORK/r.file" "$runner" "$WORK/r.rows" "$WORK/r.checks"
[ "$(cat "$WORK/r.rows")" = scripts/test-beta.lua ] && [ "$(cat "$WORK/r.checks")" = fast-rows ] || fail "a request FILE naming a check is not split"
ok
# An unknown name stays a row name, so the filter still refuses it BY NAME (never a silent drop); a commented line is no check.
wa_fast_request_split 'not-a-check' "$runner" "$WORK/r.rows" "$WORK/r.checks"
[ "$(cat "$WORK/r.rows")" = not-a-check ] && [ ! -s "$WORK/r.checks" ] || fail "an unknown or commented name became a check"
unknown_status=0; unknown_err="$(wa_fast_row_filter "$candidates" "$WORK/r.rows" 2>&1 >/dev/null)" || unknown_status=$?
[ "$unknown_status" = 2 ] && grep -q 'fast_narrow:unknown_row: not-a-check' <<< "$unknown_err" || fail "an unknown name is not refused by name: $unknown_err"
ok
# The real runner: the split is what fast.sh calls, and it makes a checks-only request a run of those checks ALONE.
grep -q 'wa_fast_request_split "$WA_FAST_ROWS"' "$ROOT/scripts/fast.sh" || fail "scripts/fast.sh does not split WA_FAST_ROWS into rows and checks"
wa_fast_is_check "$ROOT/scripts/fast.sh" fast-rows || fail "the real runner's fast-rows check is not recognised"
ok
echo "fast-rows ok ($checks checks)"
