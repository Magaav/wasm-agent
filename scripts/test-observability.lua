-- Hermetic regression tests, not a task benchmark. Run only with a scratch
-- WASM_AGENT_HOME and --db; HTTP is replaced before any agent can run.
local json=dofile('lua/vendor/json.lua')
local native_getenv=host.getenv
local overrides={WASM_AGENT_LLM_API_KEY='test-only',WASM_AGENT_PROVIDER='opencode-go',
  WASM_AGENT_LLM_MODEL='deepseek-v4.1-flash',WASM_AGENT_PI_MODELS_STORE='missing-test-store',
  WASM_AGENT_CONTEXT_BUDGET='0',WASM_AGENT_MAX_TOOL_ROUNDS='3'}
host.getenv=function(key) if overrides[key]~=nil then return overrides[key] end return native_getenv(key) end
host.http=function() error('unexpected HTTP in hermetic test') end
host.http_stream=host.http
local memory=dofile('lua/core/memory.lua'); memory.setup()
local telemetry=dofile('lua/core/telemetry.lua')
local output=dofile('lua/core/tool_output.lua')
local tools=dofile('lua/core/tools.lua')
local provider=dofile('lua/core/provider.lua')
local cases=0
local function check(ok,message) assert(ok,message); cases=cases+1 end
local function session(title) return memory.start_session('',title,{user_id='master',node_id='',title=title}) end

local raw={prompt_tokens=1000,completion_tokens=200,total_tokens=1200,
  prompt_tokens_details={cached_tokens=800},completion_tokens_details={reasoning_tokens=150}}
local normalized=telemetry.normalize(raw,{input=1,output=2,cacheRead=.1})
check(normalized.input==200 and normalized.cacheRead==800 and normalized.total==1200,'disjoint Pi token accounting')
check(normalized.reasoning==150 and math.abs(normalized.cost-.00068)<1e-10,'reasoning is subset, not additional output cost')
check(not telemetry.normalize(nil).known,'missing usage is unknown')
check(not telemetry.normalize({prompt_tokens=1,completion_tokens=1}).cache_known,'unreported cache is unknown')
check(not telemetry.normalize(raw).cost_known,'unpriced tokens are not free')
check(telemetry.estimate_messages({{role='user',content={{type='image_url',image_url={url=string.rep('b',1000000)}}}}})<1300,'image estimate is not base64 length')
check(telemetry.normalize({prompt_tokens=1,completion_tokens=1,prompt_cache_hit_tokens=3}).issue=='cache_exceeds_input','inconsistent provider accounting visible')
local shape=telemetry.prompt_shape({
  {role='system',content='rules'},
  {role='assistant',content='',reasoning_content='thinking',tool_calls={{id='call',type='function',['function']={name='read',arguments='{"path":"first"}'}}}},
  {role='tool',tool_call_id='call',content='file body'},
},{{type='function',['function']={name='read'}}})
check(shape.reasoning_source_bytes==8 and shape.tool_arguments_source_bytes==16 and shape.tool_calls==1 and shape.tool_results==1,'request shape separates assistant subsets and tool results')
check(shape.system_bytes==#json.encode({role='system',content='rules'}) and shape.tool_result_bytes==#json.encode({role='tool',tool_call_id='call',content='file body'}),'role sizes are exact serialized JSON bytes')
local sid=session('durability')
local span=telemetry.start({session_id=sid,run_id="run"},'model_call',{model='fixture'})
telemetry.finish(span,{ok=true,usage=raw,normalized=normalized})
local summary=telemetry.start({session_id=sid,run_id="run"},'summary',{})
telemetry.finish(summary,{ok=false,error='summary_failed',normalized=telemetry.normalize(nil)})
telemetry.start({session_id=sid,run_id='unfinished'},'model_call',{})
telemetry.event(sid,'run','','step','end',{outcome='answered'})
local report=dofile('lua/core/telemetry.lua').snapshot(sid)
check(report.total.calls==2 and report.compaction.calls==1 and report.total.failed==1,'summary failures included in durable totals')
check(report.runs==1 and report.pending==1 and report.total.missing_usage==1,'unfinished starts and run outcomes survive module restart')
local recovered_session=session('transport-recovered-cost')
local recovered_span=telemetry.start({session_id=recovered_session,run_id='recovered'},'model_call',{})
telemetry.finish(recovered_span,{ok=true,normalized=normalized,transport_failed_attempts=1})
local recovered_report=telemetry.snapshot(recovered_session)
check(recovered_report.total.transport_failed_attempts==1 and not recovered_report.total.cost_known,
  'recovered transport cannot claim complete cost when the lost attempt usage is unknown')
local page=telemetry.events(sid,0,2)
check(#page.events==2 and page.has_more and telemetry.events(sid,page.next_cursor,2).events[1].seq>page.next_cursor,'export cursor does not skip or repeat')

local text=string.rep('line data\n',9000)..'FATAL AT END'
local projected=json.decode(output.project('bash',{code=7,stdout=text}))
check(projected.omitted and projected.stdout:find('FATAL AT END',1,true),'bash preserves tail in bounded view')
check(#json.encode(projected)<=output.MAX_BYTES,'shell view including its artifact envelope fits the total byte budget')
local chunks,cursor={},1
repeat
  local page=output.read(projected.full_result.sha256,cursor,12000)
  check(not page.error and page.next_offset>cursor,'artifact pagination advances')
  chunks[#chunks+1]=page.content; cursor=page.next_offset
until cursor>projected.full_result.bytes
check(json.decode(table.concat(chunks)).stdout==text,'artifact reconstructs complete output byte-for-byte')
local unicode='€漢字🚀'; local ref=output.store(unicode); local reconstructed=''; cursor=1
repeat local part=output.read(ref.sha256,cursor,1); check(part.next_offset>cursor and utf8.len(part.content)~=nil,'small unicode pages remain valid and advance'); reconstructed=reconstructed..part.content; cursor=part.next_offset until cursor>#unicode
check(reconstructed==unicode,'unicode artifact retrieval is lossless')
check(not output.outcome('bash',{code=7}) and not output.outcome('write',{ok=false}),'failed effects are failed tools')
check(output.outcome('grep',{code=1}),'no-match is a valid search')
local fenced={error='superseded_by_steering',executed=false,effect='none'}
check(output.cancelled(fenced) and not output.outcome('write',fenced),'cancelled is non-execution, not successful effect')
check(not output.cancelled({error='superseded_by_steering',effect='none'}) and
  not output.cancelled({error='superseded_by_steering',executed=true,effect='none'}) and
  not output.cancelled({error='tool_output_storage_failed',original_result=fenced}),'uncertain/executed/storage-failed effects never cancellation')
local cancel_span=telemetry.start({session_id=sid,run_id='cancel-fixture'},'tool',{name='write'})
telemetry.finish(cancel_span,{name='write',ok=false,cancelled=true,outcome='cancelled_before_execution',error='superseded_by_steering'})
local cancelled_report=telemetry.snapshot(sid)
check(cancelled_report.tool_cancelled==1 and cancelled_report.tool_failures==0,'fenced calls counted separately, not failures')
check(tools.dispatch(memory,'tool_result',{sha256=projected.full_result.sha256},'guest').error~=nil,'artifact retrieval role gate')
local read_original=host.read_file
host.read_file=function(path)
  if path=='first' then return 'alpha\nbeta\ngamma' end
  if path=='second' then return 'one\ntwo' end
  return read_original(path)
end
local requests={{path='first',offset=2,limit=1},{path='second'},{path='missing'}}
-- The batch is the routed `tool_call` calls form now (the `*_many` tools are retired); the projection
-- of an oversized batch is the same code path it always was, keyed on the tool that carries `results`.
local routed={}
for _,request in ipairs(requests) do routed[#routed+1]={name='read',arguments=request} end
local batched=tools.dispatch(memory,'tool_call',{calls=routed},'master')
check(#batched.results==3 and batched.failed==1 and batched.ok==false,'batched reads preserve order and partial failures')
check(batched.results[1].content==tools.dispatch(memory,'read',requests[1],'master').content
  and batched.results[2].content==tools.dispatch(memory,'read',requests[2],'master').content,
  'batched ranges equal individual reads exactly')
check(batched.results[3].error=='read_file_missing'
  and tostring(batched.results[3].detail):find('missing',1,true)~=nil
  and tools.dispatch(memory,'tool_call',{calls=routed},'guest').error~=nil,
  'batched missing files and role denial remain visible')
host.read_file=read_original
local large_batch={ok=true,results={{path='first',content=text},{path='second',content=text}}}
local large_view=json.decode(output.project('tool_call',large_batch))
check(large_view.omitted and host.read_file(large_view.full_result.path)==json.encode(large_batch),
  'oversized batched view retains its complete original')
check(#json.encode(large_view)<=output.MAX_BYTES,'nested result cannot bypass the total view budget')
local scalar_view=json.decode(output.project('plugin',string.rep('x',90000)))
check(scalar_view.omitted and #json.encode(scalar_view)<=output.MAX_BYTES
  and json.decode(host.read_file(scalar_view.full_result.path))==string.rep('x',90000),
  'large scalar plugin output is bounded and exactly retrievable')
local history_page={session={id='older-session',title='previous work',summary='checkpoint'},messages={}}
for i=1,30 do history_page.messages[i]={seq=i,role='tool',content=string.rep('evidence '..i..' ',250)} end
history_page.next_before_seq=1
local history_view=json.decode(output.project('session',history_page))
check(#json.encode(history_view)<=output.MAX_BYTES and history_view.omitted and history_view.view_omitted_messages>0,
  'large session pages keep only a bounded model view')
check(history_view.messages[#history_view.messages].seq==30 and history_view.next_before_seq==history_view.messages[1].seq,
  'session view retains newest messages and a truthful pagination cursor')
check(host.read_file(history_view.full_result.path)==json.encode(history_page),
  'full session page is exactly retrievable from the artifact')
local write=host.write_file
host.write_file=function() return false end
-- Only the edited file reads as 'old text': a stub for every path also fed the modules dispatch loads
-- lazily (orchestration_mode.lua) and failed as a syntax error (v0.1.0-alpha.12 gate, 29/10).
local read=host.read_file; host.read_file=function(path) if path=='test' then return 'old text' end return read(path) end
check(tools.dispatch(memory,'edit',{path='test',old_text='old',new_text='new'},'master').error=='write_failed','failed edit cannot report success')
host.read_file=read; host.write_file=write
check(tools.dispatch(memory,'edit',{path='test',old_text='',new_text='new'},'master').error=='old_text_required','empty edit cannot mutate by accident')

-- Inject one shared provider into the real agent, without changing its source.
local original_dofile=dofile
dofile=function(path) if path=='lua/core/provider.lua' then return provider end return original_dofile(path) end
local agentlib=dofile('lua/core/agent.lua')
dofile=original_dofile
local legacy=session('legacy-bounded-context')
local legacy_original=json.encode(history_page)
check(#legacy_original>output.MAX_BYTES,'legacy fixture really exceeds the view budget')
memory.append_turn(legacy,{role='user',content='inspect prior work'})
memory.append_turn(legacy,{role='assistant',content='',tool_calls={{id='old-session-call',type='function',
  ['function']={name='session',arguments='{"session_id":"older-session","limit":30}'}}}})
memory.append_turn(legacy,{role='tool',tool_call_id='old-session-call',tool_name='session',content=legacy_original})
local legacy_context=agentlib.new(legacy,function() end,'master','master',''):build_context()
local legacy_view=json.decode(legacy_context[#legacy_context].content)
check(#legacy_context[#legacy_context].content<=output.MAX_BYTES and legacy_view.omitted
  and legacy_view.messages[#legacy_view.messages].seq==30,'rebuild bounds pre-existing nested output')
check(memory.session_messages(legacy,{all=true})[3].content==legacy_original
  and host.read_file(legacy_view.full_result.path)==legacy_original,'legacy ledger remains byte-for-byte intact')
local history=session('coverage')
for i=1,620 do memory.append_turn(history,{role=i%2==1 and 'user' or 'assistant',content='ROW_'..i}) end
local bot=agentlib.new(history,function() end,'master','master','')
local context=bot:build_context()
check(#context==621 and context[2].content=='ROW_1','all unsummarized rows included beyond 500')
local call={id='retrieval',type='function',['function']={name='bash',arguments='{}'}}
memory.append_turn(history,{role='assistant',content='',tool_calls={call},reasoning='saved reasoning'})
memory.append_turn(history,{role='tool',tool_call_id=call.id,tool_name='bash',content=json.encode(projected)})
context=bot:build_context()
check(context[#context].content==json.encode(projected),'rebuild keeps exact persisted tool view')
check(context[#context-1].reasoning_content=='saved reasoning','provider-required reasoning replay')

local budget=provider.budget
provider.budget=function() return {context=32000,reserve=4000,keep=4000,output=16000,source='test'} end
bot.context_tokens=function() return 31000,'test' end
provider.complete_with=function() return {content='',tool_calls={},finish_reason='stop'} end
local old=memory.session(history).summarized_until
check(not bot:maybe_compact(context) and memory.session(history).summarized_until==old,'empty summary cannot advance watermark')
provider.complete_with=function(_,messages)
  check(messages[2].content:find('ROW_1',1,true)~=nil,'summary starts at first unsummarized row')
  return {content='A valid checkpoint',tool_calls={},finish_reason='stop',usage=raw}
end
check(bot:maybe_compact(context) and memory.session(history).summarized_until>old,'valid summary advances coverage')
local backlog=session('bounded-summary')
local instruction='BEGIN '..string.rep('important instruction ',200)..' END'
local arguments=json.encode({path='fixture.txt',content=string.rep('exact argument ',600)})
memory.append_turn(backlog,{role='user',content=instruction})
memory.append_turn(backlog,{role='assistant',content='',tool_calls={{id='write-fixture',type='function',['function']={name='write',arguments=arguments}}}})
memory.append_turn(backlog,{role='tool',tool_call_id='write-fixture',tool_name='write',content='{"ok":true}'})
local reads=json.encode({calls={{name='read',arguments={path='source-one.lua'}},{name='read',arguments={path='source-two.lua'}}}})
memory.append_turn(backlog,{role='assistant',content='',tool_calls={{id='read-many-fixture',type='function',['function']={name='tool_call',arguments=reads}}}})
memory.append_turn(backlog,{role='tool',tool_call_id='read-many-fixture',tool_name='tool_call',content='{"ok":true}'})
for i=1,120 do memory.append_turn(backlog,{role=i%2==1 and 'user' or 'assistant',content=string.rep('past work ',200)}) end
provider.complete_with=function(_,messages)
  check(messages[2].content:find(instruction,1,true)~=nil,'compaction preserves full user instructions')
  check(messages[2].content:find(json.encode(arguments):sub(2,-2),1,true)~=nil,'compaction preserves full tool arguments')
  check(#json.encode(messages)/4<32000,'summary of oversized backlog fits its own model window')
  return {content='checkpoint',finish_reason='stop',tool_calls={}}
end
local backlog_bot=agentlib.new(backlog,function() end,'master','master','')
-- No explicit messages: the topic must measure the original input, not an
-- empty list or two copies of the already compacted context.
local topics=dofile('lua/core/context_topics.lua')
local function backlog_chars() return topics.measure(backlog_bot:build_context(),backlog_bot.tool_list).total end
local initial_chars, compact_topic=backlog_chars(), nil
backlog_bot.show_context=function(event) compact_topic=event end
check(backlog_bot:maybe_compact(),'oversized backlog compacted in a bounded prefix')
check(compact_topic and compact_topic.name=='compaction' and compact_topic.before==initial_chars
  and compact_topic.after==backlog_chars() and compact_topic.after<initial_chars,
  'implicit compaction reports the measured context on both sides of the rewrite')
check(memory.session(backlog).summary:find('read: source-one.lua',1,true) and memory.session(backlog).summary:find('read: source-two.lua',1,true),
  'compaction records every batched read path')
check(#memory.session_messages(backlog,{all=true,after_seq=memory.session(backlog).summarized_until})>20,'uncovered backlog is not falsely marked summarized')
provider.budget=budget

-- Exercise the real request serializer/accounting and real agent tool loop.
provider=original_dofile('lua/core/provider.lua')
dofile=function(path) if path=='lua/core/provider.lua' then return provider end return original_dofile(path) end
agentlib=original_dofile('lua/core/agent.lua'); dofile=original_dofile
local calls=0; local sent={}
host.http_stream=function(_,_,_,body)
  calls=calls+1; sent[calls]=json.decode(body)
  if calls==1 then return json.encode({status=200,content='',reasoning='think',stream_complete=true,finish_reason='tool_calls',usage=raw,
    tool_calls={{id='bad-run',type='function',['function']={name='run',arguments='{broken json'}}}}) end
  return json.encode({status=200,content=string.rep('ANSWER',2000),reasoning='final thought',stream_complete=true,finish_reason='stop',usage=raw,tool_calls={}})
end
local run=session('real-loop'); bot=agentlib.new(run,function() end,'master','master','')
local reply=bot:run('test the accounting without network')
check(#reply==12000,'final reply is not silently truncated at 8000')
check(sent[1].thinking.type=='enabled' and sent[1].reasoning_effort=='high' and sent[1].max_tokens>0,'Pi-compatible reasoning and output budget actually sent')
check(sent[2].messages[#sent[2].messages].content:find('invalid_tool_arguments_json',1,true)~=nil,'malformed JSON rejected before effects')
local final=memory.session_messages(run,{limit=1})[1]
check(final.reasoning=='final thought','final reasoning persisted for continuation')
local events=telemetry.events(run,0,100).events
local first_request; for _,event in ipairs(events) do if event.kind=='model_call' and event.phase=='start' then first_request=event; break end end
check(first_request.payload.request_hash==host.sha256(json.encode(sent[1])),'hash matches exact streaming request including stream options')
check(first_request.payload.prefix_audit.reason=='baseline_missing','first prepared prefix is unmeasured, not a cache promise')
local second_request
for _,event in ipairs(events) do if event.kind=='model_call' and event.phase=='start' and event.seq>first_request.seq then second_request=event;break end end
check(second_request.payload.prefix_audit.relation=='append_only' and not second_request.payload.prefix_audit.tools_changed,
  'actual provider loop records append-only messages with unchanged tool schemas')
-- The snippet index is the full envelope's: a new session defaults to the progressive one, which has no
-- prompt index to shorten, so both contexts came out the same length (v0.1.0-alpha.12 gate, 29/10).
-- A session's prefix is frozen at its first turn (docs/PROMPT-CACHE.md), so the two projections are
-- compared in a fresh session rather than by changing the mode under a running one.
overrides.WASM_AGENT_ENVELOPE_MODE='full'
overrides.WASM_AGENT_TOOL_SNIPPETS='full'
local projection=agentlib.new(session('snippet-index-full'),function() end,'master','master','')
local full_context=projection:build_context();local full_tools=json.encode(projection.tool_list)
overrides.WASM_AGENT_TOOL_SNIPPETS='names'
local short_bot=agentlib.new(session('snippet-index-names'),function() end,'master','master','')
local short_context=short_bot:build_context()
-- REMOVED with the wide surface (Victor 21/11): this row measured the opt-in SHORT index against the FULL
-- one over a surface of dozens of tools. The one path declares the run tool alone, so there is no wide
-- index for the mode to shorten, and comparing the two would measure a length of nothing. What it still
-- guarantees - that both modes declare the same schemas - is asserted below, unchanged.
check(json.encode(short_bot.tool_list)==full_tools,'both snippet modes declare the same tool schemas')
-- The same setting under a *running* session changes nothing it has already sent: the prefix is frozen
-- (docs/PROMPT-CACHE.md), so the change arrives as an appended note, never as rewritten bytes.
overrides.WASM_AGENT_ENVELOPE_MODE=nil
local switched=bot:build_context()
check(json.encode(switched[1])==json.encode(sent[1].messages[1]),'a prompt-affecting setting change cannot rewrite a live session')
overrides.WASM_AGENT_TOOL_SNIPPETS='full'
check(memory.session_messages(run,{all=true})[1].id==first_request.run_id,'request trace links to its actual user turn')
report=original_dofile('lua/core/telemetry.lua').snapshot(run)
check(report.total.calls==2 and report.tool_failures==1 and report.runs==1,'real loop durable outcomes')
check(report.total.prompt==2000 and report.total.input==400,'actual loop uses disjoint cache categories')

-- Native phase timings are durable aggregate evidence, never recurring model context.
local timing_round=0
host.http_stream=function()
  timing_round=timing_round+1
  if timing_round==1 then return json.encode({status=200,content='',stream_complete=true,finish_reason='tool_calls',usage=raw,
    tool_calls={{id='timed-bash',type='function',['function']={name='run',
      arguments=json.encode({code='return await tools.bash({command:"printf timed"});'})}}}}) end
  return json.encode({status=200,content='done',stream_complete=true,finish_reason='stop',usage=raw,tool_calls={}})
end
local timing_session=session('execution-phase-timing')
check(agentlib.new(timing_session,function() end,'master','master',''):run('measure one local fixture')=='done','timed bash run completes')
local timing_messages=memory.session_messages(timing_session,{all=true});local stored_tool
for _,message in ipairs(timing_messages) do if message.role=='tool' then stored_tool=message end end
check(stored_tool and stored_tool.content:find('"stdout":"timed"',1,true),'the script returned the nested bash output')
check(stored_tool and not stored_tool.content:find('"timing"',1,true),'native phase detail stays out of model-visible tool results')
local timing_events=telemetry.events(timing_session,0,100).events;local timed_tool
-- The outer run finishes last. Its wall clock is not the native command's phase breakdown.
for _,event in ipairs(timing_events) do
  if event.kind=='tool' and event.phase=='end' and event.payload.name=='bash' and event.payload.nested then
    timed_tool=event.payload
  end
end
check(timed_tool and timed_tool.ok,'the nested bash completed successfully')

host.http_stream=function() return json.encode({status=200,content='partial',stream_complete=false,tool_calls={},usage=raw}) end
local interrupted=agentlib.new(session('interrupted-stream'),function() end,'master','master','')
check(not pcall(interrupted.run,interrupted,'test interruption'),'incomplete stream cannot become a completed turn')
check(timed_tool.execution_timing and timed_tool.execution_timing.schema_version==1
  and timed_tool.execution_timing.complete,'native phase detail reaches aggregate telemetry: '..json.encode(timed_tool))
print('observability ok: '..cases..' assertions; zero model calls')
print('observability_fixture_session='..run)
