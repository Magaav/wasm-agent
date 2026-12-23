#!/usr/bin/env bash
# THE MAP FROM A CHANGED FILE TO THE ROWS THAT RENDER OR EXERCISE IT (scripts/lib/fast-rows.sh), and the
# command a narrowed run is built from (scripts/required-rows.sh).
#
# WHY A ROW FOR THIS. The narrowing is the one place a narrowed run can go green while a red row it did not
# run waits for main, and on 23/11 that happened three times in one evening: change/chat-view-round-2 changed
# the transcript (lua/core/cli_view.lua, rust/wa-term/src/transcript.rs), the rows that NAME the changed paths
# ran, the rows that DRAW the transcript did not, and main was red from b79da519
# (_orch/bisect-reds.out). So this row proves four things, and the third is the one that keeps the map honest:
#
#   1. the map names the rows a change requires, for the areas the brief named (a transcript file, tools.lua,
#      the features registry) - by name, never by resemblance;
#   2. a path nothing accounts for is a STATED default (`full` + exit 3, the whole suite), never zero rows
#      read as "nothing to do", and a document says so too;
#   3. EVERY RULE IS DERIVED FROM THE TREE: each of its rows reaches its area by naming it, by naming one
#      module that names it, or through the rule's own link file, each is a row this fast path runs, and each
#      pattern still matches a tracked file - so an invented or stale rule fails here instead of narrowing;
#   4. the runner's merge adds a required row the request omitted and says so by name, and refuses to narrow
#      when the report demands the whole suite.
#
#   bash scripts/test-required-rows.sh
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2
ROOT="$(pwd)"
. scripts/lib/scratch-home.sh
# THE SCRATCH ROOT THIS NODE ALLOWS (scripts/lib/scratch-home.sh): this node's TMPDIR is inside the operator
# store, so a plain mktemp -d would put the fixture library inside the real node and the guard would refuse.
root="$(wa_scratch_root wa-required-rows)" || exit 2
WORK="$(mktemp -d "$root/wa-required-rows.XXXXXX")" || exit 2
trap 'rm -rf "$WORK"' EXIT
# THIS ROW WRITES FIXTURES: its home is a scratch home, and the guard runs while HOME is still the operator's,
# so it can refuse (rule 2 of the appending quality list).
mkdir -p "$WORK/home"
wa_scratch_home_guard "$WORK/home" || exit 2
export HOME="$WORK/home"
export TMPDIR="$WORK/tmp"; mkdir -p "$TMPDIR"
unset WA_FAST_ROWS || true

checks=0
ok() { checks=$((checks + 1)); }
fail() { echo "required-rows FAILED: $*" >&2; exit 1; }
# the tags wa_fast_required_rows prints, for one path
kinds_of() { printf '%s\n' "${1:-}" | cut -f1 | sort -u | tr '\n' ' ' | sed 's/ $//'; }
rows_of() { printf '%s\n' "${1:-}" | awk -F"\t" '$1 == "row" { print $2 }'; }
has_row() { grep -qxF -- "$2" <<< "$(rows_of "${1:-}")"; }

. scripts/lib/fast-rows.sh
candidates="$(wa_fast_row_candidates)"

# ---- 1. the map names the rows a change requires, for the areas the brief named ----------------------------
# A TRANSCRIPT FILE, in both languages it exists in: the Lua renderer the rows draw with, and the Rust one the
# binary ships. The three rows are the ones that replayed a real codeact turn through scripts/replay-events.lua
# (the two that went red on 23/11, and the pty row that drives the same rendering in the binary).
for area in lua/core/cli_view.lua rust/wa-term/src/transcript.rs; do
  report="$(wa_fast_required_rows "$area")"; status=$?
  eq_status=0; [ "$status" = 0 ] || eq_status=1
  [ "$eq_status" = 0 ] || fail "$area required the whole suite (exit $status), so nothing is derived for it"
  for row in scripts/test-cli-flow.lua scripts/test-raw-view-stream.lua scripts/test-run-live.lua; do
    has_row "$report" "$row" || fail "the map does not name $row for $area: $(rows_of "$report" | tr '\n' ' ')"
  done
  ok
done
# lua/core/tools.lua AND ITS DISPATCH: the brief named turn-signal and remote-pending, the two rows that judge
# a tool call's receipt and a peer call's arguments.
report="$(wa_fast_required_rows lua/core/tools.lua)"
for row in scripts/test-turn-signal.lua scripts/test-remote-pending.lua; do
  has_row "$report" "$row" || fail "the map does not name $row for lua/core/tools.lua"
done
ok
# THE FEATURES REGISTRY: a change there is exercised by the landing's canary step, one hop away
# (scripts/lib/land-row.lua -> lua/core/land.lua -> lua/core/feature_canary.lua).
report="$(wa_fast_required_rows config/features/features.json)"
has_row "$report" scripts/test-land-until.lua || fail "the map does not name scripts/test-land-until.lua for the features registry"
has_row "$report" scripts/test-feature-health.lua || fail "the map does not name scripts/test-feature-health.lua for the features registry"
ok

# ---- 2. the stated defaults ------------------------------------------------------------------------------
# A SOURCE PATH NOTHING ACCOUNTS FOR. The name is built at run time ON PURPOSE: a test file that MENTIONS a path
# accounts for it (a check runs whatever the request says), so a literal here would account for its own fixture.
unaccounted="lua/core/zz_unaccounted_$$_module.lua"
# Both default assertions below use the same path and unchanged tree. Keep
# the real selector's report and exit status together rather than rescan it.
unaccounted_report="$(wa_fast_required_rows "$unaccounted")"; unaccounted_status=$?
report="$unaccounted_report"; status=$unaccounted_status
[ "$status" = 3 ] || fail "a path nothing accounts for did not demand the whole suite (exit $status)"
[ "$(kinds_of "$report")" = full ] || fail "a path nothing accounts for was not reported as full: $report"
grep -qF "$unaccounted" <<< "$report" || fail "the default did not name the path: $report"
ok
report="$(wa_fast_required_rows docs/missions/reports/nothing-here.md)"; status=$?
[ "$status" = 0 ] || fail "a document with no row naming it demanded a run (exit $status): $report"
[ "$(kinds_of "$report")" = none ] || fail "a document was not reported as none: $report"
[ -z "$(rows_of "$report")" ] || fail "a document required rows: $(rows_of "$report")"
ok
# A row whose FILE NAME carries `test-<module>` belongs to that module even when its text never says the path -
# the plan's own naming rule, and the one measurement of the ten landings showed I had dropped it
# (lua/core/canaries/whatsapp-index.lua stopped requiring scripts/test-whatsapp-index.lua). Never fewer than the
# planner: this is the check that says so.
report="$(wa_fast_required_rows lua/core/canaries/whatsapp-index.lua)"
has_row "$report" scripts/test-whatsapp-index.lua || fail "a row named after the module is not required: $(rows_of "$report" | tr '\n' ' ')"
ok
report="$(wa_fast_required_rows lua/core/telemetry.lua)"
has_row "$report" scripts/test-telemetry-lock-holder.lua || fail "a row named after the module is not required: $(rows_of "$report" | tr '\n' ' ')"
ok
# A CHANGED ROW IS ITS OWN REQUIREMENT: its text never names itself.
report="$(wa_fast_required_rows scripts/test-cli-flow.lua)"
has_row "$report" scripts/test-cli-flow.lua || fail "a changed row is not required by itself: $report"
ok
# A PATH THIS TREE DOES NOT HAVE is still not silently zero rows. A test file this runner does not run as a
# Lua row (a .mjs row, a .sh row, a row the ledger excludes, a row that was deleted) is a SKIP with its
# reason - the whole suite would not run it either - where a source path nothing accounts for is the whole
# suite. Both are stated; neither is a silent zero.
report="$(wa_fast_required_rows scripts/test-no-such-row-here.lua)"; status=$?
[ "$status" = 0 ] || fail "an unrunnable test file demanded the whole suite (exit $status)"
[ "$(kinds_of "$report")" = skip ] || fail "an unrunnable test file was not reported as skip: $report"
grep -qF 'the full gate runs it' <<< "$report" || fail "the skip did not say why: $report"
ok
report="$unaccounted_report"; status=$unaccounted_status
[ "$status" = 3 ] || fail "a source path nothing accounts for did not demand the whole suite (exit $status)"
[ "$(kinds_of "$report")" = full ] || fail "a source path nothing accounts for was not reported as full: $report"
ok
# AN AREA WHOSE ROWS THIS TREE DOES NOT HAVE: a copy of the map (the landing rows copy scripts/lib/fast-rows.sh
# into a fixture repository) reports each row it cannot run BY NAME as a skip - never an added row the filter
# would refuse, and never a silent hole.
mapless="$WORK/mapless"
mkdir -p "$mapless/scripts/lib" "$mapless/lua/core"
cp scripts/lib/fast-rows.sh "$mapless/scripts/lib/fast-rows.sh"
cp scripts/fast-path.exclude "$mapless/scripts/fast-path.exclude"
printf 'return {}
' > "$mapless/lua/core/cli_view.lua"
report="$( cd "$mapless" && bash -c '. scripts/lib/fast-rows.sh; wa_fast_required_rows lua/core/cli_view.lua' )"; status=$?
[ "$status" = 0 ] || fail "a copy of the map exited $status on a mapped path with no rows present"
grep -qF 'skip' <<< "$report" || fail "the rows this tree does not have were not reported: $report"
grep -qF 'scripts/test-cli-flow.lua' <<< "$report" || fail "the missing row was not named: $report"
grep -qxF 'scripts/test-cli-flow.lua' <<< "$(rows_of "$report")" && fail "a row this tree does not have was REQUESTED: $report"
# and in a tree with no test file at all, a source path nothing names is the whole suite
tree_report="$( cd "$mapless" && bash -c '. scripts/lib/fast-rows.sh; wa_fast_required_rows lua/core/zz_unknown_source.lua' )"; status=$?
[ "$status" = 3 ] || fail "a bare tree narrowed on an unaccounted source path (exit $status)"
[ "$(kinds_of "$tree_report")" = full ] || fail "a bare tree did not report the whole suite: $tree_report"
ok

# Other tests remain in runner order even if there are no runnable Lua rows. Adding
# a runnable row must neither hide those tests nor misclassify an excluded Lua file.
mkdir -p "$mapless/factory"
probe=example-input
printf '%s\n' scripts/test-only.lua > "$mapless/scripts/fast-path.exclude"
for file in scripts/test-only.lua scripts/test-only.sh factory/test-only.sh; do
  printf '%s\n' "$probe" > "$mapless/$file"
done
printf 'check example bash factory/test-only.sh\n' > "$mapless/scripts/fast.sh"
for pass in empty mixed; do
  if [ "$pass" = mixed ]; then printf 'return true\n' > "$mapless/scripts/test-live.lua"; fi
  report=$(cd "$mapless" && wa_fast_required_rows "$probe") || fail "$pass inventory: $report"
  drivers=$(awk '{print $1, $3 == "only" ? $4 : $3}' <<< "$report")
  [ "$drivers" = $'skip scripts/test-only.lua\nskip scripts/test-only.sh\nnone factory/test-only.sh' ] \
    || fail "$pass inventory lost or reordered test drivers: $report"
done
ok


# Root installer names are paths, not letters in unrelated code. Exercise both the
# Lua search and its fallback to non-Lua checks in a tree with no other readers.
bridges="$WORK/bridges"
mkdir -p "$bridges/scripts"
: > "$bridges/scripts/fast-path.exclude"
printf '%s\n' 'local i = window.width' 'local w = i + 1' 'local label = "id" .. i .. w' \
  'return "./install", "./windows", "sh input", "pwsh -File wrapper", "<i>"' > "$bridges/scripts/test-noise.lua"
printf '%s\n' 'echo installing windows' > "$bridges/scripts/test-noise.sh"
printf '%s\n' 'check install-front-door bash scripts/test-install.sh' > "$bridges/scripts/fast.sh"
for bridge in i w; do
  printf 'cat "$ROOT/%s"\n' "$bridge" > "$bridges/scripts/test-install.sh"
  report=$(cd "$bridges" && wa_fast_required_rows "$bridge") || fail "unaccounted installer $bridge: $report"
  [[ $(kinds_of "$report") == none && $report == *scripts/test-install.sh* && $report != *test-noise* ]] \
    || fail "installer $bridge selected unrelated tests: $report"
  # A shell can take the bridge as an unquoted argument. A control operator ends
  # a pathname just as a quote does, even when it touches the final character.
  printf 'return os.execute("sh %s")\n' "$bridge" > "$bridges/scripts/test-bare.lua"
  printf 'return os.execute("sh ./%s; echo done")\n' "$bridge" > "$bridges/scripts/test-semi.lua"
  printf 'return os.execute("pwsh -File %s && echo done")\n' "$bridge" > "$bridges/scripts/test-file.lua"
  printf 'return os.execute("bash -e %s && echo done")\n' "$bridge" > "$bridges/scripts/test-options.lua"
  printf 'return os.execute("sh <%s|cat")\n' "$bridge" > "$bridges/scripts/test-pipe.lua"
  printf 'return io.open("./%s")\n' "$bridge" > "$bridges/scripts/test-reader.lua"
  report=$(cd "$bridges" && wa_fast_required_rows "$bridge") || fail "installer reader: $report"
  expected=$(printf '%s\n' scripts/test-{bare,file,options,pipe,reader,semi}.lua | sort)
  [ "$(rows_of "$report" | sort)" = "$expected" ] || fail "wrong readers for $bridge: $report"
  rm "$bridges"/scripts/test-{bare,file,options,pipe,reader,semi}.lua
  ok
done

# With no direct reader, the same matcher must work through git grep on a helper.
rm "$bridges/scripts/test-install.sh"
printf 'sh i\n' > "$bridges/scripts/helper.sh"
printf 'return os.execute("sh scripts/helper.sh")\n' > "$bridges/scripts/test-helper.lua"
report=$(cd "$bridges" && git init -q && git add scripts/helper.sh && wa_fast_required_rows i) \
  || fail "installer helper not followed: $report"
[ "$(rows_of "$report")" = scripts/test-helper.lua ] || fail "wrong indirect reader: $report"
ok

# ---- 3. every rule is derived from the tree ---------------------------------------------------------------
git ls-files > "$WORK/tracked" || fail "git ls-files failed in $ROOT"
# Read the tracked inventory once, not once per pattern. Keep the runner's
# exact Bash case semantics (including * crossing /) and git's output order.
mapfile -t tracked < "$WORK/tracked"
matching_files() { # append hits for this pattern to the current rule's targets
  local pat="$1" f
  for f in "${tracked[@]}"; do case "$f" in $pat) targets+=("$f") ;; esac; done
}
# The same row can appear in several rules. Cache only its existing named
# paths, not the reachability verdict (which depends on the rule's targets).
declare -A named_cache=()
load_named_paths() { # <file> -> named array in this shell
  local f="$1" p paths=
  if [ -z "${named_cache[$f]+cached}" ]; then
    while IFS= read -r p; do
      [ ! -e "$p" ] || paths+="$p"$'\n'
    done < <(grep -oE '\b(lua|rust|scripts|fixtures|policies|config|skills|components)/[A-Za-z0-9_@.+/-]+' "$f" 2>/dev/null \
      | sed 's/[.,;:)]*$//' | sort -u)
    named_cache[$f]=${paths%$'\n'}
  fi
  named=()
  if [ -n "${named_cache[$f]}" ]; then
    mapfile -t named <<< "${named_cache[$f]}"
  fi
}
rules=0
while IFS='|' read -r patterns link rows why; do
  [ -n "${patterns:-}" ] || continue
  rules=$((rules + 1))
  read -ra pats <<< "$patterns"
  targets=()
  positives=0
  for pat in "${pats[@]}"; do
    case "$pat" in
      '!'*)
        # the exception itself must still name a directory that exists, or it silently vetoes nothing
        veto_pat="${pat#!}"
        [ -n "$(compgen -G "$veto_pat" || true)" ] || fail "rule exception '$pat' matches nothing in the tree"
        continue ;;
    esac
    positives=$((positives + 1))
    before=${#targets[@]}
    matching_files "$pat"
    [ "${#targets[@]}" -gt "$before" ] || fail "rule pattern '$pat' matches no tracked file, so the rule is stale"
  done
  [ "$positives" -gt 0 ] || fail "rule '$patterns' has no positive pattern"
  link_file=""
  case "${link:-}" in
    via:*|mirror:*)
      link_file="${link#*:}"
      [ -e "$link_file" ] || fail "rule '$patterns' names a link file that does not exist: $link_file"
      printf -v target_lines '%s\n' "${targets[@]}"
      case $'\n'"$target_lines" in
        *$'\n'"$link_file"$'\n'*) ;;
        *) targets+=("$link_file") ;;
      esac ;;
    '') ;;
    *) fail "rule '$patterns' has an unknown link '$link': use '' , via:<file> or mirror:<file>" ;;
  esac
  printf '%s\n' "${targets[@]}" > "$WORK/targets"
  if [ "${link%%:*}" = via ]; then
    # A CALLER CHAIN is proved: the link must itself name an exact target.
    load_named_paths "$link_file"
    [ "${#named[@]}" -gt 0 ] && grep -qxF -f <(printf '%s\n' "${named[@]}") "$WORK/targets" \
      || fail "rule '$patterns': via:$link_file does not name any file of the area"
  fi
  [ "$rows" = '*' ] && continue
  read -ra rule_rows <<< "$rows"
  [ "${#rule_rows[@]}" -gt 0 ] || fail "rule '$patterns' names no row and does not demand the whole suite"
  for row in "${rule_rows[@]}"; do
    case $'\n'"$candidates"$'\n' in
      *$'\n'"$row"$'\n'*) ;;
      *) fail "rule '$patterns' names $row, which this fast path does not run" ;;
    esac
    load_named_paths "$row"
    # A matching file is evidence even if another named path is a directory
    # (grep may report an error for it); keep using stdout, not grep's status.
    [ -n "$(grep -lF -f "$WORK/targets" -- "$row" "${named[@]}" 2>/dev/null)" ] \
      || fail "rule '$patterns': $row does not reach the area by name, one hop, or its link file"
  done
done < <(wa_fast_row_map)
[ "$rules" -ge 10 ] || fail "the map holds $rules rule(s), which cannot cover the areas it exists for"
ok

# ---- 4. the runner's merge ---------------------------------------------------------------------------------
# A REQUIRED ROW THE REQUEST OMITTED IS ADDED AND NAMED, and the request's own rows are kept.
printf '%s\n' scripts/test-cli-view.lua > "$WORK/request"
printf 'row\tscripts/test-cli-flow.lua\tthe map says this row draws the transcript\nrow\tscripts/test-cli-view.lua\tthe row names lua/core/cli_view.lua\n' > "$WORK/report"
wa_fast_row_merge "$WORK/request" "$WORK/report" > "$WORK/merged" 2> "$WORK/merged.err" || fail "a report with rows was refused"
grep -qxF scripts/test-cli-flow.lua "$WORK/merged" || fail "the omitted required row was not added: $(cat "$WORK/merged")"
grep -qxF scripts/test-cli-view.lua "$WORK/merged" || fail "the request's own row was dropped"
grep -qxF "$(printf 'added\tscripts/test-cli-flow.lua\t%s' 'the map says this row draws the transcript')" "$WORK/merged.err" \
  || fail "the added row was not named with its reason: $(cat "$WORK/merged.err")"
ok
# THE WHOLE SUITE IS THE ANSWER THE MERGE CANNOT OVERRIDE.
printf 'full\tsome/new/file.rs\tnothing accounts for it\n' > "$WORK/whole"
wa_fast_row_merge "$WORK/request" "$WORK/whole" > /dev/null 2> "$WORK/whole.err"; status=$?
[ "$status" = 3 ] || fail "a whole-suite report did not stop the merge (exit $status)"
grep -qF "some/new/file.rs" "$WORK/whole.err" || fail "the whole-suite refusal did not name the path"
ok
# A ROW THIS FAST PATH CANNOT RUN IS REPORTED AND NEVER ADDED (it would be fast_narrow:unknown_row).
printf 'skip\tscripts/test-cli-terminal.lua\tdeclared not run\n' > "$WORK/skip"
wa_fast_row_merge "$WORK/request" "$WORK/skip" > "$WORK/skip.out" 2> "$WORK/skip.err" || fail "a skip report was refused"
grep -qxF scripts/test-cli-terminal.lua "$WORK/skip.out" && fail "a row declared not run was added to the request"
grep -qF "scripts/test-cli-terminal.lua" "$WORK/skip.err" || fail "the unrunnable row was not reported by name"
ok

# ---- 5. the command a worker runs --------------------------------------------------------------------------
out="$(bash scripts/required-rows.sh --paths lua/core/cli_view.lua 2>/dev/null)"; status=$?
[ "$status" = 0 ] || fail "--paths on a mapped file exited $status"
grep -qxF scripts/test-cli-flow.lua <<< "$out" || fail "the command did not print the transcript row: $out"
grep -q '^# required rows for 1 named path(s)' <<< "$out" || fail "the command's header does not name the paths"
ok
out="$(bash scripts/required-rows.sh --paths "$unaccounted" 2>/dev/null)"; status=$?
[ "$status" = 3 ] || fail "--paths on an unaccounted file exited $status, not 3"
[ "$(grep -v '^#' <<< "$out")" = '*' ] || fail "the whole suite was not the single answer: $out"
ok
# A FACTORY TEST IS A TEST (04/12): factory/test-<x>.sh is the test of factory/<x>.sh, run as a check by
# scripts/fast.sh. Before this, the carrier walk counted scripts/fast.sh as USING it - and the runner every row
# goes through means the whole suite, so a one-script factory change ran 727 checks (release-tree-ready, 976 s).
# Both names are built at run time, like $unaccounted above: a test that SPELLS a path accounts for it, and
# this case would pass on its own text.
factory_test="factory/test-$(printf %s release-tree).sh"; factory_script="factory/$(printf %s release-tree).sh"
out="$(bash scripts/required-rows.sh --paths "$factory_test" 2>/dev/null)"; status=$?
[ "$status" = 0 ] || fail "--paths on a factory test exited $status, not 0 (a factory test is a test, not a runner input)"
grep -qx '[*]' <<< "$out" && fail "a factory test asked for the whole suite"
out="$(bash scripts/required-rows.sh --paths "$factory_script" 2>/dev/null)"; status=$?
[ "$status" = 0 ] || fail "--paths on a factory script whose test is a check exited $status, not 0"
ok
# THE BASE THAT CANNOT BE RESOLVED IS NAMED, NOT GUESSED: nothing is read, so nothing is proved.
bash scripts/required-rows.sh deadbeefdeadbeefdeadbeefdeadbeefdeadbeef > /dev/null 2> "$WORK/base.err"; status=$?
[ "$status" = 4 ] || fail "an unknown base exited $status, not 4"
grep -qF deadbeef "$WORK/base.err" || fail "the refusal did not name the base: $(cat "$WORK/base.err")"
ok
# THE DIFF MODE, ON A REAL REPOSITORY: the branch's own change since its merge base, working tree and
# untracked files included - a file the diff does not show is a requirement nothing checked.
fixture="$WORK/repo"
# The fixture's git must never be found ABOVE the fixture: a scratch root inside another repository (the queue's
# canonical checkout keeps its scratch under /home/<user>/wasm-agent, which is itself a git repository) answered the
# "no resolvable base" case from that parent repository once the fixture's HEAD was emptied (30/11, landing #159-#160).
export GIT_CEILING_DIRECTORIES="$WORK"
mkdir -p "$fixture/scripts/lib" "$fixture/docs" "$fixture/lua/core"
cp scripts/lib/fast-rows.sh "$fixture/scripts/lib/fast-rows.sh"
cp scripts/required-rows.sh "$fixture/scripts/required-rows.sh"
printf 'docs/a.md\n' > "$fixture/docs/a.md"
printf 'return {}\n' > "$fixture/lua/core/agent.lua"
(
  cd "$fixture" || exit 1
  git init -q -b main . && git config user.email t@t && git config user.name t
  git add -A && git commit -q -m base
  git checkout -q -b change/x
  printf 'docs/a.md, edited\n' > docs/a.md
) || fail "the git fixture could not be built"
( cd "$fixture" && bash scripts/required-rows.sh > "$WORK/diff.out" 2> "$WORK/diff.err" ); status=$?
[ "$status" = 0 ] || fail "a document-only change exited $status: $(cat "$WORK/diff.err")"
grep -q '^# required rows for 1 changed path(s) since' "$WORK/diff.out" || fail "the diff mode did not report the changed path: $(cat "$WORK/diff.out")"
grep -q 'no row is required' "$WORK/diff.out" || fail "a document-only change did not say that no row is required"
ok
# an UNTRACKED file changes the answer, and the answer says which path did it
( cd "$fixture" && printf 'new\n' > lua/core/unmapped.lua && bash scripts/required-rows.sh > "$WORK/diff2.out" 2> "$WORK/diff2.err" ); status=$?
[ "$status" = 3 ] || fail "an untracked, unaccounted file did not demand the whole suite (exit $status)"
[ "$(sed -n '$p' "$WORK/diff2.out")" = '*' ] || fail "the whole suite was not the answer: $(cat "$WORK/diff2.out")"
grep -qF lua/core/unmapped.lua "$WORK/diff2.err" || fail "the untracked path was not named: $(cat "$WORK/diff2.err")"
ok
# A DELETED PATH NOTHING LEFT NAMES reaches no row (Fable 01/12: #230's revert removed two scripts and the whole suite
# ran for them). A deletion is a fact of the diff: the path is in the base and not in the tree.
( cd "$fixture" && rm -f lua/core/unmapped.lua && git rm -q lua/core/agent.lua && bash scripts/required-rows.sh > "$WORK/del.out" 2> "$WORK/del.err" ); status=$?
[ "$status" = 0 ] || fail "a deletion nothing names demanded the whole suite (exit $status): $(cat "$WORK/del.err")"
grep -q 'lua/core/agent.lua: deleted, and nothing left in the tree names it' "$WORK/del.err" || fail "the deletion's answer did not say why: $(cat "$WORK/del.err")"
ok
# NO MAIN, NO GUESS: a tree where the base cannot be resolved exits 4 instead of narrowing to nothing.
printf '' > "$WORK/repo/.git/HEAD"
( cd "$fixture" && bash scripts/required-rows.sh > /dev/null 2> "$WORK/nobase.err" ); status=$?
[ "$status" = 4 ] || fail "a repository with no resolvable base exited $status, not 4: $(cat "$WORK/nobase.err")"
ok

# THE SENTINEL IS NOT THE NODE BINARY (Fable 01/12): every sentinel ship ran all 633 checks because rust/* demanded the
# whole suite, and the one row that reads sentinel source (test-seamless) was reached only by that accident. A change
# under rust/wa-sentinel/ requires the rows that NAME its files - test-seamless reads src/main.rs - and not the suite.
out=$(bash scripts/required-rows.sh --paths rust/wa-sentinel/src/main.rs 2>/dev/null); status=$?
[ "$status" = 0 ] || fail "a wa-sentinel change demanded the whole suite (exit $status): $out"
grep -qxF scripts/test-seamless.lua <<< "$out" || fail "a wa-sentinel/src/main.rs change did not reach the row that reads it (test-seamless.lua): $out"
ok
# ...while the node's own crates still demand everything (the rule's exception is the sentinel alone).
bash scripts/required-rows.sh --paths rust/wa-host/src/lib.rs >/dev/null 2>&1; status=$?
[ "$status" = 3 ] || fail "a node crate change (rust/wa-host) stopped demanding the whole suite (exit $status)"
ok
# REACH THROUGH CARRIERS (Fable 01/12, #236): a helper no row names is reached through the script that USES it, when a
# check runs that script - the queue's deploy-gate helper is imported by scripts/landing-queue.mjs, which a check
# runs. It was "no rule matches: the whole suite".
# The path is spelled in two parts so this file does not name it (a test that names a path reaches it directly).
helper="scripts/lib/deploy-""gate.mjs"
out=$(bash scripts/required-rows.sh --paths "$helper" 2>&1); status=$?
[ "$status" = 0 ] || fail "a helper a checked script uses still demanded the whole suite (exit $status): $out"
grep -q "$helper: check scripts/test-.* runs scripts/landing-queue.mjs, which uses $helper" <<< "$out" || fail "the carrier answer did not name its chain: $out"
ok
# ---------------------------------------------------------------------------------------------------
# THE RECORDED MAP AUDITS THE SELECTION (mission rows-record-their-inputs, item 1, Fable 02/12): the tree's own
# measurement (records/rows.tsv) may ADD a row the rules do not name - and print it by name - and may never
# remove one. Measured on main since #319: change/verify-install-needs-no-ss planned 0 rows while a row reads
# one of its files, so a change could land without the row that reads it.
#
# The fixtures below carry a '# generator' line on purpose: a record without one is UNUSABLE by design (only
# the recording run writes the file), and every row then reads everything.
record="$WORK/record.tsv"
# Exercise the real selector and reader against a small, independent history. Tiny records
# intentionally omit rows; on the full checkout each case otherwise re-discovers hundreds
# of candidates and prints an always-select explanation for every omitted row.
record_repo="$WORK/record-repo"
mkdir -p "$record_repo"/{scripts/lib,records,lua/core} || fail "could not create the record fixture"
cp scripts/required-rows.sh scripts/fast-path.exclude scripts/test-{product-version,seamless,auth-sessions}.lua "$record_repo/scripts/" || fail "could not copy the selector and rows"
cp scripts/lib/{fast-rows,recorded-readers}.sh "$record_repo/scripts/lib/" || fail "could not copy the selector libraries"
gen='# generator recorder/make-records.mjs'
row_file=scripts/test-seamless.lua
moved_input=lua/core/record-fixture.lua
printf 'return 1\n' > "$record_repo/$moved_input"
(
  cd "$record_repo" && git init -q -b main && git config user.email t@t && git config user.name t &&
    git add -A && git commit -qm base
) || fail "the record fixture base could not be built"
record_base=$(git -C "$record_repo" rev-parse HEAD) || fail "the record fixture has no base"
printf '\n-- changed since the record\n' >> "$record_repo/$row_file"
printf 'return 2\n' > "$record_repo/$moved_input"
printf '%s\n# tree %s\nscripts/test-product-version.lua\tdeadbeef\t%s\t\n' \
  "$gen" "$record_base" "$moved_input" > "$record_repo/records/rows.tsv"
git -C "$record_repo" add -A && git -C "$record_repo" commit -qm head || fail "the record fixture HEAD could not be built"
head_sha=$(git -C "$record_repo" rev-parse HEAD) || fail "the record fixture has no HEAD"
record_select() ( cd "$record_repo" && bash scripts/required-rows.sh --paths "$@" )
# 1. A ROW THE RULES DO NOT NAME, WHOSE RECORD READS THE CHANGED FILE, IS ADDED AND NAMED.
printf '%s\n# tree %s\n# schema 1\n' "$gen" "$head_sha" > "$record"
printf 'scripts/test-product-version.lua\tdeadbeef\tdocs/README.md\t\n' >> "$record"
out=$(WA_RECORDED_ROWS="$record" record_select docs/README.md 2> "$WORK/rec.err")
grep -qxF scripts/test-product-version.lua <<< "$out" || fail "a recorded reader of docs/README.md was not added to the selection"
grep -qF 'recorded reader added: scripts/test-product-version.lua (its record reads docs/README.md)' "$WORK/rec.err" \
  || fail "the added row was not named with what it reads: $(head -3 "$WORK/rec.err")"
ok
# 2. A DIRECTORY A ROW LISTED IS AN INPUT TOO: a changed path under it reaches that row (25 rows list skills/
#    on this tree, and a new file there changes their listing).
printf '%s\n# tree %s\n' "$gen" "$head_sha" > "$record"
printf 'scripts/test-product-version.lua\tdeadbeef\t\tdocs\n' >> "$record"
out=$(WA_RECORDED_ROWS="$record" record_select docs/README.md 2> "$WORK/rec.err")
grep -qxF scripts/test-product-version.lua <<< "$out" || fail "a row that LISTS docs/ was not added for a file under it"
grep -qF 'its record lists docs/' "$WORK/rec.err" || fail "the directory hit did not say it was a listing: $(head -3 "$WORK/rec.err")"
ok
# 3. A STALE RECORD (measured on an ancestor, not on this HEAD) IS NAMED AND STILL WIDENS.
printf '%s\n# tree %s\n' "$gen" "$record_base" > "$record"
printf 'scripts/test-product-version.lua\tdeadbeef\tdocs/README.md\t\n' >> "$record"
out=$(WA_RECORDED_ROWS="$record" record_select docs/README.md 2> "$WORK/rec.err")
grep -qF 'record STALE' "$WORK/rec.err" || fail "a record measured on an ancestor was not named stale: $(head -3 "$WORK/rec.err")"
grep -qxF scripts/test-product-version.lua <<< "$out" || fail "a stale record stopped widening"
ok
# 4. A RECORDED READER THE FAST PATH DOES NOT RUN IS NAMED, NOT SILENTLY DROPPED.
printf '%s\n# tree %s\n' "$gen" "$head_sha" > "$record"
printf 'scripts/test-auth-sessions.lua\tdeadbeef\tdocs/README.md\t\n' >> "$record"
out=$(WA_RECORDED_ROWS="$record" record_select docs/README.md 2> "$WORK/rec.err")
grep -qxF scripts/test-auth-sessions.lua <<< "$out" && fail "an excluded row was added to the selection"
grep -qF 'recorded reader NOT added: scripts/test-auth-sessions.lua' "$WORK/rec.err" \
  || fail "an excluded recorded reader was dropped without a name: $(head -3 "$WORK/rec.err")"
ok
# 5. THE RECORD CANNOT NARROW: a record that does not name the changed path leaves the rows named by the rules in the answer.
printf '%s\n# tree %s\n' "$gen" "$head_sha" > "$record"
printf 'scripts/test-product-version.lua\tdeadbeef\tdocs/README.md\t\n' >> "$record"
printf '%s\tdeadbeef\tdocs/other.md\t\n' "$row_file" >> "$record"
out=$(WA_RECORDED_ROWS="$record" record_select rust/wa-sentinel/src/main.rs 2>/dev/null)
grep -qxF scripts/test-seamless.lua <<< "$out" || fail "a record that does not mention the sentinel path removed test-seamless from the selection"
ok
# 6. A ROW FILE THAT CHANGED SINCE THE RECORDING READS EVERYTHING: the record describes the old text of that
#    row, so it says nothing about what the row reads now - it is named and selected whatever the diff is.
printf '%s\n# tree %s\n' "$gen" "$record_base" > "$record"
printf '%s\tdeadbeef\tdocs/other.md\t\n' "$row_file" >> "$record"
out=$(WA_RECORDED_ROWS="$record" record_select docs/README.md 2> "$WORK/rec.err")
grep -qF "$row_file (the record is older than this row file" "$WORK/rec.err" || fail "a row file changed since the recording was not named: $(head -3 "$WORK/rec.err")"
grep -qxF "$row_file" <<< "$out" || fail "a row file changed since the recording was not selected: $row_file"
ok
# 7. A RUNNABLE ROW THE RECORD HAS NO LINE FOR (added since the recording) IS SELECTED ALWAYS, and named.
printf '%s\n# tree %s\n' "$gen" "$head_sha" > "$record"
printf 'scripts/test-required-rows.lua\tdeadbeef\tdocs/README.md\t\n' >> "$record"
out=$(WA_RECORDED_ROWS="$record" record_select docs/README.md 2> "$WORK/rec.err")
grep -qF 'scripts/test-product-version.lua (no record line for this row' "$WORK/rec.err" || fail "an unrecorded row was not named: $(head -3 "$WORK/rec.err")"
grep -qxF scripts/test-product-version.lua <<< "$out" || fail "an unrecorded row was not selected always: test-product-version.lua"
ok
# 8. AN UNUSABLE RECORD MAKES EVERY ROW READ EVERYTHING, and says why: a tree this history does not contain, or
#    a file with no '# generator' line (the hand-edit case - only the recording run writes it).
printf '%s\n# tree 0000000000000000000000000000000000000000\n' "$gen" > "$record"
printf 'scripts/test-required-rows.lua\tdeadbeef\tdocs/README.md\t\n' >> "$record"
out=$(WA_RECORDED_ROWS="$record" record_select docs/README.md 2> "$WORK/rec.err")
grep -qF 'every row reads everything' "$WORK/rec.err" || fail "an unusable record did not make every row read everything: $(head -3 "$WORK/rec.err")"
grep -qF 'is not a commit here' "$WORK/rec.err" || fail "an unusable record did not say why: $(head -3 "$WORK/rec.err")"
grep -qxF scripts/test-product-version.lua <<< "$out" || fail "an unusable record did not select every row"
printf '# tree %s\n' "$head_sha" > "$record"
printf 'scripts/test-required-rows.lua\tdeadbeef\tdocs/README.md\t\n' >> "$record"
out=$(WA_RECORDED_ROWS="$record" record_select docs/README.md 2> "$WORK/rec.err")
grep -qF 'no "# generator" line' "$WORK/rec.err" || fail "a hand-written record (no generator line) was not named as unusable: $(head -3 "$WORK/rec.err")"
ok

# 9. FAIL CLOSED ON A SCRATCH THAT CANNOT BE MADE (amend 1): a selection that cannot consult a record which
#    exists is not a selection - the whole suite runs, named, not the rules' narrow answer.
TMPDIR=/nonexistent-for-the-record record_select docs/README.md > "$WORK/fc.out" 2> "$WORK/fc.err"; status=$?
[ "$status" = 3 ] || fail "a failing mktemp did not answer the whole suite (exit $status)"
[ "$(sed -n '$p' "$WORK/fc.out")" = '*' ] || fail "a failing mktemp did not print '*': $(cat "$WORK/fc.out")"
grep -qF 'mktemp failed' "$WORK/fc.err" || fail "a failing mktemp did not say why: $(cat "$WORK/fc.err")"
ok
# 10. FAIL CLOSED WHEN THE RECORD IS ABSENT HERE BUT PRESENT ON MAIN (amend 1): print '# no record: rules only'
#     and answer the whole suite - a tree that cannot see the map proves nothing by narrowing.
WA_RECORDED_ROWS=/nonexistent/rows.tsv record_select docs/README.md > "$WORK/fc2.out" 2> "$WORK/fc2.err"; status=$?
[ "$status" = 3 ] || fail "an absent record on a tree whose HEAD has one did not answer the whole suite (exit $status)"
[ "$(sed -n '$p' "$WORK/fc2.out")" = '*' ] || fail "an absent record did not print '*': $(cat "$WORK/fc2.out")"
grep -qF '# no record: rules only' "$WORK/fc2.err" || fail "an absent record was not named: $(cat "$WORK/fc2.err")"
ok
# 11. THE RECORD IS AN INPUT OF EVERY SELECTION (amend 2): a diff that changes the record or its reader cannot be
#     judged by that record, so the whole suite runs, by name - which is also what makes a hand edit of an input
#     list impossible to land without proving everything.
for owner in records/rows.tsv scripts/lib/recorded-readers.sh; do
  record_select "$owner" > "$WORK/own.out" 2> "$WORK/own.err"; status=$?
  [ "$status" = 3 ] || fail "a diff touching $owner did not answer the whole suite (exit $status)"
  [ "$(sed -n '$p' "$WORK/own.out")" = '*' ] || fail "a diff touching $owner did not print '*': $(cat "$WORK/own.out")"
  grep -qF "$owner" "$WORK/own.err" || fail "a diff touching $owner did not name it: $(cat "$WORK/own.err")"
done
ok
# 12. A STALE INPUT SET (amends 3 and 4): a file A that gained a require of a new file B is the case - the diff
#     touches only B, the record cannot know B, and the row that reads A may now read B, so it is selected.
# Use the tracked record: the row itself is unchanged and has a record line, so
# only the moved input can select it for the unknown document path.
row_with_input=scripts/test-product-version.lua
cp "$record_repo/records/rows.tsv" "$record" || fail "could not copy the stale-input record"
out=$(WA_RECORDED_ROWS="$record" record_select docs/README.md 2> "$WORK/rec.err")
grep -qxF "$row_with_input" <<< "$out" || fail "a row whose recorded input ($moved_input) changed since the record was not selected for an unknown path: $row_with_input"
grep -qF 'whose recorded inputs moved since the record' "$WORK/rec.err" || fail "the stale-input selection was not named with its reason: $(head -5 "$WORK/rec.err")"
grep -qF 'docs/README.md' "$WORK/rec.err" || fail "the unknown path was not named: $(head -5 "$WORK/rec.err")"
ok

echo "required rows ok ($checks checks, $rules rules in the map)"
