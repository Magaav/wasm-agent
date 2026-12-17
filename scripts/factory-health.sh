#!/usr/bin/env bash
# THE FULL SUITE BESIDE THE TRAIN, AND WHAT HEALTH DOES WITH IT (five-lanes step 3, 30/11).
#
#   bash scripts/factory-health.sh [--repo <checkout>]          (wa factory health)
#
# A ship runs only the rows its diff reaches (scripts/ship-check.sh), so something must run everything on what
# landed - and act, because a verdict nobody reads is the 28/11 main-health.json (43 red rows, read by no one).
# For the newest origin/main this:
#   1. MEASURES it with the full suite (scripts/main-health.sh, nice 19, under the suite lock), once per tip;
#   2. finds the rows red here and green at the previous measured tip - the only rows a landing in between can
#      have broken (a row red on both is main's own, already counted);
#   3. CONFIRMS each one alone, twice: mixed is FLAKY - a factory item, nothing reverted;
#   4. BISECTS the first-parent landings between the two tips, the row alone at each, to the landing that
#      turned it red;
#   5. REVERTS that landing through the queue: branch factory/revert-<sha12> with `git revert`, landed as an
#      ordinary ship by the health identity (health@<host>, which the queue accepts for factory/revert-* only).
#      Never a force, never a history rewrite: the revert is a new commit, and its own ship check runs.
# Every step is a line in <git dir>/wa-factory/items.tsv and health.log; wa factory status reads them.
#
# The seams (tests): WA_HEALTH_MEASURE <sha> <out.json> writes a verdict {sha, failed:[{row, section}]};
#   WA_HEALTH_ROW <tree> <section> <name> exits 0 green / 1 red; WA_HEALTH_LAND <branch> lands a branch.
# Exit: 0 nothing to do or done, 1 a revert was refused by the queue, 2 refused (nothing judged).
set -uo pipefail
repo=${WA_HEALTH_REPO:-$HOME/wasm-agent/checkout}
while [ $# -gt 0 ]; do
  case $1 in
    --repo) repo=$2; shift 2 ;;
    *) echo "factory-health: refused(unknown_argument): $1" >&2; exit 2 ;;
  esac
done
here="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
# RUN FROM A COPY: bash reads a script as it goes, and the checkout this lives in moves under a 25-minute run.
# THE HANDOFF NAMES THE COPY, AND DIES WITH IT. Measured 30/11: it was WA_HEALTH_COPIED=1, exported, so every fixture
# run of this script inside the real health run's suite (test-factory-health) inherited it, skipped the copy AND the
# setsid, recorded the REAL run's process group as its own in its health.pid - and its own "tip moved" step then
# sent TERM to that group: the real measurement died with exit 143, "judged nothing", four times on 30/11. Now a
# run is the copy only when the variable names exactly this file, and the variables are unset before anything runs.
if [ "${WA_HEALTH_COPIED:-}" != "${BASH_SOURCE[0]}" ]; then
  copy=$(mktemp "${TMPDIR:-/tmp}/factory-health-XXXXXX.sh") && cp "${BASH_SOURCE[0]}" "$copy" \
    && WA_HEALTH_COPIED="$copy" WA_HEALTH_HERE="$here" exec setsid -w bash "$here/scripts/background-lane.sh" bash "$copy" --repo "$repo"
fi
# (setsid: this run is its own process group, so a newer run can stop all of it - main-health, fast.sh, the nodes.
# background-lane.sh: the train has priority - half the cores, SCHED_IDLE, nice 19, idle IO.)
here=${WA_HEALTH_HERE:-$here}
copy=${WA_HEALTH_COPIED:-}
unset WA_HEALTH_COPIED WA_HEALTH_HERE
git -C "$repo" rev-parse --git-dir >/dev/null 2>&1 || { echo "factory-health: refused(no_repo): $repo" >&2; exit 2; }
items="$(cd "$repo" && git rev-parse --path-format=absolute --git-common-dir)/wa-factory"; mkdir -p "$items"
log="$items/health.log"
# ONE RECORD, ONE WRITER (mission health-verdict-has-one-owner, 02/12). The verdict of a run started beside a
# landing goes where the guard (scripts/preflight.sh) and the status line read it: the path scripts/main-health.sh
# already defaults to. MEASURED 02/12: this script passed `--out "$work/mh.json"`, a temp dir deleted with the
# run, so the shared record had had no writer since 06:35 BRT while four landings went by and the guard read a
# stale file. The RUN's own bookkeeping (below) stays in the git dir; the VERDICT has exactly one owner.
shared=${WA_MISSIONS_ROOT:-$HOME/Work/missions}/main-health.json
# Recovery is independent of admission mode, including inline rollback.
speed_db="$(dirname "$shared")/speed-jobs.sqlite3"
if [ -f "$speed_db" ]; then
  python3 -B "$here/scripts/factory-speed.py" "$speed_db" kick >> "$log" 2>&1 || true
fi
say() { printf '%s factory-health: %s\n' "$(date -u +%FT%TZ)" "$*" | tee -a "$log"; }
item() { printf '%s\t%s\t%s\t%s\t%s\n' "$(date -u +%s)" "$1" "$2" "$3" "${4:-}" >> "$items/items.tsv"; }
# A HEALTH RUN IS NEVER PREEMPTED BY A NEWER TIP (Fable 30/11 20:46Z, replacing "the newest tip wins" of 15:30Z,
# which starved health once ships were faster than a suite run: at 20:36Z it killed a run 6.5 min in, and at ten
# ships an hour nothing would ever be green). A run finishes; the run after it measures the NEWEST tip, and the
# landings in between are covered by it (green = all of them green; red = the bisect over the first-parent landings
# since the last green finds the culprit). One verdict per suite duration, whatever the ship rate.
# The one exception: the tip the run measures was REVERTED - its verdict can no longer be about main.
trap 'exit 143' TERM
exec 9>"$items/health.lock"
if ! flock -n 9; then
  holder=$(cat "$items/health.pid" 2>/dev/null || true); phase=$(cat "$items/health.phase" 2>/dev/null || true)
  htip=$(cat "$items/health.tip" 2>/dev/null || true)
  mypg=$(ps -o pgid= $$ | tr -d ' ')
  if [ -n "$holder" ] && [ "$holder" = "$mypg" ]; then
    # Never this run's own group: a holder that names it is a record this run inherited, not a stale run.
    say "refused(holder_is_own_group): health.pid names this run's own process group $holder; stopping nothing"
    exit 2
  fi
  # ONE WAITER IS ENOUGH: whoever runs next measures the newest tip at the moment it starts, so a second waiter
  # would only measure the same tip again.
  exec 8>"$items/health.wait"
  if ! flock -n 8; then
    echo "factory-health: a run is measuring ${htip:0:12} and another already waits for it; that one measures the newest tip"
    exit 0
  fi
  git -C "$repo" fetch -q origin 2>/dev/null || true
  if [ "$phase" = measuring ] && [ -n "$holder" ] && [ -n "$htip" ] && kill -0 "$holder" 2>/dev/null \
     && git -C "$repo" log --format=%B "$htip..origin/main" 2>/dev/null | grep -qF "This reverts commit $htip"; then
    say "the tip being measured (${htip:0:12}) was reverted: stopping that run (process group $holder) to measure the newest"
    kill -TERM -- "-$holder" 2>/dev/null || kill -TERM "$holder" 2>/dev/null
    # Its whole scope too: test fixtures that start their own session (vault servers, nodes) escape the process
    # group, and measured 30/11 five of them outlived a stopped run.
    cg=$(cat "$items/health.cgroup" 2>/dev/null || true)
    case "$cg" in */run-*.scope) [ -w "/sys/fs/cgroup$cg/cgroup.kill" ] && echo 1 > "/sys/fs/cgroup$cg/cgroup.kill" ;; esac
  else
    say "a run is ${phase:-busy} on ${htip:0:12}; it finishes, and this run then measures the newest tip"
  fi
  flock -w "${WA_HEALTH_WAIT:-7200}" 9 || { echo "factory-health: the lock was not freed; the next landing tries again"; exit 0; }
  flock -u 8
fi
ps -o pgid= $$ | tr -d ' ' > "$items/health.pid"; echo measuring > "$items/health.phase"
# WHERE A VERDICT'S TIME GOES (Fable 30/11: 47 min for a ~10 min suite, and nobody could say where): every phase is
# timed and said with the verdict, and kept in health.phases for wa factory status.
# confirm_n counts the alone runs that REALLY RAN the row (it passed or failed in a fast run); confirm_unrun the
# ones that judged nothing (rc 2/4/5). Measured 14/12: "4 alone run(s)" was said for runs whose fast verdict was
# FAILED - a count of attempts is not a count of answers.
waited_s=$SECONDS; suite_s=0; confirm_s=0; confirm_n=0; confirm_unrun=0; bisect_s=0
phases() { local line="waited ${waited_s}s, suite ${suite_s}s, confirm ${confirm_s}s (${confirm_n} alone run(s)), bisect ${bisect_s}s"
  [ "$confirm_unrun" = 0 ] || line="$line, ${confirm_unrun} alone run(s) judged nothing"
  say "${tip:0:12} phases: $line"; printf '%s\t%s\t%s\n' "$(date -u +%s)" "${tip:0:12}" "$line" > "$items/health.phases"; }
# The scope the background lane gave this run (a systemd run-*.scope, or nothing): what is left in it when the run
# ends is a fixture that escaped its test, and it goes with the run.
# ONLY A SCOPE THIS RUN OWNS: systemd names a scope after the pid it started (run-p<PID>-i<N>.scope), and the lane
# execs all the way down to this script, so the scope is this run's exactly when its name carries this run's own $$.
# Measured 30/11: health's own suite runs test-factory-health.sh, whose fixture runs of this script (WA_BG_LANE=0)
# live inside the REAL health run's scope; matching any run-*.scope, the fixture reaped the real run 6.5 min in,
# before any verdict - every health run since #194.
own_cg=$(sed -n 's/^0:://p' /proc/self/cgroup 2>/dev/null)
case "$own_cg" in */run-p$$-*.scope) printf '%s' "$own_cg" > "$items/health.cgroup" ;; *) own_cg=''; : > "$items/health.cgroup" ;; esac
reap_scope() { [ -n "$own_cg" ] || return 0; local p; for p in $(cat "/sys/fs/cgroup$own_cg/cgroup.procs" 2>/dev/null); do [ "$p" != $$ ] && kill -TERM "$p" 2>/dev/null; done; }
trap 'reap_scope; rm -rf "${work:-/nonexistent-health-work}"; [ -n "${copy:-}" ] && rm -f "$copy"' EXIT

git -C "$repo" fetch -q origin 2>/dev/null || true
tip=$(git -C "$repo" rev-parse origin/main) || { echo "factory-health: refused(no_origin_main)" >&2; exit 2; }
prev=$(jq -r '.sha // empty' "$shared" 2>/dev/null || true)
prev_verdict=$(jq -r '.verdict // (if .ok then "green" else "red" end)' "$shared" 2>/dev/null || true)
# A tip that was NOT JUDGED was never judged: the next run measures it again (an environment break is not a
# verdict about a commit, and "already measured" would freeze a broken machine's excuse in place).
if [ "$prev" = "$tip" ] && [ "$prev_verdict" != "not judged" ]; then echo "factory-health: ${tip:0:12} already measured"; exit 0; fi
echo "$tip" > "$items/health.tip"
: > "$items/health.prev-old"
[ -n "$prev" ] && jq -r '.failed[]?.row' "$shared" > "$items/health.prev-old" 2>/dev/null

# 1. MEASURE.
work=$(mktemp -d "${TMPDIR:-/tmp}/factory-health-XXXXXX")
# The seam, for tests: WA_HEALTH_MEASURE <sha> <out> <record> writes this run's red rows to <out> and THE VERDICT to
# <record> - the same two facts the real path writes, so a fixture exercises the real handoff (one record, one
# writer) and not a shape only the tests use.
measure() {
  if [ -n "${WA_HEALTH_MEASURE:-}" ]; then $WA_HEALTH_MEASURE "$1" "$2" "$shared"; return; fi
  # THE VERDICT GOES TO THE SHARED RECORD, never into this run's temp dir (02/12).
  bash "$here/scripts/main-health.sh" --repo "$repo" --sha "$1" --out "$shared" >> "$log" 2>&1; local rc=$?
  [ "$rc" = 2 ] && return 2
  # Sections come from the runner's own result file: a Lua row re-runs as a row, a check as a check.
  jq --slurpfile r "$(jq -r .result "$shared")" '{sha, failed: [ ($r[0].checks // [])[] | select(.status == "fail") | {row: .name, section: .section} ]}' \
    "$shared" > "$2"
}
# "JUDGED NOTHING" IS NEVER A RESTING STATE (Fable 30/11): once more by itself, then STUCK - an item, and
# <items>/health.stuck, which wa factory status shows first with the cause, until a verdict clears it.
cause() { grep -E 'REFUSED|STALLED' "$log" 2>/dev/null | tail -1 | sed 's/^main-health: //' | cut -c1-160; }
say "measuring ${tip:0:12} (previous ${prev:0:12})"
t_suite=$SECONDS
# WHAT THE LAST MEASUREMENT SAID ABOUT THIS TIP, read back from the shared record: the reason a run has for
# judging nothing is the record's own words, never a guess from the log.
record_reason() { jq -r 'select(.sha == $sha) | (.not_judged_because // "") + "\t" + (.reason // "")' --arg sha "$tip" "$shared" 2>/dev/null; }
record_verdict() { jq -r '.verdict // (if .ok then "green" else "red" end)' "$shared" 2>/dev/null || true; }
measure "$tip" "$work/now.json"; rc=$?
if [ "$rc" = 2 ]; then
  nb=$(record_reason | cut -f1)
  case "$nb" in
    environment|stopped)
      # no retry: the machine, or the run, was the problem - measuring it again costs another suite and
      # would find the same thing.
      say "${tip:0:12} NOT JUDGED ($nb): $(record_reason | cut -f2-)" ;;
    *)
      say "the measurement of ${tip:0:12} judged nothing ($(cause)); measuring it once more"
      measure "$tip" "$work/now.json"; rc=$? ;;
  esac
fi
echo acting > "$items/health.phase"
if [ "$(record_verdict)" = "not judged" ]; then
  # MORE THAN env_max_reds REDS, A STOPPED RUN, A MISSING BINARY: the record says `not judged` with its reason,
  # and health has nothing to confirm row by row (02/12: 511 reds were "confirmed" one at a time, ~2 h, and every
  # one of them excused as flaky). The first lines, grouped, are said here because health.log is read first.
  rsn=$(record_reason | cut -f2-)
  say "${tip:0:12} NOT JUDGED: ${rsn:-no reason recorded}"
  jq -r '.groups[]? | "\(.count)x \(.first_line)"' "$shared" 2>/dev/null | while IFS= read -r g; do say "  $g"; done
  item not-judged health "${tip:0:12}" "${rsn:-no reason recorded}"
  exit 2
fi
if [ "$rc" = 2 ]; then
  why=$(cause)
  say "STUCK: no verdict for ${tip:0:12} after two measurements: ${why:-no cause named}"
  item stuck health "${tip:0:12}" "${why:-no cause named}"
  printf '%s\t%s\t%s\n' "$(date -u +%s)" "$tip" "${why:-no cause named}" > "$items/health.stuck"
  exit 2
fi
rm -f "$items/health.stuck"
# THE GREEN RULE (Fable 30/11). Every row red in the full run is run ALONE, twice, at the tip:
#   mixed alone            -> FLAKY: an item, and it does not block green;
#   red both times         -> red at the previous tip too (or red there already in its full run): MAIN RED - STUCK
#                             "main red: <row> since <sha>", top of wa factory status, nothing else worked until it clears;
#                             green at the previous tip: the landing that broke it is bisected and reverted;
#   could not be run alone -> STUCK too: a verdict nobody could reach is never green, and never red.
# GREEN = no red row left that is not flaky: then this tip is recorded as one a release may be cut from (wa factory release --commit).
# THE FINAL VERDICT IS WRITTEN WHERE IT IS SAID (factory-boring item 5, measured 14/12: this log said 0557bf149
# green - its one red row flaky - while main-health.json kept the suite's red, and every reader of the record
# refused a commit health had passed). One step: the record's writer (scripts/main-health.sh --judged) amends the
# record of this tip, then the line is logged. A record the writer refuses is said in the log, by its refusal.
judged() { # green|red line
  local said
  said=$(bash "$here/scripts/main-health.sh" --out "$shared" --sha "$tip" --judged "$2" --verdict "$1" --blocking "${blocking:-0}" 2>&1) \
    || say "the record did not take this verdict: $said"
  say "$2"
}
request_green() { # why
  [ -f "$here/scripts/factory-artifact.sh" ] || return 0
  phases
  bash "$here/scripts/factory-artifact.sh" --repo "$repo" request "$tip" >> "$log" 2>&1 \
    && say "${tip:0:12} $1: artifact requested for the release lane"
}
suite_s=$((SECONDS - t_suite))
jq -r '.failed[] | "\(.section)\t\(.row)"' "$work/now.json" > "$work/all"
if [ ! -s "$work/all" ]; then
  request_green "green on the full suite"
  if [ -z "$prev" ]; then say "first measurement recorded: 0 red row(s) on ${tip:0:12}; nothing to compare yet"
  else say "${tip:0:12}: no row turned red since ${prev:0:12}"; fi
  # ONE VERDICT FORMAT (Fable 01/12 22:35Z): a fully clean tip ends in the same "judged:" line as every other tip, so
  # the release lane's reader (lua/core/land.lua M.health_verdict) never has to know which path wrote it.
  judged green "${tip:0:12} judged: 0 reverted, 0 not reverted, 0 flaky, 0 blocking green"
  exit 0
fi
# Rows already red in the previous tip's full run (empty when there is none).
# The rows already red in the previous tip's full run, snapshotted from the shared record BEFORE this run's
# measurement overwrote it (02/12: one record, one writer - this script writes the index, never the verdict).
: > "$work/old"
[ -n "$prev" ] && cat "$items/health.prev-old" > "$work/old" 2>/dev/null

# The row, alone, at one commit, in one stable tree (warm builds across the bisect).
tree="$items/health-tree"
. "$here/scripts/lib/health-row.sh"
row_at() { # commit section name -> 0 green, 1 red, 2 could not run it (never read as red), 3 the row is not at that commit
  local t0=$SECONDS rc
  health_row_at "$repo" "$tree" "$work" "$log" "$1" "$2" "$3"; rc=$?
  if [ "$1" = "$tip" ]; then confirm_s=$((confirm_s + SECONDS - t0))
    case "$rc" in 0|1) confirm_n=$((confirm_n + 1)) ;; *) confirm_unrun=$((confirm_unrun + 1)) ;; esac
  else bisect_s=$((bisect_s + SECONDS - t0)); fi
  return $rc
}

# A MASS RED IS BISECTED ON ONE ROW, NOT ON N (amendment 02/12 12:46Z). Above WA_HEALTH_ENV_MAX_REDS, main-health
# asked the machine twice (the binary answers, and three of the red rows fail ALONE) and wrote `verdict: red` with
# `mass_red.confirmed_alone` when the break is real. One landing caused it, so ONE row is confirmed and bisected;
# the rest stay as the record has them instead of being run one at a time for hours.
mass_row=$(jq -r 'if .mass_red then (.mass_red.confirmed_alone[0] // "") else "" end' "$shared" 2>/dev/null || true)
[ -n "$mass_row" ] && say "${tip:0:12} mass red: $(jq -r '.reason // "no reason recorded"' "$shared" 2>/dev/null), so only $mass_row is bisected"
reverted=0; refused=0; blocking=0; flaky_n=0; stuck=''
stuck_on() { # reason
  blocking=$((blocking + 1)); [ -n "$stuck" ] || stuck=$1; say "STUCK: $1"; }
while IFS="$(printf '\t')" read -r section name; do
  [ -n "$name" ] || continue
  if [ -n "$mass_row" ] && [ "$name" != "$mass_row" ]; then
    say "mass red: $name is not confirmed row by row (one row answers a mass break: $mass_row)"
    continue
  fi
  # 3. CONFIRM, alone, twice.
  # ONE GREEN ALONE ALREADY ANSWERS (30/11): red in the pool and green alone is flaky whatever a second run says, so
  # the second run is only for a row that was red the first time.
  row_at "$tip" "$section" "$name"; a=$?; b=$a; runs=1
  [ "$a" = 1 ] && { row_at "$tip" "$section" "$name"; b=$?; runs=2; }
  # THE ANSWER IN COUNTS, NOT IN EXIT CODES (mission health-confirm-runs-rows, 14/12). This line used to say
  # "alone $a/$b" - two exit codes, where 0 is green - and the release lane read it as "green/ran" (land.lua,
  # M.health_run_reds): every flaky row then looked like a 0-row confirm ("alone 0/0" was one green run, "1/0" a red
  # then a green), so no confirmed flake could ever let a release through. Now: green = alone runs that passed,
  # ran = alone runs that really ran the row; a confirm reaches "flaky" only with ran > 0 and green > 0.
  ran=0; green=0
  for r in $a $( [ "$runs" = 2 ] && echo "$b" ); do case "$r" in 0) ran=$((ran + 1)); green=$((green + 1)) ;; 1) ran=$((ran + 1)) ;; esac; done
  if [ "$a" -ge 2 ] || [ "$b" -ge 2 ] || [ "$ran" = 0 ]; then
    # A ROW THAT DID NOT RUN IS NOT JUDGED - never "flaky", never green (02/12). rc 4 is the alone run that
    # selected 0 rows; it used to come back 0 and read as a green row, which is how 511 real reds were excused.
    # rc 4 is the alone run that selected 0 rows: NOT JUDGED, and it says so first. rc 2 is a runner that produced
    # no result at all (a crash, a kill, a full disk): also never red and never green, in its old words, so the
    # item keeps the shape wa factory status and the rows already read.
    case "$a $b" in
      *4*) why="not judged: the alone run did not run $name at ${tip:0:12} (0 rows selected, so it judged nothing)" ;;
      *5*) why="not judged: $name passed alone at ${tip:0:12} but the fast run that measured it FAILED ($(cut -c1-120 "$work/row.why" 2>/dev/null)), so it proved nothing" ;;
      *) why="could not run $name alone at ${tip:0:12}" ;;
    esac
    item unjudged "$name" "health: $why"; stuck_on "$why (see health.log)"; continue
  fi
  if [ "$green" -gt 0 ]; then
    item flaky "$name" "health: red in the full run, green alone $green/$ran at ${tip:0:12}"
    say "$name: flaky (green alone $green/$ran), not acted on and not blocking green"
    printf '%s\t%s\t%s\n' "$name" "$green" "$ran" >> "$work/confirmed"
    flaky_n=$((flaky_n + 1)); continue
  fi
  if [ -z "$prev" ] || grep -qxF "$name" "$work/old"; then
    item main-red "$name" "health: red alone at ${tip:0:12}, red in the previous full run"; stuck_on "main red: $name since ${prev:0:12} (red in its full run, red twice alone at ${tip:0:12})"; continue
  fi
  row_at "$prev" "$section" "$name"; g=$?
  # A row the previous tip does not have is NEW in (prev, tip]: judged on the tip alone, and its red is the landing's
  # red - the bisect below finds the landing that added it (absent reads as not red).
  [ "$g" = 3 ] && say "$name: not at ${prev:0:12} - new since then, judged on the tip alone (red twice there)"
  if [ "$g" = 4 ]; then item unjudged "$name" "health: the alone run did not run it at ${prev:0:12} (0 rows selected)"; stuck_on "not judged: $name did not run at ${prev:0:12} (see health.log)"; continue; fi
  if [ "$g" = 2 ]; then item unjudged "$name" "health: could not run it alone at ${prev:0:12}"; stuck_on "could not run $name alone at ${prev:0:12} (see health.log)"; continue; fi
  if [ "$g" = 1 ]; then item main-red "$name" "health: red alone at ${prev:0:12} too"; stuck_on "main red: $name since ${prev:0:12} (red twice alone at ${tip:0:12}, red alone at ${prev:0:12})"; continue; fi
  blocking=$((blocking + 1))   # a landing broke it: the tip is red until the revert lands
  # 4. BISECT the first-parent landings (prev, tip]: green at lo, red at hi.
  mapfile -t landings < <(git -C "$repo" rev-list --first-parent --reverse "$prev..$tip")
  lo=-1; hi=$(( ${#landings[@]} - 1 ))
  bisected=1
  while [ $(( hi - lo )) -gt 1 ]; do
    mid=$(( (lo + hi) / 2 ))
    row_at "${landings[$mid]}" "$section" "$name"; r=$?
    # A landing where the row did not run judges nothing: no culprit is invented from it (02/12).
    if [ "$r" -ge 2 ]; then bisected=0; say "$name: NOT JUDGED at ${landings[$mid]:0:12} (the row did not run there); no culprit named"; stuck_on "not judged: $name did not run at ${landings[$mid]:0:12}, so the landing that broke it cannot be named"; break; fi
    if [ "$r" = 1 ]; then hi=$mid; else lo=$mid; fi
  done
  [ "$bisected" = 1 ] || { blocking=$((blocking - 1)); continue; }
  culprit=${landings[$hi]}
  subject=$(git -C "$repo" log -1 --format=%s "$culprit")
  say "$name: turned red at ${culprit:0:12} ($subject)"
  # 5. REVERT through the queue.
  branch="factory/revert-${culprit:0:12}"
  rt="$work/revert"; git -C "$repo" worktree add -q -B "$branch" "$rt" "$tip" >/dev/null 2>&1 || { say "$name: could not make $branch"; refused=$((refused + 1)); continue; }
  parents=$(git -C "$repo" rev-list --parents -n1 "$culprit" | wc -w)
  mainline=(); [ "$parents" -gt 2 ] && mainline=(-m 1)
  if ! git -C "$rt" -c user.name=Victor -c user.email=vic.scar@gmail.com revert --no-edit "${mainline[@]}" "$culprit" >> "$log" 2>&1; then
    git -C "$rt" revert --abort >/dev/null 2>&1; git -C "$repo" worktree remove --force "$rt" >/dev/null 2>&1
    item revert-conflict "$name" "${culprit:0:12} does not revert cleanly on ${tip:0:12}"; say "$name: ${culprit:0:12} does not revert cleanly - a factory item"; refused=$((refused + 1)); continue
  fi
  git -C "$rt" -c user.name=Victor -c user.email=vic.scar@gmail.com commit -q --amend --author='Victor <vic.scar@gmail.com>' -m "health: revert ${culprit:0:12} - it turned $name red

${culprit:0:12} ($subject) is the first landing on main's first-parent line where $name is red when run
alone: green at ${prev:0:12} and at every landing before it, red twice alone at ${tip:0:12}
(scripts/factory-health.sh: full suite beside the train, confirm, bisect, revert). Land the change
again with the row green.

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>" >> "$log" 2>&1
  git -C "$repo" worktree remove --force "$rt" >/dev/null 2>&1
  # RE-JUDGED AT ITS TURN (Fable 01/12): the queue runs this row again on the tip the revert would land on, and a
  # green row there withdraws the revert (exit 4) - a fix that landed while it waited is fixed forward.
  rejudge="bash $(printf '%q' "$here/scripts/factory-health-row.sh") --repo $(printf '%q' "$repo") $(printf '%q' "$section") $(printf '%q' "$name")"
  if [ -n "${WA_HEALTH_LAND:-}" ]; then $WA_HEALTH_LAND "$branch" "$rejudge"; lrc=$?
  else (cd "$repo" && node scripts/landing-queue.mjs land --branch "$branch" --owner "health@$(hostname)" --rejudge "$rejudge" --rejudge-row "$name") >> "$log" 2>&1; lrc=$?; fi
  if [ "$lrc" = 4 ]; then item fixed-forward "$name" "revert of ${culprit:0:12} withdrawn at its turn: $name is green on the tip it would land on"; say "$name: fixed forward - the revert of ${culprit:0:12} withdrew itself"; blocking=$((blocking - 1)); continue; fi
  if [ "$lrc" = 0 ]; then item reverted "$name" "${culprit:0:12} reverted by $branch"; say "$name: reverted ${culprit:0:12} ($branch landed)"; reverted=$((reverted + 1))
  else item revert-refused "$name" "$branch exit $lrc"; say "$name: the queue refused $branch (exit $lrc)"; refused=$((refused + 1)); fi
done < "$work/all"
[ -d "$tree" ] && git -C "$repo" worktree remove --force "$tree" >/dev/null 2>&1
# THE RECORD TAKES THE CONFIRMATION, OR THE TIP IS NOT GREEN (mission health-confirm-runs-rows, 14/12). The full
# run left main-health.json red; this run proved each red row green alone. One record, one writer: main-health.sh
# is asked to turn the record green, and it does so only when EVERY red row of that record has a confirmation that
# really ran (green > 0 of ran > 0), and no mass red. Measured 14/12: the log said "0 blocking green" while the
# record stayed red, so the door said "main is red" and wa factory status said green - two answers. If the record
# refuses, this run is not green either.
if [ "$blocking" = 0 ] && [ "$flaky_n" -gt 0 ]; then
  if bash "$here/scripts/main-health.sh" --out "$shared" --sha "$tip" --confirmed-alone "$work/confirmed" >> "$log" 2>&1; then
    say "${tip:0:12}: the record took the confirmation: $flaky_n red row(s) green alone, record green"
  else
    stuck_on "unconfirmed: the record ($shared) did not take the alone confirmation of ${tip:0:12} (see health.log), so the tip is not green"
  fi
fi
if [ "$blocking" = 0 ]; then request_green "green: $flaky_n flaky row(s) not counted"
elif [ -n "$stuck" ]; then
  printf '%s\t%s\t%s\n' "$(date -u +%s)" "$tip" "$stuck" > "$items/health.stuck"
  item stuck health "${tip:0:12}" "$stuck"
fi
[ "$blocking" = 0 ] || phases
judged "$([ "$blocking" = 0 ] && echo green || echo red)" "${tip:0:12} judged: $reverted reverted, $refused not reverted, $flaky_n flaky, $blocking blocking green"
[ "$refused" = 0 ]
