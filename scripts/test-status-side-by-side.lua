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
local reset = now + 10
local fake = {
  settings = function() return { provider = 'openai-sub', model = 'test' } end,
  configured = function() return true end,
  reasoning = function() return { selected = 'high' } end,
  providers = function() return { { id = 'opencode-go', api_key = 'fixture' }, { id = 'openai-sub' }, { id = 'anthropic', api_key = 'fixture', limits_from_replies = true } } end,
  limits = function(id)
    if id == "opencode-go" then return {}, nil, nil, "loading" end
    if id ~= 'openai-sub' then return { weekly = { percent = 90 } }, nil, 172800 end
    reads = reads + 1
    return { weekly = { percent = 58, resetsAt = now + 86400 }, rolling = { percent = 67, resetsAt = reset } }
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
  for _, snapshot in ipairs({ false, true }) do
    local text = panel.session_report('fixture', { width = width, limits_marker = snapshot })
    local _, weekly = text:gsub('7d ', '')
    local _, rolling = text:gsub('5h ', '')
    check(weekly == 2 and rolling == 1 and text:match('openai%-sub  %(in use%).-\n5h .-67%%.-\n7d .-58%%'), text)
    check(text:match('anthropic.-7d .-90%%.-2 d ago'), text)
    local go = snapshot and "opencode-go\n" .. string.char(1) .. "limits:opencode-go" or "loading limits"
    check(text:find("opencode-go", 1, true) and text:find(go, 1, true), text)
    for line in text:gmatch('[^\n]+') do
      if line:match('^%d[hd] ') then check(panel.visible_cells(line) <= width, line) end
    end
  end
end
now = reset
for _, cached in ipairs({ true, false }) do
  local mid = panel.session_report('fixture', { cached = cached })
  check(not mid:find('5h ') and mid:find('58%%'), mid)
end
generation = 2
check(not panel.session_report('fixture', { limits_marker = true }):find('58%%'), 'account switched')
check(reads == 2, 'initial read and refresh after reset, none mid-run')
dofile, host.now = load_file, clock
print('status side by side ok (' .. checks .. ' checks)')
