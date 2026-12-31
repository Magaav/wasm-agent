-- The real chat -> agent -> tools.tui_refresh() -> idle prompt path, with a simulated provider
-- and editor. Stop at the re-exec boundary: never replace the test process.
local json = dofile('lua/vendor/json.lua')
local getenv = host.getenv
local env = { WASM_AGENT_PROVIDER='opencode-go', WASM_AGENT_LLM_API_KEY='fixture-tui-refresh',
  WASM_AGENT_LLM_MODEL='deepseek-v4.1-flash', WASM_AGENT_PI_MODELS_STORE='missing-fixture-store',
  WASM_AGENT_CLI_OPENING='off', WASM_AGENT_CLI_VIEW='live', WA_SKIP_UPDATE_CHECK='1', WA_CLI_RESTARTS='' }
host.getenv = function(key) return env[key] or getenv(key) end
host.http = function() error('unexpected network') end
host.operation = function() return '{"ok":false,"error":"fixture offline"}' end
host.binary_changed = function() return '{"changed":false}' end
local memory = dofile('lua/core/memory.lua'); memory.setup()
local tools = dofile('lua/core/tools.lua')
local restart = dofile('lua/core/cli_restart.lua')
local sid = memory.start_session('', 'chat', {user_id='master'})
local ctx = {session_id=sid, user_id='master'}
local function refresh(args, role)
  return tools.dispatch(memory, 'tui_refresh', args or {}, role or 'master', ctx)
end
assert(tools.has_effect('tui_refresh'))
assert(refresh().error == 'tui_not_attached')
ctx.tui_refresh = {}
assert(refresh({}, 'guest').error == 'forbidden_for_role:guest')
assert(refresh({session_id='other'}).error == 'unknown_argument:session_id')
env.WA_CLI_RESTARTS = '3:' .. math.floor(host.now())
assert(refresh().error == 'tui_refresh_limit' and not next(ctx.tui_refresh))
env.WA_CLI_RESTARTS = ''
assert(refresh().queued)
assert(not restart.reason(ctx.tui_refresh, 'other'), 'a switch must not restart a different session')
assert(not restart.reason({}, sid), 'another terminal cannot pick up the request')
assert(restart.reason(ctx.tui_refresh, sid))

local requests, result = 0, nil
host.http_stream = function(_, _, _, body)
  requests = requests + 1
  if requests == 1 then
    local args = {code='return [await tools.tui_refresh(), await tools.tui_refresh()]'}
    return json.encode({status=200, content='', stream_complete=true, finish_reason='tool_calls',
      tool_calls={{id='call-refresh', type='function', ['function']={name='run', arguments=json.encode(args)}}}})
  end
  for _, row in ipairs(json.decode(body).messages) do
    if row.role == 'tool' then result = row.content end
  end
  return json.encode({status=200, content='Answered before restart.', stream_complete=true, finish_reason='stop'})
end
host.isatty = function() return true end
host.terminal_size = function() return '{"columns":100,"rows":30}' end
host.terminal_write = function() return true end
host.input_start = function() return '{"started":true,"editor":true}' end
host.input_editor = function() return true end
host.input_stop = function() end
local now, offset, checks = host.now, 0, 0
host.now = function() return now() + offset end
host.input_idle = function()
  checks = checks + 1
  if checks == 1 then return '{"idle":false,"draft_empty":false}' end
  if checks == 2 then return '{}' end -- an unreadable idle state is not permission to discard input
  return '{"idle":true}'
end
host.input_take = function(ms)
  if ms > 0 then offset = offset + restart.CHECK_SECONDS end
  return json.encode({lines={}, eof=offset > 10})
end
local resumed, carried
host.cli_reexec = function(args, vars)
  resumed, carried = json.decode(args), json.decode(vars)
  error('fixture reached re-exec', 0)
end
local ok, why = pcall(dofile('lua/core/chat.lua').run, {'chat', '--resume', sid, 'Refresh this terminal.'})
assert(not ok and why == 'fixture reached re-exec', tostring(why) .. ': ' .. tostring(result))
local _, queued = result:gsub('"queued":true', '')
assert(requests == 2 and queued == 2, result)
assert(checks == 3 and memory.session_state(sid).state == 'answered', 'wait for answer and positive idle')
assert(resumed[1] == 'chat' and resumed[2] == '--resume' and resumed[3] == sid)
assert(carried.WA_CLI_RESTARTS:match('^1:') and carried.WA_CLI_RESTARTED:find('TUI refresh'))
print('tui refresh ok (two queued requests, one idle restart of the same session)')
