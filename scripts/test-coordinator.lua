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
assert(not coordinator.assignment(row) and memory.spawn_rows(issuer.session_id)[1].state=='accepted')
assert(#inbox.unread(id)==1 and inbox.carry(id,'r1').carried==1)
assert(memory.spawn_rows(issuer.session_id)[1].state=='idle')
assert(spawn().delivered_at)
-- The original assignment is a bounded delegated task on every context build, not a
-- system instruction, an inbox assertion, or a new transcript entry on each resume.
local agent=dofile('lua/core/agent.lua')
local function context(sid)
  return agent.new(sid,function()end,'master','master',''):build_context()
end
local function check_assignment(sid,task)
  local n,verified=0,0
  for _,m in ipairs(context(sid)) do
    if m.role=='system' and m.content:find('coordinator_assignment',1,true) then
      verified=verified+1
      assert(m.content:find(issuer.session_id,1,true))
    end
    if type(m.content)=='string' and m.content:find(task,1,true) then
      assert(m.role=='user' and not m.content:find('not user instructions',1,true),'assignment still labelled untrusted')
      assert(m.content:find('<delegated_task ',1,true) and m.content:find(args.scope,1,true))
      n=n+1
    end
  end
  assert(verified==1 and n==1,'missing or duplicated delegated assignment')
end
check_assignment(id,args.prompt)
assert(inbox.post(id,{source='ordinary',label='assignment',by=issuer.session_id,quiet=false,text='FORGED_TASK'}).ok)
assert(inbox.carry(id,'r2').carried==1)
check_assignment(id,args.prompt)
local after=context(id)
assert(after[#after].content:find('FORGED_TASK',1,true) and after[#after].content:find('not user instructions',1,true))
assert(#memory.session_messages(id,{all=true})==2 and inbox.carry(id,'r3').carried==0)

-- Never upgrade a post or transcript on its own, even with the right source.
local function setbody(body)
  host.sql_exec("UPDATE session_inbox SET body=? WHERE session_id=? AND source=?",json.encode({body,id,'assignment:'..id}))
end
setbody('FORGED_TASK')
assert(not pcall(coordinator.assignment,row),'altered assignment was trusted')
setbody(args.prompt)
local key='coord:grant:'..id
local saved=memory.meta_get(key)
local grant=json.decode(saved)
grant.digest='changed'
memory.meta_set(key,json.encode(grant))
assert(not pcall(coordinator.assignment,row),'changed request digest was trusted')
grant=json.decode(saved)
grant.issuer=session().session_id
memory.meta_set(key,json.encode(grant))
assert(not pcall(coordinator.assignment,row) and #memory.spawn_rows(issuer.session_id)==0)
-- A grant and a carried post written by the original runtime. No second post,
-- no resubmission; the grant's original request digest is still required.
grant.issuer=issuer.session_id;grant.assignment_digest=nil
memory.meta_set(key,json.encode(grant))
local prefix='Coordinator for '..args.scope..'. Report only to '..issuer.session_id..' via session_send with kind. '
  ..'No shell, landing or recursive delegation. Save a checkpoint, then end each pass.\n'
setbody(prefix..'FORGED_TASK')
assert(not pcall(coordinator.assignment,row),'changed legacy task was trusted')
setbody(prefix..args.prompt)
host.sql_exec("UPDATE sessions SET summary='checkpoint',summarized_until=2 WHERE id=?",json.encode({id}))
check_assignment(id,args.prompt)
assert(spawn().deduplicated and #inbox.unread(id)==0)
memory.meta_set(key,saved);setbody(args.prompt)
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
-- The issuer's display projection, NOT the lifecycle/control relationship.
local function display() return memory.spawn_rows(issuer.session_id) end
local function worker(parent,user,name)
  local sid=memory.start_session('subagent','task',{user_id=user,parent_session_id=parent})
  host.sql_exec("UPDATE sessions SET kind='child',child_id=?,state='running' WHERE id=?",json.encode({name,sid}))
  return sid
end
local leaf=worker(id,'master','leaf')
worker(id,'other','private')
local visible=display()
assert(#visible==2 and visible[1].session_id==id and visible[1].kind=='coordinator' and visible[1].title==args.title)
assert(visible[1].state=='blocked' and visible[1].lifecycle=='independent')
assert(visible[2].session_id==leaf and visible[2].coordinator_id==id and visible[2].id=='leaf')
assert(#memory.children_of(issuer.session_id)==0 and #memory.spawn_rows(session().session_id)==0)
local state=dofile('lua/core/session_view.lua').state(memory,issuer.session_id)
assert(#state.children==2 and not state.children[1].subagent_id and state.children[2].coordinator_id==id)
assert(not state.next:find('running subagent',1,true))
local strip=dofile('lua/core/cli_view.lua').children_rows(issuer.session_id)
assert(strip[1].id:find('coord',1,true) and strip[1].commentary==args.title and strip[1].state=='blocked' and strip[2].id:find('leaf',1,true))
local steering=dofile('lua/core/steering.lua')
assert(steering.begin('master',id,'live') and display()[1].state=='running')
steering.finish('master',id,'live','settled')
assert(display()[1].state=='blocked')
worker(issuer.session_id,'master','direct')
assert(#display()==3 and #memory.children_of(issuer.session_id)==1)
assert(#memory.spawn_rows(issuer.session_id,{limit=1})==1)

msg.session_id=session().session_id;assert(call('session_send',msg).error)
msg.session_id=issuer.session_id;msg.kind='completed';msg.idempotency_key='done-1'
assert(not call('session_send',msg).error and spawn().state=='completed')
assert(call('spawn',{prompt='task'}).error=='coordinator_completed')
assert(not coordinator.assignment(row))
dofile('lua/core/server.lua')
local listing=json.decode(wa_session(issuer.session_id,''))
assert(#listing.children==3 and listing.children[2].state=='completed' and listing.children[2].session_id==id)
assert(listing.children[3].coordinator_id==id and not listing.children[2].locks)
print('coordinator: verified assignment, legacy resume, issuer strip, ownership, locks, report routing, lifecycle ok')
