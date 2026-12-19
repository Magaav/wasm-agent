#!/usr/bin/env bash
# A `wa` COMMAND LEAVES NO PROCESS BEHIND WHEN IT RETURNS (06/12).
#
# MEASURED on avell 06/12: `wa factory` starts wa-operations-supervisor to run its git commands and exits; the
# supervisor noticed its dead owner on a 500 ms watchdog tick, so for half a second it was a process in the caller's
# group. The agent's shell tool fails a command that leaves one behind, and so `wa factory` - the command written to
# tell an agent where the factory stands - and `wa session park` were reported as failures every time they ran.
#
# What this row holds, with the binary under test and a scratch home:
#   * the command really started a supervisor of its own (or the row proves nothing, and says SKIP);
#   * the moment the command returns, no supervisor naming it as owner exists - checked at once, with no sleep;
#   * the supervisor's own log says the owner told it, not that the watchdog found the owner gone.
#
#   bash scripts/test-cli-leaves-no-supervisor.sh <wa binary>
set -uo pipefail
bin=${1:-${WA_BIN:-}}
[ -n "$bin" ] && [ -x "$bin" ] || { echo "SKIP cli-leaves-no-supervisor: no wa binary was named"; exit 0; }
[ -x "$(dirname "$bin")/wa-operations-supervisor" ] || command -v wa-operations-supervisor >/dev/null 2>&1 \
  || { echo "SKIP cli-leaves-no-supervisor: wa-operations-supervisor is not beside $bin nor on PATH"; exit 0; }
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
scratch=$(mktemp -d "${WA_TEST_ROOT:-${TMPDIR:-/tmp}}/cli-supervisor.XXXXXX") || exit 1
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$scratch/.wasm-agent"
failed=0; checks=0
ok() { checks=$((checks + 1)); if [ "$1" = 0 ]; then echo "ok   $2"; else failed=$((failed + 1)); echo "FAIL $2${3:+: $3}"; fi; }

cd "$root" || exit 1
# In the background only to learn its pid; the row waits for it before it looks.
HOME="$scratch" WASM_AGENT_HOME="$scratch" "$bin" factory </dev/null >"$scratch/out" 2>&1 &
pid=$!
wait "$pid"; rc=$?
left=$(pgrep -af "wa-operations-supervisor .*--owner-pid $pid( |\$)" || true)
log="$scratch/.wasm-agent/operations-supervisor.log"
if [ ! -s "$log" ] && [ -z "$left" ] && ! ls "$scratch/.wasm-agent"/operations-supervisor*.json >/dev/null 2>&1; then
  echo "SKIP cli-leaves-no-supervisor: wa factory started no supervisor here (exit $rc), so there is nothing to hold"
  exit 0
fi
[ -z "$left" ]; ok $? "no supervisor of the command is alive the moment it returns" "$left"
grep -q 'the owner said it is exiting' "$log" 2>/dev/null; ok $? "the supervisor left because its owner told it" "$(tail -n 2 "$log" 2>/dev/null | tr '\n' ' ')"
! grep -q "owner $pid is gone" "$log" 2>/dev/null; ok $? "and not because the watchdog found the owner dead"

echo "cli leaves no supervisor: $checks checks, $failed failed"
[ "$failed" = 0 ]
