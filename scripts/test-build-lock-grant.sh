#!/usr/bin/env bash
# THE QUEUE HALF OF THE build LOCK GRANT (docs/EVOLUTION-PLAN.md section 1), proved where a background
# holder is allowed: this is a check, so it runs in a real shell rather than through the row's contained
# bash dispatch (which answers an empty table for a command that backgrounds a job - measured 12/12, the
# reason scripts/test-spawn-locks.lua asserts the refusal half and this file asserts the queue half).
#
# The law: a granted child QUEUES behind the node-wide build lock, exactly as every build always did. A
# grant buys the right to queue, never a bypass - so the wait must be visible and the command must run.
set -u
cd "$(dirname "$0")/.." || exit 1
. scripts/lib/build-target.sh

lock=$(wa_build_lock_path)
mkdir -p "$(dirname "$lock")" 2>/dev/null || true
[ -n "$lock" ] || { echo "test-build-lock-grant: no lock path"; exit 1; }

# 1. A child that was NOT granted the lock is refused BY NAME and builds nothing.
refused=$(WASM_AGENT_BUILD_LOCK=refuse wa_build_host_lock true 2>&1)
rc=$?
case "$refused" in
  *build_lock_not_granted*) : ;;
  *) echo "test-build-lock-grant: the ungranted child was not refused by name: $refused"; exit 1 ;;
esac
[ "$rc" -ne 0 ] || { echo "test-build-lock-grant: the ungranted child's build ran (exit $rc)"; exit 1; }

# 2. A granted child QUEUES behind a build already holding the lock, and its command then runs.
holder_out=$(mktemp)
( flock -o "$lock" sleep 3; echo held > "$holder_out" ) &
holder=$!
sleep 0.3
queued=$(WASM_AGENT_BUILD_LOCK=queue wa_build_host_lock true 2>&1)
qrc=$?
wait "$holder" 2>/dev/null
rm -f "$holder_out"
case "$queued" in
  *waited*) : ;;
  *) echo "test-build-lock-grant: a granted child did not report the queue it waited in: $queued"; exit 1 ;;
esac
[ "$qrc" -eq 0 ] || { echo "test-build-lock-grant: the granted child's command did not run (exit $qrc): $queued"; exit 1; }

echo "test-build-lock-grant: ok (ungranted refused by name; granted queued and ran)"
