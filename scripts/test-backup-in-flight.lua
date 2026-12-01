-- A periodic snapshot in flight is not due again (29/11): the sync tick asks every ~20 s and the completion memo is
-- written only when a snapshot ends, so every tick during one launched another (2-6 a night since 21/11, three
-- concurrent on the laptop). lua/core/backup.lua M.due / M.mark_started.
local paths = dofile('lua/core/paths.lua')
local data = paths.config()
assert(data:find('scratch', 1, true) or data:find('/tmp/', 1, true) or not data:match('/%.wasm%-agent$'),
  'this row writes backup memos; it needs a scratch HOME, not ' .. tostring(data))
local backup = dofile('lua/core/backup.lua')
local dir = data .. '/backups'
host.write_file(dir .. '/.keep', '')
local memo, started = dir .. '/.last-periodic', dir .. '/.last-periodic-started'
local checks = 0
local function check(v, label) assert(v, label); checks = checks + 1 end
local now = os.time()

host.write_file(memo, tostring(now - 90000) .. '\n')            -- the last snapshot is a day old: due
pcall(host.remove_file or function() end, started)
check(backup.due({ interval_s = 86400 }) == true, 'a day-old snapshot is due')

host.write_file(started, tostring(now - 30) .. ' op-test-1\n')    -- one launched 30 s ago: the next tick must not launch
local due, why = backup.due({ interval_s = 86400 })
check(due == false and type(why) == 'table' and why.in_flight_s ~= nil, 'a snapshot in flight is not due again')

host.write_file(memo, tostring(now) .. '\n')                      -- it completed: the completion memo decides
due, why = backup.due({ interval_s = 86400 })
check(due == false and why.elapsed_s ~= nil, 'after it completes the interval decides, not the start')

host.write_file(memo, tostring(now - 90000) .. '\n')            -- a start older than the hold (the op timed out)
host.write_file(started, tostring(now - backup.STARTED_HOLD_S - 5) .. ' op-test-2\n')
check(backup.due({ interval_s = 86400 }) == true, 'a start past its hold is retried, not a day later')

backup.mark_started('op-test-3')                                     -- the launcher's own writer records a start
local text = host.read_file(started) or ''
check(text:match('^%d+ op%-test%-3'), 'mark_started records the time and the operation: ' .. text)
print('backup in flight ok (' .. checks .. ' checks)')
