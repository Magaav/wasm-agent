-- Parity by construction: a field a tool DECLARES must reach the executor on the peer path too
-- (mission tool-args-honest-and-same-on-peers, item 3).
--
-- A peer call is the local call: `wa_peer_dispatch` (lua/core/server.lua) ends in `toolslib.dispatch`, the
-- same function a local call reaches. The one exception was bash with `budget_ms` (adoption), a second
-- implementation that re-picked the fields it forwarded - the class of bug this mission was opened for. Mission
-- peer-is-local P1 deleted it: a peer bash takes the local handle path with the call's own arguments.
--
-- This row enumerates the WHOLE catalogue, so a field added to ANY tool later is covered without editing it:
--   1. every catalogued tool, every declared property: the peer path delivers it to a dispatch of the same
--      capability and answers no field refusal;
--   2. the values arrive unchanged, so it is the same executor with the same arguments - bash included.
--
-- Hermetic: own scratch home, and the dispatch it measures is a stub, so nothing it enumerates runs.
local guard = dofile('scripts/lib/test-home-guard.lua')
local reason = guard.reason({ home = os.getenv('WASM_AGENT_HOME') or '',
  scratch = os.getenv('GATE_ROOT') or os.getenv('TMPDIR') or '' })
if reason then error('this test refuses to run (' .. reason .. ')') end

local json = dofile('lua/vendor/json.lua')
local memory = dofile('lua/core/memory.lua'); memory.setup()
-- ONE nodes instance for this row and tools.lua, so the transport stand-in in section 4 is the one the
-- remote branch calls (the pattern scripts/test-remote-edit.lua uses).
local nodes = dofile('lua/core/nodes.lua')
local real_dofile = dofile
dofile = function(path) if path == 'lua/core/nodes.lua' then return nodes end return real_dofile(path) end
local tools = dofile('lua/core/tools.lua')
dofile = real_dofile
-- The peer side must load THE SAME module table this row patched: `dofile` runs a file again, so the stub is
-- installed before lua/core/server.lua reads its own copy of tools.lua.
local real_dispatch = tools.dispatch
local seen = {}
tools.dispatch = function(_memory, name, args)
  seen[#seen + 1] = { name = name, args = args }
  return { error = 'parity_probe_stop', effect = 'none' }
end
dofile = function(path) if path == 'lua/core/tools.lua' then return tools end return real_dofile(path) end
local ok_server, server = pcall(real_dofile, 'lua/core/server.lua')
dofile = real_dofile
if not ok_server then error('lua/core/server.lua did not load: ' .. tostring(server)) end
-- The stub STAYS in place: the table lua/core/server.lua holds is this one, so putting the real dispatch
-- back here would make every measurement below run the real tool (and some of them would have effects).
local function restore_dispatch() tools.dispatch = real_dispatch end

local checks, failed = 0, 0
local function check(ok, label) checks = checks + 1; if not ok then failed = failed + 1; print('FAIL ' .. label) end end
local caller, author = { node_id = 'peer-parity-probe', role = 'master' }, 'master'

-- One probe value per declared field, by the type the schema declares: a value the schema itself would name.
local function probe(property)
  property = type(property) == 'table' and property or {}
  if property.type == 'integer' or property.type == 'number' then return 1 end
  if property.type == 'boolean' then return true end
  if property.type == 'array' then return {} end
  if property.type == 'object' then return {} end
  if type(property.enum) == 'table' and property.enum[1] ~= nil then return property.enum[1] end
  return 'probe'
end

local catalogue = tools.catalog('master')
check(type(catalogue) == 'table' and #catalogue > 20, 'the catalogue is enumerable (' .. tostring(type(catalogue) == 'table' and #catalogue or 0) .. ' tools)')

local tools_seen, fields_seen, refused_fields = 0, 0, {}
for _, item in ipairs(catalogue) do
  local fn = item['function'] or {}
  local name = fn.name
  local properties = type(fn.parameters) == 'table' and type(fn.parameters.properties) == 'table' and fn.parameters.properties or {}
  if type(name) == 'string' and name ~= '' then
    tools_seen = tools_seen + 1
    for field, property in pairs(properties) do
      fields_seen = fields_seen + 1
      local value = probe(property)
      seen = {}
      local answer = wa_peer_dispatch(name, { [field] = value }, caller, author)
      local delivered = seen[1] and seen[1].args and seen[1].args[field]
      -- A declared field is either DELIVERED to the executor, or the call is REFUSED BY NAME with no effect.
      -- The one legitimate refusal before the executor is the mesh's own node-scope rule: a peer asking for
      -- node-wide scope over another node's operations is refused there (lua/core/server.lua), which is a
      -- boundary, not a dropped field.
      local refused_by_name = type(answer) == 'table' and answer.error == 'peer_node_scope_not_granted'
        and answer.effect == 'none'
      if refused_by_name then
        refused_fields[#refused_fields + 1] = name .. '.' .. field
      end
      check(delivered ~= nil or refused_by_name,
        'the peer path delivers ' .. name .. '.' .. field .. ' (recorded: ' .. json.encode(seen[1] or {}):sub(1, 160) .. ')')
      if delivered ~= nil then
        check(json.encode(delivered) == json.encode(value),
          'and delivers it unchanged: ' .. name .. '.' .. field .. ' -> ' .. json.encode(delivered):sub(1, 80))
        check(seen[1].name == name,
          'the peer path runs the same capability ' .. name .. ' (recorded: ' .. tostring(seen[1] and seen[1].name) .. ')')
      end
    end
  end
end
check(tools_seen > 20 and fields_seen > 50, 'the enumeration covers the catalogue (' .. tools_seen .. ' tools, ' .. fields_seen .. ' declared fields)')
if #refused_fields > 0 then
  print('note: refused before the executor at the mesh boundary (a boundary, not a dropped field): ' .. table.concat(refused_fields, ', '))
end

-- 2. A PEER bash: every declared field of bash reaches the dispatch the local call meets, unchanged. Since
-- mission peer-is-local P1 there is no adoption wrapper to drop or refuse a field: wa_peer_dispatch hands the
-- call to the local handle path (lua/core/codemode_pending.lua invoke), whose bash executor dispatches `bash`
-- with the call's own arguments (scripts/test-peer-is-local.lua compares the answers byte for byte).
local bash_fields = {}
for field in pairs((tools.parameters('bash', 'master') or {}).properties or {}) do bash_fields[#bash_fields + 1] = field end
table.sort(bash_fields)
check(#bash_fields >= 4, 'bash declares its fields: ' .. table.concat(bash_fields, ','))
for _, field in ipairs(bash_fields) do
  seen = {}
  local args = { command = 'printf parity' }
  if field == 'timeout_seconds' then args[field] = 30
  elseif field == 'cwd' then args[field] = 'probe-cwd'
  elseif field == 'stdin' then args[field] = 'hello'
  elseif field ~= 'command' then args[field] = 'probe' end
  wa_peer_dispatch('bash', args, caller, author)
  local start = seen[1] or {}
  check(start.name == 'bash' and type(start.args) == 'table',
    'a peer bash is dispatched as bash: ' .. json.encode(start):sub(1, 200))
  check(start.args and json.encode(start.args[field]) == json.encode(args[field]),
    'a peer bash carries ' .. field .. ' as sent: ' .. json.encode(start.args or {}):sub(1, 200))
end

-- 4. THE ROUTING WORDS NEVER REACH THE PEER (regression of 23/11: the code-mode pending path re-dispatched
-- `operation` with `capability` and `node` still attached, which the validator then refused by name - the
-- stand-in was forwarding what the wire does not). `tools.remote` strips `node`/`capability` before
-- nodes.remote_call, for every capability and for every field, so an internal re-dispatch passes the
-- validator honestly instead of the validator being turned off for it.
do
  local real_remote_call = nodes.remote_call
  local crossed = {}
  nodes.remote_call = function(id, capability, args)
    crossed[#crossed + 1] = { id = tostring(id), capability = capability, args = args }
    return { ok = true, node = tostring(id), capability = capability }
  end
  local real_find = nodes.find
  nodes.find = function(sel) return { node_id = 'parity-peer', name = 'parity-peer', online = true } end
  -- P3: the call on a peer is the tool's own call with the node (the retired remote's routing words are gone;
  -- `operation` is retired by name, P2).
  for _, case in ipairs({ { 'bash', { command = 'true' } }, { 'grep', { pattern = 'x', path = '/r' } } }) do
    crossed = {}
    local answer = real_dispatch(memory, case[1], case[2], 'master', { user_id = 'master' }, nil, nil, { node = 'parity-peer' })
    local sent = crossed[1] and crossed[1].args or {}
    check(crossed[1] ~= nil and crossed[1].capability == case[1],
      'a peer ' .. case[1] .. ' crosses as its own capability: ' .. json.encode(crossed[1] or {}):sub(1, 160))
    check(sent.node == nil and sent.capability == nil,
      'and never carries the routing words: ' .. json.encode(sent):sub(1, 200))
    for key, value in pairs(case[2]) do
      check(json.encode(sent[key]) == json.encode(value),
        'the call\'s own argument ' .. key .. ' travels: ' .. json.encode(sent):sub(1, 160))
    end
  end
  nodes.remote_call = real_remote_call
  nodes.find = real_find
end
print(('tool args parity: %d check(s), %d failed'):format(checks, failed))
if failed > 0 then os.exit(1) end
