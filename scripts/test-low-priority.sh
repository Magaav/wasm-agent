#!/usr/bin/env bash
# scripts/lib/low-priority.sh (Fable 01/12): nice 19 + idle IO + 4 jobs, the pid kept; every launcher beside the lease uses it.
set -uo pipefail
here="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
fail=0; ok() { echo "ok - $1"; }; bad() { echo "FAIL $1"; fail=1; }
dry=$(env -u CARGO_BUILD_JOBS -u WA_FAST_JOBS -u WA_LOW_JOBS WA_LOW_CORES=16 WA_LOW_LOAD=28 WA_LOW_PRIORITY_DRY=1 bash "$here/scripts/lib/low-priority.sh" true)
printf '%s' "$dry" | grep -q '^nice -n 19' && ok "nice 19" || bad "no nice 19: $dry"
command -v ionice >/dev/null 2>&1 && { printf '%s' "$dry" | grep -q 'ionice -c3' && ok "idle IO" || bad "no ionice -c3: $dry"; }
printf '%s' "$dry" | grep -q 'CARGO_BUILD_JOBS=4 WA_FAST_JOBS=4' && ok "under load (28 on 16 cores) builds and runners are capped at 4, as on 01/12" || bad "caps under load: $dry"
# LOW IS BEHIND, NOT FEW (07/12): the cap is what the machine is not using - cores - load - 2, floor 4, ceiling 3/4.
lowjobs() { env -u CARGO_BUILD_JOBS -u WA_FAST_JOBS -u WA_LOW_JOBS "$@" WA_LOW_PRIORITY_DRY=1 bash "$here/scripts/lib/low-priority.sh" true | sed -n 's/^CARGO_BUILD_JOBS=\([0-9]*\) WA_FAST_JOBS=\([0-9]*\) .*/\1 \2/p'; }
[ "$(lowjobs WA_LOW_CORES=16 WA_LOW_LOAD=0)" = "12 12" ] && ok "an idle 16-core machine gives a low run 12 jobs (three quarters)" || bad "idle: $(lowjobs WA_LOW_CORES=16 WA_LOW_LOAD=0)"
[ "$(lowjobs WA_LOW_CORES=16 WA_LOW_LOAD=9)" = "5 5" ] && ok "a half-busy machine gives what is left (16 - 9 - 2)" || bad "half busy: $(lowjobs WA_LOW_CORES=16 WA_LOW_LOAD=9)"
[ "$(lowjobs WA_LOW_CORES=16 WA_LOW_LOAD=12)" = "4 4" ] && ok "a second low run beside a first one finds the floor, so two do not ask for 24" || bad "second run: $(lowjobs WA_LOW_CORES=16 WA_LOW_LOAD=12)"
[ "$(lowjobs WA_LOW_CORES=4 WA_LOW_LOAD=0)" = "4 4" ] && ok "a small machine keeps the old 4" || bad "small: $(lowjobs WA_LOW_CORES=4 WA_LOW_LOAD=0)"
[ "$(lowjobs WA_LOW_CORES=16 WA_LOW_LOAD=garbage)" = "4 4" ] && ok "an unreadable load is read as a busy machine" || bad "unreadable load: $(lowjobs WA_LOW_CORES=16 WA_LOW_LOAD=garbage)"
[ "$(lowjobs WA_LOW_CORES=16 WA_LOW_LOAD=0 WA_LOW_JOBS=6)" = "6 6" ] && ok "WA_LOW_JOBS still decides when it is set" || bad "explicit: $(lowjobs WA_LOW_CORES=16 WA_LOW_LOAD=0 WA_LOW_JOBS=6)"
dry2=$(env -u WA_COMPONENT_BUILD_ROOT WA_LOW_PRIORITY_DRY=1 bash "$here/scripts/lib/low-priority.sh" true)
printf '%s' "$dry2" | grep -q 'WA_COMPONENT_BUILD_ROOT=.*-background ' && ok "components build in a root the lease does not lock" || bad "component root: $dry2"
dry3=$(env -u WA_SHIP_BASE_NAME WA_LOW_PRIORITY_DRY=1 bash "$here/scripts/lib/low-priority.sh" true)
printf '%s' "$dry3" | grep -q 'WA_SHIP_BASE_NAME=ship-base-background$' && ok "red rows re-run on main in a base tree the lease does not lock" || bad "base tree: $dry3"
grep -q 'base_tree="$items/$base_name"' "$here/scripts/ship-check.sh" && ok "ship-check takes its base tree and lock by that name" || bad "ship-check base name"
# The nice value from /proc/<pid>/stat (field 19), not ps: under SCHED_IDLE (the health lane, background-lane.sh) ps
# prints "-" for the nice column though the value is set (measured 01/12: health red "ran as: 4 -" at 83d96465, 5x).
n=$(env -u CARGO_BUILD_JOBS WA_LOW_JOBS=4 bash "$here/scripts/lib/low-priority.sh" bash -c 'echo "$CARGO_BUILD_JOBS $(awk "{print \$19}" /proc/$$/stat)"')
[ "$(echo $n)" = "4 19" ] && ok "the command runs at nice 19 with 4 jobs" || bad "ran as: $n"
bash "$here/scripts/lib/low-priority.sh" bash -c 'sleep 1; :' & p=$!; sleep 0.3
case "$(ps -o args= -p $p)" in "bash -c sleep 1; :") ok "exec: the launcher's pid is the command's own" ;; *) bad "pid $p is $(ps -o args= -p $p)" ;; esac
wait $p
c=$(grep -c 'lib/low-priority.sh" bash "$M/' "$here/scripts/mission.sh"); [ "$c" = 3 ] && ok "mission.sh start (both) and amend launch low" || bad "mission.sh launches low: $c of 3"
# THREE PROOF SITES (lease-is-seconds): the off-lease line, the door, and the worker's own tree (prove).
c=$(grep -c 'LOW_CMD(SHIP_CHECK)' "$here/scripts/landing-queue.mjs"); [ "$c" = 3 ] && grep -q 'bash scripts/lib/low-priority.sh ${command}; else nice -n 19 ionice -c3' "$here/scripts/landing-queue.mjs" && ok "the off-lease, door and worker proofs run low (nice 19 + idle IO where the tree has no wrapper)" || bad "proofs low: $c of 3"
exit $fail
