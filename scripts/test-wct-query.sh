#!/bin/bash
# The before/after in docs/missions/reports/waiting-costs-no-turns.md needs a repeatable query.
# Exercise the actual telemetry reader on known events before the optional one-day home measurement.
set -euo pipefail
cd "$(dirname "$0")/.."
fail() { echo "wct-query: $*" >&2; exit 1; }
query=$PWD/scripts/wct-query.lua
[ -f "$query" ] || fail 'scripts/wct-query.lua is missing - the report cites a query nobody can run'
if command -v luac >/dev/null; then luac -p "$query" || fail 'scripts/wct-query.lua does not parse'; fi
for label in 'runs over' 'operation calls inside' 'more than' 'worst single run'; do
  grep -q "$label" "$query" || fail "the query no longer reports '$label'"
done

work=$(mktemp -d "${WA_ROW_SCRATCH_ROOT:-${TMPDIR:-/tmp}}/wct-query.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/home"
cat > "$work/fixture.lua" <<'LUA'
local guard = dofile('scripts/lib/test-home-guard.lua')
local reason = guard.reason{home=host.getenv('WASM_AGENT_HOME'), scratch=host.getenv('TMPDIR')}
assert(not reason, reason)
assert(dofile('lua/core/telemetry.lua').setup())
-- Five runs: 5, 6, 20 and 21 calls over 120s, plus one exactly 120s. The 21st call
-- extends its run on page two. Row 0 is stale; the filler must not count as calls.
local result = host.sql_exec([[
  WITH RECURSIVE row(i) AS (VALUES(0) UNION ALL SELECT i+1 FROM row WHERE i<1001)
  INSERT INTO harness_events(id,session_id,run_id,span_id,kind,phase,at,payload)
  SELECT i,'s', CASE WHEN i=0 THEN 'expired' WHEN i<=5 THEN 'five' WHEN i<=11 THEN 'six'
    WHEN i<=31 THEN 'twenty' WHEN i<=51 OR i=1001 THEN 'tail' WHEN i IN (53,54,55) THEN 'five' ELSE 'short' END, i,
    CASE WHEN i=53 THEN 'run' ELSE 'tool' END,
    CASE WHEN i BETWEEN 55 AND 1000 THEN 'end' ELSE 'start' END,
    ? + CASE WHEN i=0 THEN -100000 WHEN i IN (1,6,12) THEN 121 WHEN i=52 THEN 120
             WHEN i=1001 THEN 181 ELSE 0 END,
    CASE WHEN i=54 THEN '{"name":"read"}'
         WHEN i IN (1,2,1001) THEN '{"name":"operation","arguments_hash":"a"}'
         WHEN i IN (3,4) THEN '{"name":"operation","arguments_hash":"b"}'
         ELSE '{"name":"operation"}' END FROM row ORDER BY i
]], '['..(os.time()-300)..']')
assert(dofile('lua/vendor/json.lua').decode(result).changes == 1002, result)
dofile('scripts/wct-query.lua')
LUA
export WASM_AGENT_LUA_ROOT="$PWD" WCT_DAYS=1 WCT_JSON=1
bin=${WA_BIN:-wa}
expected='{"days":1,"events":1001,"runs":5,"long_runs":4,"operation_calls_in_long_runs":52,"long_runs_with_6_plus":3,"long_runs_over_20":1,"worst_run_calls":21,"worst_run_seconds":181,"repeat_poll_shapes":2,"repeat_polls":3}'
actual=$(timeout 120 env WASM_AGENT_MANAGED=0 WASM_AGENT_RENDEZVOUS='' WASM_AGENT_RELAY='' \
  HOME="$work/home" WASM_AGENT_HOME="$work/home" TMPDIR="$work" \
  WA_AGENT_DB="$work/t.db" WASM_AGENT_DB="$work/t.db" WA_SCRIPT="$work/fixture.lua" \
  "$bin" --db "$work/t.db") || fail "fixture query exited $?"
[ "$actual" = "$expected" ] || fail "wrong two-page counts: $actual"

if [ ! -d "${HOME:-/nonexistent}/.wasm-agent" ]; then
  echo "SKIP test-wct-query: no node ledger under ${HOME:-/nonexistent}/.wasm-agent, so the query has nothing to count"
  exit 0
fi
rc=0
out=$(WA_SCRIPT="$query" timeout 120 "$bin" 2>"$work/err") || rc=$?
last=$(tail -1 "$work/err")
if [[ $rc == 2 && -z $out && $last == 'wct-query: the ledger is unreadable:'* ]]; then
  echo "SKIP test-wct-query: the ledger could not be read here ($last)"; exit 0
fi
cat "$work/err" >&2
[ "$rc" = 0 ] || fail "home query exited $rc"
python3 - "$expected" "$out" <<'PY'
import json, sys
def unique(pairs):
    if len(dict(pairs)) != len(pairs):
        sys.exit('wct-query: duplicate counter')
    return dict(pairs)
fields, result = json.loads(sys.argv[1]), json.loads(sys.argv[2], object_pairs_hook=unique)
if not isinstance(result, dict) or result.keys() != fields.keys() or result['days'] != 1 or not all(
        type(n) is int and n >= 0 for n in result.values()):
    sys.exit('wct-query: invalid one-day counters')
PY
echo "wct-query ok (the report's measurement is a command: $out)"
