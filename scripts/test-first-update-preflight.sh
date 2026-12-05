#!/usr/bin/env bash
# THE FIRST-UPDATE PRE-FLIGHT REFUSES A DIRTY BOX AND CATCHES A REPLACED PAIR (03/12, R7).
#
#   bash scripts/test-first-update-preflight.sh
#
# scripts/first-update-preflight.sh is what a node whose INSTALLED sentinel predates "an answered request is never
# re-queued" runs around its first update. This row proves its three answers on a scratch install and box: a parked
# request refuses `record`; a clean box records; `check` passes on the pair an update kept and refuses a pair a
# redeploy of the running commit wrote over it (run C1). Hermetic: files only, no node, no sentinel.
set -uo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/wa-first-update-preflight-XXXXXX")" || exit 1
trap 'rm -rf "$WORK"' EXIT
checks=0; failed=0
check() { if eval "$1"; then checks=$((checks + 1)); else failed=$((failed + 1)); echo "FAIL test-first-update-preflight: $2" >&2; fi; }
INS="$WORK/bin"; BOX="$WORK/home/.wasm-agent/sentinel"
mkdir -p "$INS/rollback" "$INS/lua-core" "$BOX/requeue" "$BOX/requests" "$BOX/claimed"
for p in wa wa-sentinel wa-term wa-operations-supervisor; do printf 'old %s\n' "$p" > "$INS/$p"; printf 'stale %s\n' "$p" > "$INS/rollback/$p"; done
printf 'commit=81611d2a\nsha256=%s\n' "$(sha256sum < "$INS/wa" | awk '{print $1}')" > "$INS/installed.txt"
printf 'capabilities x\ncommit 42cf4aa92\n' > "$INS/lua-core/manifest.txt"
pf() { WA_INSTALL_DIR="$INS" WASM_AGENT_HOME="$WORK/home" bash "$ROOT_DIR/scripts/first-update-preflight.sh" "$@" 2>&1; }

printf '{}' > "$BOX/requeue/1796331353904341996-2769132-00000000000000000000.json"
OUT="$(pf record "$WORK/pair.rec")"; RC=$?
check '[ "$RC" = 1 ] && printf "%s" "$OUT" | grep -q "requeue is not empty" && [ ! -f "$WORK/pair.rec" ]' "a parked request did not refuse record (rc=$RC): $OUT"
rm -f "$BOX/requeue/"*
printf '{"1796331353904341996-2769132-00000000000000000000":{"problem":"x"}}' > "$BOX/observation-problems.json"
OUT="$(pf record "$WORK/pair.rec")"; RC=$?
check '[ "$RC" = 1 ] && printf "%s" "$OUT" | grep -q "unobserved installer"' "an unobserved installer did not refuse record (rc=$RC): $OUT"
printf '{}' > "$BOX/observation-problems.json"
OUT="$(pf record "$WORK/pair.rec")"; RC=$?
check '[ "$RC" = 0 ] && grep -q "^commit=81611d2a" "$WORK/pair.rec"' "a clean box did not record (rc=$RC): $OUT"

# the update keeps the pair it replaced (what scripts/lib/rollback-pair.sh does), then installs the new programs
for p in wa wa-sentinel wa-term wa-operations-supervisor; do cp -p "$INS/$p" "$INS/rollback/$p"; printf 'new %s\n' "$p" > "$INS/$p"; done
cp -p "$INS/installed.txt" "$INS/rollback/installed.txt"; mkdir -p "$INS/rollback/lua-core"; cp -p "$INS/lua-core/manifest.txt" "$INS/rollback/lua-core/"
OUT="$(pf check "$WORK/pair.rec")"; RC=$?
check '[ "$RC" = 0 ]' "check refused the pair the update kept (rc=$RC): $OUT"
# run C1: a redeploy of the running commit wrote the install over the pair
for p in wa wa-sentinel; do cp -p "$INS/$p" "$INS/rollback/$p"; done
printf 'commit=4ae76504\n' > "$INS/rollback/installed.txt"
OUT="$(pf check "$WORK/pair.rec")"; RC=$?
check '[ "$RC" = 1 ] && printf "%s" "$OUT" | grep -q "rollback/wa is" && printf "%s" "$OUT" | grep -q "names 4ae76504"' "check did not refuse a pair overwritten by a redeploy (rc=$RC): $OUT"
[ "$failed" = 0 ] || { echo "FAIL test-first-update-preflight: $failed of $((checks + failed)) checks failed" >&2; exit 1; }
echo "first-update preflight ok: $checks checks"
