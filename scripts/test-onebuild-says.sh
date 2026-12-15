#!/usr/bin/env bash
# The node build lock says it is busy BEFORE the wait, and a child refused the lock is told both ways out (15/12).
# Hermetic: wa_build_root is overridden to a scratch dir, so the real node lock is never touched.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/wa-onebuild-says.XXXXXX"); trap 'rm -rf "$T"' EXIT
. "$ROOT/scripts/lib/build-target.sh"
wa_build_root() { printf '%s' "$T"; }
pass=0; fail=0
ok() { if eval "$1"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL onebuild-says: $2"; fi; }
command -v flock >/dev/null || { echo "onebuild-says: skip (no flock)"; exit 0; }

# 1. a free lock: nothing said, the command runs
out=$(wa_build_host_lock echo ran 2>&1)
ok '[ "$out" = ran ]' 'a free lock runs the command and says nothing'

# 2. a held lock: the busy line comes before the command, and names the bound
( flock -o 9; sleep 2 ) 9>>"$T/build.lock" & holder=$!
sleep 0.3
out=$(WA_BUILD_HOST_LOCK_WAIT=10 wa_build_host_lock echo ran 2>&1)
wait "$holder"
ok 'printf "%s" "$out" | head -1 | grep -q "another build holds the node build lock; queueing (up to 10s"' 'a held lock is named before the wait'
ok 'printf "%s" "$out" | tail -1 | grep -q "^ran$"' 'and the command still runs once the lock frees'

# 3. a child with no grant: refused by name, with both ways out
out=$(WASM_AGENT_BUILD_LOCK=refuse wa_build_host_lock echo ran 2>&1); rc=$?
ok '[ "$rc" = 3 ] && ! printf "%s" "$out" | grep -q "^ran$"' 'an ungranted child builds nothing'
ok 'printf "%s" "$out" | grep -q "spawn(prompt, {build=true})" && printf "%s" "$out" | grep -q "wa factory land <branch>"' 'and is told the grant and the hand-off'

[ "$fail" = 0 ] || exit 1
echo "onebuild-says: $pass checks ok"
