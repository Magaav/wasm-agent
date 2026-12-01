-- One `run` call drives ONE script (28/11, idle-costs-nothing item (b)).
--
-- Measured before this: a single `run` call with the script `return 1+1` opened the code-mode component
-- TWICE, as two different sessions - `open A, advance A, open B, advance B, finish B, advance A, finish A` -
-- because the code-mode fence turned the model's `run` call into the one-line script `tools.run({...})`, and
-- that script dispatched `run` again. Each open is 15-21 ms of QuickJS boot inside the guest, so the call
-- paid it twice for nothing.
--
-- The rule this file holds: the code-mode DOOR is never wrapped in a script. `codemode` was already in
-- `DIRECT_ONLY`; `run` is the same door under another name and joins it, and the fence checks the table
-- BEFORE anything else so a connector rule can never re-wrap it.
local tools = dofile('lua/core/tools.lua')
local codemode = dofile('lua/core/codemode.lua')
local policy = dofile('lua/core/codemode_policy.lua')

local checks, failed, skipped = 0, 0, 0
local function check(ok, label)
  checks = checks + 1
  if not ok then failed = failed + 1; print('FAIL ' .. label) end
end

check(type(codemode.DIRECT_ONLY.run) == 'string', 'run is direct-only, with its reason written down')
check(type(codemode.DIRECT_ONLY.codemode) == 'string', 'codemode is direct-only')

-- The context the model's own call carries, as the tool loop sets it (`tool_call_id` + `tool_call_name`).
local ctx = { codemode = true, tool_call_id = 'call_probe', tool_call_name = 'run',
  codemode_policy = { enabled = true } }
local enforced = policy.enforced(ctx)
check(tools.fence_wraps('run', ctx) == false, 'the fence never wraps `run` - the door is not a script step')
check(tools.fence_wraps('codemode', ctx) == false, 'the fence never wraps `codemode`')
check(tools.fence_wraps('run', { codemode_nested = true, tool_call_id = 'call_probe', tool_call_name = 'run', codemode_policy = { enabled = true } }) == false,
  'a nested run is not wrapped either')
if enforced then
  check(tools.fence_wraps('whatsapp_search', ctx) == true,
    'a connector is still wrapped: the fence was narrowed, not switched off')
else
  skipped = skipped + 1
  print('SKIP the connector half: the policy does not report code mode enforced for this context')
end

print(string.format('%d checks, %d failed, %d skipped', checks, failed, skipped))
if failed > 0 then os.exit(1) end
