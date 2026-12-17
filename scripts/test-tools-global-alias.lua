-- factory-boring item 26 (measured 13-14/12): the hints a backgrounded call answers say `wait(op)` - a sandbox
-- global - and a script wrote `tools.wait(op)`, which answered "tools.wait is not a tool here". This row pins the
-- fix in lua/core/codemode_harness.lua: tools.wait / tools.cancel / tools.pending / tools.sleep are the same
-- functions as the globals, so the spelling a model reaches for runs. It runs real run blocks through the
-- codemode dispatcher.
local guard = dofile('scripts/lib/test-home-guard.lua')
local reason = guard.reason({ home = os.getenv('WASM_AGENT_HOME') or '',
  scratch = os.getenv('GATE_ROOT') or os.getenv('TMPDIR') or '' })
if reason then error('this test refuses to run (' .. reason .. ')') end

local json = dofile('lua/vendor/json.lua')
local memory = dofile('lua/core/memory.lua'); memory.setup()
local tools = dofile('lua/core/tools.lua'); local policy = dofile('lua/core/codemode_policy.lua')
local sid = memory.start_session('', 'tools global alias', { user_id = 'master' })
local ctx = { session_id = sid, user_id = 'master' }; policy.pin(memory, 'master', ctx)
local checks = 0
local function check(ok, message) assert(ok, message); checks = checks + 1 end
local function run(code) return tools.dispatch(memory, 'codemode', { code = code }, 'master', ctx) end
local function shown(result) return json.encode(result):sub(1, 900) end
-- A run block's `value` is the script's return value, JSON-encoded.
local function value(result) local ok, v = pcall(json.decode, tostring(result.value)); if ok then return v end return result.value end

local kinds = run('return [typeof tools.wait, typeof tools.cancel, typeof tools.pending, typeof tools.sleep].join(",");')
check(kinds.ok == true, 'the script ran: ' .. shown(kinds))
check(tostring(value(kinds)) == 'function,function,function,function', 'tools.wait/cancel/pending/sleep are functions: ' .. shown(kinds))

local ref = run('const k=tools.vault.key("service_x");return [k.name,k.ref,k.value,Object.isFrozen(k)].join("|")')
check(ref.ok and value(ref) == 'service_x|vault:service_x|xxxx[...value_masked]|true', 'masked reference: ' .. shown(ref))
local bad = run('return tools.vault.key("../escape")')
check(not bad.ok and shown(bad):find('invalid vault key name',1,true), 'invalid name rejected: ' .. shown(bad))

for _, action in ipairs({'add','update','remove'}) do
  local request = run('const r=tools.vault.' .. action .. '("service_x");return r.state+"|"+r.command')
  check(request.ok and value(request) == 'operator_required|/vault --' .. action .. ' service_x', action .. ' requires operator')
end
check(not run('return tools.vault.add("service_x",42)').ok, 'no second argument')

local listed = run('const a = await tools.pending(); const b = await pending(); return JSON.stringify([a.count, b.count]);')
check(listed.ok == true and tostring(value(listed)) == '[0,0]', 'tools.pending() answers what pending() answers: ' .. shown(listed))

local slept = run('const t0 = Date.now(); await tools.sleep(200); return Date.now() - t0;')
check(slept.ok == true and (tonumber(value(slept)) or 0) >= 150, 'tools.sleep(ms) really pauses: ' .. shown(slept))

-- A real tool name still wins, and an unknown name is still refused.
local unknown = run('return typeof tools.no_such_tool_here;')
check(unknown.ok ~= true and tostring(unknown.error or unknown.message):find('not a tool here', 1, true) ~= nil,
  'an unknown name is still refused: ' .. shown(unknown))

print(json.encode({ ok = true, checks = checks }))
