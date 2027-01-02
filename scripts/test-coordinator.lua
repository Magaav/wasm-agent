-- Independent coordination on the real session ledger. No executor, model calls or child launch.
local json=dofile('lua/vendor/json.lua')
local memory=dofile('lua/core/memory.lua')
-- Standalone tools can run on an empty ledger before the first session is created.
assert(not memory.coordinator_session('no-session'))
memory.setup()
local coordinator=dofile('lua/core/coordinator.lua')
local mode=dofile('lua/core/orchestration_mode.lua')
local tools=dofile('lua/core/tools.lua')
local inbox=dofile('lua/core/session_inbox.lua');inbox.setup()
local function session()
  return {session_id=memory.start_session('','chat',{user_id='master'}),user_id='master',role='master'}
end
local issuer=session()
local args={prompt='Do not start work.',lifecycle='independent',profile='coordinator',scope='test:landing',
  title='Coordinate',idempotency_key='start-1', locks={may_spawn=true,mcp={}}}
local function spawn() return tools.dispatch(memory,'spawn',args,issuer.role,issuer) end
assert(spawn().error=='subagent_not_allowed')
assert(mode.control({mode_action='set',revision=0,enabled=true},issuer).ok)
for _,k in ipairs({'remote','peer','placement','subagent','peer_call','ceiling'}) do
  issuer[k]={may_spawn=true};assert(coordinator.start(args,issuer).error);issuer[k]=nil
end
args.locks.build=true;assert(spawn().error=='invalid_coordinator_locks');args.locks.build=nil
args.locks.mcp={'not_held'};assert(spawn().error=='invalid_coordinator_grant');args.locks.mcp={}
local first=spawn();assert(first.ok,json.encode(first))
assert(first.state=='accepted' and first.turn_started==false and not first.delivered_at)
local id=first.session_id
local co={session_id=id,user_id='master',role='master'}
local row=memory.session(id)
assert(row.objective=='coordinator' and not row.parent_session_id and not dofile('lua/core/authority.lua').top_level_master_record(row))
assert(mode.read(id).enabled)
assert(spawn().deduplicated and spawn().session_id==id)
args.prompt='changed';assert(spawn().error=='idempotency_conflict');args.prompt='Do not start work.'
args.idempotency_key='start-2';assert(spawn().error=='coordinator_scope_owned');args.idempotency_key='start-1'
assert(#inbox.unread(id)==1 and inbox.carry(id,'r1').carried==1)
assert(spawn().delivered_at)
assert(not coordinator.admit(row,co))
assert(coordinator.admit(row,session()).error)
assert(not pcall(coordinator.record, {id='missing',user_id='master'}))
local allowed={}
for _,schema in ipairs(tools.all('master',co,memory)) do allowed[schema['function'].name]=true end
assert(allowed.wake and allowed.inbox and allowed.spawn and not allowed.bash and not allowed.node_update)
-- Forgetting the memory argument must not open the dispatcher. A cold interpreter
-- with a pre-existing ledger still has to check the saved grant before setup.
local ready=host.db_ready
host.db_ready=function() return false end
assert(tools.dispatch(nil,'bash',{},'master',co).error=='coordinator_tool_forbidden')
host.db_ready=ready
assert(tools.dispatch({session=memory.session},'bash',{},'master',co).error=='coordinator_tool_forbidden')
local function call(name,a) return tools.dispatch(memory,name,a or {},'master',co) end
for _,name in ipairs({'bash','write','session_handover','node_update','integrate','mcp','tool_call'}) do
  assert(call(name,{}).error=='coordinator_tool_forbidden',name)
end
assert(call('spawn',args).error=='coordinator_leaf_required')
assert(call('subagent',{action='reroute',id='bogus'}).error=='coordinator_worker_required')
assert(call('subagent',{action='start',profile='orchestration-worker',locks={may_land=true}}).error)
assert(call('wake',{probe='bad'}).error)
local codepolicy=dofile('lua/core/codemode_policy.lua')
codepolicy.pin(memory,'master',co)
if codepolicy.enforced(co) then
  local function script(code) return call('codemode',{code=code}) end
  local got=script('return await tools.inbox({action:"list",unread:true})')
  assert(got.ok,json.encode(got):sub(1,420))
  local forbidden=script('return await tools.bash({command:"true"})')
  assert(not forbidden.ok,json.encode(forbidden):sub(1,300))
  local report=script('return await tools.session_send({session_id:'..json.encode(issuer.session_id)..',kind:"progress",text:"update",idempotency_key:"coded"})')
  assert(report.ok and #inbox.unread(issuer.session_id)==1,json.encode(report):sub(1,420))
end
local msg={session_id=issuer.session_id,kind='progress',text='no effects',idempotency_key='progress-1'}
local sent=call('session_send',msg);assert(not sent.error,json.encode(sent))
assert(#inbox.unread(issuer.session_id,{loud=true})==0)
assert(call('session_send',msg).deduplicated)
msg.kind='blocked';msg.idempotency_key='blocked-1';assert(not call('session_send',msg).error)
assert(#inbox.unread(issuer.session_id,{loud=true})==1)
assert(spawn().state=='blocked')
msg.session_id=session().session_id;assert(call('session_send',msg).error)
msg.session_id=issuer.session_id;msg.kind='completed';msg.idempotency_key='done-1'
assert(not call('session_send',msg).error and spawn().state=='completed')
assert(call('spawn',{prompt='task'}).error=='coordinator_completed')
print('coordinator: ownership, locks, inbox readback, report routing, lifecycle ok')
