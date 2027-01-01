#!/usr/bin/env bash
# THE SHIP CHECK: what a landing runs before it moves main (five-lanes step 1, 30/11; Victor's rule "a landing runs
# NO gate; the gate runs only at release"). The landing queue runs this by default and refuses any other check
# command on a ship. The full suite runs beside the train (main-health), never in front of it.
#
#   1. WHICH: the Lua rows the diff requires (scripts/required-rows.sh, with the never-dropped core rows) and the
#      checks it can reach (scripts/lib/ship-select.mjs). An unaccounted change, or a diff that cannot be read,
#      runs everything - never less than the rule can prove.
#   2. RUN them on this tree with scripts/fast.sh. A row red in the pool and green alone is FLAKY there already
#      (counted as passed, its first log kept).
#   3. A row still red is RE-RUN ON MAIN (a detached worktree of the base). Red there too = a failure main already
#      has: reported and recorded (<git dir>/wa-factory/items.tsv), never charged to this branch. Green on main
#      and red here = the branch's: exit 1, each named on a "FAIL <name>" line.
#
# Exit: 0 ship it; 1 a failure this branch adds; 3 the machine could not run the checks (the queue retries).
# Env: WA_SHIP_BASE (default origin/main) - what "main" means (where a red name is re-run to see if it is main's own).
#      WA_SHIP_DIFF_BASE (default WA_SHIP_BASE) - what "the diff" is measured from. The queue sets it to a tree this
#      branch was already PROVEN on (off the lease, scripts/landing-queue.mjs), so a retest after main moved selects
#      only what moved upstream since that proof, not the whole branch again.
#      WA_SHIP_PHASES - a file this run writes its phase seconds to (json), so the queue's phases row is not "rest".
#      WA_SHIP_FAILED - a file each CHARGED name is appended to ("section<TAB>name"): the queue splits a red train by it.
#      WA_SHIP_RESULT - a file the caller names: this run's own fast result json (scripts/fast-result.mjs) is copied
#                       there before the temp dir goes, because that file is where the seconds of the checks and the
#                       seconds of the Lua rows are told apart (mission every-proof-leaves-a-record, job 1).
#                       A ledger-enabled primary run also saves WA_SHIP_RESULT.ledger.jsonl,
#                       bound to the exact result and WA_LEDGER_SHADOW_PROOF_ID (default: per-run ID).
# --plan: say what this run WOULD run ("plan full" or "plan narrow <n> row(s)") and exit 0, running nothing.
# --handoff [--ref <branch>] - THE WORKER'S OWN CHECK (EVOLUTION-PLAN section 4, FACTORY-PLAN P3). A worker's own
#      check is SECONDS, and it is not a proof: the files the branch changed PARSE (scripts/parse-check.mjs, the one list
#      of parsers), the branch merges CLEANLY onto the base (git merge-tree: no worktree, no checkout), and the rows its
#      diff reaches run on MAIN'S BINARY (scripts/lib/main-build.sh keeps one build per main commit; a tree with no
#      binary of its own has no cargo to pay). No contract checks, never the whole suite: a diff the rules cannot
#      account for is the LANE's to run, and this says so by name (exit 3) instead of spending a worker's minutes on it.
#      Exit: 0 the hand-off is clean; 1 this branch's own file or row is red; 3 it could not be judged (machine, no
#      parser, the whole suite). The merged tree is still proven once, by the lane.

set -uo pipefail
cd "$(dirname "$0")/.." || exit 2
base=${WA_SHIP_BASE:-origin/main}
diff_base=${WA_SHIP_DIFF_BASE:-$base}
plan_only=0; handoff=0; ref=""
while [ $# -gt 0 ]; do
  case "$1" in
    --plan) plan_only=1 ;;
    --handoff) handoff=1 ;;
    --ref) shift; ref="${1:-}" ;;
    --ref=*) ref="${1#--ref=}" ;;
    *) echo "ship-check: unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done
phase_t=$(date +%s); phases_json=""
phase() { local now; now=$(date +%s); phases_json="$phases_json${phases_json:+,}\"$1\":$((now - phase_t))"; phase_t=$now
  [ -n "${WA_SHIP_PHASES:-}" ] && printf '{%s}\n' "$phases_json" > "$WA_SHIP_PHASES"; true; }
work=$(mktemp -d "${TMPDIR:-/tmp}/ship-check-XXXXXX")
cleanup() { rm -rf "$work"; }
trap cleanup EXIT
say() { printf 'ship-check: %s\n' "$*"; }
# THE REASON, NOT ONLY THE NAME (amendment 02/12 15:42Z): a row that fails on both trees with a DIFFERENT first line
# is not the same failure, so it is not "already red on main". scripts/fast-result.mjs records first_error per check;
# these two readers are what the attribution compares.
failing_lines() { # <result.json> -> section<TAB>name<TAB>first_error per failing row
  node -e '
    const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    for (const c of r.checks || []) if (c.status === "fail") console.log([c.section, c.name, String(c.first_error || "").replace(/\t/g, " ").slice(0, 240)].join("\t"));
  ' "$1" 2>/dev/null || true
}
first_failing_line() { # <lines file> <section> <name> -> that row's first failing line, empty when it did not fail
  awk -F'\t' -v sect="$2" -v want="$3" '$1 == sect && $2 == want { print $3; exit }' "$1" 2>/dev/null
}
. "$(dirname -- "$0")/lib/main-red-attribution.sh"
. "$(dirname -- "$0")/lib/base-verdict.sh"
items="$(git rev-parse --path-format=absolute --git-common-dir)/wa-factory"; mkdir -p "$items"
started=$(date +%s)

# THE ENGINE SWITCH IS A TRACKED FILE (09/12): factory/engine-selects holds 0 or 1, read from the tree this run
# proves. A proof (wa factory land) and a landing (wa-land-lane.service) run in two environments, so the switch
# cannot be an environment flip; turning the engine on is a reviewed landing of this file, and off is its revert.
# An explicit WA_ENGINE_SELECTS still wins, for a measurement.
engine_selects=${WA_ENGINE_SELECTS:-}
unset WA_ENGINE_SELECTS WA_FAST_ENGINE_SELECTS WA_FAST_BASE
# An outer confirmation is not a request to drop core rows or narrow a full fallback.
unset WA_FAST_ALONE WA_FAST_ROWS WA_FAST_CHECKS WA_FAST_CHECK_SELECTION
if [ -z "$engine_selects" ] && [ "$(tr -d '[:space:]' < factory/engine-selects 2>/dev/null)" = 1 ]; then
  engine_selects=1; say "engine selects (factory/engine-selects = 1)"
fi
full=0
# Resolve a moving ref once. Only checks use Rust projected onto Lua; required rows
# must see the same raw diff as fast.sh, even with the engine off (crate => full).
if diff_base=$(git rev-parse --verify -q --end-of-options "$diff_base^{commit}"); then
  say "dependency selection: base $diff_base, engine ${engine_selects:-0}"
  node scripts/lib/rust-reach.mjs --base "$diff_base" > "$work/paths" 2> "$work/reach.err"; rrc=$?
  [ -s "$work/reach.err" ] && sed 's/^/  /' "$work/reach.err" | head -20
else
  rrc=4; say "unreadable diff base"
fi
if [ "$rrc" = 0 ]; then
  mapfile -t paths < "$work/paths"
  WA_ENGINE_SELECTS="$engine_selects" bash scripts/required-rows.sh "$diff_base" > "$work/required" 2> "$work/required.err"; rc=$?
else
  rc=3; printf '*\n' > "$work/required"
fi
case $rc in
  0) grep -v '^#' "$work/required" | grep -vx '\*' > "$work/rows" || true
     # UNDER THE ENGINE THE ANSWER ALSO NAMES CHECKS (09/12): fast.sh takes only Lua rows as rows (fast_narrow:unknown_row
     # refused the first switched proof), so the checks stay for ship-select.mjs, which reads $work/required itself.
     if [ "$engine_selects" = 1 ]; then grep -E '^(scripts/test-[^/]+\.lua|none)$' "$work/rows" > "$work/rows.lua" || true; mv "$work/rows.lua" "$work/rows"; fi ;;
  3) full=1; say "an unaccounted change: every row and check runs ($(grep -v '^#' "$work/required" | head -1))"
     # Each path that made it the whole suite, recorded (the queue's status counts them: the goal is 0).
     grep -h '^# WHOLE SUITE: ' "$work/required" "$work/required.err" 2>/dev/null | sed 's/^# WHOLE SUITE: \([^:]*\):.*/\1/' | sort -u \
       | while IFS= read -r p; do printf '%s\t%s\n' "$(date -u +%s)" "$p"; done >> "$items/unaccounted.tsv" ;;
  *) full=1; say "required-rows exit $rc ($(head -1 "$work/required.err")): every row and check runs" ;;
esac
# Every fast.sh here runs under the no-progress watchdog (scripts/no-progress-watchdog.sh, WA_STALL_S): a run whose
# output stops for that long is stopped by process group and names where (30/11: a full run sat 50 min unseen).
# Resolved from THIS tree: the base tree is main's, which may not have the script yet.
wd="$(pwd)/scripts/no-progress-watchdog.sh"
if [ "$full" = 0 ] && ! WA_ENGINE_SELECTS="$engine_selects" node scripts/lib/ship-select.mjs --fast scripts/fast.sh --required "$work/required" --paths "${paths[@]}" \
    > "$work/checks" 2> "$work/select.err"; then
  full=1; say "ship-select failed ($(tail -1 "$work/select.err")): every check runs"
fi
if [ "$plan_only" = 1 ]; then
  if [ "$full" = 1 ]; then echo "plan full"; else echo "plan narrow $(grep -cvx none "$work/rows" 2>/dev/null | tr -d ' ') row(s)"; fi
  exit 0
fi
# The runner independently checks the request against the same diff. Its selector consumes
# these inputs before rows start; never export the engine switch to fixtures.
run_narrow() {
  WA_FAST_BASE="$diff_base" WA_FAST_ENGINE_SELECTS="$engine_selects" \
    WA_FAST_STOP=first-red WA_FAST_ROWS="$work/rows" WA_FAST_CHECKS="$work/checks" WA_FAST_RESULT="$work/here.json" \
    env -u WA_ENGINE_SELECTS bash "$wd" --name ship-check -- bash scripts/fast.sh
}
if [ "$handoff" = 1 ]; then
  handoff_started=$(date +%s)
  ref=${ref:-HEAD}
  # 1. PARSE FIRST (prove-request-parses-first): a changed file that does not load is not a red row - it is nothing to
  #    run, and seconds of parsing save a proof.
  node scripts/parse-check.mjs --ref "$ref" --base "$base" > "$work/parse.out" 2>&1; prc=$?
  if [ "$prc" != 0 ]; then
    sed -n '1,12p' "$work/parse.out" | sed 's/^/handoff:   /'
    case $prc in
      1) if grep -q 'does_not_parse:' "$work/parse.out" 2>/dev/null; then
           say "handoff: does_not_parse: $(grep -c 'does_not_parse:' "$work/parse.out" | tr -d ' ') file(s) $ref changed do not load; commit a tree that parses, then hand off"; exit 1
         fi
         # EXIT 1 WITH NO does_not_parse LINE IS THE PARSER FAILING, NOT A FILE (the rule every check here keeps: a
         # tool that could not answer is unknown, and unknown is never a red file).
         say "handoff: not_judged: parse-check exited 1 without naming a file that does not parse (the parser itself failed); nothing was judged"; exit 3 ;;
      *) say "handoff: not_judged: parse-check exit $prc (no parser on this node for a language the branch changed, or the base did not resolve); nothing was run"; exit 3 ;;
    esac
  fi
  # 2. A CLEAN MERGE ONTO THE BASE, computed with no worktree and no checkout (the queue's own question).
  merge_out=$(git merge-tree --write-tree "$base" "$ref" 2>&1); mrc=$?
  if [ "$mrc" != 0 ]; then
    printf '%s\n' "$merge_out" | sed -n '2,6p' | sed 's/^/handoff:   /'
    say "handoff: merge_conflict: $ref does not merge cleanly onto $base (the queue never resolves a conflict); nothing was run"
    exit 1
  fi
  # 3. THE ROWS THIS DIFF REACHES, on main's binary. The selection above is the ship's own, so a worker and the lane
  #    agree on what the change touches; what changes is the tree it runs on and what it refuses to run.
  if [ "$full" = 1 ]; then
    say "handoff: whole_suite: this diff reaches every row and check (an unaccounted path, an unreadable diff, or the lockfile) - that is the LANE's run, not a worker's. Commit, push and hand off (wa factory land $ref); nothing was run here"
    exit 3
  fi
  [ -s "$work/rows" ] || echo none > "$work/rows"
  say "handoff: $(grep -cvx none "$work/rows") Lua row(s) + core rows, $(head -1 "$work/select.err" | sed 's/^ship-select: //'), on this tree's binary"
  run_narrow; code=$?
  handoff_secs=$(( $(date +%s) - handoff_started ))
  if [ "$code" = 0 ]; then
    say "handoff ok in ${handoff_secs}s: the change parses, merges onto $base, and its $(grep -cvx none "$work/rows") Lua row(s) passed; the lane proves the merged tree once - hand off now"
    exit 0
  fi
  say "handoff red in ${handoff_secs}s (exit $code): the rows above are this branch's own failures; fix them, commit, then hand off"
  exit $code
fi
# Request comparisons for this primary attempt only. The queue reuses result
# paths on retries, so give even two attempts at the same tree distinct IDs.
if [ -n "${WA_SHIP_RESULT:-}" ]; then
  export WA_LEDGER_SHADOW_PROOF_ID="${WA_LEDGER_SHADOW_PROOF_ID:-${work##*/}}"
fi
phase select
# A NARROW PLAN NEVER WAITS ON THE SUITE LOCK (Fable 01/12; scripts/factory-locks.tsv suite: whole-suite runs only).
# Two workers' narrow ship-checks sat 15 min in 'flock -o ~/Work/missions/.suite.lock' behind health's whole suite.
# flock -o does not pass its fd down, so the wrapper is found on this run's ancestor chain.
if [ "$full" = 0 ]; then
  a=$PPID
  while [ -n "$a" ] && [ "$a" -gt 1 ] 2>/dev/null; do
    # A ROW OF A WHOLE-SUITE RUN IS NOT A NARROW RUN UNDER THE LOCK (measured 01/12: health's own suite, under the real
    # suite lock, ran test-factory-locks, whose fixture narrow plan walked up past fast.sh to health's flock and was
    # refused - a red on main from the guard itself). The walk stops at the first whole-suite runner: a lock above it
    # is that run's.
    case "$(tr '\0' ' ' < "/proc/$a/cmdline" 2>/dev/null)" in *scripts/fast.sh*) break ;; esac
    # The process itself must BE flock (comm), holding the suite lock file - not any command line that mentions one.
    [ "$(cat "/proc/$a/comm" 2>/dev/null)" = flock ] && case "$(tr '\0' ' ' < "/proc/$a/cmdline" 2>/dev/null)" in
      *"${WA_SUITE_LOCK:-.suite.lock}"*|*/.suite.lock*)
        say "refused(narrow_under_suite_lock): a narrow plan does not take the suite lock - it is for whole-suite runs only. Run bash scripts/ship-check.sh without flock."
        exit 2 ;;
    esac
    a=$(awk '{print $4}' "/proc/$a/stat" 2>/dev/null)
  done
fi
if [ "$full" = 0 ]; then
  [ -s "$work/rows" ] || echo none > "$work/rows"
  say "$(grep -cvx none "$work/rows" | tr -d ' ') Lua row(s) + core rows, $(head -1 "$work/select.err" | sed 's/^ship-select: //')"
  # STOP AT THE FIRST RED (plan step 5): the proof is for a landing, so the first red ends the batch and the rows behind
  # it are recorded as not-run. Health and a full run keep WA_FAST_STOP unset and judge everything.
  run_narrow; code=$?
elif [ "${WA_SHIP_CHECKS_AFTER_LANDING:-1}" = 1 ] && core_checks=$( . scripts/lib/fast-rows.sh 2>/dev/null && wa_fast_core_checks 2>/dev/null ) && [ -n "$core_checks" ]; then
  # CONTRACT CHECKS RUN AFTER LANDING (golden path 12/12): a whole-suite proof still runs EVERY Lua row and the core
  # checks, but the ~240 contract checks (1040 s wall on a 4-core box, 17 min on the node) run once per main commit in
  # main-health beside the train, whose real red is reverted. They were the biggest cost of a whole-suite proof and
  # most of its noise refusals. WA_SHIP_CHECKS_AFTER_LANDING=0 runs them here again.
  printf '%s\n' "$core_checks" > "$work/checks"
  # ...EXCEPT THE CHECKS THAT DRIVE THE BINARY, WHEN THE BINARY CHANGED (14/12): a compiled change is a whole-suite path
  # (no derived row list), and the checks that start wa are the only proof of what it draws and answers before main.
  # A diff that cannot be read counts as compiled. WA_SHIP_BINARY_CHECKS=0 leaves them to main-health as before.
  binary_extra=''
  if [ "${WA_SHIP_BINARY_CHECKS:-1}" = 1 ]; then
    # The diff as git has it, not $paths: rust-reach replaces a node crate by the Lua it reaches.
    compiled=0; mapfile -t raw_paths < <(git diff --name-only "$diff_base" 2>/dev/null)
    if [ "${#raw_paths[@]}" -eq 0 ] || ! . scripts/lib/node-binaries.sh 2>/dev/null || ! command -v wa_compiled_input >/dev/null 2>&1; then compiled=1
    else for p in "${raw_paths[@]}"; do wa_compiled_input "$p" && { compiled=1; break; }; done; fi
    if [ "$compiled" = 1 ]; then
      binary_extra=$( . scripts/lib/fast-rows.sh 2>/dev/null && wa_fast_binary_checks 2>/dev/null )
      [ -n "$binary_extra" ] && printf '%s\n' "$binary_extra" >> "$work/checks" && sort -u -o "$work/checks" "$work/checks"
    fi
  fi
  say "every Lua row + $(grep -c . "$work/checks") check(s) (core${binary_extra:+ + the ones that drive the changed binary}); the other contract checks run after landing, in main-health"
  WA_FAST_STOP=first-red WA_FAST_CHECKS="$work/checks" WA_FAST_RESULT="$work/here.json" bash "$wd" --name ship-check -- bash scripts/fast.sh; code=$?
else
  WA_FAST_STOP=first-red WA_FAST_RESULT="$work/here.json" bash "$wd" --name ship-check -- bash scripts/fast.sh; code=$?
fi
# THE RUN'S OWN RESULT, KEPT FOR THE CALLER (mission every-proof-leaves-a-record, job 1): the proof's record is the
# only place the checks' seconds and the Lua rows' can be compared, and neither a kept log nor a phase second has it.
unset WA_LEDGER_SHADOW_PROOF_ID
if [ -n "${WA_SHIP_RESULT:-}" ] && cp -f "$work/here.json" "$WA_SHIP_RESULT" 2>/dev/null; then
  # Keep fast-result's exact bytes, binding and private file mode. A ledger
  # diagnostic never decides a ship verdict, including when it cannot be saved.
  if [ -f "$work/here.json.ledger.jsonl" ]; then
    mv -fT "$work/here.json.ledger.jsonl" "$WA_SHIP_RESULT.ledger.jsonl" 2>/dev/null ||
      say 'ledger comparisons could not be saved'
  fi
fi
phase run
if [ "$code" = 0 ]; then say "green in $(( $(date +%s) - started ))s"; exit 0; fi
if [ "$code" = 3 ]; then say "the machine could not run the checks (exit 3)"; exit 3; fi
if [ "$code" = 124 ]; then say "fast.sh made no progress for ${WA_STALL_S:-900} s - no output, no CPU, no lock wait - and was stopped (see the STALLED line)"; echo "SHIP-FAIL stalled (no progress; the STALLED line above names where)"; exit 1; fi

# The names that failed here, by section - and WHY, because the reason is half of the comparison now.
failing_lines "$work/here.json" > "$work/here.lines"
cut -f1,2 "$work/here.lines" > "$work/failed" 2>/dev/null || : > "$work/failed"
if [ ! -s "$work/failed" ]; then
  say "fast.sh exited $code and named no failing row: the failure is the runner's own contract, charged to this branch"
  echo "SHIP-FAIL fast.sh (exit $code, no failing row named)"
  exit 1
fi
awk -F'\t' '$1=="lua"{print $2}' "$work/failed" > "$work/failed.rows"
# No Lua row failed: say so ("none", scripts/lib/fast-rows.sh). An EMPTY request is refused and runs nothing (30/11).
[ -s "$work/failed.rows" ] || echo none > "$work/failed.rows"
awk -F'\t' '$1=="checks"{print $2}' "$work/failed" > "$work/failed.checks"
awk -F'\t' '$1!="lua" && $1!="checks"{print $2}' "$work/failed" > "$work/failed.other"
# A SECTION THAT CANNOT BE RE-RUN BY NAME GETS ONE SECOND OPINION BEFORE IT IS CHARGED (11/12). Fable 01/12 (#236)
# charged at once because re-running a crate's cargo tests cost a 1200 s base comparison and still charged. That is not
# the only second opinion available: the crate's own tests can be re-run HERE, alone, on the tree that just built them,
# which is the rule the health loop already applies to a Lua row. Three reds today were exactly this - a lock-race row
# under two proofs, a ship-check assertion that a component is not the node binary, and a tampered-artifact test whose
# neighbour had overwritten the file - each passing alone, each charging a branch ~800 s of re-prove.
# Only a `rust <crate>` section is re-run this way: it names a crate, and cargo is warm here. Anything else is charged.
# flaky is set before the second opinion, which is the first to add to it (13/12: under set -u, a crate that passed
# alone hit "flaky: unbound variable" at the line below and the proof came back RED with no failing name).
flaky=""
if [ -s "$work/failed.other" ]; then
  # THE SECOND OPINION LIVES IN ONE PLACE, WITH ITS OWN JUDGE (scripts/test-second-opinion.sh).
  . scripts/lib/second-opinion.sh
  : > "$work/charged.other"
  while IFS= read -r other; do
    [ -n "$other" ] || continue
    say "second opinion: $other cannot be re-run by name, so its crate is re-run alone (scripts/lib/second-opinion.sh)"
    if WA_SECOND_OPINION_WHY="$work/second-opinion.why" ship_second_opinion "$other"; then
      say "charged: $other failed again alone ($(cat "$work/second-opinion.why" 2>/dev/null | cut -c1-140))"
    else
      flaky="$flaky $other"
      # THE RECORD, in the same shape the row path writes: flaky is a debt with an owner, never an excuse.
      printf '%s\tflaky\t%s\tgreen alone on a second run here\t%s\n' \
        "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$other" "${WA_SHIP_FAILED:-}" >> "$items/items.tsv" 2>/dev/null || true
      say "flaky, not charged: $other (green alone on a second run; recorded in $items/items.tsv)"
      continue
    fi
    echo "$other" >> "$work/charged.other"
  done < "$work/failed.other"
  if [ -s "$work/charged.other" ]; then
    while IFS= read -r other; do [ -n "$other" ] && echo "SHIP-FAIL $other (failed here and again alone: charged)"; done < "$work/charged.other"
  # The charged names as a record, for the queue (a red train is split by what each name reads).
    [ -n "${WA_SHIP_FAILED:-}" ] && awk -F'\t' '$1!="lua" && $1!="checks"' "$work/failed" >> "$WA_SHIP_FAILED"
    say "$(grep -c . "$work/charged.other") failure(s) this branch adds in sections that cannot be re-run by name ($(( $(date +%s) - started ))s)"
    phase charged; exit 1
  fi
  say "no section charged: every failure was green on a second run ($(date -u +%H:%M:%SZ))"
fi
say "$(wc -l < "$work/failed" | tr -d ' ') failing name(s) here; asking who says they are main's own"

# Main, for exactly those names. Crate/other sections are not re-runnable by name: charged here.
basecommit=$(git rev-parse "$base") || { say "cannot resolve $base"; exit 1; }
base_short=$(git rev-parse --short "$basecommit")
# HEALTH ANSWERS FIRST (amendment 02/12 15:31Z, and it is the most serious defect we have had). MEASURED, the union's
# prove (0bb467b5d + main e0fcfb45): the branch ADDED scripts/lib/recorded-readers.sh, the check fast-rows was red on
# it, this leg re-ran that row on a base tree of its own, the re-run also said red - and the ship filed it "already red
# on main, not this branch's", so the proof said GREEN for a RED branch. Health's own result for that commit
# (fast-result-e0fcfb454ef2.json) says fast-rows = pass. A re-run is a second opinion, and a second opinion in another
# environment is not a fact about main.
#
# So: when health has a real verdict for the base sha, THAT verdict is the answer and nothing is re-run. One question,
# one owner (scripts/lib/base-verdict.sh is the reader, and the one place a later owner changes).
health_says=0
# The charges made BELOW the base question (a different reason on the same name) are counted here, with the ones the
# confirmation stage makes, so the exit status is one number however a row was charged.
new=0
have_health=$(wa_base_has_verdict "$basecommit" && echo yes || echo no)
: > "$work/base.failed"
# ONE STABLE BASE TREE, reused under a lock (30/11): a new worktree path per run is a new cargo target dir, and the
# measured confirmation of one red row cost 650 s + 1000 s of COLD builds of main. Warm, it is a row's own time.
# A LOW RUN HAS ITS OWN BASE TREE (01/12: a keystone's door proof waited 13 min on this lock behind a worker's
# 38-min base run). scripts/lib/low-priority.sh names ship-base-background; the lease holder keeps ship-base.
# AND A TREE PER PROOF SLOT (amendment 01/12 16:00Z: an off-lease ship-check waited 40+ min on ship-base-background
# while another slot's confirmation held it): the queue names ship-base-offlease-<slot>, ship-base-door-<slot> and
# ship-base-work (scripts/landing-queue.mjs), so two proofs never queue on one another about main.
base_name="${WA_SHIP_BASE_NAME:-ship-base}"
base_tree="$items/$base_name"
# NO LOCK, NO TREE WHEN HEALTH ANSWERS (amendment 02/12 15:31Z): nothing is re-run, so nothing waits on the base lock.
if [ "$have_health" = yes ]; then
  health_says=1
  say "health has graded $base_short ($(wa_base_source "$basecommit")): its verdict says which of these rows are main's own, and no base re-run happens"
else
  say "no health verdict for $base_short: re-running them on $base in a clean tree of that commit, and nothing else"
  exec 8>"$items/$base_name.lock"; flock 8
  if git -C "$base_tree" rev-parse --git-dir >/dev/null 2>&1; then
      # -fdx, NOT -fd (amendment 02/12 15:42Z, step 0's 3.2): ignored files survive -qfd and the tree is reused, so a
    # base tree is only as clean as the last mover left it. The build directory is NOT in the tree (CARGO_TARGET_DIR
    # below), so cleaning it costs no rebuild.
    git -C "$base_tree" checkout -q --detach --force "$basecommit" 2>/dev/null && git -C "$base_tree" clean -qfdx 2>/dev/null \
      || { say "cannot move $base_tree to $base"; exit 1; }
  else
    rm -rf "$base_tree"; git worktree prune 2>/dev/null
    git worktree add --detach -q "$base_tree" "$basecommit" 2>/dev/null || { say "cannot make a worktree of $base"; exit 1; }
  fi
  # THE BASE TREE IS THE BASE COMMIT AND NOTHING ELSE (amendment 02/12 15:31Z (a)): a re-run that can see the branch's
  # tree answers a different question, and its answer was, measured, the wrong one. Read back before the run.
  base_tree_ok() {
    local head dirt
    head=$(git -C "$base_tree" rev-parse HEAD 2>/dev/null)
    dirt=$(git -C "$base_tree" status --porcelain --untracked-files=normal 2>/dev/null | head -1)
    [ "$head" = "$basecommit" ] && [ -z "$dirt" ]
  }
  if ! base_tree_ok; then
    say "the base tree $base_tree does not read back as $base_short and clean (here: $(git -C "$base_tree" rev-parse --short HEAD 2>/dev/null || echo unreadable)); a re-run there says nothing about this branch"
    exit 3
  fi
  # ALONE (WA_FAST_ALONE=1, scripts/lib/fast-rows.sh): one question about named rows - not the 32 core rows again.
  # AND IN ITS OWN ENVIRONMENT (env -u): the base run must not inherit one variable that names another tree or home -
  # WASM_AGENT_LUA_ROOT is how a row reaches a tree that is not the one it is running in, which is the defect itself.
  # IN THE SAME MODE THE BRANCH RAN IN (amendment 02/12 15:42Z, step 0's 2b-i/ii): NOT ALONE. WA_FAST_ALONE=1 makes
  # the runner skip the core rows, and a row that asserts what the runner normally ADDS (fast-rows, land-rows, ...)
  # then fails on EVERY commit - measured: the union's base re-run said "the row-environment probe is not first"
  # while health's normal run of that commit was green. A row red on the base only because of the mode is not main's.
  # AND WITH ITS OWN BUILD DIRECTORY (step 0's 3.4): a CARGO_TARGET_DIR inherited from the caller is ONE directory for
  # both trees, so the base verdict could be graded by the branch's binary. Its own dir stays warm across runs.
  ( cd "$base_tree" && env -u WA_BIN -u WA_FAST_ALONE -u WASM_AGENT_LUA_ROOT -u WASM_AGENT_HOME -u WASM_AGENT_DB -u WA_COMPONENTS_DIR -u WA_FAST_REAL_STATE \
      CARGO_TARGET_DIR="$items/$base_name.target" \
      WA_FAST_ROWS="$work/failed.rows" WA_FAST_CHECKS="$work/failed.checks" WA_FAST_RESULT="$work/base.json" \
      bash "$wd" --name ship-check-base -- bash scripts/fast.sh ) > "$work/base.log" 2>&1
  if ! base_tree_ok; then
    say "the base tree moved under the re-run ($(git -C "$base_tree" rev-parse --short HEAD 2>/dev/null || echo unreadable)); its answer is not about $base_short and nothing is judged from it"
    exit 3
  fi
fi
if [ "$health_says" = 0 ] && [ -f "$work/base.json" ]; then
  failing_lines "$work/base.json" > "$work/base.lines"
  cut -f1,2 "$work/base.lines" > "$work/base.failed" 2>/dev/null || : > "$work/base.failed"
fi
phase main

# CONFIRMED, NOT GUESSED (30/11, #181): one green run on main does not make a red row the branch's - this machine's
# load-sensitive rows (esc-stops-pty: "120 ms per unit of load") and known-unstable ones (codemode-seam-bytes was in
# main's own baseline that morning) go red and green by turn. A name red here and green on main is re-run ONCE
# MORE on each tree, alone: charged only when it is red every time here and green every time on main. Anything
# mixed is FLAKY - recorded as a factory item, never a refusal.
#
# HEALTH OWNS "RED ON MAIN"; THIS LEG ONLY READS IT (mission prove-environment-sees-what-health-sees, 02/12).
# MEASURED on 73f94e74: this loop wrote 15 names to items.tsv as main's own while main-health's own run of that
# commit was red on 6 rows and agreed on ONE of them - so 14 rows green in health were filed as main's red, and a
# landing would have waved them through. A name that health's record for the SAME commit calls green is not main's
# red: the two environments differ, and this says so by name instead of excusing the row. A record about another
# commit, or no record at all, is `unknown` and this keeps its old behaviour (unknown is not yes).
health_json=$(wa_health_record_path)
# The plan this ship already made: a row in it is a row the diff REACHED, which is what "the branch's own" means. A
# whole-suite plan writes no list, and then the changed paths answer instead (scripts/lib/main-red-attribution.sh:
# wa_row_is_own).
plan_rows=$work/rows; [ -f "$plan_rows" ] || plan_rows=''
plan_checks=$work/checks; [ -f "$plan_checks" ] || plan_checks=''
shared=""; suspects=""; differs_file="$work/differs"; : > "$differs_file"
while IFS="$(printf '\t')" read -r section name; do
  [ -n "$name" ] || continue
  key="$(printf '%s\t%s' "$section" "$name")"
  if [ "$health_says" = 1 ]; then
    # HEALTH'S VERDICT IS THE ANSWER (amendment 02/12 15:31Z (b) and (c)): red in health on the base sha -> main's own,
    # exactly as before; anything else - green, or a row health never ran - is NOT main's red, so a prove that sees it
    # red is looking at the branch (or at its own environment) and this leg says so instead of excusing the row.
    case "$(wa_base_verdict "$basecommit" "$name")" in
      red)
        shared="$shared $name"
        # WHO SAID SO IS KEPT WITH THE ROW (step 0's 3.12: the base's own words were printed and deleted with $work).
        printf '%s\tmain-red\t%s\t%s\t%s\n' "$(date -u +%s)" "$name" "$base_short" "health: $(wa_base_verdict "$basecommit" "$name") in $(wa_base_source "$basecommit")" >> "$items/items.tsv"
        ;;
      *)
        printf '%s\t%s\n' "$section" "$name" >> "$differs_file"
        ;;
    esac
  elif grep -qxF "$key" "$work/base.failed"; then
    # NEVER EXCUSED BY NAME ALONE (amendment 02/12 15:42Z): the same row failing on both trees with a DIFFERENT first
    # line is two different failures, and the one this branch produced is the branch's - charged here, not filed as
    # main's. Measured (step 0): the base re-run said "the row-environment probe is not first" while the branch said
    # "a second copy of the row inventory lives in: scripts/lib/recorded-readers.sh" - and the name matched.
    here_line=$(first_failing_line "$work/here.lines" "$section" "$name")
    base_line=$(first_failing_line "$work/base.lines" "$section" "$name")
    # AN EMPTY REASON IS NOT THE SAME REASON (amendment 02/12 15:49Z): if either side recorded no first line they cannot
    # be compared, and the row is the branch's.
    if [ -z "$here_line" ] || [ -z "$base_line" ] || [ "$here_line" != "$base_line" ]; then
      if [ "$section" != lua ] && [ "$section" != checks ]; then
        echo "SHIP-FAIL $name (section $section: not re-runnable by name, charged here)"
      else
        if [ -z "$here_line" ] || [ -z "$base_line" ]; then
          echo "SHIP-FAIL $name (red here and on $base_short, and one side recorded no first line: here \"${here_line:-none}\", there \"${base_line:-none}\" - they cannot be called the same)"
        else
          echo "SHIP-FAIL $name (red here and on $base_short for a different reason: here \"$here_line\", there \"$base_line\")"
        fi
      fi
      [ -n "${WA_SHIP_FAILED:-}" ] && printf '%s\t%s\n' "$section" "$name" >> "$WA_SHIP_FAILED"
      new=$((new + 1))
    else
    case "$(wa_health_row_state "$health_json" "$basecommit" "$name")" in
      green)
        printf '%s\t%s\n' "$section" "$name" >> "$differs_file"
        ;;
      *)
        shared="$shared $name"
        printf '%s\tmain-red\t%s\t%s\n' "$(date -u +%s)" "$name" "$(git rev-parse --short "$basecommit")" >> "$items/items.tsv"
        ;;
    esac
    fi
  else
    suspects="$suspects$(printf '%s\t%s' "$section" "$name")"$'\n'
  fi
done < "$work/failed"
[ -n "$shared" ] && say "already red on main, not this branch's:$shared (recorded in $items/items.tsv)"
# THE PROVE ENVIRONMENT, NAMED, AND NOTHING JUDGED (exit 3: "the machine could not run the checks", which the
# queue answers with one serial retry and then a named environment_blocked - never a charge against the mission,
# and never a silent pass). Health grades these rows with another environment; a prove that says "main-red" here
# would hide that, and a prove that says "green" would be a lie about this tree.
# AND IT IS SPLIT BY WHOSE ROW IT IS (amendment 2026-12-02T11:22:19Z, Fable's own-rows rule). Refusing on every
# differing row would stop the lease line at load 20, where most proofs would show one: a row red here and red in the
# base tree but green in health is either this environment or a load flake. So:
#   (a) a differing row this branch's diff reached (its script changed, or a file it reads) is NOT judged: exit 3;
#   (b) differing rows that are not the branch's own, at most three: each is recorded `environment` and printed by
#       name, and the prove goes on - it may be green;
#   (c) more than three of them: the environment itself is broken, not the tree: exit 3.
# The decision is a pure function of the plan, the diff and health's record (scripts/lib/main-red-attribution.sh), so
# each case has its own row (scripts/test-prove-own-row.sh, -tolerates-others.sh, -environment-broken.sh).
# A ROW HEALTH CALLED GREEN ON THE BASE AND THAT IS RED HERE IS THE BRANCH'S - AND IT ENDS IN A VERDICT (amendment 02/12
# 15:49Z). It used to exit 3 ("not judged"), and the queue files exit 3 as a machine death: a branch's real red became a
# re-prove instead of a fix, and one load flake on a graded base killed a whole proof with no second look. So the rows
# health called green are re-run ONCE HERE, in this tree and the same mode:
#   red again  -> the branch's: exit 1, verdict RED, named ("green in main-health on <sha>, red twice here");
#   green here -> flaky: recorded with the row and both first lines, the proof goes on. Flaky is a debt with an owner,
#                 never an excuse (the list is ~/Work/missions/_queue/flaky-0212.md).
if [ "$health_says" = 1 ] && [ -s "$differs_file" ]; then
  awk -F'\t' '$1=="lua"{print $2}' "$differs_file" > "$work/h.rows"; [ -s "$work/h.rows" ] || echo none > "$work/h.rows"
  awk -F'\t' '$1=="checks"{print $2}' "$differs_file" > "$work/h.checks"
  say "confirming $(grep -c . "$differs_file") row(s) health called GREEN on $base_short: once more here, in this tree and the same mode"
  WA_FAST_ROWS="$work/h.rows" WA_FAST_CHECKS="$work/h.checks" WA_FAST_RESULT="$work/h2.json" \
    bash "$wd" --name ship-check-confirm-health -- bash scripts/fast.sh > "$work/h2.log" 2>&1 || true
  failing_lines "$work/h2.json" > "$work/h2.lines"
  cut -f1,2 "$work/h2.lines" > "$work/h2.failed" 2>/dev/null || : > "$work/h2.failed"
  while IFS="$(printf '\t')" read -r section name; do
    [ -n "$name" ] || continue
    key="$(printf '%s\t%s' "$section" "$name")"
    here_line=$(first_failing_line "$work/here.lines" "$section" "$name")
    again_line=$(first_failing_line "$work/h2.lines" "$section" "$name")
    if grep -qxF "$key" "$work/h2.failed"; then
      echo "SHIP-FAIL $name (red twice here, GREEN in main-health on $base_short: the branch's own; here \"${here_line:-no first line}\", again \"${again_line:-no first line}\")"
      [ -n "${WA_SHIP_FAILED:-}" ] && printf '%s\t%s\n' "$section" "$name" >> "$WA_SHIP_FAILED"
      new=$((new + 1))
    else
      flaky="$flaky $name"
      # The detail keeps "here2 green", which is what the prove's own rule reads: a flaky row that passed alone was
      # JUDGED, and does not block. main2 is health's answer here - no base tree was built.
      printf '%s\tflaky\t%s\tgreen in main-health on %s and here2 green (here: %s; again: %s)\t%s\n' \
        "$(date -u +%s)" "$name" "$base_short" "${here_line:-no first line}" "${again_line:-no first line}" \
        "$(git rev-parse --short HEAD)" >> "$items/items.tsv"
    fi
  done < "$differs_file"
  : > "$differs_file"
fi
: > "$work/differs.own"
if [ "$health_says" = 0 ] && [ -s "$differs_file" ]; then
  own_paths=$work/paths; [ -f "$own_paths" ] || own_paths=''
  while IFS="$(printf '\t')" read -r section name; do
    [ -n "$name" ] || continue
    [ "$(wa_row_is_own "$name" "$section" "$plan_rows" "$plan_checks" "$own_paths")" = yes ] && printf '%s\n' "$name" >> "$work/differs.own"
  done < "$differs_file"
fi
if [ "$health_says" = 0 ] && [ -s "$differs_file" ]; then
case "$(wa_prove_differing_verdict "$differs_file" "$work/differs.own")" in
  refuse-own*)
    say "environment differs from main-health on rows THIS BRANCH'S DIFF REACHES, so nothing was judged: red in this prove and GREEN there on $(git rev-parse --short "$basecommit")"
    for name in $(awk '{print $2}' <<< "$(wa_prove_differing_verdict "$differs_file" "$work/differs.own")"); do
      echo "SHIP-FAIL $name (the branch's own row, red in this prove and GREEN in main-health on $(git rev-parse --short "$basecommit"); not judged)"
    done
    say "the prove environment is not the one main-health grades with, and these rows are this branch's to answer (health record: $health_json)"
    exit 3 ;;
  refuse-many*)
    many=$(awk '{print $2}' <<< "$(wa_prove_differing_verdict "$differs_file" "$work/differs.own")")
    say "environment differs from main-health on $many row(s) - more than three, so the prove environment itself is broken, not this tree (health on $(git rev-parse --short "$basecommit") is GREEN on them)"
    while IFS="$(printf '\t')" read -r section name; do [ -n "$name" ] && echo "SHIP-FAIL $name (environment differs: red in this prove, GREEN in main-health on $(git rev-parse --short "$basecommit"))" ; done < "$differs_file"
    say "nothing was judged about this branch (health record: $health_json)"
    exit 3 ;;
  *)
    # (b) NOT JUDGED, NOT THIS BRANCH'S - named, recorded, and the prove goes on.
    if [ -s "$differs_file" ]; then
      notours=$(awk -F'\t' '{printf "%s ", $2}' "$differs_file")
      while IFS="$(printf '\t')" read -r section name; do
        [ -n "$name" ] || continue
        printf '%s\tenvironment\t%s\tred in this prove (here and on %s), GREEN in main-health on the same commit\t%s\n' \
          "$(date -u +%s)" "$name" "$(git rev-parse --short "$basecommit")" "$(git rev-parse --short HEAD)" >> "$items/items.tsv"
      done < "$differs_file"
      say "NOT JUDGED, not this branch's:${notours} (red here and on $(git rev-parse --short "$basecommit"), GREEN in main-health on that commit - recorded as environment in $items/items.tsv)"
    fi ;;
esac
fi

if [ -n "$suspects" ]; then
  printf '%s' "$suspects" | awk -F'\t' '$1=="lua"{print $2}' > "$work/s.rows"
  [ -s "$work/s.rows" ] || echo none > "$work/s.rows"
  printf '%s' "$suspects" | awk -F'\t' '$1=="checks"{print $2}' > "$work/s.checks"
  printf '%s' "$suspects" | awk -F'\t' '$1!="lua" && $1!="checks" && $2!=""{print $2}' > "$work/s.other"
  say "confirming $(printf '%s' "$suspects" | grep -c .) name(s): once more alone here and once more on main"
  # Here and on main AT ONCE (two trees, two build dirs): the answer is the slower of the two rows, not their sum.
  # IN PARALLEL, CAPPED (Fable 01/12 20:49Z): WA_FAST_JOBS=1 made a 5-name confirmation one row at a time; alone means
  # these names and nothing else (fast.sh never widens an ALONE run). At most 4 at once: a confirmation exists to take
  # load out of the answer, and sixteen suspects at once would put it back.
  confirm_jobs=${WA_FAST_JOBS:-$(nproc 2>/dev/null || echo 4)}; [ "$confirm_jobs" -gt 4 ] 2>/dev/null && confirm_jobs=4
  # NOT ALONE EITHER (amendment 02/12 15:42Z): both confirmation runs are made the way the branch's own run was, so a
  # row that only fails when the core rows are missing cannot be re-confirmed into "flaky" - it failed for a reason the
  # branch never had.
  WA_FAST_JOBS=$confirm_jobs WA_FAST_ROWS="$work/s.rows" WA_FAST_CHECKS="$work/s.checks" WA_FAST_RESULT="$work/here2.json" bash "$wd" --name ship-check-confirm -- bash scripts/fast.sh > "$work/here2.log" 2>&1 &
  here2_pid=$!
  ( cd "$base_tree" && env -u WA_FAST_ALONE CARGO_TARGET_DIR="$items/$base_name.target" WA_FAST_JOBS=$confirm_jobs WA_FAST_ROWS="$work/s.rows" WA_FAST_CHECKS="$work/s.checks" WA_FAST_RESULT="$work/base2.json" \
      bash "$wd" --name ship-check-confirm-base -- bash scripts/fast.sh ) > "$work/base2.log" 2>&1
  wait "$here2_pid"
  failing_lines "$work/here2.json" > "$work/here2.lines"
  failing_lines "$work/base2.json" > "$work/base2.lines"
  cut -f1,2 "$work/here2.lines" > "$work/here2.failed" 2>/dev/null || : > "$work/here2.failed"
  cut -f1,2 "$work/base2.lines" > "$work/base2.failed" 2>/dev/null || : > "$work/base2.failed"
  while IFS="$(printf '\t')" read -r section name; do
    [ -n "$name" ] || continue
    key="$(printf '%s\t%s' "$section" "$name")"
    if [ "$section" != "lua" ] && [ "$section" != "checks" ]; then
      echo "SHIP-FAIL $name (section $section: not re-runnable by name, charged here)"; new=$((new + 1)); continue
    fi
    here2_red=0; base2_red=0
    grep -qxF "$key" "$work/here2.failed" && here2_red=1
    grep -qxF "$key" "$work/base2.failed" && base2_red=1
    here2_line=$(first_failing_line "$work/here2.lines" "$section" "$name")
    base2_line=$(first_failing_line "$work/base2.lines" "$section" "$name")
    if [ "$here2_red" = 1 ] && [ "$base2_red" = 0 ]; then
      echo "SHIP-FAIL $name (red twice here, green twice on main $(git rev-parse --short "$basecommit"))"; new=$((new + 1))
      [ -n "${WA_SHIP_FAILED:-}" ] && printf '%s\t%s\n' "$section" "$name" >> "$WA_SHIP_FAILED"
    elif [ "$here2_red" = 1 ] && [ "$base2_red" = 1 ] && { [ -z "$here2_line" ] || [ -z "$base2_line" ] || [ "$here2_line" != "$base2_line" ]; }; then
      # THE SAME NAME, A DIFFERENT FAILURE (amendment 02/12 15:42Z): "mixed" would excuse the branch's own red.
      echo "SHIP-FAIL $name (red on both trees for a different reason: here \"$here2_line\", there \"$base2_line\")"; new=$((new + 1))
      [ -n "${WA_SHIP_FAILED:-}" ] && printf '%s\t%s\n' "$section" "$name" >> "$WA_SHIP_FAILED"
    else
      flaky="$flaky $name"
      printf '%s\tflaky\t%s\tmixed on confirmation (here2 %s, main2 %s)\t%s\n' "$(date -u +%s)" "$name" \
        "$(grep -qxF "$key" "$work/here2.failed" && echo red || echo green)" "$(grep -qxF "$key" "$work/base2.failed" && echo red || echo green)" \
        "$(git rev-parse --short HEAD)" >> "$items/items.tsv"
    fi
  done <<< "$suspects"
fi
phase confirm
[ -n "$flaky" ] && say "flaky, not charged:$flaky (recorded in $items/items.tsv)"
if [ "$new" = 0 ]; then say "green in $(( $(date +%s) - started ))s: no failure this branch adds"; exit 0; fi
say "$new failure(s) this branch adds ($(( $(date +%s) - started ))s)"
exit 1
