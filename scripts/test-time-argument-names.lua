-- factory-boring item 27 (measured 13-14/12): `bash` refused `timeout_ms` (it takes `timeout_seconds`) with no name
-- to use instead - the two words are too far apart for the nearest-name rule - and `setTimeout` was believed not
-- to sleep. The declared names differ by tool (timeout_seconds, timeout_ms, wait_s, wait_ms) and renaming them
-- would move schema bytes, so the fix is at the refusal (lua/core/json_contract.lua TIME_UNITS/time_intent):
-- a time word the tool does not declare names the one it does, and the outer door converts the value.
-- This row pins both doors, and that setTimeout really pauses the script.
local guard = dofile('scripts/lib/test-home-guard.lua')
local reason = guard.reason({ home = os.getenv('WASM_AGENT_HOME') or '',
  scratch = os.getenv('GATE_ROOT') or os.getenv('TMPDIR') or '' })
if reason then error('this test refuses to run (' .. reason .. ')') end

local json = dofile('lua/vendor/json.lua')
local memory = dofile('lua/core/memory.lua'); memory.setup()
local tools = dofile('lua/core/tools.lua'); local policy = dofile('lua/core/codemode_policy.lua')
local contract = dofile('lua/core/json_contract.lua')
local arguments = dofile('lua/core/tool_arguments.lua')
local sid = memory.start_session('', 'time argument names', { user_id = 'master' })
local ctx = { session_id = sid, user_id = 'master' }; policy.pin(memory, 'master', ctx)
local checks = 0
local function check(ok, message) assert(ok, message); checks = checks + 1 end
local function run(code) return tools.dispatch(memory, 'codemode', { code = code }, 'master', ctx) end
local function value(result) local ok, v = pcall(json.decode, tostring(result.value)); if ok then return v end return result.value end

-- 1. The intent table, alone: the declared name of the same family wins, in either direction.
local bash_like = { command = { type = 'string' }, timeout_seconds = { type = 'integer' } }
check(contract.field_intent('bash', 'timeout_ms', bash_like) == 'timeout_seconds', 'timeout_ms -> timeout_seconds')
check(contract.field_intent('x', 'timeout_seconds', { timeout_ms = { type = 'integer' } }) == 'timeout_ms', 'timeout_seconds -> timeout_ms')
check(contract.field_intent('x', 'timeout_ms', { wait_s = { type = 'integer' } }) == 'wait_s', 'another family when the tool has only that')
check(contract.field_intent('x', 'timeout_ms', { command = { type = 'string' } }) == nil, 'no time name declared: no guess')
check(contract.time_convert('timeout_ms', 'timeout_seconds', 5000) == 5, '5000 ms is 5 s')
check(contract.time_convert('timeout_ms', 'timeout_seconds', 1500) == 2, 'a fraction rounds up, never to a shorter timeout')
check(contract.time_convert('wait_s', 'wait_ms', 3) == 3000, '3 s is 3000 ms')

-- 2. The outer door: the refusal names the declared word AND the converted value.
local refused = arguments.refusal('bash', { command = 'true', timeout_ms = 5000 }, { type = 'object', properties = bash_like }, {})
check(type(refused) == 'table' and refused.did_you_mean == 'timeout_seconds', 'the outer door names timeout_seconds: ' .. json.encode(refused or {}))
check(tostring(refused.fix):find('`timeout_seconds: 5`', 1, true) ~= nil, 'and the value in its unit: ' .. tostring(refused.fix))

-- 3. The door inside a run block: the real bash schema, the measured call.
local inner = run('try { await tools.bash({command:"true", timeout_ms:5000}); return "ran"; } catch (e) { return String(e && e.message || e); }')
local said = tostring(value(inner))
check(said:find('timeout_ms', 1, true) ~= nil and said:find('timeout_seconds', 1, true) ~= nil and said:find('did you mean', 1, true) ~= nil,
  'a script calling bash with timeout_ms is told timeout_seconds: ' .. said:sub(1, 500))

-- 4. setTimeout really pauses the script (a timer on the script clock, lua/core/codemode_harness.lua).
local slept = run('const t0 = Date.now(); await new Promise(r => setTimeout(r, 400)); return Date.now() - t0;')
check(slept.ok == true and (tonumber(value(slept)) or 0) >= 350, 'setTimeout(r, 400) paused the script: ' .. json.encode(slept):sub(1, 400))

print(json.encode({ ok = true, checks = checks }))
