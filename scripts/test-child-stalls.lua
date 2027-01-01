local json=dofile('lua/vendor/json.lua')
local memory=dofile('lua/core/memory.lua');memory.setup()
local original,getenv=dofile,host.getenv
local enabled,held,park=true,true,false
host.getenv=function(k)
 if k=='WASM_AGENT_COMPLETION_WAKE' then return '1' end
 if k=='WASM_AGENT_CHILD_STALLED' then return enabled and '1' or '0' end
 return getenv(k)
end
local phase=getenv('WA_STALL_PHASE')
local sql=dofile('lua/core/sql_answer.lua')
local function rows(q) return assert(sql.run('sql_query',q)) end
local sid=phase=='reopen' and rows("SELECT parent_session FROM child_completions WHERE child_id='restart-ready'")[1].parent_session
  or memory.start_session('','parent',{user_id='owner'})
local ctx={user_id='owner',role='master',session_id=sid}
local wakes,prompts,health={},{},{}
local wedge,interrupt,claims=false,false,0
local api={control=function(a)
 local h=assert(health[a.id],a.id)
 return {subagent_id=a.id,state=h.state or 'running',settled=h.settled,execution=h}
 end,
 row=function() end,claim_delivery=function() claims=claims+1;return true end,
 backfill=function() end,reap_expired=function() end}
dofile=function(p)
 if p=='lua/core/users.lua' then return {find=function() return {role='master'} end,is_master=function() return true end} end
 if p=='lua/core/nodes.lua' then return {is_master=function() return true end} end
 if p=='lua/core/selfloop.lua' then return {paused=function() return park end} end
 if p=='lua/core/deploy_pause.lua' then return {claim_state=function() return held and 'held' or 'free' end} end
 if p=='lua/core/subagent.lua' then return api end
 if p=='lua/core/agent.lua' then return {new=function() return {run=function(_,prompt)
   prompts[#prompts+1]=prompt
   if wedge then coroutine.yield('running') end
 end} end} end
 return original(p)
end
local busy,refused=false,0
host.enqueue_completion=function(raw)
 local args=json.decode(raw)
 assert(args.session_id==sid and (args.kind=='child_stalled' or (not args.kind and args.id=='child-2')))
 if interrupt then coroutine.yield('dispatching') end
 if busy then
   refused=refused+1
   return json.encode({not_started=true,error='session_busy'})
 end
 wakes[#wakes+1]=raw
 return json.encode({accepted=true,run_id=#wakes})
end
local c=dofile('lua/core/completions.lua')
local function ticks(n) for _=1,n do c.tick(api) end end
local function stalled() return {health='stalled',generation='g',episode=1} end

-- Default: reload Lua and simulate a boot change. For a real ledger reopen run
-- WA_STALL_PHASE=seed then WA_STALL_PHASE=reopen with the same scratch --db.
local stages={'accepted','running','dispatching','ready'}
local function recovery()
 local pending=rows([[SELECT child_id,state FROM child_completions
   WHERE state IN ('accepted','running','dispatching','ready') ORDER BY rowid]])
 assert(#pending==4)
 for i,state in ipairs(stages) do assert(pending[i].state==state,state) end
 held=false
 local before,turns=#wakes,#prompts
 ticks(4)
 assert(#wakes==before+1 and json.decode(wakes[#wakes]).id==pending[4].child_id)
 assert(json.decode(wa_completion_run(wakes[#wakes])).ok)
 ticks(4)
 assert(#wakes==before+1 and #prompts==turns+1 and prompts[#prompts]:find('restart-ready',1,true))
 for i=1,3 do
   local id=pending[i].child_id
   local raw=json.encode({id=id,owner='owner',session_id=sid,kind='child_stalled'})
   assert(json.decode(wa_completion_run(raw)).error=='completion_not_admitted')
   local row=assert(sql.run('sql_query','SELECT state FROM child_completions WHERE child_id=?',{id}))[1]
   assert(row.state=='unknown',stages[i])
   assert(c.stall_facts()[4-i].state=='unknown')
 end
end
if phase=='reopen' then
 for _,state in ipairs(stages) do health['restart-'..state]=stalled() end
 recovery()
 print('child stalls: reopened scratch ledger, only ready resumed')
 return
end
local function seed()
  -- Suspend at real transitions, never returning a receipt or finishing a wedged
  -- agent turn. Repeated same-boot ticks must leave both handoffs alone.
  local function suspend(fn,state)
   local thread=coroutine.create(fn)
   local ok,where=coroutine.resume(thread)
   assert(ok and where==state,tostring(where))
  end
  local base,turns=#wakes,#prompts
  for _,state in ipairs(stages) do
   local id='restart-'..state
   health[id]=stalled();c.watch(id,ctx)
   held=state=='ready'
   interrupt=state=='dispatching'
   if interrupt then suspend(function() ticks(6) end,state) else ticks(6) end
   interrupt=false
   if state=='running' then
     wedge=true;suspend(function() wa_completion_run(wakes[#wakes]) end,state);wedge=false
   end
   ticks(6)
   local fact=c.stall_facts()[1]
   assert(fact.state==state and fact.parent_session==sid,state)
   if state=='accepted' or state=='running' then assert(fact.run_id==tostring(#wakes)) end
  end
  assert(#wakes==base+2 and #prompts==turns+1)
end
if phase=='seed' then seed();print('child stalls: scratch ledger seeded');return end

for i=1,20 do
 local id='child-'..i
 health[id]={health='stalled',generation='g',episode=1,cause='stream_idle',step=3,phase='stream',
   elapsed_ms=250000,progress_age_ms=200000,heartbeat_age_ms=100,heartbeat_expected=false,retry_count=2}
 c.watch(id,ctx)
end
-- Shadow mode must not even queue an incident for later delivery. Remove
-- the parent hold so it cannot hide an unintended wake.
held=false;enabled=false;c.tick(api);c.tick(api)
assert(#wakes==0 and #prompts==0 and not c.stall_facts())
assert(not host.sql_query("SELECT child_id FROM child_completions WHERE target_id='child_stalled'",'[]'):find('child_id'))
held=true
enabled=true;c.tick(api);c.tick(api);assert(#wakes==0)
assert(host.sql_query("SELECT detail FROM child_completions WHERE state='ready'",'[]'):find('parent_blocked'))
assert(c.stall_facts()[1].parent_blocked==1)
held=false;park=true;c.tick(api);assert(#wakes==0)
-- A writer can reserve the session after the claim check, before enqueue.
park=false;busy=true;c.tick(api)
assert(refused>0 and #wakes==0 and c.stall_facts()[1].parent_blocked==1)
c=dofile('lua/core/completions.lua');busy=false;c.tick(api);c.tick(api);assert(#wakes==1)
assert(c.stall_facts()[1].parent_blocked==0 and c.stall_facts()[1].state=='accepted')
health['child-1'].health='healthy';health['child-2'].state='completed'
wa_completion_run(wakes[1]);wa_completion_run(wakes[1]);assert(#prompts==1)
local _,count=prompts[1]:gsub('stream_idle','');assert(count==18 and prompts[1]:find('child_stalled'))
local notice=json.decode(prompts[1]:match('before acting%. (.+)$'))
assert(#notice==18 and notice[1].child)
for k,v in pairs(health[notice[1].child]) do if k~='health' then assert(notice[1][k]==v,k) end end
assert(not dofile('lua/core/orchestration_mode.lua').is_task(prompts[1]))
assert(dofile('lua/core/context_topics.lua').row({role='user',content=prompts[1]}).name=='child_stalled')
health['child-2'].state='running';health['child-1'].health='stalled';health['child-1'].episode=2
c.tick(api);c.tick(api);assert(#wakes==2)
health['child-1'].health='healthy';wa_completion_run(wakes[2]);assert(#prompts==1)
health['child-1'].health='stalled';health['child-1'].episode=3
c.tick(api);c.tick(api);assert(#wakes==3)
host.sql_exec("UPDATE child_completions SET boot='previous' WHERE state='accepted'",'[]')
c.tick(api);wa_completion_run(wakes[3]);assert(#wakes==3 and #prompts==1)
-- Recovery must rearm alerts even after three episodes in the same generation.
for episode=4,5 do
  health['child-1'].health='healthy';c.tick(api)
  health['child-1'].health='stalled';health['child-1'].episode=episode
  c.tick(api);c.tick(api);c.tick(api)
  assert(#wakes==episode,'missing or duplicate wake for episode '..episode)
  wa_completion_run(wakes[episode]);c.tick(api);c.tick(api)
  assert(#prompts==episode-2 and #wakes==episode,'duplicate or lost episode '..episode)
end
assert(c.status('child-1','owner').state=='watching')
print('child stalls: 20 batched, holds, stale suppression, rearm, ambiguous restart, completion isolation ok')

-- A terminal result invalidates its accepted incident but still owes one notice.
health['child-2'].episode=2;ticks(2)
assert(#wakes==6 and claims==0)
health['child-2'].state='completed';health['child-2'].settled=true
assert(json.decode(wa_completion_run(wakes[6])).not_started)
enabled=false;ticks(3)
assert(#wakes==7 and claims==1 and json.decode(wakes[7]).id=='child-2')
assert(json.decode(wa_completion_run(wakes[7])).ok)
assert(json.decode(wa_completion_run(wakes[7])).error=='completion_not_admitted')
assert(#prompts==4 and prompts[4]:find('Child completion notice'))
assert(c.status('child-2','owner').state=='delivered')

-- Roll back after admission, before the simulated turn starts.
enabled=true;health['child-1'].episode=6;ticks(2)
assert(#wakes==8)
enabled=false
assert(json.decode(wa_completion_run(wakes[8])).not_started)
enabled=true;ticks(3)
assert(#wakes==8 and #prompts==4 and claims==1)

-- Cross scan pages: each new child appears exactly once, no oversized notice.
for i=1,65 do
 local id='page-'..i
 health[id]=stalled();c.watch(id,ctx)
end
for _=1,10 do
 local start=#wakes
 c.tick(api)
 for i=start+1,#wakes do assert(json.decode(wa_completion_run(wakes[i])).ok) end
end
assert(#prompts==7,'expected three correlated batches across scan pages')
local seen={}
for i=5,#prompts do
 local batch=json.decode(prompts[i]:match('before acting%. (.+)$'))
 assert(#batch>0 and #batch<=32)
 for _,item in ipairs(batch) do
   assert(item.child:match('^page%-') and not seen[item.child])
   seen[item.child]=true
 end
end
for i=1,65 do assert(seen['page-'..i],i) end
assert(claims==1)

seed()
host.runtime_info=function() return json.encode({boot_id='simulated-replacement'}) end
c=dofile('lua/core/completions.lua')
recovery()
print('child stalls: completion, rollback, pages, stuck parent, simulated boot ok')
