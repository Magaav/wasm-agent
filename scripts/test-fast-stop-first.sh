#!/usr/bin/env bash
# STOP AT THE FIRST RED: the switch, its three helpers, and the wiring that puts them in the runner's path.
#
#   bash scripts/test-fast-stop-first.sh
#
# WHAT THIS PROVES, and what it does not. The three helpers are READ OUT OF scripts/fast.sh (not copied) and their
# behaviour is exercised here: armed with first-red, an existing flag means stopped; unset, nothing stops. The rest is a
# WIRING guard - it refuses a tree where `run_lua` does not look at the flag before it runs a row, where a red does not
# set it, where the prove door does not arm it, or where health does arm it. It does NOT run a whole batch: that needs a
# binary, and the claim it would add (the rows behind a red are skipped) is the one line of code this row reads.
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
cd "$ROOT" || exit 2
checks=0; failed=0
ok() { checks=$((checks + 1)); if [ "${2:-}" = 1 ]; then echo "ok   $1"; else failed=$((failed + 1)); echo "FAIL $1${3:+: $3}"; fi; }

# ---- the three helpers, as shipped --------------------------------------------------------------------------
body=$(awk '/^wa_fast_stop_armed\(\) \{/{i=1} i{print} i&&/^export -f wa_fast_stop_armed/{exit}' scripts/fast.sh)
[ -n "$body" ] || { echo 'FAIL the stop helpers are not in scripts/fast.sh'; exit 1; }
eval "$body"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/wa-test-fast-stop.XXXXXX") || exit 2
trap 'rm -rf "$WORK"' EXIT
export FAST_STOP_FILE="$WORK/stop"

unset WA_FAST_STOP
if wa_fast_stopped; then r=1; else r=0; fi
ok 'unarmed, an existing flag stops nothing' "$([ "$r" = 0 ] && echo 1)"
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

if [ "$failed" -gt 0 ]; then echo "fast-stop-first: FAILED ($failed of $checks)"; exit 1; fi
echo "fast-stop-first ok ($checks checks)"
