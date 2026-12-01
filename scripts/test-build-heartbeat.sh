#!/usr/bin/env bash
# A build is not a stall (scripts/lib/build-target.sh wa_build_host_lock, 01/12): while it waits for the node build
# lock or compiles, it says so every WA_BUILD_HEARTBEAT_S; it returns the build's own status; the heartbeat dies with it.
set -uo pipefail
here="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/build-heartbeat-XXXXXX"); trap 'rm -rf -- "$tmp"' EXIT
export WASM_AGENT_HOME="$tmp"
. "$here/scripts/lib/build-target.sh"
fail=0
out=$(WA_BUILD_HEARTBEAT_S=1 wa_build_host_lock bash -c 'sleep 3; exit 7' 2>&1); rc=$?
[ "$rc" = 7 ] && echo "ok - the build's own status comes back" || { echo "FAIL status $rc"; fail=1; }
n=$(printf '%s' "$out" | grep -c 'still in the build after')
[ "$n" -ge 2 ] && echo "ok - a 3 s build under a 1 s heartbeat says it is building ($n lines)" || { echo "FAIL beats $n: $out"; fail=1; }
before=$(printf '%s' "$out" | grep -c 'still in the build'); sleep 2
out2=$(WA_BUILD_HEARTBEAT_S=1 wa_build_host_lock true 2>&1)
[ -z "$out2" ] && echo "ok - a build quicker than the heartbeat prints nothing" || { echo "FAIL quick build printed: $out2"; fail=1; }
exit $fail
