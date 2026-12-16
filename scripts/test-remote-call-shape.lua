-- Model-free contracts for the call shapes weaker models get wrong: remote mis-nesting, the
-- tool_call wrapper, truncated argument JSON, and the commentary preamble. Evidence: a DeepSeek
-- session where 49 of 114 routed calls failed on shape alone (38 mis-nested remote, 6 truncated
-- JSON, 5 non-object arguments). No network, no paid model call.
local json=dofile('lua/vendor/json.lua')
local real_getenv=host.getenv
local overrides={WASM_AGENT_PROVIDER='opencode-go',WASM_AGENT_LLM_API_KEY='fixture-key',
  WASM_AGENT_LLM_MODEL='deepseek-v4.1-flash',WASM_AGENT_PI_MODELS_STORE='missing-test-store',
  WASM_AGENT_CONTEXT_BUDGET='0',WASM_AGENT_MAX_TOOL_ROUNDS='3',WASM_AGENT_ENVELOPE_MODE='full',
  }
-- The row names its surface: codemode for the cases below (the declared tool surface the guideline
-- was written against), and nil - the node's default, CodeAct - for the variant in section 7. A pin
-- that covered the whole file left the default surface untested (review of 18/11, item 3).
local raw_surface='codemode'
host.getenv=function(k) if k=='WASM_AGENT_RAW_CODE' then return nil end if overrides[k]~=nil then return overrides[k] or nil end return real_getenv(k) end
host.http=function() error('network forbidden in this fixture') end
host.http_stream=host.http
local memory=dofile('lua/core/memory.lua');memory.setup()
local tools=dofile('lua/core/tools.lua')
local routed=dofile('lua/core/routed_calls.lua')
local contract=dofile('lua/core/json_contract.lua')
local agent=dofile('lua/core/agent.lua')
local nodes=dofile('lua/core/nodes.lua')
local checks=0;local function check(v,why)assert(v,why);checks=checks+1 end
local me=nodes.node_name()
local root=dofile('lua/core/paths.lua').data()..'/remote-shape/'
local file=root..'note.txt';assert(host.write_file(file,'remote-ok\n'))
local sid=memory.start_session('','remote shape',{user_id='master'})
local ctx={session_id=sid,user_id='master'}
local function call(name,args,raw)ctx.tool_arguments_json=raw;local r=tools.dispatch(memory,name,args,'master',ctx);ctx.tool_arguments_json=nil;return r end

-- 1. The remote surface: flat, nested (legacy) and the evidence's mis-nested shape.
local remote_schema
for _,s in ipairs(tools.all('master'))do if s['function'].name=='remote' then remote_schema=s['function'] end end
check(remote_schema.parameters.properties.command and remote_schema.parameters.properties.path,'remote schema advertises capability params at the top level')
check(remote_schema.description:find('flat',1,true),'remote description shows the flat form')
local a=assert(tools.remote_arguments({node='n1',capability='bash',command='ls'}))
check(a.node=='n1' and a.capability=='bash' and a.args.command=='ls' and not a.hoisted,'flat form')
a=assert(tools.remote_arguments({node='n1',capability='bash',args={command='ls'}}))
check(a.args.command=='ls' and not a.hoisted,'legacy nested form unchanged')
a=assert(tools.remote_arguments({args={command='select a, b from t',capability='bash',node='openclaw'}},{}))
check(a.node=='openclaw' and a.capability=='bash' and a.args.command=='select a, b from t' and a.args.node==nil and a.args.capability==nil,'evidence mis-nesting hoisted')
check(a.hoisted and #a.hoisted==2,'hoist is reported')
a=assert(tools.remote_arguments({node='n1',args={args={command='ls'},capability='bash'}},{}))
check(a.capability=='bash' and a.args.command=='ls','emptied args.args collapses one level')
a=assert(tools.remote_arguments({node='n1',capability='bash',args='{"command":"ls"}'}))
check(a.args.command=='ls','args sent as a JSON string is parsed')

-- 2. Never guess: ambiguity and conflicts refuse, with the reason.
local _,r=tools.remote_arguments({capability='bash',args={node='a',args={node='b',command='ls'}}},{})
check(r and r.error=='remote_node_ambiguous' and #r.found_in==2,'node found in two places refuses')
local catalog={{type='function',['function']={name='probe',parameters={type='object',properties={node={type='string'}}}}}}
_,r=tools.remote_arguments({capability='probe',args={node='x'}},catalog)
check(r and r.error=='remote_node_ambiguous' and r.found_in=='args','key the capability owns is never hoisted')
_,r=tools.remote_arguments({capability='bash',args={node='x'}},function() error('catalog down') end)
check(r and r.error=='remote_node_ambiguous','unreadable catalogue cannot prove the hoist safe')
_,r=tools.remote_arguments({node='n1',capability='bash',command='ls',args={command='rm -rf /'}})
check(r and r.error=='remote_argument_conflict' and r.key=='command','conflicting duplicate refuses')
check(not json.encode(r):find('rm -rf',1,true),'refusal does not echo the payload')

-- 3. Errors that teach.
r=call('remote',{args={command='ls'}})
check(r.error=='remote_node_required','precise missing-node error, not unknown_node:nil')
check(r.received.top_level_keys[1]=='args' and r.received.args_keys[1]=='command','received keys named, not values')
check(r.example:find('"node"',1,true) and r.note:find('top level',1,true),'minimal correct example given')
local listed=false;for _,n in ipairs(r.online_nodes)do if n==me then listed=true end end
check(listed,'online nodes listed')
r=call('remote',{node='no-such-node',capability='bash',command='true'})
check(r.error=='unknown_node:no-such-node' and type(r.online_nodes)=='table' and r.note,'unknown node keeps its code and lists the online nodes')
r=call('remote',{node=me})
check(r.error=='remote_capability_required','missing capability named')

-- 4. End to end through tool_call, with the evidence's exact mis-nested shape (local node).
-- A mis-nested call whose capability declares its OWN `node` is now REFUSED AS AMBIGUOUS instead of being
-- guessed at: `read`/`grep`/`write`/`edit`/`ls` took a `node` argument of their own (mission
-- tool-args-honest-and-same-on-peers, item 7), so `{args:{node,capability,path}}` can mean the remote node or
-- the file tool's node, and the refusal names both readings and where to put the remote one. The hoist itself
-- is unchanged for a capability that has no `node` of its own - the case below, and the one the evidence in
-- this file's header came from.
local raw='{"arguments":{"args":{"path":'..json.encode(file)..',"capability":"read","node":'..json.encode(me)..'}},"name":"remote"}'
r=call('tool_call',json.decode(raw),raw)
check(r.error=='remote_node_ambiguous','a mis-nested call whose capability has its own node is refused as ambiguous: '..json.encode(r):sub(1,240))
check(type(r.note)=='string' and r.note:find('put the remote',1,true),'and the refusal says where to put it: '..tostring(r.note))
raw='{"arguments":{"args":{"capability":"bash","node":'..json.encode(me)..',"command":"printf hoisted"}},"name":"remote"}'
r=call('tool_call',json.decode(raw),raw)
check(json.encode(r):find('hoisted',1,true)~=nil,'a mis-nested call with no ambiguity still hoists and runs: '..json.encode(r):sub(1,240))
check(type(r.normalized)=='string' and r.normalized:find('node from args',1,true),'the repair is reported to the model')
raw='{"name":"remote","arguments":{"node":'..json.encode(me)..',"capability":"read","path":'..json.encode(file)..'}}'
r=call('tool_call',json.decode(raw),raw)
check(r.content=='remote-ok\n' and r.normalized==nil,'flat remote through tool_call, nothing to report')

-- 5. tool_call wrapper normalization.
local readargs=json.encode({path=file})
r=call('tool_call',{name='read',arguments=readargs})
check(r.content=='remote-ok\n' and r.normalized:find('JSON string',1,true),'arguments as a JSON string parsed')
r=call('tool_call',{name='read',path=file})
check(r.content=='remote-ok\n' and r.normalized:find('moved path',1,true),'params beside name moved into arguments')
r=call('tool_call',{name='remote',arguments={capability='read',path=file},node=me})
check(r.content=='remote-ok\n','remote node beside name merged')
r=call('tool_call',{arguments={name='read',arguments={path=file}}})
check(r.content=='remote-ok\n' and r.normalized:find('unwrapped',1,true),'doubled wrapper unwrapped')
r=call('tool_call',{name='tool_call',arguments={name='read',arguments={path=file}}})
check(r.content=='remote-ok\n','tool_call wrapping tool_call unwrapped')
r=call('tool_call',{name='read',arguments={path=file},path='/other'})
check(r.error=='tool_call_arguments_ambiguous' and r.key=='path','same key in both places with different values refuses')
r=call('tool_call',{name='read',arguments='not json'})
check(r.error=='tool_arguments_object_required' and r.received.arguments.type=='string' and r.example,'non-object string: type named, example given')
r=call('tool_call',{name='read',arguments='[1,2]'})
check(r.error=='tool_arguments_object_required','JSON array string is not an object')
r=call('tool_call',{name='read',arguments={1,2}})
check(r.error=='tool_arguments_object_required' and r.received.arguments.type=='array' and r.problem:find('array',1,true),'array arguments named')
r=call('tool_call',{arguments={path=file}})
check(r.error=='tool_arguments_object_required' and r.problem:find('name',1,true),'missing name named')
check(routed.normalize({name='read',arguments={path='x'}}).arguments.path=='x','canonical call passes through untouched')
r=call('tool_call',{name='read',arguments={},calls={}})
check(r.error=='tool_call_forms_are_exclusive','batch forms are not normalized')

-- 6. Truncated JSON: balanced closers only, schema-validated.
check(contract.close_truncated('{"command":"ls"')=='{"command":"ls"}','one missing closer')
check(select(2,contract.close_truncated('{"a":{"b":[1,2'))==']}}','closers in nesting order')
for _,bad in ipairs({'{"command":"ls','{"a":1,','{"a":','{"a":{','{"a":[}','{"a":1}','{broken json'})do
  check(not contract.close_truncated(bad),'refused: '..bad)
end
local list=tools.all('master')
local args,err,completed,note=agent.parse_tool_arguments('tool_call','{"name":"remote","arguments":{"node":"n1","capability":"bash","command":"ls"}',list,'master')
check(args and args.arguments.command=='ls' and completed:sub(-2)=='}}' and note:find('}',1,true),'truncated tool_call repaired when target schema validates')
args,err=agent.parse_tool_arguments('tool_call','{"name":"no_such_tool","arguments":{"x":1}',list,'master')
check(not args and err.error=='invalid_tool_arguments_json','unknown target: no repair')
args,err=agent.parse_tool_arguments('tool_call','{"name":"remote","arguments":{"command":"ls"}',list,'master')
check(not args and err.error=='invalid_tool_arguments_json','repaired object failing the target schema is refused')
args=agent.parse_tool_arguments('read','{"path":"x"',list,'master')
check(args and args.path=='x','direct tool repaired')
args,err=agent.parse_tool_arguments('read','{"path":7',list,'master')
check(not args,'schema mismatch after completion refused')
args,err=agent.parse_tool_arguments('tool_call','{"name":"remote","arguments":{"node":"n1"',list,'master')
check(not args and err.unclosed_braces==2 and err.example:find('"arguments"',1,true) and err.problem,'teaching refusal: problem, unclosed count, example')
overrides.WASM_AGENT_ARGUMENT_REPAIR='0'
args=agent.parse_tool_arguments('read','{"path":"x"',list,'master')
check(not args,'knob disables the repair');overrides.WASM_AGENT_ARGUMENT_REPAIR=nil

-- 7. Prompt: the preamble rule and the flat remote hint are present.
local full=agent.system_prompt('master',nil,nil,list,'full')
check(full:find(agent.PREAMBLE_GUIDELINE,1,true),'preamble guideline in the full prompt')
local progressive=agent.system_prompt('master',nil,nil,tools.envelope('master',ctx),'progressive')
check(progressive:find(agent.PREAMBLE_GUIDELINE,1,true),'preamble guideline in the progressive prompt')
-- REMOVED with the codemode surface (Victor 21/11): this row asserted the `tool_call(name="remote", ...)`
-- EXAMPLE, which lived in the codemode progressive tools section. The one path's progressive section is the
-- run-tool one, and it does not name `tools.remote` at all - the same gap the native node had at base, now
-- the only path. Adding that sentence is a prompt change with its own cache miss: docs/missions/reports/
-- one-run-path.md, "not done here". The four sections above still pin the flat/nested shapes the model
-- sends; what is gone is only the sentence that showed it.
check(not agent.system_prompt('master',nil,nil,{},'full'):find(agent.PREAMBLE_GUIDELINE,1,true),'no tools, no preamble rule')

-- The relay's deadline (item E, 19/11): before this, a relayed call that ran out of time answered
-- "relay_timeout" and nothing else, so the model's next step was the same long call again. The sentence
-- now names the cap the loop enforces and the exact call that starts the work ON that node.
local function has(text,needle) return tostring(text):find(needle,1,true)~=nil end
check(nodes.RELAY_DEADLINE_SECONDS==60 and nodes.RELAY_ATTEMPTS==3 and nodes.RELAY_ATTEMPT_HOLD_SECONDS==20,
  'the cap the sentence names is the one the relay loop enforces')
local deadline_note=nodes.relay_deadline_note({name='work'},'relay_timeout')
check(has(deadline_note,'within 60 s'),'the note names the real cap: '..deadline_note:sub(1,120))
check(has(deadline_note,'3 attempts'),'the note names the attempt count')
check(has(deadline_note,'tools.remote({node:"work", capability:"operation", action:"start"'),
  'the note carries the exact tools.operation start call on that node')
check(has(deadline_note,'action:"await"'),'and the await that collects it')
-- Through the caller: a relayed call that timed out answers with that sentence, not a bare code. Neither
-- the roster nor the network is reached (find and request are stubbed for two lines).
local real_find, real_request, real_mesh = nodes.find, nodes.request, nodes.mesh_enabled
local peer_id=string.rep('b',64)
nodes.find=function() return { name='work', node_id=peer_id } end
nodes.mesh_enabled=function() return false end -- the relay path is the one under test
nodes.request=function() return { error='relay_timeout', retryable=true, deadline_seconds=60, attempts=3, rid='rid-1' } end
local timed_out=nodes.remote_call('work','bash',{command='cargo test'})
nodes.find, nodes.request, nodes.mesh_enabled = real_find, real_request, real_mesh
check(type(timed_out)=='table' and timed_out.error=='remote_error' and timed_out.detail=='relay_timeout',
  'the caller reports the relay timeout: '..tostring(timed_out and timed_out.error))
check(has(timed_out.message,'within 60 s') and has(timed_out.fix,'action:"start"'),
  'and the model gets the cap and the start call in message and fix')
check(timed_out.deadline_seconds==60 and timed_out.attempts==3,'the numbers travel with the answer')
check(timed_out.retryable==true,'it is still marked retryable: the action may not have run')
-- Round 3, item 5: the note and the fix must name the operation tool's REAL parameter (wait_ms) and a wait
-- under the relay cap. Round 2 said `wait_s:300`, which is not a parameter of any tool and which the relay
-- would cut at 60 s. Both numbers are read from the code here, never written twice in this file.
local operation_schema
-- The node's catalogue, not the model's list: since one-command-tool a master script's model is not offered
-- `operation`, and the peer's operation tool the note names is the node's own (lua/core/retired.lua WINDOW).
for _,s in ipairs(tools.catalog('master'))do if s['function'].name=='operation' then operation_schema=s['function'] end end
check(operation_schema and operation_schema.parameters.properties.wait_ms,'the operation tool really takes wait_ms')
local wait_max=operation_schema.parameters.properties.wait_ms.maximum
check(wait_max==nodes.OPERATION_AWAIT_MAX_MS,'the pinned maximum is the schema own ('..tostring(wait_max)..' ms)')
check(operation_schema.parameters.properties.wait_s==nil,'and there is no wait_s parameter to name')
check(nodes.RELAY_AWAIT_SLICE_MS<nodes.RELAY_DEADLINE_SECONDS*1000,
  'the slice is under the relay cap ('..nodes.RELAY_AWAIT_SLICE_MS..' ms < '..(nodes.RELAY_DEADLINE_SECONDS*1000)..' ms)')
check(nodes.RELAY_AWAIT_SLICE_MS<=wait_max,'and no larger than the parameter maximum')
check(has(deadline_note,'wait_ms:'..nodes.RELAY_AWAIT_SLICE_MS),'the note names wait_ms with the real value')
check(has(deadline_note,'await in slices of 10 s until it settles'),'the note says how long a slice is')
check(not has(deadline_note,'wait_s'),'and never names a parameter that does not exist')
check(has(timed_out.fix,'wait_ms:'..nodes.RELAY_AWAIT_SLICE_MS),'the fix field carries the same parameter')
check(has(timed_out.fix,'await in slices of 10 s until it settles'),'and the same slices')
check(not has(timed_out.fix,'wait_s'),'and no wait_s in the fix either')
check(nodes.RELAY_AWAIT_SLICE_MS==10000 and nodes.OPERATION_AWAIT_MAX_MS==10000,
  'the slice is the measured 10 s maximum of wait_ms, taken as min(10 s, the relay cap)')

-- Item 3 (change/remote-pending): the relay-deadline note is no longer the whole story - a relayed bash
-- that outlives the hold is ADOPTED on the peer and answers a handle. The note and the fix must say so,
-- because a model that reads only "the call stopped waiting" re-issues the same long call for ever.
check(has(deadline_note,'ADOPTED'),'the note says a long relayed bash is adopted, not killed')
check(has(deadline_note,'{state:"pending", op, node}'),'and names the handle shape it answers')
check(has(deadline_note,'wait(op)') and has(deadline_note,'cancel(op)'),
  'and the two calls that route back to that node')
check(has(timed_out.fix,'wait(op)') and has(timed_out.fix,'cancel(op)'),
  'the fix names them too, so the next step is not a re-issue')
check(nodes.RELAY_PEER_BUDGET_MS>0 and nodes.RELAY_PEER_BUDGET_MS<nodes.RELAY_DEADLINE_SECONDS*1000,
  'the budget a peer adopts by is inside the relay hold ('..nodes.RELAY_PEER_BUDGET_MS..' ms)')

-- The DEFAULT surface, through a real run (review of 18/11, row 2's CodeAct variant): CodeAct declares
-- nothing and the run block is the only way to act, so the step-preamble rule is exactly what a run of
-- bare tool lines lacks - the red this row fixed was a live session, not a property of the declared-tool
-- surface. A prompt assembled by hand is not that surface: this runs the real loop with a stubbed
-- provider and reads the system message it was given.
-- rel r1 R2: the surface this run is about is pinned BEFORE the run, not after it (re-applied onto
-- main's version, review r5 item 4). An unset switch now resolves from the provider, so the CodeAct
-- surface has to be asked for explicitly - 'nil' here would run the node's own mode, not CodeAct.
raw_surface='only'
local codeact_sent={}
local previous_stream=host.http_stream
host.http_stream=function(_,_,_,body)
  codeact_sent[#codeact_sent+1]=json.decode(body)
  return json.encode({status=200,content='done',stream_complete=true,finish_reason='stop',
    usage={prompt_tokens=10,completion_tokens=5,total_tokens=15},tool_calls={}})
end
local codeact_sid=memory.start_session('','codeact-shape',{user_id='master',node_id='',title='codeact-shape'})
local codeact_ok,codeact_reply=pcall(function() return agent.new(codeact_sid,function() end,'master','master',''):run('read it') end)
host.http_stream=previous_stream
check(codeact_ok,'the default-surface run completed: '..tostring(codeact_reply))
local codeact_declared=codeact_sent[1] and #((codeact_sent[1].tools) or {}) or -1
local codeact_name=''
if codeact_declared>0 and codeact_sent[1].tools and codeact_sent[1].tools[1] and codeact_sent[1].tools[1]['function'] then
  codeact_name=tostring(codeact_sent[1].tools[1]['function'].name)
end
check(codeact_declared==1 and codeact_name=='run','the run declared the one door ('..codeact_declared..': '..codeact_name..'), so it acts through run(code=...)')
local codeact_system=''
for _,message in ipairs((codeact_sent[1] or {}).messages or {}) do if message.role=='system' then codeact_system=message.content end end
check(codeact_system:find(agent.PREAMBLE_GUIDELINE,1,true)~=nil,'preamble guideline on the DEFAULT CodeAct surface')
-- 8. Agent loop: OpenAI-chat-style content + tool_calls is stored and emitted as commentary, and a
-- truncated call runs once completed.
local step,sent=0,{}
host.http_stream=function(_,_,_,body)
  step=step+1;sent[step]=json.decode(body)
  if step==1 then return json.encode({status=200,content='Reading the note to confirm the fixture.',stream_complete=true,
    finish_reason='tool_calls',usage={prompt_tokens=10,completion_tokens=5,total_tokens=15},
    tool_calls={{id='trunc',type='function',['function']={name='read',arguments='{"path":'..json.encode(file)}}}}) end
  return json.encode({status=200,content='done',stream_complete=true,finish_reason='stop',usage={prompt_tokens=10,completion_tokens=5,total_tokens=15},tool_calls={}})
end
local run=memory.start_session('','commentary',{user_id='master',node_id='',title='commentary'})
local events={}
check(agent.new(run,function(e)events[#events+1]=e end,'master','master',''):run('read it')=='done','loop finished')
local step_row,tool_row
for _,row in ipairs(memory.session_messages(run,{all=true}))do
  if row.role=='assistant' and row.phase=='commentary' then step_row=row end
  if row.role=='tool' then tool_row=row end
end
check(step_row and step_row.content=='Reading the note to confirm the fixture.','chat-style preamble stored as commentary content')
local phased=false;for _,e in ipairs(events)do if e.type=='step_phase' and e.phase=='commentary' and e.text==step_row.content then phased=true end end
check(phased,'preamble emitted live as commentary')
local replayed=false;for _,m in ipairs(sent[2].messages)do if m.role=='assistant' and m.content=='Reading the note to confirm the fixture.' then replayed=true end end
check(replayed,'preamble replayed to the provider, not dropped')
local out=json.decode(tool_row.content)
check(out.content=='remote-ok\n' and out.normalized:find('appended }',1,true),'truncated call ran once completed, and says so')
print('remote call shape ok ('..checks..' checks, 0 skipped)')
