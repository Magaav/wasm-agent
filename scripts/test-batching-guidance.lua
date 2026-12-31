-- Model-free test of the default batching guidance and actual loop grouping. The opt-in
-- "candidate 1" treatment (WASM_AGENT_BATCHING_GUIDANCE) was retired on 04/11: never measured
-- live, it removed the default parallel-shell line. Its two useful rules are now default text.
local json=dofile('lua/vendor/json.lua')
local real_getenv=host.getenv
local overrides={WASM_AGENT_PROVIDER='opencode-go',WASM_AGENT_LLM_API_KEY='fixture-only',
  WASM_AGENT_LLM_MODEL='deepseek-v4.1-flash',WASM_AGENT_PI_MODELS_STORE='missing-test-store',
  WASM_AGENT_CONTEXT_BUDGET='0',WASM_AGENT_MAX_TOOL_ROUNDS='3'}
host.getenv=function(k) if overrides[k]~=nil then return overrides[k] end return real_getenv(k) end
host.http=function() error('unexpected network in batching fixture') end
host.http_stream=host.http
local tools=dofile('lua/core/tools.lua')
local memory=dofile('lua/core/memory.lua');memory.setup()
local telemetry=dofile('lua/core/telemetry.lua')
local agent=dofile('lua/core/agent.lua')
local checks=0
local function check(v,label) assert(v,label);checks=checks+1 end
local list=tools.all('master')
local original_schemas=json.encode(list)
local prompt=agent.system_prompt('master',nil,nil,list)
check(prompt:find('When multiple tool actions are independent',1,true),'default grouping guidance present')
check(prompt:find('may overlap independent shell commands',1,true),'parallel shell line kept')
check(prompt:find('leave anything that depends on a result for the next response',1,true),'dependent actions wait for the next response')
check(not prompt:find('Batching candidate 1:',1,true) and not prompt:find('solver worktrees',1,true),'retired treatment text is gone')
-- Victor, 19/11: the <turn> block reports HARNESS friction only.
-- The model's complaints about its own process (it guessed before measuring, its probe measured nothing)
-- are not harness reports. Principle 0, no classifier: the prompt asks for the right thing instead of a
-- filter later guessing which complaint is which. Pinned as written, and the retired wording pinned as
-- GONE, because a paraphrase here quietly changes what every session reports.
local HURT='Only for actual wa friction (not your mistakes or project problems)'
check(prompt:find(HURT,1,true),'the turn is harness-only')
check(prompt:find('Otherwise omit the block.',1,true) and not prompt:find('End every answer',1,true),'quiet answers omit feedback')
check(select(2,prompt:gsub('Only for actual wa friction',''))==1,'the rule is said once')
check(prompt:match('<turn>\ntool: [^\n]+\ncost: [^\n]+\nhurt: [^\n]+\n</turn>'),'three fields on separate lines')
check(agent.system_prompt('master',nil,nil,tools.all_for({read=true},'master')):find(HURT,1,true)~=nil,'the rule survives a smaller tool surface')
overrides.WASM_AGENT_BATCHING_GUIDANCE='1';overrides.WASM_AGENT_EDIT_SOURCE_FIRST='1'
check(agent.system_prompt('master',nil,nil,list)==prompt,'retired switches no longer change the prompt')
overrides.WASM_AGENT_BATCHING_GUIDANCE=nil;overrides.WASM_AGENT_EDIT_SOURCE_FIRST=nil
local read_only=agent.system_prompt('master',nil,nil,tools.all_for({read=true},'master'))
local read_only_guidance=read_only:gsub('<available_skills>.-</available_skills>','')
for _,retired_name in ipairs(dofile('lua/core/retired.lua').list()) do
  check(not read_only_guidance:find(retired_name,1,true),'guidance never names a retired batch: '..retired_name)
end
check(json.encode(list)==original_schemas,'prompt building does not alter any schemas')
local root=dofile('lua/core/paths.lua').data()..'/batching/'
local first,second=root..'first.txt',root..'second.txt'
assert(host.write_file(first,'alpha\nbeta\n'));assert(host.write_file(second,'second\n'))
local requests={{path=first,offset=2,limit=1},{path=second},{path=root..'missing.txt'}}
-- Run three independent reads in one CodeAct script and a second script in
-- the same response. Keep each error with its input, not just a failure count.
local function run(id,code)
  return {id=id,type='function',['function']={name='run',arguments=json.encode({code=code})}}
end
local calls={
  run('range-group','const requests='..json.encode(requests)..[[;
    return await Promise.all(requests.map(r=>tools.read(r)));]]),
  run('single-range','return await tools.read('..json.encode({path=first,offset=1,limit=1})..');'),
}
local function execute(mode)
  local step,sent=0,{}
  host.http_stream=function(_,_,_,body)
    step=step+1;sent[step]=json.decode(body)
    if step==1 then return json.encode({status=200,content='',stream_complete=true,finish_reason='tool_calls',
      usage={prompt_tokens=100,completion_tokens=20,total_tokens=120},tool_calls=calls}) end
    return json.encode({status=200,content='verified fixture',stream_complete=true,finish_reason='stop',
      usage={prompt_tokens=100,completion_tokens=20,total_tokens=120},tool_calls={}})
  end
  local sid=memory.start_session('','batch-'..mode,{user_id='master',node_id='',title='batch-'..mode})
  check(agent.new(sid,function() end,'master','master',''):run('read the known ranges')=='verified fixture','mock loop finished normally')
  check(step==2,'two calls returned together need one follow-up model request')
  local results={}
  for _,row in ipairs(memory.session_messages(sid,{all=true})) do if row.role=='tool' then results[#results+1]=row end end
  check(#results==2 and results[1].tool_call_id=='range-group' and results[2].tool_call_id=='single-range','group keeps original call ids and result order')
  local output=dofile('lua/core/tool_output.lua')
  local batch=json.decode(results[1].content)
  local sibling=output.parse_view(results[2].content)
  check(batch.code=='read_file_missing' and #batch.calls==3 and #sibling.calls==1,'request group retains all four receipts')
  -- CodeAct preserves each nested original by hash even when a script fails.
  local raw={}
  for _,receipt in ipairs({batch.calls[1],batch.calls[2],batch.calls[3],sibling.calls[1]}) do
    raw[#raw+1]=assert(output.load(receipt.sha256))
  end
  local missing=json.decode(raw[3])
  check(json.decode(raw[1]).content=='beta\n' and json.decode(raw[2]).content=='second\n'
    and missing.error=='read_file_missing' and tostring(missing.detail):find('missing.txt',1,true)~=nil,
    'all ranges and partial failures survive batching')
  check(json.decode(raw[4]).content=='alpha\n','sibling exact result retained')
  local starts,ends,reads={},{},{}
  for _,e in ipairs(telemetry.events(sid,0,100).events) do
    if e.kind=='tool' and e.phase=='start' and not e.payload.nested then starts[#starts+1]=e.payload end
    if e.kind=='tool' and e.phase=='end' then
      if e.payload.nested then reads[#reads+1]=e.payload else ends[#ends+1]=e.payload end
    end
  end
  check(#starts==2 and #ends==2,'tool telemetry has matched boundaries')
  check(starts[1].tool_group_id==starts[2].tool_group_id and starts[1].tool_group_size==2
    and starts[1].tool_group_index==1 and starts[2].tool_group_index==2,'response group identity/count/order measured')
  check(#reads==4 and reads[3].codemode_call==3 and reads[3].ok==false and reads[4].codemode_call==1 and reads[4].ok,
    'nested reads and the failed item are distinct from the two outer calls')
  check(starts[1].batching_guidance=='control'
    and ends[1].batching_guidance==starts[1].batching_guidance,'both telemetry boundaries name actual treatment')
  check(ends[1].ok==false,'partial read failure not disguised as group success')
  check(not results[1].content:find('batching_guidance',1,true),'instrumentation does not enter tool results')
  return sent[1].messages[1].content,raw
end
local a,ar=execute('a');local b,br=execute('b')
check(a==b,'serialized system prompt is stable across runs')
check(json.encode(ar)==json.encode(br),'read outputs byte-identical across runs')
print('batching guidance ok ('..checks..' checks; zero paid model calls)')
