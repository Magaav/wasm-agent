-- Drive the plain chat prompt and its idle prefetch without a terminal or child process.
local json = dofile('lua/vendor/json.lua')
local now, logs, applied = 100, 0, false
local status_requests = {}
local original = host
host = {
  now = function() return now end,
  log = function() logs = logs + 1 end,
  -- Keep the interpreter's source loader working, but don't read a real ledger setting.
  getenv = function(name)
    if name ~= 'WASM_AGENT_DB' then return original.getenv(name) end
  end,
  read_file = original.read_file,
  sha256 = original.sha256,
  runtime_info = function() return json.encode({binary_path = 'C:/User Name/wa.exe'}) end,
  operation = function(action, raw)
    if action == 'start' then return '{"operation_id":"test"}' end
    if action == 'status' then
      status_requests[#status_requests + 1] = json.decode(raw)
      return json.encode({settled=true, error=now == 100 and 'spawn_failed: private details' or nil,
        code=now == 100 and -1 or 0})
    end
    if action == 'read' then return json.encode({content=now == 100 and '' or '{"views":[]}\r\n'}) end
    error('unexpected operation: ' .. tostring(action))
  end,
}
local output = {}
local idle = dofile('lua/core/idle_reads.lua')
local view = dofile('lua/core/cli_view.lua').new({live = false, register = false,
  out = function(text) output[#output + 1] = text end})
idle.forget()
view:prompt()
local prompt = '❯ '
assert(table.concat(output) == prompt, 'plain prompt must draw before prefetch')

local opts = {apply = function() applied = true end}
-- Direct prints bypass both host.log and the renderer. Capture them on the same prompt line.
local function tick()
  local saved = print
  print = function() output[#output + 1] = '\n' end
  local ok, result = pcall(idle.tick, opts)
  print = saved
  assert(ok, result)
  return result
end
assert(tick().started)
for _ = 1, 2 do assert(tick().in_flight, 'unreadable answer must be retried') end
local result = tick()
assert(logs == 0 and not applied and table.concat(output) == prompt, 'idle failure polluted the prompt')
assert(result.reason == 'answer_unreadable: -1', 'unreadable answer reason lost')
assert(idle._state.diagnostic == 'spawn_failed (code -1)', 'sanitized failure diagnostic lost')
now = now + idle.MAX_AGE
assert(tick().started)
assert(tick().settled and applied and not idle._state.reported and not idle._state.diagnostic,
  'recovery must apply the answer and clear the failure')
assert(#status_requests > 0, 'prefetch never checked status')
for _, request in ipairs(status_requests) do
  assert(request.wait_ms == 0, 'idle status must not wait on the operation')
end
assert(logs == 0 and table.concat(output) == prompt, 'recovery polluted the prompt')
idle.forget()
host = original
print('idle prompt and recovery OK')
