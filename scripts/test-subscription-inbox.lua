-- One-shot waits can end in a loud inbox item instead of a scheduler turn.
local why = dofile('scripts/lib/scratch-home.lua').guard('test-subscription-inbox.lua')
if why then error(why) end
local memory = dofile('lua/core/memory.lua')
local json = dofile('lua/vendor/json.lua')
local inbox = dofile('lua/core/session_inbox.lua')
memory.setup()
local sid = memory.start_session('test','coordinator',{user_id='master'})
local ctx = {user_id='master',session_id=sid}
local now = math.floor(host.now())
local loop
local function reopen()
  loop = dofile('lua/core/selfloop.lua')
  loop.seam_override = function() return false,'seam_disabled' end
  loop.set_test_clock(function() return now end)
end
reopen()
local function sql(statement, params, write)
  local answer = (write and host.sql_exec or host.sql_query)(statement,json.encode(params or {}))
  if type(answer)=='string' then answer=json.decode(answer) end
  assert(not answer.error, answer.error)
  return answer
end
local function row(id) return sql('SELECT * FROM self_wakes WHERE id=?',{id})[1] end
local function subscribe(id, context, delivery)
  return loop.subscribe({event='build.done',failure_event='build.failed',progress_event='build.progress',
    id=id,timeout_seconds=10,max_seconds=25,delivery=delivery or 'inbox',reason='Watch build',prompt='Inspect receipt.'},context or ctx)
end
local function arm(id) return assert(subscribe(id).wake).id end
local function emit(step,id,t)
  return loop.publish('build.'..step,{id=id,secret='never copy payloads'},{now=now+t}).matched
end
local function tick(t)
  local result = loop.tick({now=now+t,boot='test',dispatch=function() error('unexpected dispatch') end})
  assert(result.dispatched==0 and result.unknown==0 and result.deferred==0,json.encode(result))
end
local function items(n)
  local rows=inbox.unread(sid,{loud=true})
  assert(#rows==n and #inbox.unread(sid)==n,json.encode(rows))
  return rows
end
local function delivered(id,n,needle)
  local item=items(n)[n]
  local wake=row(id)
  assert(wake.status=='delivered' and wake.attempts==0 and wake.due_at==nil)
  assert(item.source=='subscription:'..id and item.body:find(needle,1,true),json.encode(item))
  assert(item.body:find('Inspect receipt.',1,true) and not item.body:find('never copy',1,true))
  assert(loop.fired_count(sid)==0,'inbox settlement is not a model turn')
end
assert(subscribe('no',nil,'bad').error=='subscribe_invalid_delivery')
assert(subscribe('no',{session_id=sid,user_id='other'}).error=='selfloop_forbidden_session')
for _,child in ipairs({memory.start_session('test','subagent'),memory.start_session('test','chat',{parent_session_id=sid}),
    memory.start_session('test','remote')}) do
  assert(not subscribe('no',{session_id=child,user_id='master'}).ok)
end
local cancelled=arm('cancel')
assert(loop.cancel({id=cancelled},ctx).ok and emit('done','cancel',1)==0)
local first=arm('one')
assert(emit('done','two',1)==0 and emit('failed','one',2)==1 and emit('done','one',3)==0)
local fact=json.decode(row(first).event_json)
assert(fact.id=='one' and fact.topic=='build.failed' and fact.outcome=='failed')
delivered(first,1,row(first).event_json)

-- Abort AFTER post, at the retirement write. The item rolls back, the fact
-- stays pending, and a fresh scheduler consumes exactly that fact, not timeout.
local second=arm('two')
sql([[CREATE TEMP TRIGGER interrupt_post BEFORE UPDATE OF status ON self_wakes
  WHEN NEW.status='delivered' BEGIN SELECT RAISE(ABORT,'test interrupt'); END]],{},true)
assert(emit('done','two',2)==1 and row(second).status=='pending')
items(1)
sql('DROP TRIGGER interrupt_post',{},true)
reopen()
tick(20)
assert(json.decode(row(second).event_json).topic=='build.done')
delivered(second,2,row(second).event_json)
assert(emit('done','two',3)==0)

local deadline=arm('three')
assert(emit('progress','wrong',7)==0 and row(deadline).due_at==now+10)
assert(emit('progress','three',8)==0 and row(deadline).due_at==now+18)
assert(emit('progress','three',17)==0 and row(deadline).due_at==now+25)
tick(24)
items(2)
assert(emit('done','three',25)==0,'deadline wins at equality')
-- Interrupt a timeout too. A compact component plan must not claim the
-- pending inbox row, even when the post fails. Recover via the native tick.
local old = host.selfloop
local planned, unexpected = false, false
loop.seam_override = function() return true end
host.selfloop = function(args)
  if json.decode(args).op=='plan' then
    planned=true
    return {ok=true,result={due={{id=deadline,session_id=sid,owner='master'}}}}
  end
  unexpected=true
  error('only the plan may run')
end
sql([[CREATE TEMP TRIGGER interrupt_timeout BEFORE UPDATE OF status ON self_wakes
  WHEN NEW.status='delivered' BEGIN SELECT RAISE(ABORT,'test timeout interrupt'); END]],{},true)
tick(25)
host.selfloop=old
assert(planned and not unexpected and row(deadline).status=='pending')
items(2)
sql('DROP TRIGGER interrupt_timeout',{},true)
reopen()
tick(26)
tick(27)
delivered(deadline,3,'max_seconds')
assert(items(3)[3].body:find('Outcome unknown',1,true))
local silence=arm('four')
assert(not loop.claim_due(sid,'master',{now=now+10,boot='test'}))
delivered(silence,4,'timeout_seconds')

local held,withdrawn=arm('held'),arm('withdrawn')
assert(loop.pause(sid,'master','test',{now=now}).ok)
assert(emit('done','held',1)==1 and emit('done','withdrawn',2)==1)
assert(loop.cancel({id=withdrawn},ctx).ok)
tick(20)
items(4)
assert(loop.resume(sid,'master',{now=now+21}).resumed)
tick(21)
delivered(held,5,row(held).event_json)
local changed=arm('changed')
sql('UPDATE sessions SET user_id=? WHERE id=?',{'other',sid},true)
assert(emit('done','changed',1)==1 and row(changed).status=='cancelled')
sql('UPDATE sessions SET user_id=? WHERE id=?',{'master',sid},true)
tick(30)
items(5)
assert(loop.summary(sid).pending==0)

-- A valid prompt can exceed the inbox byte limit. A compact notice must retain
-- the outcome, not block the scheduler or deliver a partial instruction.
local function large(id)
  return assert(loop.subscribe({event='build.done',id=id,delivery='inbox',timeout_seconds=10,
    prompt=string.rep('x',8000)},ctx).wake).id
end
local function compact(id,n,needle)
  local item=items(n)[n]
  local wake=row(id)
  assert(wake.status=='delivered' and wake.attempts==0 and #wake.prompt==8000)
  assert(item.source=='subscription:'..id and #item.body<=inbox.NOTE_MAX_BYTES)
  assert(item.body:find(needle,1,true) and item.body:find(id,1,true) and item.body:find('omitted',1,true))
  assert(not item.body:find('xxxxxxxx',1,true))
end
local big=large('big')
assert(emit('done','big',1)==1)
compact(big,6,row(big).event_json)
local late=large('late')
assert(not loop.claim_due(sid,'master',{now=now+10,boot='test'}))
compact(late,7,'Outcome unknown')
local broad=large(nil)
local huge=string.rep('y',inbox.NOTE_MAX_BYTES)
assert(emit('done',huge,1)==1 and json.decode(row(broad).event_json).id==huge)
compact(broad,8,'matched')
assert(emit('done',huge,2)==0 and #items(8)==8)
local idle_at=host.now()+inbox.GATHER_S+1
assert(inbox.idle({now=idle_at}).scheduled==1 and inbox.idle({now=idle_at}).scheduled==0)
assert(loop.summary(sid).pending==1,'one idle wake for all eight items')
-- The console claims the batched wake, not the original subscription. The
-- component commits the claim but its compact wake omits the session and owner.
local claimed_id
loop.seam_override=function() return true end
host.selfloop=function(args)
  local request=json.decode(args)
  assert(request.op=='claim')
  local changed=sql([[UPDATE self_wakes SET status='dispatching',boot=?,attempts=attempts+1
    WHERE id=? AND status='pending']],{request.boot,request.id},true)
  assert(changed.changes==1)
  claimed_id=request.id
  return {ok=true,result={claimed={id=request.id,has_event=false,status='dispatching'}}}
end
local claimed=loop.claim_due(sid,'master',{now=idle_at,boot='console'})
host.selfloop=old
reopen()
assert(claimed_id and claimed and claimed.id==claimed_id,'expected a component claim')
assert(not loop.close_spent(claimed,idle_at),'console cancelled an unread subscription inbox')
assert(claimed.session_id==sid and claimed.owner=='master' and row(claimed.id).status=='dispatching')
assert(#items(8)==8 and not loop.claim_due(sid,'master',{now=idle_at,boot='other'}))
-- A competing turn really can consume the batch before the console runs.
sql("UPDATE session_inbox SET read_at=?,read_by='carried' WHERE session_id=? AND read_at IS NULL",{idle_at,sid},true)
assert(loop.close_spent(claimed,idle_at) and row(claimed.id).status=='cancelled')
print('inbox subscriptions ok: 8 durable facts, 1 idle wake, console claim and read race')
