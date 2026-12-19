-- EVERY SUBSCRIPTION SIDE BY SIDE (29/11, Victor's screenshot: /status paged to 1/2 and opencode-go's rows went to
-- page 2 under its bare name). lua/core/status.lua columns_for / side_by_side.
local status = dofile('lua/core/status.lua')
local json = dofile('lua/vendor/json.lua')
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
local reads, scope = 0, string.rep('a', 64)
local owner = scope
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
    if not owner then return {}, 'ChatGPT usage unavailable', nil, 'failed' end
    return { weekly = { percent = 58, resetsAt = now + 86400 }, rolling = { percent = 67, resetsAt = reset } }, nil, 0, 'ready', owner
  end,
}
dofile = function(path)
  if path == 'lua/core/provider.lua' then return fake end
  if path == 'lua/core/openai_sub_auth.lua' then return { identity = function() return { limit_scope = scope } end } end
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
    if snapshot then
      local key, payload = text:match('openai%-sub  %(in use%)\n' .. string.char(1) .. 'limits:openai%-sub:(%x+):([^\n]+)')
      check(key == scope and weekly == 1 and rolling == 0, text)
      local cached = json.decode(payload)
      check(cached.at == now and cached.usage.rolling.percent == 67 and cached.usage.rolling.resetsAt == reset
        and cached.usage.weekly.percent == 58 and cached.usage.weekly.resetsAt == now + 86400, text)
    else
      check(weekly == 2 and rolling == 1 and text:match('openai%-sub  %(in use%).-\n5h .-67%%.-\n7d .-58%%'), text)
    end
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
scope = string.rep('b', 64)
local switched = panel.session_report('fixture', { limits_marker = true })
check(switched:find('limits:openai-sub:' .. scope .. ':null', 1, true) and not switched:find('58%%'), switched)
check(not panel.session_report('fixture', { cached = true }):find('58%%'), 'account switched')
check(reads == 2, 'initial read and refresh after reset, none mid-run')
local mismatch = panel.session_report('fixture', {})
check(mismatch:find('account changed') and not mismatch:find('58%%'), mismatch)
owner = nil
for _ = 1, 2 do
  local failed = panel.session_report('fixture', {})
  check(failed:find('ChatGPT usage unavailable') and not failed:find('58%%'), failed)
end
check(reads == 4, 'do not repeat failed idle GETs')
now, owner = now + 30, scope
check(panel.session_report('fixture', {}):find('58%%') and reads == 5, 'retry after cooldown')
scope = nil
for _, marker in ipairs({ true, false }) do
  local absent = panel.session_report('fixture', { limits_marker = marker })
  check(absent:find('no local account') and not absent:find('58%%') and reads == 5, absent)
end
-- Exercise the colored pager, not only the unstyled report.
scope = string.rep('c', 64)
fake.limits = function(id)
  if id == 'openai-sub' then return {weekly={percent=75,resetsAt=now+437716}},nil,0,'ready',scope end
  return {rolling={percent=67,resetsAt=now-1},weekly={percent=90,resetsAt=now+999}},nil,172800
end
local balloon = dofile('lua/core/balloon.lua')
for _, width in ipairs({80, 116}) do
  local colored = panel.session_lines('fixture', {width=width, color=true})
  local pages = panel.pages(balloon, colored)
  local text = table.concat(pages[1].lines, '\n'):gsub('\27%[[%d;]*m', '')
  check(text:match('openai%-sub[^\n]+anthropic'), text)
  check(text:find('75%%') and text:find('90%%') and text:find('2 d ago'), text)
  check(text:find('expired') and not text:find('67%%'), text)
end
dofile, host.now = load_file, clock
print('status side by side ok (' .. checks .. ' checks)')
