local json = dofile('lua/vendor/json.lua')
local now, logs, applied = 100, 0, false
local original = host
host = setmetatable({
  now = function() return now end,
  log = function() logs = logs + 1 end,
  runtime_info = function() return json.encode({binary_path = 'C:/User Name/wa.exe'}) end,
  operation = function(action)
    if action == 'start' then return '{"operation_id":"test"}' end
    if action == 'status' then return json.encode({settled=true, error=now == 100 and 'spawn_failed: private details' or nil, code=now == 100 and -1 or 0}) end
    return json.encode({content=now == 100 and '' or '{"views":[]}\r\n'})
  end,
}, { __index = original })
local idle = dofile('lua/core/idle_reads.lua')
idle.forget()
local opts = {apply = function() applied = true end}
assert(idle.tick(opts).started)
assert(idle.tick(opts).in_flight)
assert(idle.tick(opts).in_flight)
local result = idle.tick(opts)
assert(logs == 0 and not applied, 'idle failure polluted the prompt')
assert(result.reason == 'answer_unreadable: -1')
assert(idle._state.diagnostic == 'spawn_failed (code -1)')
now = now + idle.MAX_AGE
assert(idle.tick(opts).started)
assert(idle.tick(opts).settled and applied and not idle._state.reported and not idle._state.diagnostic)
print('idle prompt and recovery OK')
host = original
