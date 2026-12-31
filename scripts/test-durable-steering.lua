local json=dofile('lua/vendor/json.lua')
local getenv=host.getenv
host.getenv=function(k)
  if k=='WASM_AGENT_LLM_API_KEY' then return 'fixture' end
  if k=='WASM_AGENT_PROVIDER' then return 'opencode-go' end
  if k=='WASM_AGENT_LLM_MODEL' then return 'deepseek-v4.1-flash' end
  if k=='WASM_AGENT_PI_MODELS_STORE' then return 'missing' end
  return getenv(k)
end
local memory=dofile('lua/core/memory.lua');memory.setup()
local steering=dofile('lua/core/steering.lua')
local provider=dofile('lua/core/provider.lua')
local original=dofile
local tools=dofile('lua/core/tools.lua')
dofile=function(p)
  if p=='lua/core/provider.lua' then return provider end
  if p=='lua/core/tools.lua' then return tools end
  return original(p)
end
local agent=original('lua/core/agent.lua');dofile=original
local sid=memory.start_session('','steering',{user_id='owner'})
local ctx={user_id='owner',session_id='coordinator'}
local bot=agent.new(sid,function() end,'master','owner','')
local calls,dispatches=0,0
local dispatch=tools.dispatch
tools.dispatch=function(...) dispatches=dispatches+1;return dispatch(...) end
local function run(id,code)
  return {id=id,type='function',['function']={name='run',arguments=json.encode({code=code})}}
end
local root=dofile('lua/core/paths.lua').data()..'/steering/'
local probe=root..'probe.txt'
local stale=root..'stale-probe.txt'
local forbidden=root..'NEVER-WRITTEN.txt'
assert(host.write_file(probe,'steering read'))
local read_code='return await tools.read({path:'..json.encode(probe)..'})'
local function write_code(path,text)
  return 'return await tools.write('..json.encode({path=path,content=text})..')'
end
local receipt
provider.complete_with=function(_,messages)
  calls=calls+1
  if calls==1 then
    receipt=steering.control({session_id=sid,text='Use the corrected requirement',idempotency_key='one'},ctx)
    assert(receipt.state=='queued',json.encode(receipt))
    return {content='',tool_calls={run('stale',write_code(stale,'SHOULD-NOT-RUN'))},usage={prompt_tokens=10,completion_tokens=10,total_tokens=20}}
  end
  assert(messages[#messages].content=='Use the corrected requirement','next call sees exact steering')
  return {content='corrected',tool_calls={},usage={prompt_tokens=10,completion_tokens=10,total_tokens=20}}
end
assert(bot:run('original')=='corrected' and calls==2 and dispatches==0 and host.path_kind(stale)=='missing','stale effect fenced')
local status=steering.control({action='steering_status',session_id=sid},ctx)
assert(status.receipts[1].state=='read' and status.target.state=='settled','durable receipt settled')
local again=steering.control({session_id=sid,text='Use the corrected requirement',idempotency_key='one'},ctx)
assert(again.deduplicated and again.id==receipt.id,'retry returns original receipt')
local closed=steering.control({session_id=sid,text='Use the corrected requirement',idempotency_key='one'},ctx,receipt.run_id,true)
assert(closed.deduplicated and closed.id==receipt.id,'settled child retry returns accepted receipt')
assert(steering.control({session_id=sid,text='fresh',idempotency_key='closed-new'},ctx,receipt.run_id,true).error=='no_active_steering_target')
assert(steering.control({session_id=sid,text='different',idempotency_key='one'},ctx).error=='idempotency_conflict')
assert(steering.control({session_id=sid,text='new',idempotency_key='two'},ctx).error=='no_active_steering_target')
assert(steering.control({session_id=sid,text='race',idempotency_key='race'},ctx,receipt.run_id).error=='no_active_steering_target','settlement race refuses stale trusted child target')
assert(steering.control({session_id=sid,text='new',idempotency_key='two'},{user_id='other'}).error=='forbidden_steering_session')
local found=0
for _,r in ipairs(memory.session_messages(sid)) do if r.id==receipt.id then
  found=found+1;assert(r.trace[1].kind=='steering' and r.trace[1].state=='read' and r.trace[1].run_id==receipt.run_id,'durable steering display identity')
end end
assert(found==1,'atomic consumption appends once')
steering.begin('owner',sid,'second')
assert(steering.control({session_id=sid,text='x',idempotency_key='stale',run_id='old'},ctx).error=='steering_target_changed')
local pending=steering.control({session_id=sid,text='next',idempotency_key='second'},ctx)
assert(not steering.admit('owner',sid,'second'),'queued message fences admission')
local view=steering.view(sid);assert(view[1].id==pending.id and view[1].state=='queued' and view[1].text==nil,'existing session read exposes bounded queued steering identity without duplicating text or consumption')
assert(#steering.consume('owner',sid,'second')==1 and #steering.consume('owner',sid,'second')==0)
assert(steering.admit('owner',sid,'second'),'consumed inbox permits new plan')
steering.control({session_id=sid,text='interrupted',idempotency_key='third'},ctx)
host.sql_exec("UPDATE steering_runs SET boot='old-boot' WHERE session_id=?",json.encode({sid}))
status=steering.control({action='steering_status',session_id=sid},ctx)
assert(status.target.state=='unknown' and status.receipts[#status.receipts].state=='deferred','restart does not replay')
-- A run can contain arbitrary effects: before admission even a read-only script has to be
-- fenced. Once admitted, queue steering BEFORE the nested read and prove it still runs once.
local function check_read(before_run)
  local sid2=memory.start_session('','steering-read',{user_id='owner'})
  local bot2=agent.new(sid2,function() end,'master','owner','')
  local calls2,read_dispatches=0,0
  local dispatch2=tools.dispatch
  local function queue()
    local receipt2=steering.control({session_id=sid2,text='Use the corrected requirement',idempotency_key='read-one'},ctx)
    assert(receipt2.state=='queued',json.encode(receipt2))
  end
  tools.dispatch=function(memory_,name,args,role,context,...)
    if name=='run' and not before_run then queue() end
    if name=='read' and context.codemode_nested then read_dispatches=read_dispatches+1 end
    return dispatch2(memory_,name,args,role,context,...)
  end
  provider.complete_with=function(_,messages)
    calls2=calls2+1
    if calls2==1 then
      if before_run then queue() end
      return {content='',tool_calls={run('stale-read',read_code)},usage={prompt_tokens=10,completion_tokens=10,total_tokens=20}}
    end
    assert(messages[#messages].content=='Use the corrected requirement','the read case must still see the exact steering')
    local tool=messages[#messages-1]
    assert(tool.role=='tool' and tool.tool_call_id=='stale-read','received the run result')
    if before_run then
      local result=json.decode(tool.content)
      assert(result.error=='superseded_by_steering' and result.executed==false,'an unadmitted script is fenced')
    else
      assert(tool.content:find('steering read',1,true),'the admitted read reached the provider: '..tool.content)
    end
    return {content='corrected',tool_calls={},usage={prompt_tokens=10,completion_tokens=10,total_tokens=20}}
  end
  assert(bot2:run('original')=='corrected' and calls2==2,'one steering correction without reissuing the read')
  tools.dispatch=dispatch2
  assert(read_dispatches==(before_run and 0 or 1),'unexpected nested read count: '..read_dispatches)
end
check_read(true)
check_read(false)

-- The internal parallel launcher must fence both effects before dispatch.
dispatches=0
local batch=tools.start_parallel_bash({
 {id='a',['function']={name='bash',arguments='{"command":"echo SHOULD-NOT-RUN"}'}},
 {id='b',['function']={name='bash',arguments='{"command":"echo SHOULD-NOT-RUN"}'}}
},memory,'master',{steering_admit=function() return false end})
assert(batch.a.result.error=='superseded_by_steering' and batch.b.result.error=='superseded_by_steering','parallel dispatch fenced')
assert(dispatches==0,'no stale side effects')
-- The fence is for effects. A read has nothing steering could undo, and fencing one costs a whole
-- model round: a steering message that arrived during a batch of reads voided the batch, reads
-- included, and they were re-issued verbatim one round later.
assert(tools.has_effect('bash') and tools.has_effect('write') and tools.has_effect('edit') and
  tools.has_effect('subagent') and tools.has_effect('client'),'an effect must keep the fence')
assert(not tools.has_effect('read') and not tools.has_effect('grep') and not tools.has_effect('ls') and
  not tools.has_effect('graph') and not tools.has_effect('recall') and not tools.has_effect('session'),
  'a read must not be fenced by steering')
-- A retired batch name is a refusal, not an effect: fencing it would cost a model round for a sentence.
assert(not tools.has_effect('read_many') and not tools.has_effect('write_many') and not tools.has_effect('edit_many'),
  'a retired name is refused without a steering fence')
assert(tools.has_effect('some-plugin-tool-this-file-never-heard-of'),'an unknown tool must default to effectful')
assert(tools.has_effect(nil),'a nameless call must default to effectful')
-- Queue steering DURING an admitted read: the next effect in that batch must be a typed cancellation.
local sid3=memory.start_session('','steering-midbatch',{user_id='owner'})
local events3={};local bot3=agent.new(sid3,function(e) events3[#events3+1]=e end,'master','owner','')
local rounds3=0
provider.complete_with=function(_,messages)
  rounds3=rounds3+1
  if rounds3==1 then return {content='',tool_calls={
    run('read-before-fence',read_code),
    run('write-after-fence',write_code(forbidden,'forbidden'))
  },usage={prompt_tokens=10,completion_tokens=1}} end
  local tool=messages[#messages-1]
  assert(tool.role=='tool' and tool.tool_call_id=='write-after-fence' and
    json.decode(tool.content).error=='superseded_by_steering','the provider sees the cancelled write block')
  assert(messages[#messages].content=='Stop stale write','mid-batch steering delivered')
  return {content='corrected',tool_calls={},usage={prompt_tokens=10,completion_tokens=1}}
end
local saved_dispatch=tools.dispatch
local reads,writes=0,0
tools.dispatch=function(memory_,name,args,role,context,...)
  if name=='write' then writes=writes+1 end
  local value=saved_dispatch(memory_,name,args,role,context,...)
  if name=='read' and context.codemode_nested and value.content=='steering read' then
    reads=reads+1
    steering.control({session_id=sid3,text='Stop stale write',idempotency_key='midbatch'},ctx)
  end
  return value
end
assert(bot3:run('original')=='corrected' and rounds3==2);tools.dispatch=saved_dispatch
assert(reads==1 and writes==0 and host.path_kind(forbidden)=='missing','read completed once and stale write never dispatched')
local fenced_event
for _,event in ipairs(events3) do if event.type=='tool_result' and event.name=='run' then fenced_event=event end end
assert(fenced_event and fenced_event.cancelled==true and fenced_event.failed==false and fenced_event.result.executed==false,'typed neutral cancelled event')
local totals=dofile('lua/core/telemetry.lua').snapshot(sid3)
assert(totals.tool_cancelled==1 and totals.tool_failures==0,'actual loop cancellation separated from failure totals')
-- A steered turn is a turn: an attached picture must reach the transcript exactly as a normal
-- turn's picture does, through the same content-addressed attachment store. Reusing the message id
-- that the receipt already returns is the idempotency fence; the bytes are not copied into the inbox.
local sid4=memory.start_session('','steering-image',{user_id='owner'})
steering.begin('owner',sid4,'image-run')
local png='data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFAAH/q842iQAAAABJRU5ErkJggg=='
local image_receipt=steering.control({session_id=sid4,text='what is in this picture?',
  images={{name='steer.png',mime='image/png',data=png}},idempotency_key='image-one'},ctx)
assert(image_receipt.state=='queued' and image_receipt.images~=nil,'image steering accepted')
local stored=dofile('lua/vendor/json.lua').decode(image_receipt.images)
assert(#stored==1 and stored[1].mime=='image/png' and stored[1].sha256 and stored[1].name=='steer.png','receipt carries the attachment reference')
local same=steering.control({session_id=sid4,text='what is in this picture?',
  images={{name='steer.png',mime='image/png',data=png}},idempotency_key='image-one'},ctx)
assert(same.deduplicated and same.id==image_receipt.id,'retry with the same picture is one steering receipt')
assert(steering.control({session_id=sid4,text='what is in this picture?',
  images={{name='other.png',mime='image/png',data='data:image/png;base64,AAAA'}},idempotency_key='image-one'},ctx).error=='idempotency_conflict','a different picture under the same key is refused')
assert(steering.control({session_id=sid4,text='bad',
  images={{name='bad.svg',mime='image/svg+xml',data='data:image/svg+xml;base64,AAAA'}},idempotency_key='image-bad'},ctx).error:match('^unsupported_image_type'),'the steering intake uses the same accepted image types as chat')
steering.consume('owner',sid4,'image-run')
local consumed=0
for _,row in ipairs(memory.session_messages(sid4)) do if row.id==image_receipt.id then
  consumed=consumed+1
  assert(row.content=='what is in this picture?' and #row.images==1,'steering turn is stored once with its text')
  assert(row.images[1].sha256==stored[1].sha256 and row.images[1].mime=='image/png','the exact attachment reference reaches the run')
  local loaded=memory.load_image(row.images[1])
  assert(loaded.b64==png:match('base64,(.*)$') and not loaded.missing,'the stored bytes resolve like a normal turn image')
  end
end
assert(consumed==1,'image steering appends exactly once')
print('durable steering ok')
