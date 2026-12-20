-- A COMMAND THAT RAN AND WAS STOPPED IS NOT "REFUSED" (mission bash-is-true, 04/12).
--
-- Measured on v0.1.4 (c5f4bc159), one run block:
--   `echo before; sleep 5; echo after` with timeout_seconds 1 ->
--       "this node refused bash: deadline exceeded (deadline_exceeded)."
--       fix: "clear the condition `deadline_exceeded` - deadline exceeded - where it lives (this node), then send
--            the call again; ..."
--   `sleep 41 & echo started` ->
--       "this node refused bash: background descendants (background_descendants)." and the same fix.
-- Neither was refused. The first ran for its whole second and printed `before`; the second ran, printed `started`,
-- and its child was stopped. A model told "refused" reads "nothing happened" and runs it again; the fix sentence
-- gave it nothing to change. Both codes now have their own entry in lua/core/refusal.lua. What this row pins:
--   1. the sentence says the command RAN and was stopped, and does not say it was refused;
--   2. the fix names something the caller can change (a longer timeout / wait_s: 0), not "clear the condition";
--   3. what the command printed before the stop is still on the answer;
--   4. the code a script matches on is unchanged (deadline_exceeded, background_descendants).
-- Hermetic: its own scratch home, local commands only, no peer, no model, no network.
if not host then error('this test runs under the node (WA_SCRIPT), not plain Lua') end
local json = dofile('lua/vendor/json.lua')

local function refuse(why) print('REFUSED test-bash-ended: ' .. why); os.exit(2) end
local why_home = dofile('scripts/lib/scratch-home.lua').guard('test-bash-ended')
if why_home then refuse(why_home) end

local memory = dofile('lua/core/memory.lua'); memory.setup()
local tools = dofile('lua/core/tools.lua')
local refusal = dofile('lua/core/refusal.lua')
local checks = 0
local function check(value, label) assert(value, label); checks = checks + 1 end
local function has(text, needle) return type(text) == 'string' and text:find(needle, 1, true) ~= nil end

local sid = memory.start_session('', 'bash ended', { user_id = 'master' })
local ctx = { session_id = sid, user_id = 'master', role = 'master' }

-- The sentences themselves, from the one module that writes them.
for _, case in ipairs({
  { code = 'deadline_exceeded', change = 'timeout_seconds' },
  { code = 'background_descendants: use an explicit operation and keep its shell waiting', change = 'wait_s: 0' } }) do
  local built = refusal.build(case.code, {}, { tool = 'bash', origin = 'this node' })
  local name = case.code:match('^[%w_]+')
  check(type(built) == 'table' and type(built.message) == 'string' and type(built.fix) == 'string',
    name .. ': the refusal module answers a message and a fix: ' .. json.encode(built):sub(1, 300))
  check(built.tier == 'code', name .. ': it is described from its own entry, not the unknown-code sentence: ' .. tostring(built.tier))
  check(has(built.message, 'RAN') and has(built.message, 'stopped'), name .. ': the message says it ran and was stopped: ' .. built.message)
  check(has(built.message, 'not refused') and not has(built.message, ' refused bash'),
    name .. ': and says it was NOT refused: ' .. built.message)
  check(not has(built.fix, 'clear the condition'), name .. ': the fix is no longer the empty sentence: ' .. built.fix)
  check(has(built.fix, case.change), name .. ': it names what the caller can change (' .. case.change .. '): ' .. built.fix)
  check(built.error == case.code, name .. ': the code a script matches on is unchanged: ' .. tostring(built.error))
end

-- The same through ONE REAL RUN BLOCK: what a script's catch receives.
local function thrown(call)
  local code = 'try { const r = await tools.bash(' .. call .. '); text(JSON.stringify({returned:r})); }'
    .. ' catch (e) { let m = String(e && e.message || e); let o = null; try { o = JSON.parse(m); } catch (_) {}'
    .. ' text(JSON.stringify({threw:true, text:m, object:o})); }'
  local result = tools.dispatch(memory, 'codemode', { code = code }, 'master', ctx)
  local item = type(result) == 'table' and result.items and result.items[1]
  check(type(item) == 'table' and type(item.text) == 'string',
    'the run block answered: ' .. json.encode(result):sub(1, 500))
  local ok, decoded = pcall(json.decode, item.text)
  check(ok and type(decoded) == 'table', 'and it is JSON: ' .. tostring(item.text):sub(1, 300))
  return decoded
end

local late = thrown('{command:"echo before; echo ebefore >&2; sleep 6; echo after", timeout_seconds:1}')
check(late.threw == true, 'a command stopped at its timeout still raises in a script (unchanged): ' .. json.encode(late):sub(1, 300))
check(has(late.text, 'deadline_exceeded'), 'with its code')
check(has(late.text, 'RAN until its deadline') and not has(late.text, 'refused bash'),
  'and the sentence says it ran, not that it was refused: ' .. late.text:sub(1, 400))
check(not has(late.text, 'clear the condition'), 'and the empty fix is gone')
check(has(late.text, 'before') and has(late.text, 'ebefore'), 'what it printed before the stop is on the answer: ' .. late.text:sub(1, 900))
check(not has(late.text, '"after'), 'and nothing from after the stop')

local child = thrown('{command:"sleep 41 & echo started"}')
check(child.threw == true, 'a shell that leaves a background child still raises in a script (unchanged): ' .. json.encode(child):sub(1, 300))
check(has(child.text, 'background_descendants'), 'with its code')
check(has(child.text, 'RAN, and its shell exited leaving a background process') and not has(child.text, 'refused bash'),
  'and the sentence says what happened: ' .. child.text:sub(1, 400))
check(child.object and child.object.code == -1 and child.object.process_exit_code == 0,
  'the supervisor stopped a descendant, but the shell itself exited zero: ' .. child.text:sub(1, 650))
local view = dofile('lua/core/bash_result.lua')
local kept = view.slim(child.object)
local wake = view.wake_view({ op = 'op-child', tool = 'bash', state = 'failed', error = kept.error }, kept)
check(kept.ok == false and kept.process_exit_code == 0 and has(wake, 'shell exit 0, supervisor -1')
    and has(wake, 'background_descendants'), 'cleanup survives a second projection and a wake: ' .. wake:sub(1, 300))
check(has(child.text, 'started'), 'what it printed is on the answer')
check(has(child.text, 'wait_s: 0'), 'and the fix names the call that keeps a process: ' .. child.text:sub(1, 900))

print(json.encode({ ok = true, checks = checks }))
