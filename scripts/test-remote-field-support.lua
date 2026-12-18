-- Mixed-fleet tools.at: real dispatcher, cache and catalogue; no network.
local guard = dofile('scripts/lib/test-home-guard.lua')
assert(not guard.reason({home = os.getenv('WASM_AGENT_HOME'),
  scratch = os.getenv('GATE_ROOT') or os.getenv('TMPDIR'), root = os.getenv('WA_ROW_SCRATCH_ROOT')}))
host.http = function() error('network forbidden') end
host.http_stream = host.http
local memory = dofile('lua/core/memory.lua'); memory.setup()
local nodes = dofile('lua/core/nodes.lua')
local original = dofile
dofile = function(path)
  if path == 'lua/core/nodes.lua' then return nodes end
  return original(path)
end
local tools = dofile('lua/core/tools.lua')
local federation = dofile('lua/core/federation.lua')
local peers = {}
for _, id in ipairs({'old', 'new', 'unknown'}) do
  peers[id] = {node_id = id, name = 'fixture-' .. id, online = true}
end
nodes.list = function() return {peers.old, peers.new, peers.unknown} end
nodes.find = function(name) return peers[name:match('^fixture%-(.+)$')] end
nodes.operator_status = function() return {operator_of_peer = true} end
nodes.reachable = function() return true end
local refreshing = true
local sent = {}
nodes.remote_call = function(id, capability, args)
  if refreshing then
    assert(capability == 'federation' and args.action == 'catalog')
    if id == 'new' then return federation.serve(args, {role = 'master'}) end
    return {ok = true, tools = {}, version = id == 'old' and '0.1.1' or nil}
  end
  sent[#sent + 1] = {capability = capability, args = args}
  return {ok = true}
end
federation.refresh()
refreshing = false
local checks, failed = 0, 0
local function check(ok, label)
  checks = checks + 1
  if not ok then failed = failed + 1; print('FAIL ' .. label) end
end
local function call(id, name, args)
  sent = {}
  return tools.dispatch(memory, name, args, 'master', {user_id = 'master'}, nil, nil, {node = 'fixture-' .. id})
end
for _, row in ipairs({{'bash', 'stdin', {command = 'cat', stdin = ''}},
                      {'grep', 'context', {pattern = 'x', context = 0}}}) do
  local name, field, args = table.unpack(row)
  for _, id in ipairs({'old', 'unknown'}) do
    local result = call(id, name, args)
    check(result.error == 'peer_field_unsupported' and result.effect == 'none' and result.field == field
      and result.peer == 'fixture-' .. id, id .. ' refuses ' .. name .. '.' .. field)
    check(#sent == 0, id .. ' gets no send for ' .. field)
    if id == 'old' then check(result.peer_version == '0.1.1', 'refusal preserves known version') end
  end
  local result = call('new', name, args)
  check(result.ok and #sent == 1 and sent[1].capability == name and sent[1].args[field] == args[field],
    'modern peer receives ' .. name .. '.' .. field .. ' unchanged')
end
local plain = call('old', 'bash', {command = 'ls'})
check(plain.ok and #sent == 1, 'plain bash on old peer still sends')
local missing = call('missing', 'bash', {command = 'cat', stdin = 'x'})
check(missing.error == 'unknown_node:fixture-missing' and #sent == 0, 'unknown node stays unknown')
print(('remote field support: %d checks, %d failed'):format(checks, failed))
if failed > 0 then os.exit(1) end
