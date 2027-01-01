-- Real ledger, delivery claim, outbox, idle batching and carry. No model or scheduler.
local json=dofile('lua/vendor/json.lua')
local memory=dofile('lua/core/memory.lua');memory.setup()
local sql=dofile('lua/core/sql_answer.lua')
local child=dofile('lua/core/subagent.lua')
local inbox=dofile('lua/core/session_inbox.lua')
local function exec(statement,p) return assert(sql.run('sql_exec',statement,p)) end
local function contains(text,s) return text:find(s,1,true) end

local issuer={role='master',user_id='master',session_id=memory.start_session('','chat',{user_id='master'})}
local mode=dofile('lua/core/orchestration_mode.lua')
assert(mode.control({mode_action='set',enabled=true,revision=0},issuer).ok)
local grant=dofile('lua/core/coordinator.lua').start({profile='coordinator',lifecycle='independent',
  scope='deliveries',prompt='Review results',locks={may_spawn=true},idempotency_key='assign'},issuer)
local parent=assert(grant.session_id,grant.error)
assert(inbox.carry(parent,'assignment').carried==1)
local post=assert(inbox.post)
local posts,wakes={},{}
local fault
inbox.post=function(sid,item)
  posts[#posts+1]=item
  if fault=='reject' then return {error='temporary refusal'} end
  local r=post(sid,item)
  if fault=='after_post' then coroutine.yield('posted') end
  return r
end
local original,getenv=dofile,host.getenv
host.getenv=function(k)
  if k=='WASM_AGENT_COMPLETION_WAKE' or k=='WASM_AGENT_CHILD_STALLED' then return '1' end
  return getenv(k)
end
host.enqueue_completion=function(raw)
  wakes[#wakes+1]=json.decode(raw)
  return json.encode({accepted=true,run_id=#wakes})
end
dofile=function(p)
  if p=='lua/core/users.lua' then return {find=function() return {role='master'} end,is_master=function() return true end} end
  if p=='lua/core/nodes.lua' then return {is_master=function() return true end} end
  if p=='lua/core/session_inbox.lua' then return inbox end
  if p=='lua/core/subagent.lua' then return child end
  return original(p)
end
local c=dofile('lua/core/completions.lua')
local function watch(id,sid,occurrence)
  c.watch(id,{role='master',user_id='master',session_id=sid or parent},occurrence)
end
local function add(id,state,sid)
  exec([[INSERT INTO sessions(id,objective,parent_session_id,started_at,user_id,kind,child_id,state,result)
    VALUES (?,'subagent',?,?,'master','child',?,?,?)]],{'session-'..id,sid or parent,host.now(),id,state,json.encode({reply='child text'})})
  watch(id,sid)
end
local function status(id) return assert(c.status(id,'master')) end
local function tick()
  c.tick({control=function(a)
    local row=child.row(a.id)
    if row then return {subagent_id=a.id,session_id=row.id,state=row.state,settled=true,error=row.state=='failed' and 'private error' or nil} end
    if a.id=='slow' then return {subagent_id=a.id,state='running',execution={health='stalled',generation='g',episode=1}} end
    return {subagent_id=a.id,state='completed',settled=true,session_id='peer-session'}
  end})
end
local function loud() return inbox.unread(parent,{loud=true}) end

add('ok','completed');watch('ok')
add('bad','failed')
add('seen','completed');assert(child.claim_delivery('seen','await'))
tick();tick()
assert(#wakes==0 and #posts==2 and #loud()==2 and status('seen').state=='skipped')
for _,id in ipairs({'ok','bad'}) do
  local s=status(id)
  assert(child.row(id).delivered_via=='notice' and s.state=='inboxed' and s.run_id=='')
  local packet=json.decode(s.packet)
  assert(packet.child.id==id and packet.review.kind==(id=='bad' and 'recovery' or 'evaluation'))
  assert(packet.session.id=='session-'..id and packet.deploy and packet.cause.report=='present')
end
local now=host.now()+inbox.GATHER_S+1
assert(inbox.idle({now=now}).scheduled==1 and inbox.idle({now=now}).scheduled==0)
local batch=inbox.carry(parent,'batch')
assert(batch.carried==2 and contains(batch.text,'session-ok') and contains(batch.text,'session-bad'))
assert(contains(batch.text,'completed') and contains(batch.text,'failed') and contains(batch.text,'completion.packet'))
assert(not contains(batch.text,'private error') and not contains(batch.text,'child text'))
assert(contains(batch.text,'not authorization') and contains(batch.text,'does not mean acted on'))
assert(status('ok').state=='inboxed' and inbox.carry(parent,'again').carried==0)

-- No scheduler fallback on a refusal. Crash after the retry was stored, carry it before
-- recovery, then reload with a different boot. Neither unread nor a wake is resurrected.
add('retry','failed');fault='reject';tick()
local pending=status('retry')
assert(pending.state=='inbox_pending' and contains(pending.detail,'temporary refusal') and #loud()==0)
assert(child.row('retry').delivered_via=='notice' and #wakes==0)
fault='after_post';local interrupted=coroutine.create(tick)
local ok,where=coroutine.resume(interrupted)
assert(ok and where=='posted' and status('retry').state=='inbox_pending',tostring(where))
local stale=json.encode({id='retry',owner='master',session_id=parent})
assert(json.decode(wa_completion_run(stale)).error=='completion_not_admitted')
assert(inbox.carry(parent,'before-ack').carried==1)
exec("UPDATE child_completions SET boot='old' WHERE child_id='retry'")
fault=nil;c=dofile('lua/core/completions.lua');tick();tick()
assert(#posts==5 and posts[3].source==posts[5].source and posts[3].text==posts[5].text)
assert(status('retry').state=='inboxed' and status('retry').packet==pending.packet)
assert(json.decode(wa_completion_run(stale)).error=='completion_not_admitted')
assert(#wakes==0 and #loud()==0 and inbox.idle({now=now+10}).scheduled==0)

-- An interrupted claim has no authority to post. A result can still win before retry.
local claim=child.claim_delivery
child.claim_delivery=function() error('claim unavailable') end
add('race','completed');tick()
assert(status('race').state=='inbox_pending' and #posts==5)
child.claim_delivery=claim;assert(claim('race','result'));tick()
assert(status('race').state=='skipped' and contains(status('race').detail,'result') and #posts==5)

-- Remote followups share a target, not a settlement identity.
watch('peer',parent,'first');watch('peer',parent,'next');tick();tick()
assert(#wakes==0 and #posts==7 and posts[6].source~=posts[7].source and #loud()==2)
local nested=memory.start_session('','coordinator',{parent_session_id=parent})
add('nested','completed',nested)
local remote=memory.start_session('','coordinator',{node_id='elsewhere'})
add('remote','completed',remote)
local changed=memory.start_session('','coordinator')
add('changed','completed',changed);exec("UPDATE sessions SET user_id='other' WHERE id=?",{changed})
tick()
for _,id in ipairs({'nested','remote','changed'}) do assert(status(id).state=='blocked') end
assert(#posts==7 and #wakes==0)

-- A pending post cannot turn into a direct enqueue if the destination changes.
local moved=memory.start_session('','coordinator')
add('moved','failed',moved);fault='reject';tick();fault=nil
assert(status('moved').state=='inbox_pending')
exec("UPDATE sessions SET objective='chat' WHERE id=?",{moved});tick()
assert(status('moved').state=='blocked' and #posts==8 and #wakes==0)

-- Ordinary parents and nonterminal stall batches keep their own scheduler semantics.
add('ordinary','completed',memory.start_session('','chat'));watch('slow');tick();tick()
assert(#posts==8 and #wakes==2 and wakes[1].id=='ordinary' and wakes[2].kind=='child_stalled')
assert(status('ordinary').state=='accepted' and status('slow').state=='watching')
print('completion inbox ok (claims, evidence, one idle batch, interrupted handoff, scoped routing; '..
  (post==fixture_post and 'fixture post' or 'real post')..')')
