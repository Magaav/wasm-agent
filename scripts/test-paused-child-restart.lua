-- factory-boring item 20 (13/12): after a `wa serve` restart, a child paused for a deploy is resumed, or settled
-- `lost` with "resume lost" by name. Measured: two children of 6ac85601 stayed `paused` for a day across restarts,
-- because only a `child_completions` row in `watching` ever asked the runtime for them back.
--
--   WASM_AGENT_HOME=$(mktemp -d) WA_SCRIPT=scripts/test-paused-child-restart.lua wa --db <that home>/t.db
local json = dofile('lua/vendor/json.lua')
local why_home = dofile('scripts/lib/scratch-home.lua').guard('test-paused-child-restart')
if why_home then print('REFUSED test-paused-child-restart: ' .. why_home); os.exit(2) end

local memory = dofile('lua/core/memory.lua'); memory.setup()
local original = dofile
local checks, failed = 0, 0
local function ok(value, label)
  checks = checks + 1
  if value then print('  ok   ' .. label) else failed = failed + 1; print('  FAIL ' .. label) end
end

local function with_stubs(fn)
  dofile = function(path)
    if path == 'lua/core/users.lua' then
      return { find = function(id) if id == 'owner' then return { role = 'master' } end return nil end,
        is_master = function(role) return role == 'master' end }
    end
    if path == 'lua/core/nodes.lua' then return { is_master = function() return true end } end
    return original(path)
  end
  local answer = fn()
  dofile = original
  return answer
end

local completions = with_stubs(function() return original('lua/core/completions.lua') end)
local parent = memory.start_session('', 'parent', { user_id = 'owner' })
local function paused_child(child_id, user, parent_id)
  local sid = memory.start_session('', 'child ' .. child_id, { user_id = user })
  host.sql_exec("UPDATE sessions SET kind='child', child_id=?, state='paused', parent_session_id=? WHERE id=?",
    json.encode({ child_id, parent_id or '', sid }))
  return sid
end
local function row(child_id)
  return json.decode(host.sql_query("SELECT state, error FROM sessions WHERE child_id=?", json.encode({ child_id })))[1] or {}
end

local given = paused_child('child-given', 'owner', parent)
local refused = paused_child('child-refused', 'owner', parent)
local orphan = paused_child('child-orphan', 'owner', '')
local watched = paused_child('child-watched', 'owner', parent)
host.sql_exec("INSERT INTO child_completions(child_id,target_id,owner,parent_session,state) VALUES(?,?,?,?,'watching')",
  json.encode({ 'child-watched', 'child-watched', 'owner', parent }))

local asked = {}
local api = { control = function(args, ctx)
  if args.action == 'resume' then
    asked[#asked + 1] = { id = args.id, session = ctx.session_id }
    if args.id == 'child-given' then
      host.sql_exec("UPDATE sessions SET state='running' WHERE child_id=?", json.encode({ args.id }))
      return { resumed = true }
    end
    return { resumed = false, error = 'unknown_subagent' }
  end
  return { subagent_id = args.id, state = 'paused' }
end }

local boot = json.decode(host.runtime_info()).boot_id
local handled = completions.sweep_paused(api, boot)
ok(handled == 3, 'the three paused children nothing watches are handled (got ' .. tostring(handled) .. ')')
local names = {}
for _, a in ipairs(asked) do names[a.id] = a.session end
ok(names['child-given'] == parent, 'a paused child is handed back under its parent session')
ok(row('child-given').state == 'running', 'and the runtime runs it again')
ok(row('child-refused').state == 'lost', 'a child the runtime will not give back is settled lost')
ok(tostring(row('child-refused').error):find('resume lost after a restart: child child-refused', 1, true) ~= nil,
  'named: ' .. tostring(row('child-refused').error))
ok(tostring(row('child-refused').error):find('unknown_subagent', 1, true) ~= nil, 'with the runtime reason')
ok(names['child-orphan'] == nil and row('child-orphan').state == 'lost', 'a child with no parent is not asked, and is lost by name')
ok(names['child-watched'] == nil and row('child-watched').state == 'paused', 'a watched child is left to give_back')
local again = completions.sweep_paused(api, boot)
ok(again == 0, 'the sweep runs once per boot')

print(string.format('paused child restart: %d checks, %d failed', checks, failed))
if failed > 0 then os.exit(1) end
print('paused child restart ok')
