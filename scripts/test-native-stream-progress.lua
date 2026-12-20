-- Native Codex Responses: a busy connection is not proof of a usable tool call.
-- No live provider, credentials, wall-clock wait, or tool dispatch.
local guard = dofile('scripts/lib/scratch-home.lua').guard('test-native-stream-progress.lua')
assert(not guard, guard)
local json = dofile('lua/vendor/json.lua')
local wire = dofile('lua/core/subscription_wire.lua')
local checks = 0
local function check(ok, why) assert(ok, why); checks = checks + 1 end
local function call(i)
  return {type='response.output_item.added',output_index=i,
    item={type='function_call',name='run',id='fc_'..i,call_id='test-'..i}}
end
local function fragment(i, text)
  return {type='response.function_call_arguments.delta',output_index=i,delta=text}
end
local function feed(s, e) s.event('',json.encode(e)) end
local pad = string.rep(' ',8191)..'\n'
local s = wire.session({})
feed(s,call(0)); feed(s,call(1))
feed(s,fragment(0,pad)); feed(s,fragment(1,pad))
feed(s,fragment(0,'text'..pad)); feed(s,fragment(1,'text'))
feed(s,fragment(0,pad:sub(2)))
local ok, err = pcall(feed,s,fragment(0,'\t'))
check(not ok and tostring(err):find('subscription_argument_padding:',1,true), 'per-item padding across chunks')
local safe, discarded, _, parser = s.recovery()
check(safe and parser.padding_bytes==16384 and discarded.tools_executed==0, 'classified at the bound')
local healthy=wire.session({})
feed(healthy,call(0))
for i=1,10 do feed(healthy,fragment(0,string.rep('x',8192)..' ')) end
feed(healthy,{type='response.output_item.added',output_index=1,item={type='message',phase='final_answer'}})
feed(healthy,{type='response.output_text.delta',output_index=1,delta=pad..pad..pad})
check(healthy.can_yield(), 'large nonblank arguments and answer whitespace are not runaway arguments')

local real_getenv, retries, now, cancelled = host.getenv, 1, 0, false
host.getenv=function(key)
  if key=='WASM_AGENT_SUBSCRIPTION_TRANSPORT_RETRIES' then return tostring(retries) end
  return real_getenv(key)
end
host.monotonic_ms=function() return now end
host.sleep=function(ms) now=now+ms end
host.run_cancelled=function() return json.encode({cancelled=cancelled}) end
host.http=function() error('unexpected HTTP') end
wire.credential_provider=function() return {access='fixture',account_id='test'} end
local function exercise(mode, opts)
  local attempts, first, events = 0, nil, {}
  now, cancelled = 0, false
  opts=opts or {}; opts.timeout_seconds=opts.timeout_seconds or 120
  host.stream=function(raw) events[#events+1]=json.decode(raw) end
  host.http_sse=function(_,_,_,body,line)
    attempts=attempts+1
    first=first or body
    check(body==first,'only the original inference input is retried')
    local function send(e) line('data: '..json.encode(e)); line('') end
    if mode=='recover' and attempts==2 then
      send({type='response.output_item.done',output_index=0,item={type='message',id='answer',
        phase='final_answer',content={{type='output_text',text='ok'}}}})
      send({type='response.completed',response={status='completed'}})
      return '{"status":200,"termination":"callback_stopped"}'
    end
    if mode=='finishing' then
      send({type='response.output_item.done',output_index=0,item={type='message',id='answer',
        phase='final_answer',content={{type='output_text',text='ok'}}}})
      now=30000
      line('data: {"type":"response.completed","response":{"status":"completed"}}')
      line(': comment before the delimiter'); line('')
      return '{"status":200,"termination":"callback_stopped"}'
    end
    if mode=='unsafe' then send({type='unknown.effect'}) end
    send(call(0)); send(fragment(0,'{"code":"partial'))
    if mode=='quiet' or mode=='patient' then
      now=29999; line(': still waiting')
      now=30000; line(': still waiting')
      if mode=='patient' then
        now=90000; line(': still waiting')
        send({type='response.output_item.done',output_index=0,item={type='function_call',
          id='fc_0',call_id='test-0',name='run',arguments='{"code":"completed"}'}})
        send({type='response.completed',response={status='completed'}})
        return '{"status":200,"termination":"callback_stopped"}'
      end
      error('heartbeat should have yielded')
    end
    send(fragment(0,pad))
    if mode=='cancel' then cancelled=true end
    send(fragment(0,pad))
    error('padding should have stopped this attempt')
  end
  local success,result=pcall(wire.complete,'gpt-6.3-astra',{{role='user',content='fixture'}},nil,true,opts)
  return success,result,attempts,events
end
local success,result,n,events=exercise('recover')
check(success and result.content=='ok' and #result.tool_calls==0 and n==2, 'clean regeneration without a steer')
check(events[1].type=='decision' and events[#events].state=='recovered','recovery is reported')
success,result,n=exercise('repeat')
check(not success and n==2 and tostring(result):find('subscription_retry_exhausted:',1,true), 'finite retry budget')
success,result,n=exercise('unsafe',{steering_boundary=function() error('unsafe stream cannot replan') end})
check(not success and n==1 and tostring(result):find('subscription_retry_suppressed:',1,true), 'unsafe stream not replayed')
success,result,n=exercise('cancel')
check(not success and n==1 and result=='run_cancelled','cancellation wins')
retries=0
success,result,n=exercise('repeat')
check(not success and n==1 and tostring(result):find('subscription_argument_padding:',1,true), 'retry switch respected')
local boundary={}
success,result,n=exercise('quiet',{steering_boundary=function() return boundary end})
check(not success and result==boundary and n==1 and now==30000, 'heartbeats do not starve pending steering')
success,result,n=exercise('patient',{steering_boundary=function() return nil end})
check(success and n==1 and #result.tool_calls==1,'without steering a slow valid decision can finish')
success,result,n=exercise('finishing',{steering_boundary=function() return boundary end})
check(success and n==1 and result.content=='ok','a framed terminal wins over a simultaneous steer')
print('native stream progress ok ('..checks..' checks)')
