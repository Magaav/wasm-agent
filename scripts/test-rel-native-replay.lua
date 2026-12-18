-- Review r2, item 5: the rel-native transcript shape replayed through the REAL loop.
--
-- Measured 19/11 on avell (which runs the BASE binary), out.log ~16590-16610 (run 8acc22c3, 212
-- rounds, 118m): round after round the model replied with a js run block containing a nested
-- await on an operation, and the block answered a PENDING operation whose log line is mostly a
-- timer. On the third identical round the guard stopped the turn with guard_repeated_calls and
-- killed a legitimate build.
--
-- It runs through the RAW CODE channel (lua/core/raw_code.lua), which is how the measured session
-- worked: this node is raw-code-only, and a codemode TOOL call is refused there. A first version
-- sent codemode tool_calls and measured codemode_only, not the guard - the shape never ran.
--
-- A REAL supervised operation backs it (a sleep that outlives the loop), so nothing is stubbed in
-- the operation path: same tool, same nesting, same pending answer.
--
-- Scratch node only. Refuses the node's own home.
local json=dofile('lua/vendor/json.lua')
local real_getenv=host.getenv
local overrides={WASM_AGENT_PROVIDER='opencode-go',WASM_AGENT_LLM_API_KEY='rel-replay-fixture',
  WASM_AGENT_LLM_MODEL='deepseek-v4.1-flash',WASM_AGENT_PI_MODELS_STORE='missing-test-store',
  WASM_AGENT_CONTEXT_BUDGET='0'}
host.getenv=function(k)
  if k=='WASM_AGENT_RAW_CODE' then return nil end
  if k=='WASM_AGENT_CODEMODE' then return nil end
  if overrides[k]~=nil then return overrides[k] end
  return real_getenv(k)
end
host.http=function() error('network forbidden in the rel-native replay fixture') end

do
  local home=tostring(real_getenv('WASM_AGENT_HOME') or '')
  local trimmed=home:gsub('[/\\\\]+$','')
  local scratch=trimmed:find('scratch',1,true)~=nil or trimmed:find('tmp',1,true)~=nil
    or trimmed:find('temp',1,true)~=nil or trimmed:find('TMP',1,true)~=nil
    or trimmed:match('^/var/folders/')~=nil
  local real_node=trimmed:match('[/\\\\]%.wasm%-agent$')~=nil
  if home=='' or not scratch or real_node then
    print('refusing to run: WASM_AGENT_HOME must be a scratch or temp directory, and never the node home (got '..home..')')
    os.exit(2)
  end
end

local memory=dofile('lua/core/memory.lua');memory.setup()
local tools=dofile('lua/core/tools.lua')
local original=dofile
dofile=function(p) if p=='lua/core/tools.lua' then return tools end return original(p) end
local agent=dofile('lua/core/agent.lua')
dofile=original
local platform=dofile('lua/core/platform.lua')

local checks,failed=0,0
local function ok(condition,label)
  checks=checks+1
  if not condition then failed=failed+1;print('FAIL rel-native-replay: '..label) end
end

local user='rel-native-replay'
local sid=memory.start_session('','rel-native-replay',{user_id=user,node_id='',title='rel replay'})
local shell=tostring(platform.shell() or ''):lower()
local command=shell:find('cmd',1,true) and 'ping -n 45 127.0.0.1 >NUL' or 'sleep 45 >/dev/null 2>&1'
local ctx={session_id=sid,user_id=user,run_id=host.uuid()}
-- The build is a script's own handle, as it would be now (mission peer-is-local P2: the `operation` tool is retired):
-- bash with wait_s:0, registered in the scope this session's scripts run in, so a later script's wait(op) follows it.
local pending=dofile('lua/core/codemode_pending.lua')
local scope=host.sha256(json.encode({session=sid,user=user,role='master',
  workspace=memory.session_workspace and memory.session_workspace(sid) or nil,profile=nil}))
local function dispatch(name,args,raw) return tools.dispatch(memory,name,args,'master',ctx,raw) end
local params={command=command,timeout_seconds=120}
local started=pending.invoke(dispatch,{ctx=ctx,scope=scope,session=sid,dispatch=dispatch},'bash',params,json.encode(params),0,nil)
ok(type(started)=='table' and type(started.op)=='string','a real supervised operation started as a handle')
local op=type(started)=='table' and started.op or nil
if not op then
  print(string.format('ok rel-native-replay: %d checks, %d failed',checks,failed))
  os.exit(1)
end

local FENCE='```'
local function script_block()
  -- The measured shape (19/11) was an operation await plus a status LOOK; its spelling now is the handle's own:
  -- wait(op) for a second, and the bytes it has written so far.
  local a='const a = await wait("'..op..'", {wait_s:1});'
  local c='return {state:a.state, op:a.op, log:a.output_bytes};'
  return a..'\n'..c
end

-- ONE path (Victor 21/11): the action is the run TOOL CALL, not a fenced block. The prose before it
-- stays the step's commentary; the script is the call's `code` argument.
local reply_text='Still queued. Waiting.'
local reply_call=json.encode({id='call_run_poll',type='function',
  ['function']={name='run',arguments=json.encode({code=script_block()})}})

local rounds=0
host.http_stream=function()
  rounds=rounds+1
  if rounds>10 then
    return json.encode({status=200,content='the build finished',stream_complete=true,
      finish_reason='stop',usage={prompt_tokens=10,completion_tokens=5,total_tokens=15}})
  end
  return json.encode({status=200,content=reply_text,stream_complete=true,
    finish_reason='tool_calls',usage={prompt_tokens=10,completion_tokens=5,total_tokens=15},
    tool_calls={json.decode(reply_call)}})
end

local handle=agent.new(sid,function() end,'master',user,'')
local ran,result=pcall(handle.run,handle,'wait for that build')
local stopped_by_guard=tostring(result):find('guard_repeated_calls',1,true)~=nil
pcall(tools.supervise, memory, {action='cancel',id=op},'master',ctx)

ok(rounds>3,'the loop ran more than three rounds of the measured shape (ran '..rounds..')')
ok(not stopped_by_guard,
  'the measured rel-native shape did NOT trip guard_repeated_calls (ended with: '..tostring(result):sub(1,240)..')')

print(string.format('ok rel-native-replay: %d checks, %d failed',checks,failed))
if failed>0 then os.exit(1) end