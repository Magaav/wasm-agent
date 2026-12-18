-- Offline: run with WA_SCRIPT and WASM_AGENT_LUA_ROOT pointing at this tree.
local load = dofile
local json = load('lua/vendor/json.lua')
local nodes = load('lua/core/nodes.lua')
local federation = load('lua/core/federation.lua')
local cache, roster, sends, lists
host.sql_query = function() return json.encode({{value = json.encode({peers = cache})}}) end
nodes.list = function() lists = lists + 1; return roster end
nodes.remote_call = function(id, capability)
  sends = sends + 1
  return {ok = true, id = id, capability = capability}
end
nodes.operator_status = function() return {} end
nodes.rendezvous_url = function() error('unexpected discovery') end
dofile = function(path)
  if path == 'lua/core/nodes.lua' then return nodes end
  if path == 'lua/core/federation.lua' then return federation end
  if path == 'lua/core/hooks.lua' then
    return {active = function() return false end, configured = function() return false end}
  end
  return load(path)
end
local tools = dofile('lua/core/tools.lua')
local tool = 'mcp_fixture_read'
local own = {node_id = 'stable', name = 'shared', tools = {{name = tool}}}
local shadow = {node_id = 'other', name = 'stable', tools = {{name = tool}}}
local duplicate = {node_id = 'other', name = 'shared', tools = {}}
local checks, failures = 0, 0
local function check(ok, label)
  checks = checks + 1
  if not ok then failures = failures + 1; print('FAIL '..label) end
end
local function dispatch(selector, name)
  return tools.dispatch({}, name, {}, 'master', {}, nil, nil, {node = selector})
end
for _, reverse in ipairs({false, true}) do
  local function rows(a, b) if reverse then return {b, a} else return {a, b} end end
  local suffix = ' reverse='..tostring(reverse)
  cache, roster, sends, lists = rows(own, shadow), rows(own, shadow), 0, 0
  local peer = federation.tool_on('stable', tool)
  check(peer and peer.node_id == 'stable', 'cache exact ID wins'..suffix)
  local answer = dispatch('stable', tool)
  check(answer.id == 'stable' and answer.capability == 'federation', 'dispatch exact ID wins'..suffix)
  check(sends == 1 and lists == 0, 'cached replay sends once without discovery'..suffix)
  own.tools = {}
  check(federation.tool_on('stable', tool) == nil, 'missing tool never falls through to shadow name'..suffix)
  answer = dispatch('stable', tool)
  check(answer.id == 'stable' and answer.capability == tool, 'non-export fallback stays on exact ID'..suffix)
  own.tools = {{name = tool}}
  cache, roster, sends, lists = rows(own, duplicate), rows(own, duplicate), 0, 0
  check(federation.tool_on('shared', tool) == nil, 'duplicate name refused before inspecting tools'..suffix)
  answer = dispatch('shared', tool)
  check(answer.error == 'ambiguous_node:shared' and answer.effect == 'none' and sends == 0 and lists == 0,
    'cache ambiguity cannot fall through'..suffix)
  cache = {}
  answer = dispatch('shared', 'bash')
  check(answer.error == 'ambiguous_node:shared' and answer.effect == 'none' and sends == 0,
    'roster ambiguity cannot dispatch a built-in'..suffix)
  roster = rows(own, shadow)
  answer = dispatch('stable', 'bash')
  check(answer.id == 'stable', 'built-in transport receives stable ID'..suffix)
end
print(string.format('peer selector: %d checks, %d failures', checks, failures))
assert(failures == 0)
