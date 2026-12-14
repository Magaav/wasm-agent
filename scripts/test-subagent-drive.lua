-- CHILDREN ARE EASY TO DRIVE (docs/missions/factory-boring.md section F, and the three subagent bugs measured 14/12).
-- Model-free: the real control facade (lua/core/subagents.lua) over a mocked native runtime, with real session rows.
--
--   a. `reconcile` on a native child is handled by the router: it re-reads the child (runtime + session row) and never
--      answers unknown_subagent_action, the refusal it gave while the tool listed the action.
local original_dofile = dofile
local json = original_dofile('lua/vendor/json.lua')
local memory = original_dofile('lua/core/memory.lua')
memory.setup()
local checks = 0
local function check(ok, label) assert(ok, label); checks = checks + 1 end
local owner = 'drive-owner'
local parent = memory.start_session('', 'parent', { user_id = owner })
local ctx = { user_id = owner, role = 'master', session_id = parent, run_id = 'drive-run' }
local receipts = {}
local native = {}
host.subagent = function(action, raw)
  local args = json.decode(raw)
  native[#native + 1] = action
  if action == 'status' or action == 'result' then
    local found = receipts[args.id]
    return json.encode(found or { error = 'unknown_subagent' })
  end
  if action == 'list' then
    local items = {}
    for _, value in pairs(receipts) do items[#items + 1] = value end
    return json.encode({ subagents = items, count = #items })
  end
  if action == 'lookup_session' then return json.encode({ found = false }) end
  return json.encode({ error = 'unknown_subagent_action' })
end
dofile = function(name)
  if name == 'lua/core/orchestrator.lua' then return { control = function() return false end, enabled = function() return false end } end
  if name == 'lua/core/completions.lua' then return { watch = function() end, status = function() return {} end } end
  return original_dofile(name)
end
local api = original_dofile('lua/core/subagents.lua')

-- a. reconcile ------------------------------------------------------------------------------------------------
receipts['native-a'] = { subagent_id = 'native-a', session_id = 'sess-native-a', profile = 'explore',
  parent_session_id = parent, state = 'completed', settled = true }
local reconciled = api.control({ action = 'reconcile', id = 'native-a' }, ctx)
check(reconciled.error == nil and reconciled.subagent_id == 'native-a' and reconciled.state == 'completed', 'a: reconcile re-reads a native child')
check(type(reconciled.reconciled) == 'string', 'a: and says what reconciling a native child did')
check(native[#native] == 'status', 'a: by reading it, never by forwarding the action to the runtime')
check(api.control({ action = 'reconcile' }, ctx).error == 'subagent_id_required', 'a: reconcile without an id is refused by name')
local unknown = api.control({ action = 'reconcile', id = 'nobody' }, ctx)
check(unknown.error ~= 'unknown_subagent_action', 'a: an unknown id is never unknown_subagent_action')

dofile = original_dofile
print(string.format('subagent drive ok (%d checks, 0 skipped)', checks))
