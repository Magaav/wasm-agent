#!/usr/bin/env bash
# scripts/lib/low-priority.sh (Fable 01/12): nice 19 + idle IO + load-aware job caps, the pid kept; every launcher beside the lease uses it.
set -uo pipefail
here="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
fail=0; ok() { echo "ok - $1"; }; bad() { echo "FAIL $1"; fail=1; }
# One dry run per load case. Check the exit as well as both complete job counts.
low="$here/scripts/lib/low-priority.sh"
preview() {
  env -u CARGO_BUILD_JOBS -u WA_FAST_JOBS -u WA_LOW_JOBS -u WA_COMPONENT_BUILD_ROOT -u WA_SHIP_BASE_NAME \
    WA_LOW_PRIORITY_DRY=1 "$@" bash "$low" true
}
has_caps() {
  # Only one command line and one summary: a conflicting second summary is a failure.
  local summary=${1#*$'\n'}
  [[ $summary != "$1" && $summary != *$'\n'* && $summary == "CARGO_BUILD_JOBS=$2 WA_FAST_JOBS=$2 "* ]]
}
check_jobs() {
  local jobs=$1 label=$2 dry
  shift 2
  dry=$(preview "$@") || { bad "preview $* exited $?: $dry"; return; }
  has_caps "$dry" "$jobs" && ok "$label" || bad "$*: $dry"
}
# The same launch under load must also use the background component and base trees.
dry=$(preview WA_LOW_CORES=16 WA_LOW_LOAD=28) || bad "loaded preview exited $?: $dry"
[[ $dry == 'nice -n 19 '* ]] && ok "nice 19" || bad "no nice 19: $dry"
if command -v ionice >/dev/null 2>&1; then
  [[ $dry == *'ionice -c3 '* ]] && ok "idle IO" || bad "no ionice -c3: $dry"
fi
has_caps "$dry" 4 && ok "under load (28 on 16 cores) builds and runners are capped at 4, as on 01/12" || bad "caps under load: $dry"
# LOW IS BEHIND, NOT FEW: cores - load - 2, floor 4, ceiling 3/4.
check_jobs 12 'an idle 16-core machine gives a low run 12 jobs (three quarters)' WA_LOW_CORES=16 WA_LOW_LOAD=0
check_jobs 5 'a half-busy machine gives what is left (16 - 9 - 2)' WA_LOW_CORES=16 WA_LOW_LOAD=9
check_jobs 4 'a second low run beside a first one finds the floor, so two do not ask for 24' WA_LOW_CORES=16 WA_LOW_LOAD=12
check_jobs 4 'a small machine keeps the old 4' WA_LOW_CORES=4 WA_LOW_LOAD=0
check_jobs 4 'an unreadable load is read as a busy machine' WA_LOW_CORES=16 WA_LOW_LOAD=garbage
check_jobs 6 'WA_LOW_JOBS still decides when it is set' WA_LOW_CORES=16 WA_LOW_LOAD=0 WA_LOW_JOBS=6
[[ $dry == *'WA_COMPONENT_BUILD_ROOT='*'-background '* ]] && ok "components build in a root the lease does not lock" || bad "component root: $dry"
[[ $dry == *' WA_SHIP_BASE_NAME=ship-base-background' ]] && ok "red rows re-run on main in a base tree the lease does not lock" || bad "base tree: $dry"

grep -q 'base_tree="$items/$base_name"' "$here/scripts/ship-check.sh" && ok "ship-check takes its base tree and lock by that name" || bad "ship-check base name"
# The nice value from /proc/<pid>/stat (field 19), not ps: under SCHED_IDLE (the health lane, background-lane.sh) ps
# prints "-" for the nice column though the value is set (measured 01/12: health red "ran as: 4 -" at 83d96465, 5x).
if n=$(env -u CARGO_BUILD_JOBS WA_LOW_JOBS=4 bash "$low" bash -c 'echo "$CARGO_BUILD_JOBS $(awk "{print \$19}" /proc/$$/stat)"'); then
  [ "$n" = "4 19" ] && ok "the command runs at nice 19 with 4 jobs" || bad "ran as: $n"
else
  bad "nice probe exited $?"
fi
bash "$low" bash -c 'sleep 1; :' & p=$!; sleep 0.3
case "$(ps -o args= -p $p)" in "bash -c sleep 1; :") ok "exec: the launcher's pid is the command's own" ;; *) bad "pid $p is $(ps -o args= -p $p)" ;; esac
wait "$p" || bad "pid $p exited $?"
c=$(grep -c 'lib/low-priority.sh" bash "$M/' "$here/scripts/mission.sh"); [ "$c" = 3 ] && ok "mission.sh start (both) and amend launch low" || bad "mission.sh launches low: $c of 3"
# THREE PROOF SITES (lease-is-seconds): the off-lease line, the door, and the worker's own tree (prove).
c=$(grep -c 'LOW_CMD(SHIP_CHECK)' "$here/scripts/landing-queue.mjs"); [ "$c" = 3 ] && grep -q 'bash scripts/lib/low-priority.sh ${command}; else nice -n 19 ionice -c3' "$here/scripts/landing-queue.mjs" && ok "the off-lease, door and worker proofs run low (nice 19 + idle IO where the tree has no wrapper)" || bad "proofs low: $c of 3"
exit $fail
