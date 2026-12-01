-- A BODY THAT WENT QUIET MID-ANSWER IS A PAUSE, NOT AN ENDING (mission body-timeout-never-ends-a-run, item 3).
--
-- Measured 01/12: ten assistant rows "run_failed: provider_error - the provider call failed:
-- provider_error: timeout: receive body" in six sessions, one attempt each and no provider_retry between -
-- the class matched the generic transient text but that budget is OPT-IN and therefore 0, so nothing retried
-- and the turn ended with everything it had done lost from the model's view.
--
-- What is pinned here:
--   * the failure is its own class, matched from the transport's words AND from the host's marker, and it is
--     not a response timeout, not an unknown failure, and not a wall that repetition bounds;
--   * its budget is UNBOUNDED by default (Victor 01/12: "if provider hangs, it should keep on retrying until
--     it gets back and we keep on moving seamlessly"), 1..30 s backoff, bounded only by name
--     (WASM_AGENT_PROVIDER_BODY_RETRIES) or off (WASM_AGENT_PROVIDER_RETRIES=0);
--   * the same step is asked again - one question, one owner - and the run answers once the provider comes back;
--   * a stall that survives a bounded budget says how many replays it took, instead of reading like the first
--     quiet second of the run.
--
-- Hermetic: the provider is replaced before the agent runs; no paid call, no network.
local native_getenv=host.getenv
local overrides={WASM_AGENT_LLM_API_KEY='test-only',WASM_AGENT_PROVIDER='opencode-go',
  WASM_AGENT_LLM_MODEL='deepseek-v4.1-flash',WASM_AGENT_PI_MODELS_STORE='missing-test-store',
  WASM_AGENT_CONTEXT_BUDGET='0',WASM_AGENT_PROVIDER_RETRIES=nil}
local cleared={WASM_AGENT_PROVIDER_FIRST_RESPONSE_SECONDS=true,WASM_AGENT_PROVIDER_RESPONSE_RETRIES=true,
  WASM_AGENT_PROVIDER_BODY_RETRIES=true}
host.getenv=function(key)
  if overrides[key]~=nil then return overrides[key] end
  if cleared[key] then return nil end
  return native_getenv(key)
end
host.http=function() error('unexpected HTTP in hermetic test') end
host.http_stream=host.http
local slept_ms=0
local real_sleep=host.sleep
host.sleep=function(ms) slept_ms=slept_ms+(tonumber(ms) or 0) end

local memory=dofile('lua/core/memory.lua'); memory.setup()
local original_dofile=dofile
local provider=dofile('lua/core/provider.lua')
dofile=function(path) if path=='lua/core/provider.lua' then return provider end return original_dofile(path) end
local agentlib=original_dofile('lua/core/agent.lua')
dofile=original_dofile

local checks=0
local function check(ok,message) assert(ok,message); checks=checks+1 end
local function session(title) return memory.start_session('',title,{user_id='master',node_id='',title=title}) end
local usage={prompt_tokens=1000,completion_tokens=20,total_tokens=1020}

-- The two shapes the transport and the host produce. The host's marker also names the bound, its size and the
-- request's total's owner (host.rs, http_transport::StreamControl::explain).
local transport_body='lua/core/provider.lua:1861: provider_error: timeout: receive body'
local host_body='provider_error: timeout: receive body (provider_body_stalled: no bytes for 180 s, the idle bound, '
  ..'after 111.3 s of the request; the request is bounded by a total of 3600 s from http_stream(seconds=3600), '
  ..'and nothing that was cut off was executed)'
local request_deadline='provider_error: timeout: global (the request\'s own deadline of 3600 s from '
  ..'http_stream(seconds=3600) expired after 3600 s)'

-- ------------------------------------------------------------------ its own class, and only its own
check(provider.is_body_timeout(transport_body),'the transport wording is a body stall')
check(provider.is_body_timeout(host_body),'the host marker is a body stall, whatever words the transport used')
check(provider.is_body_timeout('... provider_error: timeout: receive body (provider_body_stalled: no bytes for 180 s)'),
  'the marker alone is enough')
check(not provider.is_body_timeout('provider_error: timeout: receive response (provider_stalled: no response within 90s)'),
  'a lost response is a different class')
check(not provider.is_body_timeout('provider_error: timeout: connect'),'a connect timeout is a different class')
check(not provider.is_body_timeout('provider_http_503: unavailable'),'an HTTP answer is not a stall')
check(not provider.is_response_timeout(host_body),'and a body stall is not a response timeout')
check(not provider.is_transient(host_body),
  'the generic opt-in transient bucket does not claim it: that bucket defaults to 0, which is how this ended runs')
check(not provider.is_unknown_failure(host_body),'and it is not an unclassified failure either')
check(not provider.repeats_are_a_wall(host_body),
  'an identical stall is not a wall: the text repeats exactly when the provider is hanging')
check(provider.is_request_deadline(request_deadline),
  'a request whose own deadline expired in the body is named, not retried: the budget it spent is gone')
check(not provider.is_body_timeout(request_deadline),'and that is not a stall')

-- ------------------------------------------------------------------ the budget and its wait
check(provider.body_timeout_retries()==math.huge,
  'unbounded while it stays a stall, by default: '..tostring(provider.body_timeout_retries()))
overrides.WASM_AGENT_PROVIDER_BODY_RETRIES='2'
check(provider.body_timeout_retries()==2,'the operator can bound it by name: '
  ..tostring(provider.body_timeout_retries()))
overrides.WASM_AGENT_PROVIDER_RETRIES='0'
check(provider.body_timeout_retries()==0,'and the general off-switch turns it off: '
  ..tostring(provider.body_timeout_retries()))
overrides.WASM_AGENT_PROVIDER_RETRIES=nil
overrides.WASM_AGENT_PROVIDER_BODY_RETRIES=nil
local first=provider.body_timeout_backoff_ms(1)
local second=provider.body_timeout_backoff_ms(2)
check(first>=750 and first<=1250,'the first wait is about 1 s, jittered: '..first)
check(second>=1500 and second<=2500,'the second is about 2 s: '..second)
-- The cap is on the WAIT (after the jitter), sampled: one call is a coin flip on a cap applied before the jitter
-- (01/12: red on 0afded70 and on its parent; the message, a second call, printed 27896). 500 draws make it certain.
local worst, worst_unknown = 0, 0
for _ = 1, 500 do
  worst = math.max(worst, provider.body_timeout_backoff_ms(12))
  worst_unknown = math.max(worst_unknown, provider.unknown_backoff_ms(12))
end
check(worst<=30000,'and the wait is capped at 30 s, jitter included (worst of 500): '..worst)
check(worst>=22500,'and the cap is still a wait worth having (worst of 500): '..worst)
check(worst_unknown<=30000,'an unclassified failure waits under the same cap (worst of 500): '..worst_unknown)

-- ------------------------------------------------------------------ the turn answers after the stalls
local sid=session('provider-body-stall')
local events={}
local bot=agentlib.new(sid,function(event) events[#events+1]=event end,'master','master','')
local calls=0
local asked={}
provider.complete_with=function(model,messages,tools,stream,opts)
  calls=calls+1
  asked[calls]={count=#messages,last=tostring(messages[#messages] and messages[#messages].content or '')}
  if calls<3 then error(host_body) end
  return {content='answered after the quiet body',tool_calls={},finish_reason='stop',usage=usage}
end
slept_ms=0
local reply=bot:run('answer even though the body went quiet twice')
check(reply=='answered after the quiet body','the turn answers once the provider comes back: '..tostring(reply))
check(calls==3,'two replays of the same step: '..tostring(calls))
check(slept_ms>=1500,'the replays waited before asking again: '..tostring(slept_ms)..' ms')
check(asked[1] and asked[2] and asked[1].count==asked[2].count and asked[1].last==asked[2].last,
  'the same question is asked again - one question, one owner, nothing duplicated into the context')
local said,named,uncapped=false,false,false
for _,event in ipairs(events) do
  if event.type=='status' and tostring(event.text):find('went quiet mid-answer',1,true) then
    said=true
    if tostring(event.text):find('no limit',1,true) then uncapped=true end
    if tostring(event.text):find('asking the same question again',1,true) then named=true end
  end
end
check(said,'the run says the body went quiet, in one status line per replay')
check(named,'and says what it is doing about it')
check(uncapped,'and says the budget is uncapped, so a reader knows Esc is the lever')

-- ------------------------------------------------------------------ a stall that survives its budget
overrides.WASM_AGENT_PROVIDER_BODY_RETRIES='2'
local stuck=session('provider-body-stall-bounded')
local stuck_bot=agentlib.new(stuck,function() end,'master','master','')
local stuck_calls=0
provider.complete_with=function() stuck_calls=stuck_calls+1; error(host_body) end
slept_ms=0
local ok,problem=pcall(stuck_bot.run,stuck_bot,'never answers')
check(not ok,'a body that never comes back fails the turn once its budget is spent')
check(tostring(problem):find('the body stalled again after 2 replay(s)',1,true)~=nil,
  'the failure counts the replays instead of reading like the first quiet second: '..tostring(problem))
check(stuck_calls>=3,'the request was asked again, not silently abandoned: '..tostring(stuck_calls))
overrides.WASM_AGENT_PROVIDER_BODY_RETRIES=nil

-- ------------------------------------------------------------------ the off-switch is respected
overrides.WASM_AGENT_PROVIDER_RETRIES='0'
local off=session('provider-body-stall-off')
local off_bot=agentlib.new(off,function() end,'master','master','')
local off_calls=0
provider.complete_with=function() off_calls=off_calls+1; error(host_body) end
local off_ok,off_problem=pcall(off_bot.run,off_bot,'do not replay')
check(not off_ok,'the operator off-switch still fails the turn')
check(tostring(off_problem):find('the body stalled again',1,true)==nil,
  'and with the switch off nothing claims to have replayed: '..tostring(off_problem))
overrides.WASM_AGENT_PROVIDER_RETRIES=nil

host.sleep=real_sleep
print(string.format('ok provider-body-stall-retry: %d checks',checks))
