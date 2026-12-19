#!/bin/bash
# waiting-costs-no-turns: exercise the short window, not the comments describing it.
set -euo pipefail
cd "$(dirname "$0")/.."
fail() { echo "wct-waiting: $*" >&2; exit 1; }
query=$PWD/scripts/wct-waiting.lua
[ -r "$query" ] || fail 'scripts/wct-waiting.lua is missing'
bin=${WA_BIN:-wa}
work=$(mktemp -d "${WA_ROW_SCRATCH_ROOT:-${TMPDIR:-/tmp}}/wct-waiting.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/home"
export WASM_AGENT_LUA_ROOT="$PWD" WCT_HOURS=0.05

# Insert in reverse time order: usage belongs to the FIRST subsequent tool round of the same run.
cat >"$work/fixture.lua" <<'LUA'
local guard = dofile('scripts/lib/test-home-guard.lua')
local reason = guard.reason{home=host.getenv('WASM_AGENT_HOME'), scratch=host.getenv('TMPDIR')}
assert(not reason, reason)
assert(dofile('lua/core/telemetry.lua').setup())
local json = dofile('lua/vendor/json.lua')
local base = os.time() - 60
local function event(i, run, kind, phase, payload)
  local result = host.sql_exec('INSERT INTO harness_events(id,session_id,run_id,span_id,kind,phase,at,payload) VALUES(?,?,?,?,?,?,?,?)',
    json.encode({tostring(i),'s',run,'span',kind,phase,base+i,json.encode(payload)}))
  assert(json.decode(result).changes == 1, result)
end
local function tool(i, run, round, name, hash)
  event(i, run, 'tool', 'start', {round=round, name=name, arguments_hash=hash})
end
-- A waits in 1 (operation) and 3 (identical bash); changed hash and repeated run are work.
-- B's mixed round is work; its second round waits. The expired operation is outside 0.05 hours.
tool(14,'B',2,'operation','y')
event(13,'B','model_call','end',{usage={input=6}})
tool(12,'B',1,'read','x')
tool(11,'B',1,'operation','x')
tool(10,'A',6,'run','x')
tool(9,'A',5,'run','x')
tool(8,'A',4,'bash','b')
event(7,'A','model_call','end',{usage={input=13}})
tool(6,'A',3,'bash','a')
event(5,'A','model_call','end',{usage={input=10,output=1}})
tool(4,'A',2,'bash','a')
event(3,'A','model_call','end',{usage={prompt=5,completion=2}})
tool(2,'A',1,'operation','x')
-- The 1,001st in-window event opens A's first round: losing page two loses its tokens.
local fill = host.sql_exec([[
  WITH RECURSIVE pad(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM pad WHERE i<987)
  INSERT INTO harness_events(id,session_id,run_id,span_id,kind,phase,at,payload)
  SELECT 'pad'||i,'s','A','span','run','start',?,'{}' FROM pad
]], json.encode({base}))
assert(json.decode(fill).changes == 987, fill)
event(1,'A','model_call','end',{usage={input=2,output=1}})
tool(-300,'old',1,'operation','x')
dofile('scripts/wct-waiting.lua')
LUA

# Two nonempty pages, then the same cursor. Hitting the cap instead is not a successful end.
fixture() {
  timeout 30 env HOME="$work/home" WASM_AGENT_HOME="$work/home" TMPDIR="$work" \
    WASM_AGENT_MANAGED=0 WASM_AGENT_RENDEZVOUS='' WASM_AGENT_RELAY='' \
    WA_AGENT_DB="$work/t.db" WASM_AGENT_DB="$work/t.db" WA_SCRIPT="$1" WCT_JSON="$2" WCT_PAGES=3 WCT_DAYS=7 \
    "$bin" --db "$work/t.db" 2>>"$work/fixture.err"
}
header=$(fixture "$work/fixture.lua" '') || { cat "$work/fixture.err" >&2; fail 'fixture failed'; }
[[ ${header%%$'\n'*} == 'wct-waiting: last 0.05 hour(s) - 1001 ledger rows, 2 runs, 8 rounds' ]] || fail "wrong header: $header"
actual=$(fixture "$query" 1) || { cat "$work/fixture.err" >&2; fail 'fixture query failed'; }
if grep -Eqi 'same cursor|wct-waiting: stopped at the page cap' "$work/fixture.err"; then
  fail "fixture did not end on the repeated cursor: $(tail -2 "$work/fixture.err")"
fi
expected='{"days":0,"rows":1001,"runs":2,"rounds":8,"waiting_rounds":3,"waiting_share_pct":37.50,"waiting_tokens":20,"all_tokens":40,"waiting_token_share_pct":50.00,"runs_with_waiting":2,"worst_run_waiting_rounds":2,"usage_keys":"completion,input,output,prompt"}'
[ "$actual" = "$expected" ] || fail "wrong waiting costs: $actual"

# Retain the real three-minute integration. Never accept a plausible last line after a failed exit.
out=$(WA_SCRIPT="$query" WCT_JSON=1 timeout 120 "$bin" 2>"$work/err") || { cat "$work/err" >&2; fail 'home query failed'; }
if grep -qi 'same cursor' "$work/err"; then fail 'the end of the ledger is still reported as an error'; fi
python3 - "$expected" "$out" <<'PY'
import json, sys
def unique(pairs):
    if len(dict(pairs)) != len(pairs):
        sys.exit('wct-waiting: duplicate counter')
    return dict(pairs)
fields, r = json.loads(sys.argv[1]), json.loads(sys.argv[2], object_pairs_hook=unique)
if (not isinstance(r, dict) or fields.keys() != r.keys() or r['days'] != 0
    or any(type(r[k]) is not int or r[k] < 0 for k in fields if type(fields[k]) is int)
    or r['waiting_rounds'] > r['rounds'] or r['waiting_tokens'] > r['all_tokens']):
    sys.exit('wct-waiting: invalid three-minute counters')
PY
echo "wct-waiting ok (hours window answers, a repeated cursor is the end of the ledger, the header survives a fraction)"
