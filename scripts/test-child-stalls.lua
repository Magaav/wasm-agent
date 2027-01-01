local json=dofile('lua/vendor/json.lua')
local memory=dofile('lua/core/memory.lua');memory.setup()
local original,getenv=dofile,host.getenv
local enabled,held,park=true,true,false
host.getenv=function(k) if k=='WASM_AGENT_CHILD_STALLED' then return enabled and '1' or '0' end return getenv(k) end
local sid=memory.start_session('','parent',{user_id='owner'})
local ctx={user_id='owner',role='master',session_id=sid}
local wakes,prompts,health={},{},{}
local api={control=function(a) return {subagent_id=a.id,state=health[a.id].state or 'running',execution=health[a.id]} end,
 backfill=function() end,reap_expired=function() end}
dofile=function(p)
 if p=='lua/core/users.lua' then return {find=function() return {role='master'} end,is_master=function() return true end} end
 if p=='lua/core/nodes.lua' then return {is_master=function() return true end} end
 if p=='lua/core/selfloop.lua' then return {paused=function() return park end} end
 if p=='lua/core/deploy_pause.lua' then return {claim_state=function() return held and 'held' or 'free' end} end
 if p=='lua/core/subagent.lua' then return api end
 if p=='lua/core/agent.lua' then return {new=function() return {run=function(_,prompt) prompts[#prompts+1]=prompt end} end} end
 return original(p)
end
host.enqueue_completion=function(raw) wakes[#wakes+1]=raw;return json.encode({accepted=true,run_id=#wakes}) end
local c=dofile('lua/core/completions.lua')
for i=1,20 do
 local id='child-'..i
 health[id]={health='stalled',generation='g',episode=1,cause='stream_idle'}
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
c=dofile('lua/core/completions.lua');park=false;c.tick(api);c.tick(api);assert(#wakes==1)
health['child-1'].health='healthy';health['child-2'].state='completed'
wa_completion_run(wakes[1]);wa_completion_run(wakes[1]);assert(#prompts==1)
local _,count=prompts[1]:gsub('stream_idle','');assert(count==18 and prompts[1]:find('child_stalled'))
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
