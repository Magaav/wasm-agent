#!/usr/bin/env bash
# "main is green" as a RECORDED FACT: run the full fast path once on main's own tip and write the verdict down.
#
#   bash scripts/main-health.sh [--repo <checkout>] [--out <file>] [--keep]
#   bash scripts/main-health.sh --line [--record <file>] [--behind <n>] [--max-age <seconds>]
#   bash scripts/main-health.sh --out <record> --sha <commit> --confirmed-alone <tsv: row, green, ran>
#       (the AGE of the last real verdict, and how far behind the tip it is: what scripts/health-line.sh and
#        ~/Work/missions/status.sh print. Read-only, one line, RED past N landings or an hour.)
#
# WHY THIS EXISTS (21/11). Main was red from bfad4f8f on `lua5.4 scripts/gen-refusal-codes.lua --check` and
# nothing said so: land243 and land244 were green (their narrowed gates never ran the row), land245 was the
# first round whose rows included it and it went red TWICE for a fault it had not made (855 s), then sat
# stopped for 40+ minutes while ten finished missions waited. Every one of those landings judged a mission
# against a main nobody had measured. So after every landing this runs the whole fast path against the tip
# that landing produced, at low priority and under the suite lock, and writes:
#
#   ~/Work/missions/main-health.json  {sha, verdict, ok, failed:[{row, first_lines}], seconds, at, ...}
#
# ONE RECORD, ONE WRITER (mission health-verdict-has-one-owner, 02/12). This file is the ONLY writer of that
# record: the guard (scripts/preflight.sh) reads it, the status line reads it, and the run that happens BESIDE
# a landing (scripts/factory-health.sh) points its measurement AT THIS PATH - it never diverts the verdict into
# its own temp dir. MEASURED 02/12: factory-health passed `--out "$work/mh.json"`, so nothing had written the
# shared record since 06:35 BRT while four landings went by and the guard read a stale file.
#
# `verdict` is the whole answer in one word: "green", "red" or "not judged" (with `reason`). A run that is
# stopped, loses its binary, cannot finish or sees more reds than a landing can make writes "not judged" HERE,
# in the same record - silence is the one thing this file may not say (02/12).
#
# The preflight and the landing then compare a red row with this file: a row that is red on main ALONE is
# reported as MAIN RED and is not counted against the mission (scripts/preflight.sh). status.sh prints it on
# its first line. Nothing here changes a tree: it reads main, builds a scratch worktree of it, runs the suite
# there and deletes the worktree again.
#
# Exit: 0 green, 1 red, 2 refused / not judged (nothing was judged - and an unknown verdict is never written
# as green). The record always says which, and why.
#
# Environment:
#   WA_MAIN_HEALTH_REPO   the checkout whose `main` is measured (default $HOME/wasm-agent/checkout)
#   WA_MAIN_HEALTH_OUT    where the verdict is written (default <missions root>/main-health.json, then
#                         $HOME/Work/missions/main-health.json)
#   WA_MAIN_HEALTH_ROOT   where the scratch worktree lives (default $HOME/.wasm-agent/main-health)
#   WA_SUITE_LOCK         the suite lock (default <missions root>/.suite.lock)
#   WA_MAIN_HEALTH_NICE   the priority (default 19: a health run never competes with a landing)
#   WA_MAIN_HEALTH_KEEP=1 keep the scratch worktree (for reading a red row's own log)
#   WA_HEALTH_ENV_MAX_REDS more red rows than this is "environment broken", not a verdict about main
#                         (default 25): no per-row confirmation loop, `not judged` in the record
set -uo pipefail
# This script's own tree (the no-progress watchdog lives beside it; the tree it measures may not have it yet).
here_mh="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
usage() { sed -n '2,4p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }
repo=${WA_MAIN_HEALTH_REPO:-$HOME/wasm-agent/checkout}
out=${WA_MAIN_HEALTH_OUT:-}
root=${WA_MAIN_HEALTH_ROOT:-$HOME/.wasm-agent/main-health}
missions=${WA_MISSIONS_ROOT:-$HOME/Work/missions}
env_max_reds=${WA_HEALTH_ENV_MAX_REDS:-25}
lock=${WA_SUITE_LOCK:-$missions/.suite.lock}
nice_level=${WA_MAIN_HEALTH_NICE:-19}
keep=0
line_mode=0 behind_max=2 age_max=3600 confirmed_alone=''
judged_line='' judged_verdict='' judged_blocking=''
while [ $# -gt 0 ]; do
  case $1 in
    --repo) [ $# -ge 2 ] || { echo "main-health: refused(value_missing): --repo needs a directory" >&2; exit 2; }; repo=$2; shift 2 ;;
    --out) [ $# -ge 2 ] || { echo "main-health: refused(value_missing): --out needs a file" >&2; exit 2; }; out=$2; shift 2 ;;
    --sha) [ $# -ge 2 ] || { echo "main-health: refused(value_missing): --sha needs a commit" >&2; exit 2; }; want_sha=$2; shift 2 ;;
    --keep) keep=1; shift ;;
    --record) [ $# -ge 2 ] || { echo "main-health: refused(value_missing): --record needs a file" >&2; exit 2; }; out=$2; shift 2 ;;
    --behind) [ $# -ge 2 ] || { echo "main-health: refused(value_missing): --behind needs a number" >&2; exit 2; }; behind_max=$2; shift 2 ;;
    --max-age) [ $# -ge 2 ] || { echo "main-health: refused(value_missing): --max-age needs seconds" >&2; exit 2; }; age_max=$2; shift 2 ;;
    --line) line_mode=1; shift ;;
    --judged) [ $# -ge 2 ] || { echo "main-health: refused(value_missing): --judged needs the verdict line" >&2; exit 2; }; judged_line=$2; shift 2 ;;
    --verdict) [ $# -ge 2 ] || { echo "main-health: refused(value_missing): --verdict needs green or red" >&2; exit 2; }; judged_verdict=$2; shift 2 ;;
    --blocking) [ $# -ge 2 ] || { echo "main-health: refused(value_missing): --blocking needs a number" >&2; exit 2; }; judged_blocking=$2; shift 2 ;;
    --confirmed-alone) [ $# -ge 2 ] || { echo "main-health: refused(value_missing): --confirmed-alone needs a file" >&2; exit 2; }; confirmed_alone=$2; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "main-health: refused(unknown_argument): $1" >&2; usage >&2; exit 2 ;;
  esac
done
[ -n "$out" ] || out=$missions/main-health.json

# ---- the final verdict of a run beside a landing (factory-boring item 5, measured 14/12) ----------------------
#
# health.log said 0557bf149 green (its one red row flaky, not counted) at 12:26Z, and this record kept the red of
# its 12:22Z suite run: the suite's verdict is not the run's. scripts/factory-health.sh confirms each red row alone
# and reaches the FINAL verdict after this script wrote its own - so it hands that verdict back HERE, in the same
# step it logs it (one record, one writer: this file), and the two can never disagree:
#   main-health.sh --out <record> --sha <tip> --judged "<the judged line>" --verdict green|red --blocking <n>
# It only amends a record about that same commit; counts.failed becomes the blocking rows, and the suite's own
# count stays as counts.failed_in_suite. The rows red in the suite (failed[]) are kept as they were.
# A record --confirmed-alone already turned green keeps that shape (its full run's counts, failed[], .full_run and
# .confirmed_alone): the final verdict only adds .judged. A green over full-run reds no confirmation took is refused.
if [ -n "$judged_line" ]; then
  case $judged_verdict in green|red) ;; *) echo "main-health: refused(verdict_unknown): --verdict is green or red, not '$judged_verdict'" >&2; exit 2 ;; esac
  case $judged_blocking in ''|*[!0-9]*) echo "main-health: refused(blocking_unknown): --blocking needs a number" >&2; exit 2 ;; esac
  [ -n "${want_sha:-}" ] || { echo "main-health: refused(value_missing): --judged needs --sha" >&2; exit 2; }
  recorded=$(jq -r '.sha // empty' "$out" 2>/dev/null)
  [ "$recorded" = "$want_sha" ] || { echo "main-health: refused(record_names_another_commit): $out is about ${recorded:-nothing}, not $want_sha - the verdict was not written" >&2; exit 2; }
  # GREEN HAS ONE RULE HERE TOO (mission health-confirm-runs-rows, 14/12): a record red in its full run turns green
  # only through --confirmed-alone (every red row green alone, ran > 0). A final "green" over full-run reds that
  # record never took is refused by name, and the record keeps its red - a 0-row confirm never unblocks a release.
  if [ "$judged_verdict" = green ]; then
    unconfirmed=$(jq -r 'if ((.failed // []) | length) > 0 and ((.verdict == "green" and ((.confirmed_alone.rows // []) | length) > 0) | not)
      then ([.failed[]? | (.row // .name // .) | tostring] | join(", ")) else "" end' "$out" 2>/dev/null) \
      || { echo "main-health: refused(record_unreadable): $out" >&2; exit 2; }
    [ -z "$unconfirmed" ] || { echo "main-health: refused(unconfirmed): $out is red in its full run on $unconfirmed and took no alone confirmation (--confirmed-alone) - the verdict was not written" >&2; exit 2; }
  fi
  tmp_record="$out.judged.$$"
  jq --arg v "$judged_verdict" --arg line "$judged_line" --argjson blocking "$judged_blocking" --arg at "$(date -u +%FT%TZ)" \
    'if $v == "green" and ((.confirmed_alone.rows // []) | length) > 0 then .judged = {line: $line, at: $at}
     else .verdict = $v | .ok = ($v == "green")
       | .counts = ((.counts // {}) | .failed_in_suite = (.failed_in_suite // .failed) | .failed = $blocking)
       | .judged = {line: $line, at: $at} end' "$out" > "$tmp_record" && mv "$tmp_record" "$out" \
    || { rm -f "$tmp_record"; echo "main-health: refused(record_unwritable): $out" >&2; exit 2; }
  exit 0
fi

# ---- the line: how old the last REAL verdict is, and how far behind it is (Fable 02/12) ----------------
#
# WHY THIS LIVES HERE. MEASURED 02/12: the shared record was last written at 06:35 BRT (73f94e74) and four landings
# went by while the status line said "main-health green" - true about a commit from hours earlier. A verdict without
# its age and its distance is the same bug in one line, and the program that WRITES the record is the one that can
# describe it (one record, one writer, one reader of the same shape).
#   exit 0  a real verdict about a tip at most $behind_max landings and $age_max seconds old
#   exit 1  RED: no record, a record that is not a verdict ("not judged"), or one too old / too far behind
health_line() {
  humans() { # <seconds> -> 12m / 2h10m
    local s=$1
    if [ "$s" -lt 3600 ]; then printf '%dm' "$((s / 60))"; return; fi
    printf '%dh%02dm' "$((s / 3600))" "$(((s % 3600) / 60))"
  }
  command -v jq >/dev/null 2>&1 || { echo "RED health: jq is not on PATH, so the record cannot be read"; return 2; }
  if [ ! -f "$out" ]; then
    echo "RED health: no verdict recorded ($out) - the run beside a landing writes it"
    return 1
  fi
  local sha verdict at reason rows at_s age age_ok behind behind_ok short where when line
  sha=$(jq -r '.sha // ""' "$out" 2>/dev/null)
  verdict=$(jq -r '.verdict // (if .ok then "green" else "red" end)' "$out" 2>/dev/null)
  at=$(jq -r '.at // ""' "$out" 2>/dev/null)
  reason=$(jq -r '.reason // ""' "$out" 2>/dev/null)
  rows=$(jq -r '(.failed // []) | length' "$out" 2>/dev/null)
  case "$sha" in ''|null) sha='' ;; esac
  age='?'; age_ok=1
  if [ -n "$at" ] && at_s=$(date -d "$at" +%s 2>/dev/null); then
    age=$(( $(date +%s) - at_s ))
    [ "$age" -le "$age_max" ] || age_ok=0
  else
    age_ok=0
  fi
  behind='?'; behind_ok=1
  if [ -n "$sha" ] && command -v git >/dev/null 2>&1; then
    behind=$(git -C "$repo" rev-list --count --first-parent "$sha..origin/main" 2>/dev/null)
    [ -n "$behind" ] || behind=$(git -C "$repo" rev-list --count --first-parent "$sha..main" 2>/dev/null)
    if [ -n "$behind" ]; then [ "$behind" -le "$behind_max" ] || behind_ok=0; else behind='?'; behind_ok=0; fi
  else
    behind_ok=0
  fi
  short=${sha:0:12}
  where="$([ "$behind" = '?' ] && echo 'landings behind unknown' || echo "$behind landings behind")"
  when="$([ "$age" = '?' ] && echo 'age unknown' || echo "$(humans "$age") old")"
  if [ "$verdict" = "not judged" ]; then
    echo "RED health: no real verdict - the last run (${short:-unknown tip}) was not judged (${reason:-no reason recorded}), $where, $when"
    return 1
  fi
  if [ "$verdict" = "green" ]; then
    local flaky; flaky=$(jq -r '(.confirmed_alone.rows // []) | length' "$out" 2>/dev/null)
    line="health: last verdict ${short:-unknown tip} green$([ "${flaky:-0}" -gt 0 ] 2>/dev/null && echo " ($flaky full-run red(s) confirmed green alone)"), $where, $when"
  else
    line="health: last verdict ${short:-unknown tip} MAIN RED${rows:+ (${rows} row(s))}, $where, $when"
  fi
  # Two landings is where a verdict stops being about the tip anyone is landing on; an hour is where a run that
  # takes ~20 minutes should have happened again. Past either, the line is RED.
  if [ "$behind_ok" = 1 ] && [ "$age_ok" = 1 ]; then echo "$line"; return 0; fi
  case "$line" in RED\ *) echo "$line" ;; *) echo "RED $line" ;; esac
  return 1
}
if [ "$line_mode" = 1 ]; then health_line; exit $?; fi

# ---- a red record whose every red row was CONFIRMED GREEN ALONE (mission health-confirm-runs-rows, 14/12) ----
# scripts/factory-health.sh runs each red row of the full run alone; a row green there is flaky, not main's red.
# The record stays the one answer: this writer, and only this one, turns it green - when the record is about
# --sha, its verdict is red, it is no mass red, and EVERY row in .failed has a confirmation with ran > 0 and
# 0 < green <= ran. Anything less is refused by name and the record is left as it was (a 0-row confirm proves
# nothing, and never unblocks a release). The full run's own facts stay: .failed and .counts are not rewritten;
# .full_run says it was red, .confirmed_alone says which rows were proved flaky and by how many runs.
if [ -n "$confirmed_alone" ]; then
  [ -n "$want_sha" ] || { echo "main-health: refused(value_missing): --confirmed-alone needs --sha" >&2; exit 2; }
  [ -s "$out" ] || { echo "main-health: refused(no_record): $out does not exist" >&2; exit 2; }
  [ -f "$confirmed_alone" ] || { echo "main-health: refused(no_confirmation): $confirmed_alone does not exist" >&2; exit 2; }
  rows_json=$(jq -R -s '[split("\n")[] | select(length > 0) | split("\t") | {row: .[0], green: (.[1] | tonumber? // 0), ran: (.[2] | tonumber? // 0)}]' "$confirmed_alone") \
    || { echo "main-health: refused(confirmation_unreadable): $confirmed_alone" >&2; exit 2; }
  why=$(jq -r --arg sha "$want_sha" --argjson rows "$rows_json" '
    (.verdict // (if .ok then "green" else "red" end)) as $v
    | ([.failed[]?.row] | unique) as $red
    | (.sha // "") as $rs
    | if (($rs != "") and (($rs | startswith($sha)) or ($sha | startswith($rs)))) | not then "record_other_commit: the record is about \(.sha // "nothing"), not \($sha)"
      elif $v != "red" then "record_not_red: the record says \($v)"
      elif .mass_red then "mass_red: a mass red is not confirmed row by row"
      elif ($red | length) == 0 then "no_red_rows: the record names no red row"
      else ([ $red[] as $n | select(([ $rows[] | select(.row == $n and .ran > 0 and .green > 0 and .green <= .ran) ] | length) == 0) | $n ]) as $miss
        | if ($miss | length) > 0 then "unconfirmed: \($miss | join(", ")) has no alone confirmation that ran (green > 0 of ran > 0)" else "" end
      end' "$out" 2>/dev/null) || why="record_unreadable: $out"
  if [ -n "$why" ]; then echo "main-health: refused($why)" >&2; exit 2; fi
  jq --argjson rows "$rows_json" --arg at "$(date -u +%FT%TZ)" '
    ([.failed[]?.row] | unique) as $red
    | . + {verdict: "green", ok: true,
           full_run: {verdict: "red", failed: ($red | length)},
           confirmed_alone: {at: $at, by: "scripts/factory-health.sh",
                             rows: [ $rows[] | select(.row as $n | $red | index($n)) ]}}' "$out" > "$out.tmp" && mv "$out.tmp" "$out" \
    || { echo "main-health: refused(write_failed): cannot write $out" >&2; exit 2; }
  echo "main-health: $(jq -r '.sha[0:12]' "$out") green: $(jq -r '[.confirmed_alone.rows[] | "\(.row) green alone \(.green)/\(.ran)"] | join(", ")' "$out") (red in the full run, confirmed alone) -> $out" >&2
  exit 0
fi

# THE TEMP FLOOR, BEFORE MAIN'S TIP IS EVEN CHECKED OUT (item 4 of the tests-clean-their-tmp round, 23/11).
#
# This script exists to turn a suite run into a RECORDED verdict about main. On 23/11 it wrote one about a full
# disk instead: 22808bc8 was red on ENOSPC, /tmp being a 16 G tmpfs that the rows had filled with 4,721
# scratch entries, and a red like that is indistinguishable from a tree that does not build - the landing queue
# then blames the mission that was waiting. So the machine is asked first, and a machine without room is a
# refusal by name (exit 2, "nothing was judged"), never a verdict.
. "$(dirname -- "$0")/lib/temp-floor.sh"
# The queue, said in the run own log (item 1, 23/11): see scripts/lib/lock-wait.sh.
. "$(dirname -- "$0")/lib/lock-wait.sh"
if ! tmp_note=$(wa_tmp_floor_check /tmp "${TMPDIR:-}"); then
  case "$tmp_note" in
    tmp_unknown:*) tmp_code=tmp_unknown ;;
    *) tmp_code=tmp_low ;;
  esac
  echo "main-health: refused(${tmp_code:-tmp_low}): $tmp_note. Nothing was judged." >&2
  exit 2
fi
# WHAT THIS CANNOT DO WITHOUT, refused by name rather than half-done: without git there is no tip to measure,
# without the lock this run would compete with a landing (19/11: load 105 on 16 cores, timing rows red at
# random), and without a way to read the result file the verdict would be a guess about a log.
for tool in git flock nice; do
  command -v "$tool" >/dev/null 2>&1 || { echo "main-health: refused(tool_missing): $tool is not on PATH, so nothing can be judged" >&2; exit 2; }
done
command -v jq >/dev/null 2>&1 || { echo "main-health: refused(jq_missing): jq is not on PATH, so the result file cannot be read" >&2; exit 2; }
[ -d "$repo/.git" ] || [ -f "$repo/.git" ] || { echo "main-health: refused(no_repo): $repo is not a git checkout" >&2; exit 2; }
# WHICH TIP IS GRADED, AND BY WHOM (28/11, operator). MEASURED: the loop announced "grading 12379703" and this script
# graded 9eaa1dbc - the CHECKOUT's local `main` branch, which lags origin/main by however long nobody pulled, while the
# loop claims origin/main. So a green page could be about a commit from hours ago and the line blamed a tip nobody
# measured. Two fixes: the caller may pass the tip it claimed (--sha), and the default is origin/main AFTER a fetch,
# never a local branch that only moves when a human pulls.
want_sha=${want_sha:-}
if [ -n "$want_sha" ]; then
  sha=$(git -C "$repo" rev-parse --verify -q "$want_sha^{commit}" 2>/dev/null) || {
    echo "main-health: refused(bad_sha): $repo does not have $want_sha" >&2; exit 2; }
else
  git -C "$repo" fetch -q origin 2>/dev/null || true
  sha=$(git -C "$repo" rev-parse --verify -q origin/main 2>/dev/null) || \
  sha=$(git -C "$repo" rev-parse --verify -q main 2>/dev/null) || {
    echo "main-health: refused(no_main): $repo has no main to measure" >&2; exit 2; }
fi
short=${sha:0:12}

mkdir -p "$root" "$(dirname "$out")" || { echo "main-health: refused(root_unwritable): $root or $out" >&2; exit 2; }
# THE LOCK'S DIRECTORY TOO: flock cannot open a file in a directory that is not there, and the answer would
# then be "no result file" about a run that never started (measured: a scratch home with no missions root).
mkdir -p "$(dirname "$lock")" 2>/dev/null || { echo "main-health: refused(lock_unwritable): $(dirname "$lock")" >&2; exit 2; }
# ONE STABLE WORKTREE OF MAIN'S TIP, reused (30/11). It used to be wt-<sha>-<pid>, a new path per run, and the
# build root keys a cargo target dir by tree path: every health run - one after every landing since
# five-lanes step 3 - paid a COLD build of the node binary and every component, at nice 19 but beside every
# ship. One path keeps the builds warm; a lock keeps two runs from sharing it. The suite still runs in a tree
# of its own, so a run that writes cannot touch the operator's checkout.
tree=$root/tree
exec 7>"$root/tree.lock"
flock 7
cleanup() {
  # THE HOLD GOES WITH THE RUN, always: a dir left held by a dead run would be pinned by nothing but a stale
  # file (wa_build_held calls a hold whose pid is gone stale, so this is tidiness and not the guarantee).
  [ -n "${health_target:-}" ] && wa_build_hold_clear "$health_target" 2>/dev/null
  if [ "$keep" = 1 ]; then echo "main-health: kept $tree"; return; fi
  git -C "$tree" clean -qfd >/dev/null 2>&1 || true
}
trap cleanup EXIT

# A RUN THAT CANNOT FINISH SAYS SO IN THE SAME RECORD (mission health-verdict-has-one-owner, 02/12). The guard
# and the status line read one file, so the one answer they cannot survive is silence: a stopped run leaves a
# record that names ITS tip and says `not judged` with a reason, never the previous run's verdict pretending to
# be about this tip.
not_judged() { # <kind> <reason...>
  local kind=$1; shift
  jq -n --arg sha "$sha" --arg at "$(date -u +%FT%TZ)" --argjson seconds "${seconds:-0}" \
    --argjson rc "${rc:-0}" --arg log "$root/fast-$short.log" --arg kind "$kind" --arg reason "$*" \
    '{schema:1, sha:$sha, at:$at, seconds:$seconds, log:$log, ok:false, verdict:"not judged",
      not_judged_because:$kind, reason:$reason, counts:{checks:null,passed:null,failed:null,skipped:null}, failed:[]}' \
    > "$out.tmp" 2>/dev/null && mv "$out.tmp" "$out" \
    || printf '{"schema":1,"sha":"%s","ok":false,"verdict":"not judged","not_judged_because":"%s","reason":"%s","failed":[]}\n' \
         "$sha" "$kind" "$(printf '%s' "$*" | tr -d '"\')" > "$out"
  echo "main-health: NOT JUDGED (${kind}): $*" >&2
}
stopped() { # <signal>
  trap - TERM INT
  not_judged stopped "the run was stopped (${1:-TERM}) before it judged $short - no verdict was reached"
  exit 2
}
trap 'stopped TERM' TERM
trap 'stopped INT' INT
if git -C "$tree" rev-parse --git-dir >/dev/null 2>&1; then
  git -C "$tree" checkout --quiet --detach --force "$sha" >/dev/null 2>&1 && git -C "$tree" clean -qfd >/dev/null 2>&1 || {
    echo "main-health: refused(worktree_failed): cannot move $tree to $sha" >&2; exit 2; }
else
  rm -rf "$tree"; git -C "$repo" worktree prune >/dev/null 2>&1 || true
  git -C "$repo" worktree add --quiet --detach "$tree" "$sha" >/dev/null 2>&1 || {
    echo "main-health: refused(worktree_failed): cannot check out $sha into $tree" >&2; exit 2; }
fi
result=$root/fast-result-$short.json
rm -f "$result"
# PIN THE BINARY AND ITS BUILD DIR FOR THE WHOLE RUN (mission health-verdict-has-one-owner, 02/12).
# MEASURED 02/12: the suite started with `tree-9ca72adbbaff/release/wa` in hand, another landing's build went
# over the build cap 6 minutes later and deleted that directory as "the oldest build output", and 511 of 659
# rows failed with "No such file or directory". The tree's build LOCK was free throughout - fast.sh compiles at
# the start and then runs rows for twenty minutes - so the lock alone could never have saved it. The hold file
# below (scripts/lib/build-target.sh, wa_build_held) is what every deleter asks before it deletes.
health_target=''
if [ -f "$here_mh/scripts/lib/build-target.sh" ]; then
  . "$here_mh/scripts/lib/build-target.sh"
  health_target=$(wa_build_prepare "$tree" --quiet 2>>"$root/hold-$short.log") || health_target=''
  if [ -n "$health_target" ]; then
    wa_build_hold_write "$health_target" "health run $short (pid $$)" >/dev/null 2>&1 || health_target=''
    [ -n "$health_target" ] && echo "main-health: holding $health_target for this run (a deleter skips a held dir)" >&2
  fi
fi
started=$(date +%s)
# THE QUEUE IS A FACT, NOT A SILENCE (item 1, 23/11): a run that waits behind another suite names the holder
# in its own log before the wait, then waits as it always did.
if ! flock -n -o "$lock" true 2>/dev/null; then
  { wa_lock_wait_note "$lock" 2>/dev/null || true; } >> "$root/fast-$short.log"
fi
WA_FAST_RESULT=$result WA_FAST_KEEP_LOGS=$root/fast-logs-$short \
  flock -o "$lock" nice -n "$nice_level" bash "$here_mh/scripts/no-progress-watchdog.sh" --name main-health -- bash -c "cd '$tree' && bash scripts/fast.sh" \
  > "$root/fast-$short.log" 2>&1
rc=$?
seconds=$(( $(date +%s) - started ))
# THE RECORD FOLLOWS MAIN (fresh-records 15/12): this run just filled the ledger with what every row read at $sha,
# so the row map the selection widens by is regenerated from it, here, beside the train - never in a landing. A
# proof then selects by what rows read on a recent main, not by a snapshot (records/rows.tsv was 6 days and 80
# always-selected rows stale). Best effort: a failure leaves the previous record, and says so.
# ABSOLUTE (health 15/12): from the canonical checkout --git-common-dir says ".git", and the generator runs in
# "$tree" - "ENOTDIR: .git/wa-factory/records/rows.tsv.<pid>", and no record was regenerated.
records_dir="$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)/wa-factory/records"
if [ -f "$tree/scripts/records-from-ledger.mjs" ] && mkdir -p "$records_dir" 2>/dev/null; then
  if (cd "$tree" && node scripts/records-from-ledger.mjs --rev "$sha" --out "$records_dir/rows.tsv.$$") > "$root/records-$short.log" 2>&1; then
    mv -f "$records_dir/rows.tsv.$$" "$records_dir/rows.tsv"
    echo "main-health: row record regenerated at $short: $(head -1 "$root/records-$short.log" | cut -c1-160)" >&2
  else
    rm -f "$records_dir/rows.tsv.$$"
    echo "main-health: row record NOT regenerated at $short (kept the previous one): $(tail -1 "$root/records-$short.log" | cut -c1-200)" >&2
  fi
fi
# KEEP MAIN'S BUILD FOR THE BRANCHES (golden path 12/12, scripts/lib/main-build.sh): the binary this run measured, when
# it is this commit's, and the engine built in the same warm tree, kept by commit. A branch whose compiled inputs are
# main's runs on them with no cargo at all. Kept whatever the verdict: a branch is built on main either way.
if [ -f "$result" ] && [ -f "$here_mh/scripts/lib/main-build.sh" ] && [ "${WA_MAIN_BUILD_KEEP:-1}" = 1 ]; then
  kept_bin=$(jq -r '.env.bin // empty' "$result" 2>/dev/null)
  kept_commit=$(jq -r '.env.commit // empty' "$result" 2>/dev/null)
  case "$sha" in "$kept_commit"*) ;; *) kept_bin='' ;; esac
  [ -n "$kept_commit" ] || kept_bin=''
  ( . "$here_mh/scripts/lib/build-target.sh"; . "$here_mh/scripts/lib/main-build.sh"
    kept=$(wa_main_build_keep "$tree" "$sha" "$kept_bin" 2>>"$root/keep-$short.log") \
      && echo "main-health: kept main's build for branches at $kept" >&2 \
      || echo "main-health: main's build was not kept (see $root/keep-$short.log); branches build as before" >&2 )
fi

# THE VERDICT COMES FROM THE RUNNER'S OWN RESULT FILE, never from the exit code alone: a run that wrote no
# result file judged nothing, and that is `ok: false` with a named why (unknown is not yes).
now=$(date -u +%FT%TZ)
if [ ! -f "$result" ]; then
  not_judged no_result "the fast path wrote no result file (exit $rc), so nothing was judged; log $root/fast-$short.log"
  exit 2
fi

jq --arg sha "$sha" --arg at "$now" --argjson seconds "$seconds" \
   --arg log "$root/fast-$short.log" --arg result "$result" '
  {schema: 1, sha: $sha, at: $at, seconds: $seconds, log: $log, result: $result,
   ok: ((.summary.ok == true) and ((.summary.failed // 1) == 0)),
   verdict: (if ((.summary.ok == true) and ((.summary.failed // 1) == 0)) then "green" else "red" end),
   counts: {checks: (.summary.checks // null), passed: (.summary.passed // null), failed: (.summary.failed // null), skipped: (.summary.skipped // null)},
   failed: [ (.checks // [])[] | select(.status == "fail") | {row: .name, section: (.section // ""), first_lines: [ (if (.first_error // "") == "" then "(the row printed no first line)" else .first_error end) ]} ] }
' "$result" > "$out.tmp" || {
  echo "main-health: refused(write_failed): cannot stage $out" >&2; exit 2; }
# A deferred green must not become visible before its job is durable.
if [ "${WA_HEALTH_SPEED_MODE:-inline}" = deferred ] && jq -e '.ok == true' "$out.tmp" >/dev/null; then
  speed_worker="$(dirname "${BASH_SOURCE[0]}")/factory-speed.py"
  speed_db="$missions/speed-jobs.sqlite3"
  if ! receipt=$(python3 -B "$speed_worker" "$speed_db" enqueue "$sha" "$tree" "$result" "$missions") ||
     ! jq --argjson receipt "$receipt" '.performance = ($receipt + {state:"pending"})' "$out.tmp" > "$out.pending" ||
     ! mv "$out.pending" "$out.tmp"; then
    rm -f "$out.pending"
    not_judged speed_enqueue "could not persist deferred speed handoff for $sha"
    exit 2
  fi
  speed_deferred=1
fi
mv "$out.tmp" "$out" || { echo "main-health: refused(write_failed): cannot publish $out" >&2; exit 2; }
if [ "${speed_deferred:-0}" = 1 ]; then
  python3 -B "$speed_worker" "$speed_db" kick || echo "main-health: speed worker launch failed; job remains queued" >&2
fi

# MORE REDS THAN A LANDING CAN MAKE IS NOT A VERDICT ABOUT MAIN (mission health-verdict-has-one-owner, 02/12).
# MEASURED 02/12: 511 of 659 rows failed because this run's own binary had been deleted under it, and health then
# "confirmed" all 511 one at a time - about two hours - excusing every one as flaky. A red count above
# env_max_reds (default 25) is an answer about the MACHINE, so it is written down as one, with the first lines
# grouped, and nothing is confirmed row by row. The same is true when the binary this run measured is simply not
# there any more: whatever the rows said, they did not say it about this tip.
fast_bin=$(jq -r '.env.bin // empty' "$result" 2>/dev/null)
reds=$(jq -r '(.failed // []) | length' "$out" 2>/dev/null || echo 0)
case "$reds" in ''|*[!0-9]*) reds=0 ;; esac
if [ -n "$fast_bin" ] && [ ! -e "$fast_bin" ] && [ "$reds" -gt 0 ]; then
  groups=$(jq -r '[ (.failed // [])[] | (.first_lines[0] // "(no first line)") ] | group_by(.) | map({first_line: .[0], count: length}) | sort_by(-.count) | .[0:5] | .[] | "  \(.count)x \(.first_line)"' "$out" 2>/dev/null)
  jq --arg bin "$fast_bin" '
    . + {verdict: "not judged", not_judged_because: "environment",
         reason: ("environment: the binary this run measured (" + $bin + ") went away while it ran, so its " + ((.failed // []) | length | tostring) + " red row(s) are not a judgement about main"),
         groups: [ (.failed // [])[] | (.first_lines[0] // "(no first line)") ] | group_by(.) | map({first_line: .[0], count: length}) | sort_by(-.count) | .[0:5]}' \
    "$out" > "$out.tmp" 2>/dev/null && mv "$out.tmp" "$out"
  echo "main-health: NOT JUDGED (environment): the binary this run measured ($fast_bin) went away while it ran; top first lines:" >&2
  [ -n "$groups" ] && printf '%s\n' "$groups" >&2
  exit 2
fi
if [ "$reds" -gt "$env_max_reds" ]; then
  # A REAL MASS BREAK IS NOT THE ENVIRONMENT (amendment 02/12 12:46Z). A landing that breaks the kernel or the
  # runner reddens hundreds of rows WITH the binary in hand; calling that "environment" would leave main red and
  # nobody saying so, with no row rerun and no revert. So before the environment verdict the machine is asked
  # twice: is the binary this run measured still there and does it answer, and do THREE of the red rows (the
  # first, the middle and the last) still fail ALONE on this tree? Three rows that ran and are red (rc 1) are a
  # verdict about main; anything that did not run (rc 4/2) or a binary that is gone is the machine.
  binary_ok=0
  if [ -n "$fast_bin" ] && [ -x "$fast_bin" ]; then
    if command -v timeout >/dev/null 2>&1; then
      timeout 30 "$fast_bin" --version >/dev/null 2>&1 && binary_ok=1
    else
      "$fast_bin" --version >/dev/null 2>&1 && binary_ok=1
    fi
  fi
  sample_why=''; sample_n=0; sample_red=0; confirmed_json='[]'
  if [ "$binary_ok" = 1 ]; then
    . "$here_mh/scripts/lib/health-row.sh"
    alone_work=$root/alone-$short; mkdir -p "$alone_work"
    while IFS="$(printf '\t')" read -r s_section s_name; do
      [ -n "$s_name" ] || continue
      sample_n=$((sample_n + 1))
      health_row_at "$repo" "$tree" "$alone_work" "$root/fast-$short.log" "$sha" "$s_section" "$s_name"; s_rc=$?
      # EVERY SAMPLE IS RUN, even after a green one (amendment 02/12 13:03Z): ONE sampled row that happens to be green
      # alone is a load flake among hundreds of real reds, and stopping there would turn a broken main into
      # "environment". The count is what decides, not the first surprising answer.
      case "$s_rc" in
        1) sample_red=$((sample_red + 1)); confirmed_json=$(printf '%s' "$confirmed_json" | jq --arg n "$s_name" '. + [$n]') ;;
        0) sample_why="${sample_why:+$sample_why; }$s_name is GREEN alone" ;;
        4) sample_why="${sample_why:+$sample_why; }$s_name did not run alone (0 rows selected)" ;;
        5) sample_why="${sample_why:+$sample_why; }$s_name passed alone but its fast run FAILED (not judged)" ;;
        3) sample_why="${sample_why:+$sample_why; }$s_name does not exist at this commit" ;;
        *) sample_why="${sample_why:+$sample_why; }could not run $s_name alone (rc $s_rc)" ;;
      esac
    done < <(jq -r '(.failed // []) as $f | ($f | length) as $n | [ $f[0], $f[($n / 2 | floor)], $f[$n - 1] ] | .[] | "\(.section // "")\t\(.row)"' "$out" 2>/dev/null)
  else
    sample_why="the binary this run measured (${fast_bin:-none}) is gone or does not answer --version"
  fi
  # TWO OF THREE IS ENOUGH (amendment 02/12 13:03Z). Above a mass red, a landing broke the kernel or the runner; two of
  # the three sampled rows red ALONE is already a verdict about main, and the third being green alone is a flake. 0 or 1
  # of 3 confirms nothing, and that is the machine's answer, not main's.
  if [ "$binary_ok" = 1 ] && [ "$sample_n" -ge 2 ] && [ "$sample_red" -ge 2 ]; then
    # The culprit is bisected on ONE of them (the first confirmed), never on all of them - a mass break is one
    # landing, and one row answers it.
    jq --argjson rows "$reds" --argjson confirmed "$confirmed_json" --argjson tried "$sample_n" '
      . + {verdict: "red", mass_red: {rows: $rows, confirmed_alone: $confirmed, sampled: $tried},
           reason: ("mass red: " + ($rows | tostring) + " rows, " + (($confirmed | length) | tostring) + " of " + ($tried | tostring) + " confirmed alone")}' \
      "$out" > "$out.tmp" 2>/dev/null && mv "$out.tmp" "$out"
    echo "main-health: MASS RED at $short: $reds rows, $sample_red of $sample_n confirmed alone ($(printf '%s' "$confirmed_json" | jq -r 'join(" ")')) - one of them is bisected, not all" >&2
    rows=$(jq -r '(.failed // []) | map(.row) | join(" ")' "$out" 2>/dev/null | cut -c1-300)
    echo "main-health: MAIN RED at $short: $rows ($seconds s, mass red) -> $out"
    exit 1
  fi
  jq --argjson max "$env_max_reds" --arg why "$([ -n "$sample_why" ] && printf '%s' "$sample_why" || printf '%s of %s red alone, so nothing about main was confirmed' "$sample_red" "$sample_n")" '
    . + {verdict: "not judged", not_judged_because: "environment",
         reason: ("environment: " + ((.failed // []) | length | tostring) + " of " + ((.counts.checks // 0) | tostring) + " rows failed, more than " + ($max | tostring) + ", and no mass break could be shown about main (" + $why + ") - nothing was confirmed or judged"),
         groups: [ (.failed // [])[] | (.first_lines[0] // "(no first line)") ] | group_by(.) | map({first_line: .[0], count: length}) | sort_by(-.count) | .[0:5]}' \
    "$out" > "$out.tmp" 2>/dev/null && mv "$out.tmp" "$out"
  echo "main-health: NOT JUDGED (environment): $reds rows failed, more than $env_max_reds, and ${sample_why:-nothing could be run alone}; top first lines:" >&2
  jq -r '.groups[]? | "  \(.count)x \(.first_line)"' "$out" 2>/dev/null >&2
  exit 2
fi

# THE SPEED LINE FOR THIS COMMIT (change/speed-board, 22/11; the binary comes from the fast run on
# 23/11). One JSON line per commit on main, kept as history under the missions root and judged against
# the last ten MEASURED commits at a comparable load. It runs AFTER the verdict is written, it can never
# fail the health run, and it only uses a binary that IS this commit: a number taken with another
# commit's binary would not be about this commit (rule 1).
#
# WHICH BINARY, MEASURED 23/11 (that is why this block changed): the rule used to be "the installed
# binary, and only when installed.txt names exactly this commit". The install lags main by landings, so
# nearly every commit got four rows of 'unavailable: no binary to measure' - 071d1ab5, 899fdd47,
# fe60dc0a, 3665b1b7, e9a42d20, da912828 and ae3cbb37 in ~/Work/missions/speed-history.jsonl - and a
# board with no numbers read as fine. The fast path above has just BUILT this tree's own binary
# (scripts/lib/fast-binary.sh, stamped with this commit and identified by the stamp, not by the path),
# so that is the binary the rows run. It is asked for through the same resolver, and only a binary whose
# stamp is THIS sha is used.
#   * the tree's binary the fast run built or verified: fresh, or explicitly named by WA_BIN, and stamped
#     with $sha;
#   * else the installed one, and only when installed.txt names this commit (the old rule, kept as the
#     fallback for a machine whose build could not run);
#   * else no --bin at all: the board then says 'unavailable' and speed-stats judges that a RED row, which
#     is the honest answer for a commit nothing could measure.
if [ "${speed_deferred:-0}" != 1 ] && [ -f "$tree/scripts/speed-board.sh" ]; then
  # WHICH BINARY, MEASURED TWICE (mission speed-board-landing-kinds, 23/11). The rule used to be "the
  # installed binary, and only when installed.txt names exactly this commit", so nearly every commit got
  # four rows of 'unavailable' (071d1ab5, 899fdd47, fe60dc0a, 3665b1b7, e9a42d20, da912828, ae3cbb37 in
  # speed-history.jsonl) and a board with no numbers read as fine. Then it became "the tree's binary,
  # through scripts/lib/fast-binary.sh", which failed on 4b314af5 for a reason worth writing down:
  # main-health runs for ~20 minutes, a LANDING moved main to 3655948d while it measured, the deploy of
  # 3655948d replaced ~/.local/bin/wa - and the speed block runs at the END of that run. The plan then
  # resolved a binary that was no longer 4b314af5 and refused it, correctly, so the four live rows went
  # 'unavailable' although fast.sh at the START of the same run had printed "4b314af5 fresh: built from
  # this tree". installed.txt named 3655948d for the same reason: deploy.sh writes it as the FINAL record
  # of a deploy, so it names the last install that FINISHED - never this commit's proof, and never a
  # statement about the bytes at any path.
  #
  # So the first source is FAST'S OWN RESULT - the binary that ran this very tree, with the commit it was
  # built from and its sha256 (scripts/fast.sh:420 writes both, scripts/fast-result.mjs puts them in the
  # result as env.bin, env.commit, env.bin_sha256) - and it is used only while the bytes are still the ones
  # fast.sh graded. A path whose sha256 has changed is another build (a landing, a deploy) and is refused
  # BY NAME rather than measured as this commit. Then the plan (a binary whose stamp is $sha), then the old
  # installed.txt rule, then no --bin at all: speed-stats judges four live rows without a number a RED row,
  # which is the honest answer for a commit nothing could measure (rule 1: unknown is not yes).
  speed_bin=""; speed_source=""; speed_reason=""
  fast_bin=$(jq -r '.env.bin // empty' "$result" 2>/dev/null)
  fast_commit=$(jq -r '.env.commit // empty' "$result" 2>/dev/null)
  fast_sha=$(jq -r '.env.bin_sha256 // empty' "$result" 2>/dev/null)
  if [ -n "$fast_bin" ] && [ -x "$fast_bin" ] && [ -n "$fast_commit" ] && [ "${sha:0:${#fast_commit}}" = "$fast_commit" ]; then
    if command -v sha256sum >/dev/null 2>&1; then
      now_sha=$(sha256sum "$fast_bin" 2>/dev/null | cut -d' ' -f1)
    else
      now_sha=""
    fi
    case "$fast_sha" in
      ''|unknown)
        speed_reason="the fast run recorded no sha256 for $fast_bin, so its bytes cannot be shown to be $short" ;;
      *)
        if [ -n "$now_sha" ] && [ "$now_sha" = "$fast_sha" ]; then
          speed_bin=$fast_bin
          speed_source="the binary this run's fast path proved for $short (sha256 ${fast_sha:0:12})"
        elif [ -n "$now_sha" ]; then
          speed_reason="the binary the fast path used ($fast_bin) was sha256 ${fast_sha:0:12} and is now ${now_sha:0:12}: another build replaced it while this run measured"
        else
          speed_reason="sha256sum is not on PATH, so the fast run's binary ($fast_bin) cannot be shown to be the bytes it graded"
        fi ;;
    esac
  elif [ -n "$fast_bin" ]; then
    speed_reason="the binary of the fast run ($fast_bin) is gone, or its commit ($fast_commit) is not $short"
  fi
  if [ -z "$speed_bin" ]; then
    speed_bin=$(ROOT=$tree bash -c '
      set -u
      . "$ROOT/scripts/lib/fast-binary.sh" 2>/dev/null || exit 1
      fast_binary_plan >/dev/null 2>&1 || exit 1
      [ "${FAST_BIN_ACTION:-}" = use ] || exit 1
      case "${FAST_BIN_VERDICT:-}" in fresh|explicit) ;; *) exit 1 ;; esac
      [ -n "${FAST_BIN:-}" ] && [ -x "$FAST_BIN" ] || exit 1
      [ "${FAST_BIN_COMMIT:-}" = "$1" ] || exit 1
      printf "%s" "$FAST_BIN"
    ' _ "$sha" 2>/dev/null) || speed_bin=""
    [ -n "$speed_bin" ] && speed_source="the tree's own binary, by its stamp (scripts/lib/fast-binary.sh)"
  fi
  if [ -z "$speed_bin" ]; then
    speed_installed=$(sed -n 's/^commit=//p' "$HOME/.local/bin/installed.txt" 2>/dev/null | head -1)
    # A PREFIX COMPARISON, and it had to be repaired: installed.txt records the commit in the 8 characters
    # `wa install` writes, so the old test `[ "${sha#$speed_installed}" = "" ]` stripped those 8 from the
    # 40-character sha and compared the REMAINDER with the empty string - true only when installed.txt
    # carried all 40 characters, which it never does. Measured 23/11: every commit on main got four rows
    # of 'unavailable' even when the installed node WAS that commit (scripts/test-main-health.sh case 9 is
    # the check that fails on the old form).
    if [ -n "$speed_installed" ] && [ "${sha:0:${#speed_installed}}" = "$speed_installed" ] \
        && [ -x "$HOME/.local/bin/wa" ]; then
      speed_bin="$HOME/.local/bin/wa"
      speed_source="the installed node, and installed.txt names this commit"
    fi
  fi
  # The binary is named on main-health's stderr, WITH WHERE IT CAME FROM: a speed row whose binary nobody
  # can name is the failure scripts/lib/fast-binary.sh exists to prevent, and "where did that come from" is
  # the question the 4b314af5 hour was spent on. When there is none, the reason it could not be had goes
  # beside it, so the four RED rows have a cause and not just a verdict.
  if [ -n "$speed_bin" ]; then
    echo "main-health: speed binary $speed_bin (source: $speed_source)" >&2
  else
    echo "main-health: speed binary (none: no binary of $short on this machine${speed_reason:+ - $speed_reason}, so the four live rows are RED)" >&2
  fi
  speed_args=(--measure --root "$tree" --sha "$sha")
  [ -n "$speed_bin" ] && speed_args+=(--bin "$speed_bin")
  WA_MISSIONS_ROOT="$missions" bash "$tree/scripts/speed-board.sh" "${speed_args[@]}" \
    >> "$root/speed-$short.log" 2>&1 || true
  # The board's own last line, and any RED row, on stderr: main-health's stdout stays its one verdict.
  grep -E '^speed-board:' "$root/speed-$short.log" 2>/dev/null | tail -n 8 | sed 's/^/main-health: /' >&2 || true
fi

ok=$(jq -r '.ok' "$out" 2>/dev/null)
rows=$(jq -r '(.failed // []) | map(.row) | join(" ")' "$out" 2>/dev/null)
if [ "$ok" = true ]; then
  echo "main-health: green at $short ($seconds s, $(jq -r '.counts.checks // "?"' "$out") checks) -> $out"
  exit 0
fi
echo "main-health: MAIN RED at $short: $rows ($seconds s) -> $out"
exit 1
