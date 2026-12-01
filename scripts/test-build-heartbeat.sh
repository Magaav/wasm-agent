#!/usr/bin/env bash
# wa_build_host_lock returns the build's own status; a draining check pool in fast.sh names the checks still running.
# (No heartbeat inside wa_build_host_lock: its orphaned sleep held a caller's output pipe 120 s after every build, 01/12.)
set -uo pipefail
here="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/build-heartbeat-XXXXXX"); trap 'rm -rf -- "$tmp"' EXIT
export WASM_AGENT_HOME="$tmp"
. "$here/scripts/lib/build-target.sh"
fail=0
out=$(WA_BUILD_HEARTBEAT_S=1 wa_build_host_lock bash -c 'sleep 3; exit 7' 2>&1); rc=$?
[ "$rc" = 7 ] && echo "ok - the build's own status comes back" || { echo "FAIL status $rc"; fail=1; }
# The contract-check pool: the real check()/check_drain() from fast.sh, a stub check_now that takes 3 s.
fns=$(awk '/^check\(\) \{/,/^}/; /^check_drain\(\) \{/,/^}/' "$here/scripts/fast.sh")
out3=$(work=$(mktemp -d "$tmp/pool-XXXX"); mkdir -p "$work/checks"; check_jobs=2; check_seq=0; check_pending=""
  ran=0 fails=0 skipped=0 envfails=0 failed_rows=""
  check_now() { sleep 3; echo "ok $1"; }
  eval "$fns"
  WA_BUILD_HEARTBEAT_S=1 check slow-one true; WA_BUILD_HEARTBEAT_S=1 check slow-two true
  WA_BUILD_HEARTBEAT_S=1 check_drain; echo "drained ran=$ran")
printf '%s' "$out3" | grep -q 'checks still running after .*slow-one' && ok3=1 || ok3=0
[ "$ok3" = 1 ] && echo "ok - a draining check pool names the checks still running" || { echo "FAIL pool heartbeat: $out3"; fail=1; }
printf '%s' "$out3" | grep -q '^ok slow-two' && printf '%s' "$out3" | grep -q 'drained' && echo "ok - the pool still prints every check's lines after the heartbeat" || { echo "FAIL pool output: $out3"; fail=1; }
exit $fail
