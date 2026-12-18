-- Only run by journal_push_native_console with its disposable ledger.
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
host.run_journal_arm('')
