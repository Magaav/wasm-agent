#!/usr/bin/env bash
# EVERYTHING BESIDE THE LEASE RUNS LOW (Fable 01/12 09:47: 5-min load 28 on 16 cores tripled the lease's seconds).
#   bash scripts/lib/low-priority.sh <command...>
# runs the command at nice 19, idle IO class (ionice -c3), with cargo and the test runner capped at WA_LOW_JOBS (4)
# jobs unless the caller set them - so three of these cannot ask for 48 cores. Every factory launcher uses it: workers
# (mission.sh start/amend), the off-lease and door proofs. The lease holder's checks are the one caller that does not.
# Health's suite uses the stronger scripts/background-lane.sh (SCHED_IDLE, half the cores), with the same cap.
# Not SCHED_IDLE here: a proof at load 28 must still make progress, or the no-progress watchdog calls it stalled.
# exec all the way, so the pid a launcher records is the command's own.
# WA_LOW_PRIORITY_DRY=1 prints the command line and the caps, and exits 0.
set -uo pipefail
[ $# -gt 0 ] || { echo "usage: low-priority.sh <command...>" >&2; exit 2; }
# Red rows re-run on main in a base tree of their own, never on the lease's (scripts/ship-check.sh, 01/12).
# The node build lock is the lease's (scripts/factory-locks.tsv build-host, lease-only): low work never queues on it.
export WA_BUILD_HOST_LOCK_HELD=1
export WA_SHIP_BASE_NAME="${WA_SHIP_BASE_NAME:-ship-base-background}"
# HOW MANY JOBS "LOW" IS (07/12). It was the constant 4, chosen on 01/12 at load 28 - and it stayed 4 on an idle
# machine: measured 07/12 on avell (16 cores, 1-minute load 0.11), a proof ran 117 rows at ~3.5 at a time for 181 s
# and compiled a cold host at 4 rustc for 211 s. Low means BEHIND everything else, which nice 19 and the idle IO class
# already say; it does not have to mean few. So the cap is what the machine is not using: cores - load - 2 (the two are
# the node and the lease), never under the old 4 and never over three quarters of the cores, so a second low run that
# starts beside the first still finds the floor. At load 28 this is 4, as it was. WA_LOW_JOBS still decides when set.
wa_low_jobs() {
  local cores load free top
  cores=${WA_LOW_CORES:-$(nproc 2>/dev/null || echo 4)}
  load=${WA_LOW_LOAD:-$(awk '{ printf "%d", $1 + 0.5 }' /proc/loadavg 2>/dev/null || echo "$cores")}
  case "$cores" in ''|*[!0-9]*) cores=4 ;; esac
  case "$load" in ''|*[!0-9]*) load=$cores ;; esac
  free=$(( cores - load - 2 )); top=$(( cores * 3 / 4 ))
  [ "$free" -gt "$top" ] && free=$top
  [ "$free" -lt 4 ] && free=4
  printf '%s' "$free"
}
WA_LOW_JOBS="${WA_LOW_JOBS:-$(wa_low_jobs)}"
export CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-$WA_LOW_JOBS}" WA_FAST_JOBS="${WA_FAST_JOBS:-$WA_LOW_JOBS}"
# NO LOCK THE LEASE WAITS ON (01/12 10:01: #279 on the lease was refused "stalled" - its component build sat 900 s on
# <component build root>/.src.lock behind nice-19 worker builds). Low work builds components in a root of its own,
# <default>-background (the one background-lane.sh uses), so the lease's root has only the lease on it.
here_lp="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
if [ -z "${WA_COMPONENT_BUILD_ROOT:-}" ] && . "$here_lp/component-build-root.sh" 2>/dev/null; then
  export WA_COMPONENT_BUILD_ROOT="$(wa_component_build_root_default)-background"
fi
prefix=(nice -n 19)
command -v ionice >/dev/null 2>&1 && prefix+=(ionice -c3)
if [ "${WA_LOW_PRIORITY_DRY:-}" = 1 ]; then
  printf '%s\n' "${prefix[*]} $*"; printf 'CARGO_BUILD_JOBS=%s WA_FAST_JOBS=%s WA_COMPONENT_BUILD_ROOT=%s WA_SHIP_BASE_NAME=%s\n' "$CARGO_BUILD_JOBS" "$WA_FAST_JOBS" "${WA_COMPONENT_BUILD_ROOT:-}" "$WA_SHIP_BASE_NAME"; exit 0
fi
exec "${prefix[@]}" "$@"
