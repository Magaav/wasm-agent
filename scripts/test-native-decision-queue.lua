-- Native Responses -> agent -> chat queue, with only the host reader, SSE and effect faked.
-- The next line arrives during the unfinished decision, not between calls to chat.
local guard = dofile('scripts/lib/scratch-home.lua').guard('test-native-decision-queue.lua'); assert(not guard, guard)
local json = dofile('lua/vendor/json.lua')
local store = dofile('lua/core/paths.lua').data() .. '/decision-fixture/credentials.json'
local env = {
  WASM_AGENT_PROVIDER='openai-sub',
WASM_AGENT_REASONING='low',
  WASM_AGENT_SUBSCRIPTION_TRANSPORT='', WASM_AGENT_OPENAI_SUB_STORE=store,
  WASM_AGENT_SUBSCRIPTION_TRANSPORT_RETRIES='0', WASM_AGENT_PROVIDER_RETRIES='0',
  WASM_AGENT_RUN_FAILURE_WAKE_SECONDS='0', WASM_AGENT_CONTEXT_BUDGET='0',
}
local getenv = host.getenv
host.getenv = function(key) return env[key] or getenv(key) end
assert(host.write_file(store, json.encode({version=1, provider='openai-codex', type='oauth',
  access='fixture', refresh='fixture', expires=host.now()*1000+3600000, account_id='fixture'})))
local unexpected = {}
local function forbidden(kind)
  return function()
    unexpected[#unexpected+1] = kind
    error('unexpected ' .. kind)
  end
end
host.http_stream = forbidden('HTTP stream')
-- Background chat checks get inert local responses; nothing leaves this process.
local releases = 'https://api.github.com/repos/Magaav/wasm-agent/releases'
host.http = function(method, url)
  if method == 'GET' and (url == releases..'/latest' or url == releases..'?per_page=100&page=1') then
    return '{"status":503,"body":"fixture offline"}'
  end
  return forbidden('HTTP '..tostring(url))()
end
host.operation = function(action, raw)
  local args = json.decode(raw).args or {}
  if action == 'start' and (args[1] == 'idle-reads' or (args[1] == '--db' and args[3] == 'idle-reads')) then
    return '{"ok":false,"error":"fixture offline"}'
  end
  return forbidden('operation '..tostring(action))()
end
host.sleep = function() end

local first, next_turn = 'Synthetic first turn', 'Synthetic queued turn'
local buffered, delivered = {first}, false
host.isatty = function(stream) return stream == "stdin" end
host.input_start = function() return '{"started":true}' end
host.input_stop = function() end
host.input_take = function()
  local lines = buffered
  buffered = {}
  if lines[1] == next_turn then delivered = true end
  return json.encode({lines=lines, now={false}, eof=delivered, running=not delivered})
end

local effects, incomplete = 0, 0
local load = dofile
local tools = load('lua/core/tools.lua')
local dispatch = tools.dispatch
tools.dispatch = function(memory, name, args, ...)
  if name == 'read' and args.path == 'count-earlier' then
    effects = effects + 1
    return {ok=true, content='earlier effect recorded'}
  elseif name == 'read' and args.path == 'never-dispatch' then
    incomplete = incomplete + 1
    return {ok=true}
  end
  return dispatch(memory, name, args, ...)
end
dofile = function(path)
  if path == 'lua/core/tools.lua' then return tools end
  return load(path)
end

local asks, fixture_errors = 0, {}
local function witness(ok, message)
  if not ok then fixture_errors[#fixture_errors+1] = message end
end
host.http_sse = function(method, url, _, body, line)
  asks = asks + 1
  assert(asks <= 3, 'decision exceeded fixture request budget')
  witness(method == 'POST' and url:find('/codex/responses',1,true), 'not native Responses')
  local req = json.decode(body)
  witness(req.model == 'gpt-6.1-sol' and req.reasoning and req.reasoning.effort == 'low', 'not Sol low')
  local id = 'synthetic-' .. asks
  local function send(event)
    line('data: ' .. json.encode(event)); line('')
  end
  send({type='response.created',response={id=id}})
  if asks <= 2 then
    local item = {type='function_call', id='fc-'..id, call_id='call-'..id, name='read',
      arguments=json.encode({path=asks==1 and 'count-earlier' or 'never-dispatch'})}
    send({type='response.output_item.added',output_index=0,item=item})
    if asks == 2 then
      witness(effects == 1, 'second decision did not follow the earlier effect')
      buffered = {next_turn}
      -- Even valid-looking arguments are not dispatchable before item/response commit.
      return '{"status":200,"termination":"eof"}'
    end
    send({type='response.output_item.done',output_index=0,item=item})
  else
    witness(delivered and body:find(next_turn,1,true), 'third request did not take queued input')
    local item = {type='message',id='msg-'..id,phase='final_answer',
      content={{type='output_text',text='Queued turn answered.'}}}
    send({type='response.output_item.added',output_index=0,item=item})
    send({type='response.output_text.delta',output_index=0,delta='Queued turn answered.'})
    send({type='response.output_item.done',output_index=0,item=item})
  end
  send({type='response.completed',response={id=id,status='completed',usage={input_tokens=100,output_tokens=20}}})
  return '{"status":200,"termination":"eof"}'
end

local memory = dofile('lua/core/memory.lua'); memory.setup()
assert(dofile('lua/core/provider.lua').set_model('gpt-6.1-sol'))
local sid = memory.start_session('', 'native decision queue', {user_id='master'})
assert(dofile('lua/core/chat.lua').run({'chat','--session',sid}) == 0, 'chat did not exit at fixture EOF')
local failed, answered
for _, event in ipairs(dofile('lua/core/telemetry.lua').events(sid,0,200).events) do
  if event.kind == 'subscription_transport' and event.phase == 'attempt'
    and tostring(event.payload.error):find('subscription_stream_truncated:',1,true) then
    failed = event.run_id
  elseif event.kind == 'step' and event.phase == 'end' and event.payload.outcome == 'answered' then
    answered = event.run_id
  end
end
local named, reply = false, false
for _, row in ipairs(memory.session_messages(sid,{limit=20})) do
  local text = tostring(row.content)
  named = named or (text:find('run_failed:',1,true) and text:find('subscription_stream_truncated:',1,true))
  reply = reply or (row.role == 'assistant' and text == 'Queued turn answered.')
end
witness(asks == 3, 'expected exactly two first-turn requests and one queued request, got '..asks)
witness(effects == 1 and incomplete == 0, ('dispatch counts: earlier=%d incomplete=%d'):format(effects,incomplete))
witness(named, 'first run did not settle with named truncation')
witness(reply and failed and failed ~= '' and answered and answered ~= '' and failed ~= answered,
  'queued reply did not settle under a distinct run ID: '..tostring(failed)..' / '..tostring(answered))
witness(#unexpected == 0, 'unexpected capabilities: '..table.concat(unexpected, ', '))
assert(#fixture_errors == 0, table.concat(fixture_errors, string.char(10)))
print('ok native-decision-queue: named truncation, distinct queued answer, one prior effect, no partial dispatch')
