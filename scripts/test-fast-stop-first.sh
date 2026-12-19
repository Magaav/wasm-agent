#!/usr/bin/env bash
# STOP AT THE FIRST RED: the switch, its three helpers, and the wiring that puts them in the runner's path.
#
#   bash scripts/test-fast-stop-first.sh
#
# Executes the stop and scheduling helpers read from scripts/fast.sh, and checks
# the stop wiring. The timing comparison models a serial batch; no wa binary or Lua runs.
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
cd "$ROOT" || exit 2
checks=0; failed=0
ok() { checks=$((checks + 1)); if [ "${2:-}" = 1 ]; then echo "ok   $1"; else failed=$((failed + 1)); echo "FAIL $1${3:+: $3}"; fi; }

# ---- the three helpers, as shipped --------------------------------------------------------------------------
body=$(awk '/^wa_fast_stop_armed\(\) \{/{i=1} i{print} i&&/^export -f wa_fast_stop_armed/{exit}' scripts/fast.sh)
[ -n "$body" ] || { echo 'FAIL the stop helpers are not in scripts/fast.sh'; exit 1; }
eval "$body"

WORK=$(mktemp -d "${WA_TEST_ROOT:-${TMPDIR:-/tmp}}/wa-test-fast-stop.XXXXXX") || exit 2
trap 'rm -rf "$WORK"' EXIT
export FAST_STOP_FILE="$WORK/stop"

unset WA_FAST_STOP
: > "$FAST_STOP_FILE" || exit 2
if wa_fast_stopped; then r=1; else r=0; fi
ok 'unarmed, an existing flag stops nothing' "$([ "$r" = 0 ] && echo 1)"
rm -f "$FAST_STOP_FILE" || exit 2
wa_fast_stop
if [ -e "$FAST_STOP_FILE" ]; then r=1; else r=0; fi
ok 'unarmed, a red creates no flag' "$([ "$r" = 0 ] && echo 1)"

export WA_FAST_STOP=first-red
if wa_fast_stopped; then r=1; else r=0; fi
ok 'armed, no flag yet means go' "$([ $r = 0 ] && echo 1)"
wa_fast_stop
if wa_fast_stopped; then r=1; else r=0; fi
ok 'armed, a red sets the flag and the run is stopped' "$r"

# ---- the wiring ----------------------------------------------------------------------------------------------
run_head=$(awk '/^run_lua\(\) \{/{i=1; n=0} i{n++; if(n<=12) print} i&&/^}$/{exit}' scripts/fast.sh)
ok 'run_lua checks the flag before it runs a row' "$(printf '%s' "$run_head" | grep -q 'wa_fast_stopped' && echo 1)"
ok '...and records the row as a named skip, never a pass' "$(printf '%s' "$run_head" | grep -q 'not run: the run stopped at the first red' && grep -q 'record_row skip lua'<<<"$run_head" && echo 1)"
ok '...and writes the tsv line as notrun' "$(printf '%s' "$run_head" | grep -q 'notrun' && echo 1)"
ok 'a red sets the flag' "$(grep -q 'FAST_STOP_ROW=\$f; wa_fast_stop' scripts/fast.sh && echo 1)"
ok 'the rows the stop kept are counted' "$(grep -q 'lua_notrun=' scripts/fast.sh && echo 1)"
ok '...and added to skipped, so the verdict cannot claim them' "$(grep -q 'skipped=\$((skipped + lua_notrun))' scripts/fast.sh && echo 1)"
ok 'the prove door arms the switch (narrow plan)' "$(grep -q 'WA_FAST_STOP=first-red WA_FAST_ROWS' scripts/ship-check.sh && echo 1)"
ok 'the prove door arms the switch (full plan)' "$(grep -q 'WA_FAST_STOP=first-red WA_FAST_RESULT' scripts/ship-check.sh && echo 1)"
ok 'health does NOT arm it: its job is the whole tree' "$(! grep -q 'WA_FAST_STOP' scripts/main-health.sh && echo 1)"

# Exercise the shipped reporting code on tiny TSVs, not a nested fast run.
report_body=$(awk '
  /^lua_total=/ {take=1}
  /^envleft=/ {take=0}
  /^ran=.*lua_total/ || /^echo "fast: lua .*passed/ {print}
  /^probe_row=/ || /^if .*\[ "\$fails" = 0 \]/ {take=1}
  /^# The holes in those passes/ || /^# ---- the machine-readable result/ {take=0}
  take {print}
' scripts/fast.sh)
probe=scripts/test-fast-row-environment.lua
report_fixture() (
  work=$WORK/report
  mkdir -p "$work/logs" || exit 2
  printf '%s\n' "$@" > "$work/lua.tsv"
  cut -f3 "$work/lua.tsv" > "$work/lua.list"
  printf '%s\n' "$marker" > "$work/logs/${probe##*/}.out"
  ran=0 fails=0 skipped=0 elapsed=0
  wa_fast_row_skips() { :; }
  last_line_of() { tail -n 1 "$1"; }
  eval "$report_body"
  printf 'ran=%s fails=%s skipped=%s exit=%s\n' "$ran" "$fails" "$skipped" "$exit_code"
)
probe_ok=$(printf '0\t1\t%s\tfast row environment ok\tok' "$probe")
probe_stop=$(printf '0\t0\t%s\tstopped\tnotrun' "$probe")
fresh=$'0\t2\tfresh.lua\tok\tok'
reused=$'0\t0\treused.lua\tsaved pass\tok'
red=$'1\t2\tglobals.lua\tfailed\tcode'
report=$(marker='fast row environment ok' report_fixture "$fresh" "$reused" "$probe_ok")
ok 'fresh, reused and confirmed probe verdicts count as passes' \
  "$(grep -q 'lua 3/3 passed' <<< "$report" && grep -qx 'ran=3 fails=0 skipped=0 exit=0' <<< "$report" && echo 1)"
report=$(marker='' report_fixture "$red" "$probe_stop" "$reused" $'0\t0\tlater.lua\tstopped\tnotrun')
ok 'first red excludes stopped rows from passes and checks, without a secondary probe failure' \
  "$(grep -q 'lua 1/4 passed' <<< "$report" && grep -qx 'ran=2 fails=1 skipped=2 exit=1' <<< "$report" && ! grep -q 'FAIL fast-row-environment' <<< "$report" && echo 1)"
report=$(marker='' report_fixture "$probe_stop")
ok 'a stopped probe without a recorded red still fails closed' \
  "$(grep -qx 'ran=0 fails=0 skipped=1 exit=1' <<< "$report" && ! grep -q 'FAIL fast-row-environment' <<< "$report" && echo 1)"
report=$(marker='' report_fixture "$probe_ok")
ok 'a successful probe exit without the marker is a hard failure' \
  "$(grep -q 'passed without confirming' <<< "$report" && grep -qx 'ran=1 fails=1 skipped=0 exit=1' <<< "$report" && echo 1)"
report=$(marker='' report_fixture "$fresh")
ok 'an absent probe is still a hard failure' \
  "$(grep -q 'never ran, so nothing checked' <<< "$report" && grep -qx 'ran=1 fails=1 skipped=0 exit=1' <<< "$report" && echo 1)"

# Exercise the shipped scheduling helpers without starting fast.sh, building wa or running Lua.
for helper in wa_fast_lua_prioritize wa_fast_lua_save_failures fast_now_ms; do
  body=$(awk -v name="$helper" 'index($0, name "() {")==1 {i=1} i{print} i&&/^}$/{exit}' scripts/fast.sh)
  [ -n "$body" ] || { echo "FAIL missing helper: $helper"; exit 1; }
  eval "$body"
done
hint="$WORK/failed"
list="$WORK/selected"
# These correspond to an already duration-ordered selection, longest first.
printf '%s\n' slow green red-slow red-fast > "$WORK/duration"
cp "$WORK/duration" "$list"
wa_fast_lua_prioritize "$hint" "$list"
ok 'missing hints preserve duration order' "$(cmp -s "$WORK/duration" "$list" && echo 1)"
printf 'old\n' > "$hint"
printf '%s\n' $'1\t1\tred-fast\tfailed\tcode' $'1\t2\tred-slow\tfailed\tcode' \
  $'1\t3\tremoved\tfailed\tcode' $'1\t0\tgreen\tspawn\tenvironment' \
  $'0\t0\tslow\tskipped\tnotrun' > "$WORK/results"
snapshot_replaced() (
  # fd 3 can belong to the runner's preloaded ledger tracer. Replacing it
  # makes later redirections eligible to receive trace records as data.
  local snapshot_fd
  exec {snapshot_fd}< "$hint" || return 1
  wa_fast_lua_save_failures "$hint" "$WORK/results"
  [ "$(cat <&"$snapshot_fd")" = old ] &&
    [ "$(cat "$hint")" = $'red-fast\nred-slow\nremoved' ]
)
ok 'publication replaces the file without rewriting an open snapshot' "$(snapshot_replaced && echo 1)"
printf '%s\n' red-fast malformed >> "$hint"
printf '%s\n' red-slow red-fast slow green > "$WORK/expected"
printf 'other writer\n' > "$list.priority"
wa_fast_lua_prioritize "$hint" "$list"
ok 'ranking leaves the fixed staging path untouched' "$( [ "$(cat "$list.priority")" = 'other writer' ] && echo 1)"
ok 'known failures lead; each group retains its original order' "$(cmp -s "$WORK/expected" "$list" && echo 1)"
ok 'stale, malformed and duplicate hints do not change membership' \
  "$(cmp -s <(sort "$WORK/duration") <(sort "$list") && echo 1)"
cp "$WORK/duration" "$list"
wa_fast_lua_prioritize "$hint" "$list"
ok 'repeating the schedule yields the same order' "$(cmp -s "$WORK/expected" "$list" && echo 1)"

# Serial first-red model: only the slow passing row waits; both red rows fail immediately.
first_red_ms() {
  local start row
  rm -f "$FAST_STOP_FILE"
  start=$(fast_now_ms)
  while IFS= read -r row; do
    case "$row" in
      slow) sleep 1.2 ;;
      red-*) wa_fast_stop; printf '%s\n' "$(( $(fast_now_ms) - start ))"; return ;;
    esac
  done < "$1"
}
baseline_ms=$(first_red_ms "$WORK/duration")
priority_ms=$(first_red_ms "$list")
echo "serial fixture time to first failure: duration-only ${baseline_ms}ms, failure-first ${priority_ms}ms"
ok 'failure-first avoids waiting for the slow passing row' \
  "$( [ -n "$baseline_ms" ] && [ -n "$priority_ms" ] && [ "$priority_ms" -lt "$baseline_ms" ] && echo 1)"

if [ "$failed" -gt 0 ]; then echo "fast-stop-first: FAILED ($failed of $checks)"; exit 1; fi
echo "fast-stop-first ok ($checks checks)"
