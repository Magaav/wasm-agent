#!/usr/bin/env bash
# THE TRAIN HAS PRIORITY (Fable 30/11, five-lanes step 4). Work beside the train - factory health's full suite,
# the release lane's artifact builds - runs through this (workers and proofs: scripts/lib/low-priority.sh):
#
#   bash scripts/background-lane.sh <command...>
#
# on half the cores (the upper half: taskset), at SCHED_IDLE (chrt --idle: it runs only on CPU nobody else wants),
# nice 19, idle IO class (ionice -c3), and - where the user's systemd answers - in its own scope with CPUWeight=1 and
# IOWeight=1. Measured 30/11 before this: a ship's checks went 190 s -> 394 s at load 8-10 with health beside them.
# WA_BG_LANE=0 runs the command as it is (tests; a run that must finish).
# WA_BG_LANE_DRY=1 prints the command line it would exec and exits 0.
set -uo pipefail
[ $# -gt 0 ] || { echo "usage: background-lane.sh <command...>" >&2; exit 2; }
[ "${WA_BG_LANE:-1}" = 0 ] && exec "$@"
# NO LOCK THE TRAIN WAITS ON. A SCHED_IDLE process holding a lock a ship needs is a priority inversion: the ship
# waits on work that only runs when the CPU is idle. Two locks are shared on this node, and the lane takes neither:
# - the node build lock (scripts/lib/build-target.sh wa_build_host_lock): announced as held, so the lane's builds
#   do not queue on it and never make a ship's build queue behind them;
# - the component source lock (build-components.sh, <component build root>/.src.lock): the lane builds components in
#   a build root of its own, <default>-background (cold once, warm after).
here_bl="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
export WA_BUILD_HOST_LOCK_HELD=1
# BUILDS BESIDE THE LEASE ARE CAPPED (Fable 01/12 09:47: load 28 on 16 cores - three background builds asked for 48):
# cargo and the test runner get WA_BG_JOBS (4) jobs each unless the caller set them.
export CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-${WA_BG_JOBS:-4}}" WA_FAST_JOBS="${WA_FAST_JOBS:-${WA_BG_JOBS:-4}}"
if [ -z "${WA_COMPONENT_BUILD_ROOT:-}" ] && . "$here_bl/lib/component-build-root.sh" 2>/dev/null; then
  export WA_COMPONENT_BUILD_ROOT="$(wa_component_build_root_default)-background"
fi
prefix=()
if [ "${WA_BG_SCOPE:-1}" != 0 ] && command -v systemd-run >/dev/null 2>&1 \
   && systemd-run --user --scope --quiet -p CPUWeight=1 true >/dev/null 2>&1; then
  prefix+=(systemd-run --user --scope --quiet -p CPUWeight=1 -p IOWeight=1)
fi
n=$(nproc 2>/dev/null || echo 1)
if [ "$n" -ge 2 ] && command -v taskset >/dev/null 2>&1; then prefix+=(taskset -c "$(( n / 2 ))-$(( n - 1 ))"); fi
command -v chrt >/dev/null 2>&1 && prefix+=(chrt --idle 0)
prefix+=(nice -n 19)
command -v ionice >/dev/null 2>&1 && prefix+=(ionice -c3)
if [ "${WA_BG_LANE_DRY:-}" = 1 ]; then printf '%s\n' "${prefix[*]} $*"; printf 'env WA_BUILD_HOST_LOCK_HELD=%s WA_COMPONENT_BUILD_ROOT=%s\n' "$WA_BUILD_HOST_LOCK_HELD" "${WA_COMPONENT_BUILD_ROOT:-}"; printf 'caps CARGO_BUILD_JOBS=%s WA_FAST_JOBS=%s\n' "$CARGO_BUILD_JOBS" "$WA_FAST_JOBS"; exit 0; fi
exec "${prefix[@]}" "$@"
