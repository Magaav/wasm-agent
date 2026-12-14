-- factory-boring item 31 (measured 13-14/12): a backgrounded timer - a `sleep` - settled and woke its session for
-- a turn about nothing. This row pins lua/core/handle_wake.lua: the settle of a call whose whole work is waiting
-- schedules no wake (and is not polled again), while a settle of real work still schedules exactly one.
local why_home = dofile('scripts/lib/scratch-home.lua').guard('test-timer-settle-no-wake.lua')
if why_home then print('REFUSED ' .. why_home); os.exit(2) end
local json = dofile('lua/vendor/json.lua')
local memory = dofile('lua/core/memory.lua'); memory.setup()
dofile('lua/core/selfloop.lua').setup()
local wake = dofile('lua/core/handle_wake.lua')

local checks = 0
local function check(value, label) checks = checks + 1; if not value then error(label, 2) end end
local function wakes(op)
  local raw = host.sql_query('SELECT id FROM self_wakes WHERE id=?', json.encode({ 'handle:' .. op }))
  return type(raw) == 'string' and json.decode(raw) or raw
end

for _, case in ipairs({
  { tool = 'sleep' }, { tool = 'bash', command = 'sleep 30' }, { tool = 'bash', command = '  sleep 2.5;' },
  { tool = 'operation', command = 'sleep 5m' },
}) do
  check(wake.timer_only(case), 'a pure timer: ' .. json.encode(case))
end
for _, case in ipairs({
  { tool = 'bash', command = 'sleep 30; make build' }, { tool = 'bash', command = 'cargo build' },
  { tool = 'bash', command = 'sleep $N' }, { tool = 'subagent' }, {},
}) do
  check(not wake.timer_only(case), 'real work: ' .. json.encode(case))
end

local sid = memory.start_session('', 'timer settle', { user_id = 'master' })
local timer = { op = 'op-timer-' .. host.uuid(), tool = 'bash', command = 'sleep 30', state = 'done' }
check(wake.schedule(sid, 'scope-timer', timer, { code = 0, stdout = '' }) == true,
  'a timer settle answers true, so the sweep marks it once and does not poll it again')
check(#wakes(timer.op) == 0, 'and no wake row exists for it')

local work = { op = 'op-work-' .. host.uuid(), tool = 'bash', command = 'make build', state = 'done' }
check(wake.schedule(sid, 'scope-timer', work, { code = 0, stdout = 'built' }) == true, 'real work is scheduled')
check(#wakes(work.op) == 1, 'and exactly one wake row exists for it')

print(json.encode({ ok = true, checks = checks }))
