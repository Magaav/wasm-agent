-- Only run by journal_push_native_console with its disposable ledger.
if host.getenv('WA_TEST_WAKE_WRITER') == '1' then
  local memory = dofile('lua/core/memory.lua')
  memory.setup()
  local id = memory.start_session('local', 'chat', {id='wake-proof', user_id='master', node_id='local'})
  local loop = dofile('lua/core/selfloop.lua')
  local result = loop.schedule({in_seconds=600, reason='fixture'}, {user_id='master', role='master', session_id=id})
  assert(result.ok and id == 'wake-proof')
  return
end
local follow = dofile('lua/core/run_follow.lua').new('console')
local seen, ended = {}, nil
local function draw(event) seen[#seen+1] = event.type .. ':' .. event.text end
local hooks = {ended = function(_, state) ended = state end}
local function send(value)
  print(value)
  io.stdout:flush()
end
assert(follow:step(draw, hooks) and follow.push and #seen == 0)
-- No timer-driven step. Each subsequent snapshot needs a native input wake.
for i, kind in ipairs({'delta', 'progress', 'tool_result', 'reply', 'completed'}) do
  if i == 1 then send('armed') end
  local start = host.monotonic_ms()
  host.input_take(5000)
  assert(host.monotonic_ms() - start < 4500, 'missed journal wake')
  local live = follow:step(draw, hooks)
  if i < 5 then
    assert(live and #seen == i and seen[i] == kind .. ':visible', kind)
  else
    assert(not live and ended == kind and #seen == 4)
  end
  send(kind)
end
-- Change sessions without restarting the interpreter. The other session's
-- already committed delta must become visible only in this snapshot.
local other = dofile('lua/core/run_follow.lua').new('other')
assert(other:step(draw, hooks) and other.push)
assert(#seen == 5 and seen[5] == 'delta:hidden')
send('switched')
local start = host.monotonic_ms()
host.input_take(5000)
assert(host.monotonic_ms() - start < 4500, 'missed switched session wake')
assert(other:step(draw, hooks) and #seen == 6 and seen[6] == 'delta:second')
local json = dofile('lua/vendor/json.lua')
assert(json.decode(host.run_journal_arm('')).status == 'fallback')
assert(json.decode(host.run_journal_arm('console')).status == 'snapshot')
assert(json.decode(host.run_journal_arm('console')).status == 'idle')
host.run_journal_arm('')
send('dropped')

-- No admission or event is written during this handshake.
local wakes = dofile('lua/core/run_follow.lua').new('wake-proof')
local pending
local observe = {wakes_changed=function()
  pending = dofile('lua/core/selfloop.lua').summary('wake-proof').pending
end}
assert(not wakes:step(draw, observe) and wakes.push)
send('wake-ready')
start = host.monotonic_ms()
host.input_take(15000)
assert(host.monotonic_ms() - start < 14500, 'no standalone wake notification')
assert(not wakes:step(draw, observe) and pending == 1, 'wake summary not visible')
host.run_journal_arm('')
send('wake-visible')
