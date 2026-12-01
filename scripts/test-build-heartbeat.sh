#!/usr/bin/env bash
# wa_build_host_lock returns the build's own status, and a draining check pool prints every check's lines in order.
# (Its heartbeats left with solo/stall-by-progress: the watchdog counts output, CPU and lock waits as progress, and a
# heartbeat inside a build held a caller's output pipe 120 s after every build, 01/12.)
set -uo pipefail
here="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/build-heartbeat-XXXXXX"); trap 'rm -rf -- "$tmp"' EXIT
export WASM_AGENT_HOME="$tmp"
. "$here/scripts/lib/build-target.sh"
fail=0
s=$(date +%s); wa_build_host_lock bash -c 'exit 7' >/dev/null 2>&1; rc=$?
[ "$rc" = 7 ] && echo "ok - the build's own status comes back" || { echo "FAIL status $rc"; fail=1; }
o=$(wa_build_host_lock bash -c 'echo built' 2>/dev/null); [ "$o" = built ] && [ $(( $(date +%s) - s )) -lt 10 ] && echo "ok - a build's output ends with the build (nothing holds the pipe)" || { echo "FAIL pipe held: $o"; fail=1; }
fns=$(awk '/^check\(\) \{/,/^}/; /^check_drain\(\) \{/,/^}/' "$here/scripts/fast.sh")
out3=$(work=$(mktemp -d "$tmp/pool-XXXX"); mkdir -p "$work/checks"; check_jobs=2; check_seq=0; check_pending=""
  ran=0 fails=0 skipped=0 envfails=0 failed_rows=""
  check_now() { sleep 1; echo "ok $1"; }
  eval "$fns"
  check one true; check two true; check_drain; echo "drained ran=$ran")
printf '%s' "$out3" | grep -q '^ok one' && printf '%s' "$out3" | grep -q '^ok two' && printf '%s' "$out3" | grep -q drained \
  && echo "ok - the pool prints every check's lines when it drains" || { echo "FAIL pool output: $out3"; fail=1; }
exit $fail
