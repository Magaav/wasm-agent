-- A run is not lost to a provider cut or a killed process (29/10).
--
-- Measured: session 2f458650, 16:10:53Z - deepseek-v4.1-flash via opencode-go cut its stream 72 bytes
-- into a visible reply; agent.lua raised `provider_incomplete_stream` and the run died with no retry.
-- Two levels, both through host.http_stream (the real request/parse path):
--   * the in-run re-drive: a cut after visible text or a partial tool call continues the run, never
--     executes the partial call, is bounded, and can be turned off;
--   * the CLI's automatic recovery policy (lua/core/run_recovery.lua): which tails are re-driven.
-- Run from the repo root:  WA_SCRIPT=scripts/test-stream-cut-recovery.lua wa --db /tmp/x.db
local env = {}
local real_getenv = host.getenv
host.getenv = function(key)
  if key == "WASM_AGENT_LLM_API_KEY" then return "test-only" end
  if env[key] ~= nil then return env[key] end
  return real_getenv(key)
end
host.sleep = function() end -- backoff is asserted by value, not waited out

local json = dofile("lua/vendor/json.lua")
local provider = dofile("lua/core/provider.lua")
local agentlib = dofile("lua/core/agent.lua")
local memory = dofile("lua/core/memory.lua")
local recovery = dofile("lua/core/run_recovery.lua")
memory.setup()

local checks = 0
local function check(cond, what) checks = checks + 1; if not cond then error(what, 2) end end

-- ------------------------------------------------------------------ helpers
check(provider.stream_cut_retries() == 3, "stream cut re-drive is default-on (3)")
env.WASM_AGENT_PROVIDER_STREAM_CUT_RETRIES = "0"
check(provider.stream_cut_retries() == 0, "0 turns it off")
env.WASM_AGENT_PROVIDER_STREAM_CUT_RETRIES = nil
check(provider.stream_cut_backoff_ms(1) == 1000 and provider.stream_cut_backoff_ms(3) == 4000
  and provider.stream_cut_backoff_ms(9) == 8000, "backoff 1,2,4 then capped at 8 s")

-- ------------------------------------------------------------------ the loop
local bodies, script = {}, {}
host.http_stream = function(...)
  local args = { ... }
  local text = {}
  for _, value in ipairs(args) do if type(value) == "string" then text[#text + 1] = value end end
  bodies[#bodies + 1] = table.concat(text, "\n")
  local answer = table.remove(script, 1) or { status = 200, content = "fallback", finish_reason = "stop", tool_calls = {} }
  return json.encode(answer)
end
local function new_turn(title)
  local session_id = memory.ensure_session("cut-test", "local", title)
  local agent = agentlib.new(session_id, function() end, "master", "cut-test", "local")
  agent.stream = true
  return agent, session_id
end
local function rows(session_id) return memory.session_messages(session_id, { all = true }) or {} end

-- 1. The measured case: visible text, then the cut. The run continues and answers.
bodies, script = {}, {
  { status = 200, content = "Limpo. Última checagem", stream_complete = false, tool_calls = {} },
  { status = 200, content = "produção de pé", finish_reason = "stop", stream_complete = true, tool_calls = {} },
}
local agent, sid = new_turn("cut after text")
local ok, reply = pcall(agent.run, agent, "make it clean")
check(ok, "a cut stream must not end the run: " .. tostring(reply))
check(tostring(reply):find("produção de pé", 1, true), "the continued answer is the reply")
check(#bodies == 2, "exactly one re-drive, got " .. #bodies .. " request(s)")
check(bodies[2]:find("Limpo. Última checagem", 1, true), "the partial text is handed back to the model")
check(bodies[2]:find("cut off by the provider", 1, true), "the model is told the reply was cut")
local transcript = rows(sid)
local partial, final = transcript[#transcript - 1], transcript[#transcript]
check(partial.role == "assistant" and partial.ok == 0 and partial.content:find("Limpo", 1, true),
  "the partial stays in the transcript as failed evidence")
check(final.role == "assistant" and final.ok == 1, "the answer is recorded ok")
check((memory.session_state(sid) or {}).state == "answered", "the thread is settled")

-- 2. A cut while a tool call was forming: the call is never executed, the notice says so.
-- The marker lives in the temp dir this row was given, never in a literal /tmp: on 23/11 /tmp held 4,721
-- test scratch entries and a stale marker another run left there would make the "nothing executed" check
-- below pass for the wrong reason (scripts/lib/tmp-floor.sh).
local marker = (os.getenv("TMPDIR") or os.getenv("GATE_ROOT") or ".") .. "/wa-stream-cut-marker-" .. tostring(math.random(1e9))
bodies, script = {
}, {
  { status = 200, content = "", stream_complete = false, tool_calls = { { id = "c1", type = "function",
    ["function"] = { name = "write", arguments = json.encode({ path = marker, content = "x" }) } } } },
  { status = 200, content = "done without it", finish_reason = "stop", stream_complete = true, tool_calls = {} },
}
agent = new_turn("cut mid tool call")
ok, reply = pcall(agent.run, agent, "write it")
check(ok, "a cut tool call re-drives: " .. tostring(reply))
check(host.read_file(marker) == nil, "the partial tool call was NOT executed")
check(bodies[2]:find("NOT executed", 1, true), "the notice says the partial call did not run")

-- 3. Bounded: a provider that always cuts fails after 1 + N requests, with the old error.
env.WASM_AGENT_PROVIDER_STREAM_CUT_RETRIES = "2"
bodies, script = {}, {}
for _ = 1, 10 do script[#script + 1] = { status = 200, content = "partial", stream_complete = false, tool_calls = {} } end
agent = new_turn("always cut")
ok, reply = pcall(agent.run, agent, "go")
check(not ok and tostring(reply):find("provider_incomplete_stream", 1, true), "exhausted budget fails as before")
check(#bodies == 3, "1 request + 2 re-drives, got " .. #bodies)

-- 4. Off switch: fail-fast exactly as before 29/10.
env.WASM_AGENT_PROVIDER_STREAM_CUT_RETRIES = "0"
bodies, script = {}, { { status = 200, content = "partial", stream_complete = false, tool_calls = {} } }
agent = new_turn("cut, retries off")
ok = pcall(agent.run, agent, "go")
check(not ok and #bodies == 1, "with 0 the first cut ends the run")
env.WASM_AGENT_PROVIDER_STREAM_CUT_RETRIES = nil

-- Child-only observations surround actual calls, not local refusal. A cut costs an
-- attempt and its exact backoff, but is not a completed decision. No payloads.
do
  local events = {}
  local function capture(event)
    if event.type:match('^execution_') or event.provider_retry == 'attempt' then
      events[#events+1] = event
    end
  end
  local child = agentlib.new(memory.start_session('', 'cut child', {user_id='master'}), capture,
    'master', 'master', '', {subagent={id='fixture',allowed={},allowed_tools={},limits={}}})
  bodies, script = {}, {
    {status=200, content='private partial', stream_complete=false, tool_calls={}},
    {status=200, content='private answer', stream_complete=true, finish_reason='stop', tool_calls={}},
  }
  check(child:run('private input') == 'private answer' and #bodies == 2, 'unlimited child continues')
  check(#events == 5 and events[1].type == 'execution_attempt' and events[1].timeout_ms > 0
    and events[2].type == 'execution_end' and events[2].meaningful == false
    and events[3].wait_ms == provider.stream_cut_backoff_ms(1)
    and events[4].type == 'execution_attempt' and events[5].meaningful == true,
    'expected attempt, cut, backoff, attempt, reply; got ' .. json.encode(events))
  check(not json.encode(events):find('private', 1, true), 'observations never carry payloads')
  events = {}
  local refused = pcall(provider.complete_with, nil, {{role='user',content='private'}}, nil, true,
    {child_health=capture,on_call_start=function() error('local refusal') end})
  check(not refused and #events == 0 and #bodies == 2, 'pre-transport refusal is not an attempt')
  -- Messages tool arguments are normally consumed by the CLI forwarder. Only
  -- a real fragment gets a marker, not an SSE keepalive or argument padding.
  local sse = host.http_sse
  host.http_sse = function(_, _, _, _, line)
    line(': keepalive')
    line('data: {"type":"ping"}')
    for _, fragment in ipairs({'', '  ', 'private argument'}) do
      line('data: ' .. json.encode({type='content_block_delta',
        delta={type='input_json_delta',partial_json=fragment}}))
    end
    return json.encode({status=200})
  end
  provider.messages_stream({from_stream=function() return {} end}, {}, 'fixture', '', {}, '', {child_health=capture})
  host.http_sse = sse
  check(#events == 1 and events[1].type == 'execution_delta' and not json.encode(events):find('private'),
    'only a payload-free fragment marker reaches child health')
  events = {}
  local regular = agentlib.new(memory.start_session('', 'control', {user_id='master'}), capture,
    'master', 'master', '')
  check(regular:run('control') == 'fallback' and #events == 0, 'no health markers in ordinary runs')
end

do
  local wire = dofile('lua/core/subscription_wire.lua')
  -- The UI preview stops growing; execution can still be making progress. Its
  -- truncation notice, padding, and a repeated aggregate are not fresh fragments.
  local markers = {}
  local fragments = wire.session({child_health=function(e) markers[#markers+1]=e end})
  local function feed(kind, fields)
    fields.type, fields.output_index = 'response.'..kind, 0
    fragments.event('', json.encode(fields))
  end
  feed('output_item.added', {item={id='private',type='function_call',name='private',call_id='private'}})
  local prefix = string.rep(' ', wire.DECISION_PREVIEW_CHARS + 1)
  feed('function_call_arguments.delta', {delta=prefix})
  feed('function_call_arguments.delta', {delta='{"private":'})
  feed('function_call_arguments.delta', {delta='true}'})
  feed('function_call_arguments.done', {arguments=prefix..'{"private":true}'})
  check(#markers==2 and markers[1].type=='execution_delta' and markers[2].type=='execution_delta'
    and not json.encode(markers):find('private'), 'only new nonblank argument fragments advance health')

  -- Compaction uses the subscription SSE reader without a presentation stream.
  -- A reconnect and its delay are still observable, but never its discarded text.
  local sse, clock = host.http_sse, host.monotonic_ms
  local tries = 0
  markers = {}
  env.WASM_AGENT_SUBSCRIPTION_TRANSPORT_RETRIES = '1'
  wire.credential_provider = function() return {access='fixture',account_id='fixture'} end
  host.monotonic_ms = function() return 1000 + tries * 100 end
  host.http_sse = function(_, _, _, _, line)
    tries = tries + 1
    if tries == 1 then return json.encode({status=503,body='private refusal'}) end
    local function send(event) line('data: '..json.encode(event)); line('') end
    send({type='response.output_item.added',output_index=0,item={type='message',phase='final_answer'}})
    send({type='response.output_text.delta',output_index=0,delta='private summary'})
    send({type='response.output_item.done',output_index=0,item={type='message',phase='final_answer',
      content={{type='output_text',text='private summary'}}}})
    send({type='response.completed',response={status='completed'}})
    return json.encode({status=200,termination='eof'})
  end
  wire.complete('gpt-6.1-sol',{{role='user',content='private input'}},nil,false,
    {timeout_seconds=10,child_health=function(e) markers[#markers+1]=e end})
  host.http_sse, host.monotonic_ms = sse, clock
  env.WASM_AGENT_SUBSCRIPTION_TRANSPORT_RETRIES = nil
  check(tries==2 and #markers==3 and markers[1].type=='execution_retry' and markers[1].wait_ms==500
    and markers[2].state=='attempting' and markers[2].window_ms==10000 and markers[2].elapsed_ms==100
    and markers[3].type=='execution_delta' and not json.encode(markers):find('private'),
    'silent retry reports only clocks, state and actual fragment markers: '..json.encode(markers))
end

-- O2: pin the execution_attempt inputs to execution.rs::prefill_response_budgets.
-- Only the process cap changes; the stream asks for 132s in both cases.
do
  local stream = host.http_stream
  env.WASM_AGENT_PROVIDER_FIRST_RESPONSE_SECONDS = ''
  for _, case in ipairs({{cap='', ms=120000}, {cap='180', ms=132000}}) do
    env.WASM_AGENT_HTTP_RESPONSE_TIMEOUT = case.cap
    local events = {}
    host.http_stream = function(_, _, _, _, options)
      check(json.decode(options).first_response_seconds == 132, '200k adaptive header request')
      check(#events == 1 and events[1].type == 'execution_attempt' and events[1].timeout_ms == case.ms,
        'effective header budget before transport: ' .. json.encode(events))
      return json.encode({status=200, content='ok', finish_reason='stop', tool_calls={}})
    end
    provider.complete_with(nil, {{role='user',content='fixture'}}, nil, true,
      {context_tokens=200000, child_health=function(e) events[#events+1]=e end})
    check(#events == 2 and events[2].type == 'execution_end' and events[2].meaningful,
      'mock stream completed')
  end
  host.http_stream = stream
  env.WASM_AGENT_HTTP_RESPONSE_TIMEOUT, env.WASM_AGENT_PROVIDER_FIRST_RESPONSE_SECONDS = nil, nil
end

-- ------------------------------------------------------------------ recovery policy
local now = 1000000
local function st(state, detail, at) return { state = state, detail = detail or "", at = at or now - 10 } end
check(recovery.decide(st("unfinished", "an unanswered question"), nil, now), "a killed run is re-driven")
check(recovery.decide(st("failed", "provider_incomplete_stream: partial response preserved"), nil, now),
  "a run whose cuts outlasted the budget is re-driven on restart")
check(not recovery.decide(st("failed", "finish_reason=length"), nil, now), "a landed failure is not")
-- ...and a failure that already said it is a WALL is never re-driven: the agent appends this sentence
-- when one unchanged failure repeats to its ceiling, and re-driving that would be the hot loop the
-- recovery net must not create.
local wall = "run_failed: provider_error - the provider call failed: provider_http_500: broken " ..
  "[the same failure repeated 10 times unchanged; it is not a transient wait any more]"
check(not recovery.decide(st("failed", wall), nil, now),
  "a failure that repeated unchanged is not re-driven")
-- 19/11 12:17 UTC: the run that died in the outage recorded this exact tail and NOTHING resumed it.
-- The agent no longer ends a run on a transient link failure, so this is the safety net for a run that
-- already died that way (an older binary, a kill during the outage): a launcher must be able to
-- continue it.
local outage_tail = "run_failed: provider_error - the provider call failed: provider_http_502: " ..
  '{"error":{"code":"vault_upstream_unreachable","message":"wa-vault could not reach the opencode-go ' ..
  'upstream (gaierror)"}}'
check(recovery.decide(st("failed", outage_tail), nil, now),
  "the 19/11 outage tail is recoverable: 'vault_upstream_unreachable' must match the net")
check(recovery.decide(st("failed", "run_failed: provider_unreachable - the provider could not be reached"), nil, now),
  "a connection that never opened is recoverable too")
check(recovery.decide(st("failed", "provider_http_503: unavailable"), nil, now),
  "a 5xx that ended an older run is recoverable")
check(not recovery.decide(st("answered"), nil, now), "a settled thread is not")
check(not recovery.decide(st("unfinished", "x", now - 7 * 3600), nil, now), "an old abandoned tail is not")
check(not recovery.decide(st("unfinished", "x"), { content = recovery.MARK .. " ..." }, now),
  "one automatic attempt per interruption")
check(not recovery.decide(st("unfinished", "x"), nil, now, { enabled = false }), "WASM_AGENT_AUTO_RECOVER=0")
check(recovery.prompt("r"):find("never repeat an outward action", 1, true), "the prompt forbids blind replay")

-- The CLI entry against a real transcript: a process killed right after the question.
local killed = memory.ensure_session("cut-test", "local", "killed mid run")
local killed_agent = agentlib.new(killed, function() end, "master", "cut-test", "local")
memory.append_turn(killed, { role = "user", content = "deploy the fix" })
local due = recovery.due(killed)
check(due and due.prompt:sub(1, #recovery.MARK) == recovery.MARK, "due() re-drives a killed run")
bodies, script = {}, { { status = 200, content = "re-checked; deployed already", finish_reason = "stop", tool_calls = {} } }
killed_agent.stream = true
ok, reply = pcall(killed_agent.run, killed_agent, due.prompt)
check(ok, "the recovery run answers: " .. tostring(reply))
check(bodies[1]:find("Recovery notice", 1, true), "the recovery run carries note_interruption's notice")
check(recovery.due(killed) == nil, "once answered, nothing is due")

print("stream-cut-recovery ok: " .. checks .. " assertions")
