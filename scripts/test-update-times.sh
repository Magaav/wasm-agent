#!/usr/bin/env bash
# WHERE AN UPDATE'S SECONDS WENT IS IN ITS RESULT (C3, Fable 03/12).
#
#   bash scripts/test-update-times.sh
#
# The result line counts from the person's command to the node answering on the new build, and says how much of
# that was waiting for a running turn. Both ends inside the installer are kept by scripts/lib/update-times.sh:
# upgrade.sh records the idle wait (every way the wait ends) and the moment the new build answered; deploy.sh
# clears the file before any upgrade.sh call and folds it into deploy-result.json and the request's own result.
# Claims:
#   1. the lib: reset, idle, healthy -> the JSON members, whole numbers; nothing recorded -> null, never invented;
#   2. deploy.sh's OWN write_result (extracted and run with stubs) writes valid JSON carrying them, to the shared
#      result and to deploy-protocol/<id>/result.json;
#   3. upgrade.sh records the idle wait after the wait loop AND on every exit out of it, and marks healthy right
#      after the listener check passes, before installed.txt is recorded; deploy.sh resets before every upgrade.sh.
# Hermetic: a scratch directory, no node, no build, no network.
set -uo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR" || exit 1
checks=0
fail() { echo "FAIL test-update-times: $*" >&2; exit 1; }
ok() { checks=$((checks + 1)); }
WORK="$(mktemp -d "${TMPDIR:-/tmp}/wa-update-times-XXXXXX")" || fail "no scratch directory"
trap 'rm -rf "$WORK"' EXIT
. scripts/lib/update-times.sh
valid() { python3 -c 'import json,sys; json.loads(sys.stdin.read())' 2>/dev/null; }

# ---- 1. the lib -------------------------------------------------------------------------------------------------
INS="$WORK/install"; mkdir -p "$INS"
J="{$(wa_update_times_json "$INS")}"
printf '%s' "$J" | valid || fail "nothing recorded: not JSON: $J"
ok
printf '%s' "$J" | grep -q '"idle_wait_s":null,"healthy_epoch":null' || fail "nothing recorded must read null: $J"
ok
printf 'idle_wait_s=99\nhealthy_epoch=1\n' > "$INS/upgrade-times.txt"
wa_update_times_reset "$INS"
[ ! -f "$INS/upgrade-times.txt" ] || fail "reset left the previous deploy's numbers"
ok
wa_update_times_idle "$INS" 40; wa_update_times_healthy "$INS" 1800000123
J="{$(wa_update_times_json "$INS")}"
printf '%s' "$J" | grep -q '"idle_wait_s":40,"healthy_epoch":1800000123' || fail "recorded numbers: $J"
ok
wa_update_times_idle "$INS" "4x" && fail "a non-number idle wait was accepted"
ok

# ---- 2. deploy.sh's own write_result --------------------------------------------------------------------------
WR="$(sed -n '/^write_result() {/,/^}/p' scripts/deploy.sh)"
[ -n "$WR" ] || fail "write_result not found in deploy.sh"
OUT="$( INSTALL_DIR="$INS" SENTINEL_CONFIG="$WORK/config" REQUEST_ID="1800000000-abc" COMMIT=c0ffee REASON=r EXPECTED_SHA=c0ffee \
  bash -c ". scripts/lib/update-times.sh; wa_phases_json() { printf '[{\"name\":\"installing\",\"ms\":41000}]'; }; $WR
  write_result true 'installed c0ffee'" 2>&1 )" || fail "write_result failed: $OUT"
for f in "$INS/deploy-result.json" "$WORK/config/sentinel/deploy-protocol/1800000000-abc/result.json"; do
  [ -f "$f" ] || fail "no $f"
  valid < "$f" || fail "$f is not JSON: $(cat "$f")"
  grep -q '"idle_wait_s":40,"healthy_epoch":1800000123' "$f" || fail "$f lacks the times: $(cat "$f")"
  grep -q '"at_epoch":[0-9]\{10\}' "$f" || fail "$f lacks at_epoch: $(cat "$f")"
  grep -q '"request_id":"1800000000-abc"' "$f" || fail "$f lacks its request id"
  ok
done

# ---- 3. the callers ---------------------------------------------------------------------------------------------
LOOP="$(sed -n '/^IDLE_WAIT_STARTED=/,/^record_idle_wait$/p' scripts/upgrade.sh)"
[ -n "$LOOP" ] || fail "upgrade.sh: no idle wait bracketed by IDLE_WAIT_STARTED= ... record_idle_wait"
ok
[ "$(printf '%s\n' "$LOOP" | grep -c 'exit 1')" = "$(printf '%s\n' "$LOOP" | grep -c 'record_idle_wait; exit 1')" ] \
  || fail "upgrade.sh: an exit out of the idle wait that does not record it"
ok
HEALTHY_LINE="$(grep -n 'wa_update_times_healthy "\$INSTALL_DIR"' scripts/upgrade.sh | head -1 | cut -d: -f1)"
LISTENER_LINE="$(grep -n 'if \[ -n "\$LISTENER" \] && \[ "\$LISTENER" = "\$RECORDED" \]; then' scripts/upgrade.sh | head -1 | cut -d: -f1)"
RECORD_LINE="$(grep -n 'record_install || { say "node upgraded, but installed.txt could not be recorded"' scripts/upgrade.sh | head -1 | cut -d: -f1)"
[ -n "$HEALTHY_LINE" ] && [ -n "$LISTENER_LINE" ] && [ -n "$RECORD_LINE" ] && [ "$LISTENER_LINE" -lt "$HEALTHY_LINE" ] && [ "$HEALTHY_LINE" -lt "$RECORD_LINE" ] \
  || fail "upgrade.sh: healthy is not marked between the listener check ($LISTENER_LINE) and the record ($RECORD_LINE): $HEALTHY_LINE"
ok
RESET_LINE="$(grep -n '^wa_update_times_reset "\$INSTALL_DIR"' scripts/deploy.sh | head -1 | cut -d: -f1)"
FIRST_UPGRADE="$(grep -n 'bash "\$UPGRADE"' scripts/deploy.sh | head -1 | cut -d: -f1)"
[ -n "$RESET_LINE" ] && [ -n "$FIRST_UPGRADE" ] && [ "$RESET_LINE" -lt "$FIRST_UPGRADE" ] || fail "deploy.sh does not reset the times before its first upgrade.sh ($RESET_LINE vs $FIRST_UPGRADE)"
ok
grep -q 'ship_file "\$ROOT/scripts/lib/update-times.sh"' scripts/deploy.sh || fail "deploy.sh does not ship update-times.sh beside itself"
ok
echo "update times ok: $checks checks"
