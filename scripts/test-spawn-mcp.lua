-- Actual admission, registry, workspace and dispatch policy. Fake only the worker,
-- checkout allocation and final MCP transport. No peer, connector or model traffic.
local json = dofile('lua/vendor/json.lua')
local memory = dofile('lua/core/memory.lua'); memory.setup()
local mcp = dofile('lua/core/mcp.lua')
local spaces = dofile('lua/core/workspaces.lua')
local owner, spec, invoked
spaces.preflight_source = function() return {} end
spaces.ensure = function(_, _, _, options) owner = options.orchestration_owner; return {} end
mcp.invoke = function(input, ctx)
  invoked = {name=input.tool, cwd=ctx.cwd}
  return {ok=true, result_json='{}', outcome='settled', tool_call_issued=true}
end
local load = dofile
dofile = function(path)
  if path == 'lua/core/mcp.lua' then return mcp end
  if path == 'lua/core/workspaces.lua' then return spaces end
  return load(path)
end
local tools = dofile('lua/core/tools.lua')
local agents = dofile('lua/core/subagents.lua')
dofile = load
host.subagent = function(action, payload)
  if action == 'list' then return '{"subagents":[]}' end
  assert(action == 'start', action)
  spec = json.decode(payload)
  return json.encode({subagent_id=spec.id, session_id=spec.session_id, parent_session_id=spec.parent_session_id})
end
local sid = memory.start_session('', 'fixture', {user_id='master'})
local root = {role='master', user_id='master', session_id=sid, node_id='fixture'}
assert(dofile('lua/core/orchestration_mode.lua').control({mode_action='set',enabled=true,revision=0}, root).ok)
local row = {enabled=true, revision=1, definition={id='demo',tools={}},probe={ok=true,schema_hash='demo',tools={}}}
local function add(name, effect, schema)
  row.definition.tools[name] = effect
  table.insert(row.probe.tools, {name=name,input_schema_json=schema or '{"type":"object"}'})
  return mcp.namespace('demo', name)
end
local read, write = add('get','read'), add('put','write')
local bad = add('invalid','write','[]')
add('unapproved')
local function seed()
  memory.meta_set('mcp.extensions.v1',json.encode({schema=1,revision=1,servers={demo=row}}))
end
seed()
local function start(ctx, locks, profile)
  local result = agents.start({prompt='fixture',locks=locks,profile=profile},ctx)
  assert(result.subagent_id, json.encode(result))
  local allowed = {}
  for _, name in ipairs(spec.allowed_tools) do allowed[name] = true end
  assert(json.encode(result.locks.mcp) == json.encode(spec.locks.mcp))
  return {role='master',user_id='master',session_id=spec.session_id,codemode_nested=true,
    subagent={allowed=allowed,allowed_tools=spec.allowed_tools,locks=spec.locks,paths=spec.paths,nodes=spec.nodes,
      limits=spec.limits,depth=spec.depth,may_spawn=spec.may_spawn}}, result.locks
end
local function denied(ctx, locks, expected)
  local before = spec
  local result = agents.start({prompt='refuse',locks=locks},ctx)
  assert(result.error == (expected or 'spawn_lock_widens') and result.not_started and before == spec,json.encode(result))
end
for _, door in ipairs({'subagent','spawn'}) do
  local schema = tools.parameters(door,'master').properties.locks.properties.mcp
  assert(schema.type == 'array' and schema.items.type == 'string')
end
local limited = {role='master',ceiling={[read]=true,[write]=false}}
local subset = assert(agents.narrow({mcp={'demo'}},limited))
assert(#subset.mcp == 1 and subset.mcp[1] == read)
assert(not agents.narrow({mcp={write}},limited))
assert(not agents.narrow({mcp={'demo'}},{role='guest'}))
assert(not agents.narrow({mcp={'demo'}},{role='master',remote=true}))
local plain = start(root,{may_spawn=true})
assert(not plain.subagent.allowed[read] and #spec.locks.mcp == 0)
denied(plain,{mcp={'demo'}})
for _, name in ipairs({'mcp','dem','demo*','get',bad,'read',mcp.namespace('demo','unapproved')}) do
  denied(root,{mcp={name}})
end
for _, invalid in ipairs({'demo',{demo=true},{1},{''}}) do denied(root,{mcp=invalid},'spawn_locks_invalid') end
denied(root,{tools={'mcp'}},'spawn_lock_exceeds_preset')
denied(root,{tools={read}},'spawn_lock_exceeds_preset')
local _, both = start(root,{mcp={'demo',write,'demo'}})
assert(#both.mcp == 2 and both.mcp[1] == read and both.mcp[2] == write)
local model = spec.model
local child, grant = start(root,{tools={'read'},mcp={write},may_spawn=true,paths={'/limited'},nodes={'fixture'},
  budget={time_seconds=50,tokens=50000,model=model}})
assert(#grant.mcp == 1 and grant.mcp[1] == write and child.subagent.allowed[write] and not child.subagent.allowed[read])
local later = add('later','write'); seed()
denied(child,{mcp={read}}); denied(child,{mcp={later}})
denied(child,{paths={'/elsewhere'}}); denied(child,{nodes={'elsewhere'}})
denied(child,{budget={time_seconds=51}}); denied(child,{budget={tokens=50001}})
denied(child,{budget={model='other'}})
assert(agents.start({prompt='x',model='other'},child).lock == 'budget.model')
local grand, narrowed = start(child,{mcp={'demo'},budget={time_seconds=25}})
assert(#narrowed.mcp == 1 and narrowed.mcp[1] == write and not grand.subagent.allowed[read] and not grand.subagent.allowed[later])
assert(spec.limits.timeout_seconds == 25 and spec.limits.max_tokens == 50000 and spec.model == model)
local omitted = start(child)
assert(not omitted.subagent.allowed[write] and spec.paths[1] == '/limited' and spec.nodes[1] == 'fixture')
assert(spec.limits.timeout_seconds == 50 and spec.limits.max_tokens == 50000 and spec.locks.budget.model == model)

local worker = start(root,{tools={'write'},may_land=false,mcp={write}},'orchestration-worker')
assert(owner == true and not spec.may_land)
local cwd = host.getenv('WASM_AGENT_LUA_ROOT')
local binding = {required=true,state='allocated',worktree=cwd}
local store = setmetatable({session_workspace=function() return binding end},{__index=memory})
local function dispatch(ctx,name,action)
  return tools.dispatch(store,name,action and {action=action} or {},'master',ctx)
end
assert(dispatch(worker,read).error == 'capability_not_in_profile:'..read)
worker.subagent.allowed.mcp = true -- even an old overbroad profile cannot manage
for _, action in ipairs({'list','describe','probe','add','enable'}) do
  assert(dispatch(worker,'mcp',action).error == 'mcp_management_forbidden_for_subagent')
end
assert(dispatch(root,write).error == 'workspace_execution_context_unsupported')
worker.subagent.locks.mcp = {'demo'}
assert(dispatch(worker,write).error == 'workspace_execution_context_unsupported')
worker.subagent.locks.mcp = {write}
binding.state = 'failed'
assert(dispatch(worker,write).error == 'session_workspace_unavailable')
binding.state, binding.worktree = 'allocated', cwd..'/missing-fixture-worktree'
assert(dispatch(worker,write).state == 'binding_missing')
binding.worktree = cwd
row.definition.vault_env = {KEY='fixture'}; seed()
assert(dispatch(worker,write).error == 'mcp_vault_env_requires_operator')
assert(not invoked)
row.definition.vault_env = nil; seed()
local result = dispatch(worker,write)
assert(result.ok and invoked.name == 'put' and invoked.cwd == cwd,json.encode(result))
row.enabled = false; seed()
assert(dispatch(worker,write).error == 'mcp_tool_not_approved')
denied(child,{mcp={'demo'}})
print('spawn MCP: exact grants, nested limits and workspace/vault checks ok')
