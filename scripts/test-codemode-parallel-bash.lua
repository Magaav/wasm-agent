-- Real QuickJS and supervised Bash. The clock is a benchmark, not a flaky pass threshold:
-- measure overlap from the supervisor's own records, and check delivery and journal order too.
local json=dofile('lua/vendor/json.lua')
local memory=dofile('lua/core/memory.lua');memory.setup()
local tools=dofile('lua/core/tools.lua')
local codemode=dofile('lua/core/codemode.lua')
codemode.seam_override=function() return false end -- the component hands out one step at a time
local pending=dofile('lua/core/codemode_pending.lua')
local root=dofile('lua/core/paths.lua').data()..'/parallel-bash'
assert(host.write_file(root..'/one','first'))
assert(host.write_file(root..'/two','second'))
local sid=memory.start_session('','code mode concurrent reads',{user_id='master'})
memory.set_session_worktree(sid,root)
local ctx={session_id=sid,user_id='master'}
local catalog=tools.all('master',ctx,memory)
local execution=tools.discovery_execution(memory,ctx)
local ids,peak,events
ctx.emit=function(event)
 if event.type=='codemode_call' then events[#events+1]=event end
end
local function status(id)
 return tools.supervise(memory,{action='status',id=id,wait_ms=0},'master',ctx)
end
local function dispatch(name,args,raw)
 local result=tools.dispatch(memory,name,args,'master',ctx,raw)
 if name=='bash' and result.operation_id then
  ids[#ids+1]=result.operation_id
  local active=0
  for _,id in ipairs(ids) do
   local op=status(id)
   assert(op.operation_id==id,json.encode(op))
   if not op.settled then active=active+1 end
  end
  peak=math.max(peak,active)
 end
 return result
end
local function run(code)
 ids,peak,events={},0,{}
 local start=host.monotonic_ms()
 local result=codemode.run(memory,{code=code},'master',ctx,catalog,function()return catalog end,dispatch,execution)
 return result,host.monotonic_ms()-start
end
local function all(...)
 local commands={}
 for i,command in ipairs({...}) do commands[i]='tools.bash({command:'..json.encode(command)..'})' end
 return 'return await Promise.all(['..table.concat(commands,',')..'])'
end
assert(run(all('pwd')).ok) -- warm both the supervisor and sandbox before comparing
local delay='sleep 0.8'
local serial,serial_ms=run('return [await tools.bash({command:"sleep 0.8"}),await tools.bash({command:"sleep 0.8"})]')
assert(serial.ok and #ids==2 and peak==1,json.encode(serial):sub(1,500))
local pair,pair_ms=run(all(delay,delay))
print(('sleep 0.8 x2: sequential %.0f ms, Promise.all %.0f ms; peak %d'):format(serial_ms,pair_ms,peak))
assert(pair.ok and #ids==2 and peak==2,'Promise.all did not overlap the operations')
assert(#pair.calls==2 and #pair.attempts==2 and #pair.unexecuted==0)
local values=json.decode(pair.value)
for i,id in ipairs(ids) do
 local call,attempt=pair.calls[i],pair.attempts[i]
 assert(call.id==attempt.id and attempt.admitted and call.ok and call.read_only and call.evidence.sha256)
 assert(values[i].operation_id==id and values[i].code==0)
 assert(pending.retained(id,ctx.pending_scope).code==0)
end
assert(#events==4 and events[2].state=='running' and events[3].id==events[1].id)
-- Both the outer attempts and the admitted tool spans open/close once per call.
local spans={}
local read=dofile('lua/core/telemetry.lua').events(sid,0,1000)
for _,row in ipairs(read.events or read) do
 if row.kind=='codemode_call' or row.kind=='tool' then
  local key=row.kind..':'..row.phase
  spans[key]=(spans[key] or 0)+1
 end
end
for _,key in ipairs({'codemode_call:start','codemode_call:end','tool:start','tool:end'}) do
 assert(spans[key]==5,json.encode(spans))
end
-- Five ready calls split at the cap; even on a slow node live events expose the exact boundary.
local bounded=run(all('sleep 0.2','sleep 0.2','sleep 0.2','sleep 0.2','sleep 0.2'))
assert(bounded.ok and #ids==5 and peak<=4 and #events==10)
assert(events[4].state=='running' and events[5].state~='running' and events[9].state=='running')
local mixed=run(all('sleep 0.3','cat two','cat one','pwd','cat one'))
assert(mixed.ok and #ids==5 and #mixed.calls==5 and #mixed.attempts==5)
local answers=json.decode(mixed.value)
assert(answers[2].stdout=='second' and answers[3].stdout=='first' and answers[5].stdout=='first')
assert(answers[4].stdout:find('parallel-bash',1,true),'lost workspace binding')
for i,id in ipairs(ids) do assert(answers[i].operation_id==id and mixed.calls[i].id==mixed.attempts[i].id) end
local effects=run(all('sleep 0.2','sleep 0.2; echo A >> marker','echo B >> marker','cat marker'))
assert(effects.ok and #ids==4 and peak==1,'an effect overlapped a predecessor')
assert(json.decode(effects.value)[4].stdout=='A\nB\n' and host.read_file(root..'/marker')=='A\nB\n')
-- Standard local execution options don't turn file reads into barriers. Explicit wait_s
-- still owns its timing, and an input subcommand must never join the read wave.
local local_reads=run('const cwd='..json.encode(root)..[=[;return await Promise.all([
 tools.bash({cwd,command:"sed -n '1,2p' one",timeout_seconds:15}),
 tools.bash({cwd,command:'tail -n 1 two',nothrow:true})]);]=])
assert(local_reads.ok and events[2].state=='running' and #ids==2,'workspace reads did not overlap')
local lines=json.decode(local_reads.value)
assert(lines[1].stdout:match('^first') and lines[2].stdout=='second','lost workspace or result order')
local explicit=run([[return await Promise.all([tools.bash({command:'cat one',wait_s:10}),tools.bash({command:'cat two'})]);]])
assert(explicit.ok and events[2].state~='running','explicit waits must stay serial')
local subcommand=run(all('cat one','echo $(cat two)'))
assert(subcommand.ok and events[2].state~='running','command substitution must stay serial')

-- Even an otherwise readable compound or a call a hook could rewrite stays serial.
local compound=run(all('sleep 0.2','echo hi; cat one'))
assert(compound.ok and events[2].state~='running')
local hooks=dofile('lua/core/hooks.lua')
local hook=assert(hooks.register('PreToolUse',function() return {} end,{matcher='bash'}))
local hooked=run(all('sleep 0.2','cat two'))
hooks.unregister(hook)
assert(hooked.ok and #ids==2 and events[2].state~='running')
-- A failure cannot cause an already admitted sibling to vanish or a later effect to run.
local failed=run(all('cat absent','sleep 0.2','echo replay > forbidden'))
assert(not failed.ok and #ids==2 and #failed.calls==2 and #failed.attempts==2,json.encode(failed):sub(1,600))
assert(not failed.calls[1].ok and failed.calls[2].ok and not host.read_file(root..'/forbidden'))
ctx.steering_admit=function() return #ids==0 end
local steered=run(all('sleep 0.2','cat one'))
ctx.steering_admit=nil
assert(not steered.ok and #ids==1 and #steered.unexecuted==1 and #steered.calls==1)
-- Stop between admissions. The two started foreground operations are both owned and
-- cancelled through the supervisor, and the third is never started.
local cancelled=host.run_cancelled
host.run_cancelled=function() return json.encode({cancelled=#ids>=2}) end
local stopped=run(all('sleep 10','sleep 10','sleep 10'))
host.run_cancelled=cancelled
assert(not stopped.ok and #ids==2 and #stopped.calls==2 and #stopped.unexecuted==1,json.encode(stopped):sub(1,600))
local index=pending.open(ctx.pending_scope)
for _,id in ipairs(ids) do
 assert(index.ops[id].state=='cancelled' and not index.ops[id].detached and status(id).settled)
end
print('ok codemode-parallel-bash')
