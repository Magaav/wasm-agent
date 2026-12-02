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
# --plan: say what this run WOULD run ("plan full" or "plan narrow <n> row(s)") and exit 0, running nothing.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2
base=${WA_SHIP_BASE:-origin/main}
diff_base=${WA_SHIP_DIFF_BASE:-$base}
plan_only=0; [ "${1:-}" = --plan ] && plan_only=1
phase_t=$(date +%s); phases_json=""
phase() { local now; now=$(date +%s); phases_json="$phases_json${phases_json:+,}\"$1\":$((now - phase_t))"; phase_t=$now
  [ -n "${WA_SHIP_PHASES:-}" ] && printf '{%s}\n' "$phases_json" > "$WA_SHIP_PHASES"; true; }
work=$(mktemp -d "${TMPDIR:-/tmp}/ship-check-XXXXXX")
cleanup() { rm -rf "$work"; }
trap cleanup EXIT
say() { printf 'ship-check: %s\n' "$*"; }
. "$(dirname -- "$0")/lib/main-red-attribution.sh"
items="$(git rev-parse --git-common-dir)/wa-factory"; mkdir -p "$items"
started=$(date +%s)

full=0
# NODE RUST BECOMES THE LUA IT REACHES (scripts/lib/rust-reach.mjs): the changed paths, with a crate compiled into
# the node replaced by the Lua files that call what its hunks define. Its cargo rows are fast.sh's own choice.
node scripts/lib/rust-reach.mjs --base "$diff_base" > "$work/paths" 2> "$work/reach.err"; rrc=$?
[ -s "$work/reach.err" ] && sed 's/^/  /' "$work/reach.err" | head -20
if [ "$rrc" = 0 ]; then
  mapfile -t paths < "$work/paths"
  # The base travels with the paths, so a path the diff DELETED is read as a deletion (scripts/lib/fast-rows.sh).
  if [ "${#paths[@]}" -gt 0 ]; then WA_REQUIRED_BASE="$diff_base" bash scripts/required-rows.sh --paths "${paths[@]}" > "$work/required" 2> "$work/required.err"; rc=$?
  else printf '# no path left once the Rust is followed\n' > "$work/required"; rc=0; fi
elif [ "$rrc" = 3 ]; then rc=3; printf '*\n' > "$work/required"
else
  say "rust-reach exit $rrc ($(tail -1 "$work/reach.err")): following the paths as they are"
  git diff --name-only "$diff_base" > "$work/paths"; mapfile -t paths < "$work/paths"
  bash scripts/required-rows.sh "$diff_base" > "$work/required" 2> "$work/required.err"; rc=$?
fi
case $rc in
  0) grep -v '^#' "$work/required" | grep -vx '\*' > "$work/rows" || true ;;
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
if [ "$full" = 0 ] && ! node scripts/lib/ship-select.mjs --fast scripts/fast.sh --required "$work/required" --paths "${paths[@]}" \
    > "$work/checks" 2> "$work/select.err"; then
  full=1; say "ship-select failed ($(tail -1 "$work/select.err")): every check runs"
fi
if [ "$plan_only" = 1 ]; then
  if [ "$full" = 1 ]; then echo "plan full"; else echo "plan narrow $(grep -cvx none "$work/rows" 2>/dev/null | tr -d ' ') row(s)"; fi
  exit 0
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
  WA_FAST_ROWS="$work/rows" WA_FAST_CHECKS="$work/checks" WA_FAST_RESULT="$work/here.json" bash "$wd" --name ship-check -- bash scripts/fast.sh; code=$?
else
  WA_FAST_RESULT="$work/here.json" bash "$wd" --name ship-check -- bash scripts/fast.sh; code=$?
fi
# THE RUN'S OWN RESULT, KEPT FOR THE CALLER (mission every-proof-leaves-a-record, job 1): the proof's record is the
# only place the checks' seconds and the Lua rows' can be compared, and neither a kept log nor a phase second has it.
[ -n "${WA_SHIP_RESULT:-}" ] && cp -f "$work/here.json" "$WA_SHIP_RESULT" 2>/dev/null
phase run
if [ "$code" = 0 ]; then say "green in $(( $(date +%s) - started ))s"; exit 0; fi
if [ "$code" = 3 ]; then say "the machine could not run the checks (exit 3)"; exit 3; fi
if [ "$code" = 124 ]; then say "fast.sh made no progress for ${WA_STALL_S:-900} s - no output, no CPU, no lock wait - and was stopped (see the STALLED line)"; echo "SHIP-FAIL stalled (no progress; the STALLED line above names where)"; exit 1; fi

# The names that failed here, by section.
node -e '
  const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
  for (const c of r.checks || []) if (c.status === "fail") console.log(c.section + "\t" + c.name);
' "$work/here.json" > "$work/failed" 2>/dev/null || true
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
# A SECTION THAT CANNOT BE RE-RUN BY NAME (a crate's cargo tests) IS CHARGED NOW (Fable 01/12, #236: a red
# `rust wa-sqlite` paid a main re-run and a here/main confirmation of nothing - 1200 s - and was charged anyway).
if [ -s "$work/failed.other" ]; then
  while IFS= read -r other; do [ -n "$other" ] && echo "SHIP-FAIL $other (not re-runnable by name: charged here, nothing re-run)"; done < "$work/failed.other"
  # The charged names as a record, for the queue (a red train is split by what each name reads).
  [ -n "${WA_SHIP_FAILED:-}" ] && awk -F'\t' '$1!="lua" && $1!="checks"' "$work/failed" >> "$WA_SHIP_FAILED"
  say "$(grep -c . "$work/failed.other") failure(s) this branch adds in sections that cannot be re-run by name ($(( $(date +%s) - started ))s)"
  phase charged; exit 1
fi
say "$(wc -l < "$work/failed" | tr -d ' ') failing name(s) here; re-running them on $base to see which are main's own"

# Main, for exactly those names. Crate/other sections are not re-runnable by name: charged here.
basecommit=$(git rev-parse "$base") || { say "cannot resolve $base"; exit 1; }
# ONE STABLE BASE TREE, reused under a lock (30/11): a new worktree path per run is a new cargo target dir, and the
# measured confirmation of one red row cost 650 s + 1000 s of COLD builds of main. Warm, it is a row's own time.
# A LOW RUN HAS ITS OWN BASE TREE (01/12: a keystone's door proof waited 13 min on this lock behind a worker's
# 38-min base run). scripts/lib/low-priority.sh names ship-base-background; the lease holder keeps ship-base.
# AND A TREE PER PROOF SLOT (amendment 01/12 16:00Z: an off-lease ship-check waited 40+ min on ship-base-background
# while another slot's confirmation held it): the queue names ship-base-offlease-<slot>, ship-base-door-<slot> and
# ship-base-work (scripts/landing-queue.mjs), so two proofs never queue on one another about main.
base_name="${WA_SHIP_BASE_NAME:-ship-base}"
base_tree="$items/$base_name"
exec 8>"$items/$base_name.lock"; flock 8
if git -C "$base_tree" rev-parse --git-dir >/dev/null 2>&1; then
  git -C "$base_tree" checkout -q --detach --force "$basecommit" 2>/dev/null && git -C "$base_tree" clean -qfd 2>/dev/null \
    || { say "cannot move $base_tree to $base"; exit 1; }
else
  rm -rf "$base_tree"; git worktree prune 2>/dev/null
  git worktree add --detach -q "$base_tree" "$basecommit" 2>/dev/null || { say "cannot make a worktree of $base"; exit 1; }
fi
# ALONE (WA_FAST_ALONE=1, scripts/lib/fast-rows.sh): one question about named rows - not the 32 core rows again.
( cd "$base_tree" && WA_FAST_ALONE=1 WA_FAST_ROWS="$work/failed.rows" WA_FAST_CHECKS="$work/failed.checks" WA_FAST_RESULT="$work/base.json" \
    bash "$wd" --name ship-check-base -- bash scripts/fast.sh ) > "$work/base.log" 2>&1
node -e '
  const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
  for (const c of r.checks || []) if (c.status === "fail") console.log(c.section + "\t" + c.name);
' "$work/base.json" > "$work/base.failed" 2>/dev/null || true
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
  if grep -qxF "$key" "$work/base.failed"; then
    case "$(wa_health_row_state "$health_json" "$basecommit" "$name")" in
      green)
        printf '%s\t%s\n' "$section" "$name" >> "$differs_file"
        ;;
      *)
        shared="$shared $name"
        printf '%s\tmain-red\t%s\t%s\n' "$(date -u +%s)" "$name" "$(git rev-parse --short "$basecommit")" >> "$items/items.tsv"
        ;;
    esac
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
: > "$work/differs.own"
if [ -s "$differs_file" ]; then
  own_paths=$work/paths; [ -f "$own_paths" ] || own_paths=''
  while IFS="$(printf '\t')" read -r section name; do
    [ -n "$name" ] || continue
    [ "$(wa_row_is_own "$name" "$section" "$plan_rows" "$plan_checks" "$own_paths")" = yes ] && printf '%s\n' "$name" >> "$work/differs.own"
  done < "$differs_file"
fi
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

new=0; flaky=""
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
  WA_FAST_JOBS=$confirm_jobs WA_FAST_ALONE=1 WA_FAST_ROWS="$work/s.rows" WA_FAST_CHECKS="$work/s.checks" WA_FAST_RESULT="$work/here2.json" bash "$wd" --name ship-check-confirm -- bash scripts/fast.sh > "$work/here2.log" 2>&1 &
  here2_pid=$!
  ( cd "$base_tree" && WA_FAST_JOBS=$confirm_jobs WA_FAST_ALONE=1 WA_FAST_ROWS="$work/s.rows" WA_FAST_CHECKS="$work/s.checks" WA_FAST_RESULT="$work/base2.json" \
      bash "$wd" --name ship-check-confirm-base -- bash scripts/fast.sh ) > "$work/base2.log" 2>&1
  wait "$here2_pid"
  fails_of() { node -e '
    const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    for (const c of r.checks || []) if (c.status === "fail") console.log(c.section + "\t" + c.name);
  ' "$1" 2>/dev/null || true; }
  fails_of "$work/here2.json" > "$work/here2.failed"
  fails_of "$work/base2.json" > "$work/base2.failed"
  while IFS="$(printf '\t')" read -r section name; do
    [ -n "$name" ] || continue
    key="$(printf '%s\t%s' "$section" "$name")"
    if [ "$section" != "lua" ] && [ "$section" != "checks" ]; then
      echo "SHIP-FAIL $name (section $section: not re-runnable by name, charged here)"; new=$((new + 1)); continue
    fi
    if grep -qxF "$key" "$work/here2.failed" && ! grep -qxF "$key" "$work/base2.failed"; then
      echo "SHIP-FAIL $name (red twice here, green twice on main $(git rev-parse --short "$basecommit"))"; new=$((new + 1))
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
