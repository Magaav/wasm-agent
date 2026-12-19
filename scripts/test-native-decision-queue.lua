-- Native Responses -> agent -> chat queue, with host I/O and the counted effect faked.
-- WA_DECISION_QUEUE_DEADLINE=1 simulates a deadline; WA_DECISION_QUEUE_LIVE=1 streams runaway padding.
-- The next line arrives during the unfinished decision, not between calls to chat.
local guard = dofile('scripts/lib/scratch-home.lua').guard('test-native-decision-queue.lua'); assert(not guard, guard)
local json = dofile('lua/vendor/json.lua')
local store = dofile('lua/core/paths.lua').data() .. '/decision-fixture/credentials.json'
local live = host.getenv('WA_DECISION_QUEUE_LIVE') == '1'
local deadline = host.getenv('WA_DECISION_QUEUE_DEADLINE') == '1'
local failure = deadline and 'subscription_timeout:' or 'subscription_stream_truncated:'
local model = 'gpt-6.2-sol'
local vault = 'http://127.0.0.1:8810'
local env = {
  WASM_AGENT_PROVIDER='openai-sub',
  WASM_AGENT_REASONING='low', WASM_AGENT_VAULT_URL=vault,
  WASM_AGENT_OPENCODE_GO_VAULT_URL=vault, WASM_AGENT_SUBSCRIPTION_TIMEOUT=deadline and '1' or '3600',
  WASM_AGENT_SUBSCRIPTION_TRANSPORT='', WASM_AGENT_OPENAI_SUB_STORE=store,
  WASM_AGENT_SUBSCRIPTION_TRANSPORT_RETRIES=live and '1' or '0', WASM_AGENT_PROVIDER_RETRIES='0',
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
-- Background chat checks get inert responses; the vault advertises no providers or MCP entries.
local releases = 'https://api.github.com/repos/Magaav/wasm-agent/releases'
host.http = function(method, url, _, body)
  if method == 'GET' and url == vault..'/status' and body == '' then
    return json.encode({status=200, body=json.encode({providers={}, mcp={}})})
  end
  if method == 'GET' and (url == releases..'/latest' or url == releases..'?per_page=100&page=1') then
    return '{"status":503,"body":"fixture offline"}'
  end
  return forbidden('HTTP '..tostring(method)..' '..tostring(url))()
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
tools.dispatch = function(_, name, args)
  if name == 'read' and args.path == 'count-earlier' then
    effects = effects + 1
    return {ok=true, content='earlier effect recorded'}
  elseif name == 'read' and args.path == 'never-dispatch' then
    incomplete = incomplete + 1
    return {ok=true}
  end
  return forbidden('tool dispatch '..tostring(name))()
end
dofile = function(path)
  if path == 'lua/core/tools.lua' then return tools end
  return load(path)
end

local tick = 0
if live or deadline then host.monotonic_ms = function() return tick end end
local asks, fixture_errors = 0, {}
local function witness(ok, message)
  if not ok then fixture_errors[#fixture_errors+1] = message end
end
host.http_sse = function(method, url, _, body, line, timeout)
  if method ~= 'POST' or url ~= 'https://chatgpt.com/backend-api/codex/responses' then
    return forbidden('SSE '..tostring(method)..' '..tostring(url))()
  end
  asks = asks + 1
  if asks > 3 then return '{"status":403,"termination":"http_error"}' end
  if deadline then witness(timeout == 1, 'unexpected SSE deadline budget: '..tostring(timeout)) end
  local req = json.decode(body)
  witness(req.model == model and req.reasoning and req.reasoning.effort == 'low', 'not Sol low')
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
      if live then
        -- An unfinished call degenerates into spaces and newlines. Every line is live;
        -- the old reader waited for a disconnect, then re-asked WITHOUT the queued text.
        send({type='response.function_call_arguments.delta',output_index=0,delta='{"path":"unfinished'})
        for i=1,4500 do
          tick = i * 10
          local ok = pcall(send,{type='response.function_call_arguments.delta',output_index=0,
            delta=string.rep(' ',70+i%10)..'\n'})
          if not ok then
            return '{"status":200,"termination":"line_callback_failed","error":"fixture callback stopped"}'
          end
        end
        witness(false,'live argument padding still accepted after '..tick..'ms')
        return '{"status":200,"termination":"read_failed","error":"Peer disconnected"}'
      end
      if deadline then
        tick = tick + 1001
        local ok, err = pcall(line, ': fixture heartbeat')
        witness(not ok and tostring(err):find(failure,1,true), 'SSE callback did not enforce deadline')
        return '{"status":200,"termination":"line_callback_failed","error":"fixture callback stopped"}'
      end
      -- Even valid-looking arguments are not dispatchable before item/response commit.
      return '{"status":200,"termination":"eof"}'
    end
    send({type='response.output_item.done',output_index=0,item=item})
  else
    witness(delivered and body:find(next_turn,1,true), 'third request did not take queued input')
    if live then
      witness(not body:find('never-dispatch',1,true), 'replayed partial tool')
      witness(body:find('earlier effect recorded',1,true), 'lost the prior tool result')
    end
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
assert(dofile('lua/core/provider.lua').set_model(model))
local sid = memory.start_session('', 'native decision queue', {user_id='master'})
assert(dofile('lua/core/chat.lua').run({'chat','--session',sid}) == 0, 'chat did not exit at fixture EOF')
local failed, answered, truncated, yielded, padded
for _, event in ipairs(dofile('lua/core/telemetry.lua').events(sid,0,200).events) do
  if event.kind == 'step' and event.phase == 'end' and event.payload.outcome == 'steering_boundary' then
    yielded = event.run_id
  elseif event.kind == 'subscription_transport' and event.phase == 'attempt'
    and event.payload.recovery_class == 'argument_padding' then
    padded = event.run_id
  elseif event.kind == 'subscription_transport' and event.phase == 'attempt'
    and tostring(event.payload.error):find('subscription_stream_truncated:',1,true) then
    truncated = event.run_id
  elseif event.kind == 'step' and event.phase == 'end' and event.payload.outcome == 'provider_failed' then
    failed = event.run_id
  elseif event.kind == 'step' and event.phase == 'end' and event.payload.outcome == 'answered' then
    answered = event.run_id
  end
end
local named, reply = false, false
for _, row in ipairs(memory.session_messages(sid,{limit=20})) do
  local text = tostring(row.content)
  named = named or (text:find('run_failed:',1,true) and text:find(failure,1,true))
  reply = reply or (row.role == 'assistant' and text == 'Queued turn answered.')
end
witness(asks == 3, 'expected exactly three requests, got '..asks)
witness(effects == 1 and incomplete == 0, ('dispatch counts: earlier=%d incomplete=%d'):format(effects,incomplete))
if live then
  local queued = 0
  witness(padded and padded == yielded and yielded == answered, 'padding did not yield and answer in the same run')
  for _,row in ipairs(memory.session_messages(sid,{limit=20})) do
    if row.role == 'user' and row.content == next_turn then queued = queued + 1 end
  end
  witness(tick > 0 and tick < 3000, 'late or missing padding guard')
  witness(reply and not failed and queued == 1, 'expected a single durable steer, no failed run')
  witness(#unexpected == 0, 'unexpected capabilities: '..table.concat(unexpected, ', '))
  assert(#fixture_errors == 0, table.concat(fixture_errors, string.char(10)))
  print('ok native-decision-queue: live response yielded at '..tick..'ms, one prior effect, no partial dispatch')
  return
end
if not deadline then witness(truncated and truncated == failed, 'missing truncation attempt telemetry') end
witness(named, 'first run did not settle with '..failure)
witness(reply and failed and failed ~= '' and answered and answered ~= '' and failed ~= answered,
  'queued reply did not settle under a distinct run ID: '..tostring(failed)..' / '..tostring(answered))
witness(#unexpected == 0, 'unexpected capabilities: '..table.concat(unexpected, ', '))
assert(#fixture_errors == 0, table.concat(fixture_errors, string.char(10)))
print('ok native-decision-queue: '..failure..' distinct queued answer, one prior effect, no partial dispatch')
