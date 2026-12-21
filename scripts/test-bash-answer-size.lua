-- THE BASH ANSWER'S FIELDS AND SIZE ARE HELD (mission bash-is-true, 04/12).
--
-- The answer to `echo hi` was 38 fields / 1,408 bytes on 22/11, 12 fields / 261 bytes after mission
-- slim-tool-results, and 19 fields / 512 bytes again on v0.1.4 (04/12) - one justified field at a time
-- (lua/core/bash_result.lua KEEP says why for each), every one of them paid on every call, including the calls
-- where it says nothing new. An allow-list of NAMES does not hold a SIZE: nothing made the growth a decision.
--
-- This row is that decision point. It pins, for the smallest real command, the exact field list and the byte size
-- of the answer on both paths. A new field, or a longer answer, is a RED ROW with the number in it - and whoever
-- adds it changes this row in the same commit and says, in the comment below, the round it saves. It removes
-- nothing and forbids nothing.
--
-- The two paths are not one shape, and the row says so instead of hiding it: a script's call carries
-- stdout_bytes and stderr_bytes, the direct call does not.
-- Hermetic: its own scratch home, local commands only, no peer, no model, no network.
if not host then error('this test runs under the node (WA_SCRIPT), not plain Lua') end
local json = dofile('lua/vendor/json.lua')

local function refuse(why) print('REFUSED test-bash-answer-size: ' .. why); os.exit(2) end
local why_home = dofile('scripts/lib/scratch-home.lua').guard('test-bash-answer-size')
if why_home then refuse(why_home) end

local memory = dofile('lua/core/memory.lua'); memory.setup()
local tools = dofile('lua/core/tools.lua')
local checks = 0
local function check(value, label) assert(value, label); checks = checks + 1 end

local sid = memory.start_session('', 'bash answer size', { user_id = 'master' })
local ctx = { session_id = sid, user_id = 'master', role = 'master' }

local function keys(value)
  local list = {}
  for key in pairs(value) do list[#list + 1] = key end
  table.sort(list)
  return table.concat(list, ',')
end
-- The three values that belong to the machine and the call, not to the shape: the node's name, the directory
-- and the operation id. Everything else is counted as it is.
local function measured(value)
  local copy = {}
  for key, item in pairs(value) do copy[key] = item end
  copy.node = 'N'; copy.effective_cwd = '/D'; copy.operation_id = 'op-X'
  return #json.encode(copy)
end

-- WHAT IS HELD. Change these only with the reason, here, for the field or the bytes you add.
-- +15 bytes on both paths for ,"success":true. A script can distinguish a successful command
-- from an accepted nonzero exit without a second call to investigate a misleading ok:true.
local DIRECT = { bytes = 318, fields = 'code,cwd_source,effective_cwd,node,ok,operation_id,output_complete,output_truncated,'
  .. 'settled,stderr,stderr_elided_bytes,stderr_truncated,stdout,stdout_elided_bytes,stdout_truncated,success,timeout_ms' }
local SCRIPT = { bytes = 352, fields = 'code,cwd_source,effective_cwd,node,ok,operation_id,output_complete,output_truncated,'
  .. 'settled,stderr,stderr_bytes,stderr_elided_bytes,stderr_truncated,stdout,stdout_bytes,stdout_elided_bytes,'
  .. 'stdout_truncated,success,timeout_ms' }

local direct = tools.dispatch(memory, 'bash', { command = 'echo hi' }, 'master', ctx)
check(type(direct) == 'table' and direct.stdout == 'hi\n' and direct.code == 0 and direct.success == true,
  'the direct call ran: ' .. json.encode(direct):sub(1, 300))
check(keys(direct) == DIRECT.fields, 'the direct answer carries exactly the held fields.\n  held: ' .. DIRECT.fields
  .. '\n  now:  ' .. keys(direct))
check(measured(direct) <= DIRECT.bytes, 'the direct answer to `echo hi` is at most ' .. DIRECT.bytes
  .. ' bytes (node, directory and operation id normalised): ' .. measured(direct))

local result = tools.dispatch(memory, 'codemode', { code = 'text(JSON.stringify(await tools.bash({command:"echo hi"})));' }, 'master', ctx)
check(type(result) == 'table' and result.ok == true and result.items and result.items[1], 'the run block ran: ' .. json.encode(result):sub(1, 400))
local script = json.decode(result.items[1].text)
check(script.stdout == 'hi\n' and script.code == 0 and script.success == true,
  'the script call ran: ' .. result.items[1].text:sub(1, 300))
check(keys(script) == SCRIPT.fields, 'a script\'s answer carries exactly the held fields.\n  held: ' .. SCRIPT.fields
  .. '\n  now:  ' .. keys(script))
check(measured(script) <= SCRIPT.bytes, 'a script\'s answer to `echo hi` is at most ' .. SCRIPT.bytes
  .. ' bytes (normalised): ' .. measured(script))
-- The one field v0.1.4 carried that said something false is gone, and stays gone.
check(script.output_hint == nil and direct.output_hint == nil, 'and neither carries a hint when nothing was left out')

print(json.encode({ ok = true, checks = checks, direct_bytes = measured(direct), script_bytes = measured(script) }))
