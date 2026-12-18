-- EVERY SUBSCRIPTION SIDE BY SIDE (29/11, Victor's screenshot: /status paged to 1/2 and opencode-go's rows went to
-- page 2 under its bare name). lua/core/status.lua columns_for / side_by_side.
local status = dofile('lua/core/status.lua')
local checks = 0
local function check(ok, label) assert(ok, label); checks = checks + 1 end
local now = 1796000000
local function blk(title, usage) return status.limit_block(usage, { title = title, now = now, width = 34 }) end
local a = blk('anthropic', { rolling = { percent = 1, resetsAt = now + 3600 }, weekly = { percent = 5, resetsAt = now + 86400 * 6 } })
local o = blk('opencode-go', { rolling = { percent = 0, resetsAt = now + 3600 }, weekly = { percent = 0, resetsAt = now + 86400 },
  monthly = { percent = 78, resetsAt = now + 86400 * 18 } })
local c = { 'claude-cli', '  limits: shown after its first reply' }

check(status.columns_for(3, 116) == 3, 'three fit at 116 columns: ' .. status.columns_for(3, 116))
check(status.columns_for(3, 80) == 2, 'two fit at 80')
check(status.columns_for(3, 60) == 1, 'one at 60')
local rows = status.side_by_side({ a, c, o }, 3, 36)
check(rows[1] == '', 'a blank line before the row of blocks')
check(#rows == 1 + math.max(#a, #c, #o), 'one row of blocks is as tall as the tallest: ' .. #rows)
check(rows[2]:find('anthropic', 1, true) and rows[2]:find('claude-cli', 1, true) and rows[2]:find('opencode-go', 1, true),
  'the three names share the first line: ' .. rows[2])
local widest = 0
for _, r in ipairs(rows) do widest = math.max(widest, status.visible_cells(r)) end
check(widest <= 116, 'no row is wider than the panel: ' .. widest)
local stacked = status.side_by_side({ a, c, o }, 1, nil)
check(#stacked == 3 + #a + #c + #o, 'one per row stacks, a blank line between')
-- A separate provider has its own two-day-old 7d. Never present it as ChatGPT usage.
local load_file, clock = dofile, host.now
local reads, generation = 0, 1
local fake = {
  settings = function() return { provider = 'openai-sub', model = 'test' } end,
  configured = function() return true end,
  reasoning = function() return { selected = 'high' } end,
  providers = function() return { { id = 'openai-sub' }, { id = 'anthropic', api_key = 'fixture', limits_from_replies = true } } end,
  limits = function(id)
    reads = reads + 1
    if id ~= 'openai-sub' then return { weekly = { percent = 90 } }, nil, 172800 end
    return { weekly = { percent = 58, resetsAt = now + 86400 }, rolling = { percent = 67, resetsAt = now + 10 } }
  end,
}
dofile = function(path)
  if path == 'lua/core/provider.lua' then return fake end
  if path == 'lua/core/openai_sub_auth.lua' then return { identity = function() return { generation = generation } end } end
  if path == 'lua/core/telemetry.lua' then return {} end
  return load_file(path)
end
host.now = function() return now end
local panel = dofile('lua/core/status.lua')
for _, width in ipairs({ 116, 34, 24 }) do
  local text = panel.session_report('fixture', { width = width, limits_marker = width ~= 116 })
  local _, count = text:gsub('7d ', '')
  check(count == 1 and text:match('5h .-67%%.-7d .-58%%') and not text:find('2 d ago'), text)
  for line in text:gmatch('[^\n]+') do
    if line:match('^%d[hd] ') then check(panel.visible_cells(line) <= width, line) end
  end
end
now = now + 10
local mid = panel.session_report('fixture', { cached = true })
check(not mid:find('5h ') and mid:find('7d '), mid)
generation = 2
check(not panel.session_report('fixture', { limits_marker = true }):find('58%%'), 'account switched')
check(reads == 1, 'one read, none mid-run')
dofile, host.now = load_file, clock
print('status side by side ok (' .. checks .. ' checks)')
