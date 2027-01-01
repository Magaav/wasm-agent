-- The reader's view of provider input. Never tag a message IN the request: the
-- provider, prompt cache, debug trace and compaction all share those tables.
local json = dofile('lua/vendor/json.lua')
local M = {}
local memory = dofile('lua/core/memory.lua')
local origins = setmetatable({}, { __mode = 'k' })

function M.chars(text)
  return utf8.len(text) or select(2, text:gsub('[^\128-\191]', ''))
end

function M.number(n)
  return (tostring(math.floor(n)):reverse():gsub('(%d%d%d)', '%1,'):reverse():gsub('^,', ''))
end

-- Prefer a writer's phase. The older automation paths have reserved headers
-- instead (the same ones the dialogue view in memory.lua recognises).
local phases = { inbox=true, session_update=true, leak_net=true, finish_contract=true,
  fake_tool_result=true, done_gate=true, steering=true, tool_images=true, patch_audit=true, stream_recovery=true }
local function source(phase, text)
  if phase == 'bash' then return nil end
  if phases[phase] then return phase end
  if text:find('^%[self%-wake[ %]]') then return 'self_wake' end
  if text:find('^%[Sentinel notice%]') then return 'sentinel' end
  if text:find('^%[Child completion notice%]') then return 'child_completion' end
  if text:find('^%[child_stalled%]') then return 'child_stalled' end
  if text:find('^%[Automatic recovery%]') then return 'automatic_recovery' end
  if text:find('^%[run failure%]') then return 'run_failure' end
  if text:find('^%[done gate · harness%]') then return 'done_gate' end
  if text:find('^%[hook context · ') or text:find('^%[Stop hook · ') then return 'hook' end
  if text:find('^Act as the git orchestrator') then
    local merge = dofile('lua/core/merge.lua')
    if text == merge.brief or text == merge.all_brief then return 'merge' end
  end
end

local function detail(name, text, trace)
  if name == 'session_update' then
    for _, span in ipairs(trace or {}) do
      if span.kind == 'session_update' and type(span.reasons) == 'table' then
        local why = table.concat(span.reasons, ', ')
        if why == 'policy' and type(span.parts) == 'table' and #span.parts > 0 then
          why = why .. ' (' .. table.concat(span.parts, ', ') .. ')'
        end
        return why
      end
    end
    if text:find('dev mode', 1, true) or text:find('Dev mode', 1, true) then return 'dev mode' end
    if text:find('tool policy or guidelines', 1, true) then return 'policy' end
  elseif name == 'self_wake' then return text:match('^%[self%-wake · (.-)%]')
  elseif name == 'inbox' then return text:match('^%[([^%]]+)%]')
  elseif name == 'hook' then return text:match('^%[.- · (.-)%]') end
end

function M.tag(message, row)
  local text = row.content or ''
  if row.role == 'tool' then
    if row.seq then origins[message] = {seq=row.seq} end
    return message
  end
  local name = source(row.phase, text)
  if name or row.phase == 'bash' then
    origins[message] = {name=name, phase=row.phase, seq=row.seq, detail=detail(name, text, row.trace)}
  end
  return message
end

function M.sequence(message)
  return origins[message] and origins[message].seq
end

function M.row(row)
  if row.role == 'summary' then
    local event = {name='compaction', text=row.content, seq=row.seq}
    for _, span in ipairs(row.trace or {}) do
      if span.kind == 'compact' then event.before, event.after = span.chars_before, span.chars_after end
    end
    return event
  end
  if row.role ~= 'user' then return end
  local text = row.content or ''
  for _, span in ipairs(row.trace or {}) do
    if span.kind == 'steering' then return {name='steering',text=text,seq=row.seq} end
  end
  local name = source(row.phase, text)
  if name then return {name=name, text=text, seq=row.seq, detail=detail(name, text, row.trace)} end
end

-- Content parts contain image data URLs: count and draw only the accompanying
-- text. Neither those URLs nor provider-private reasoning belong in this view.
local function body(message)
  if type(message.content) == 'string' then return message.content end
  local parts = {}
  for _, part in ipairs(message.content or {}) do
    if part.type == 'text' then parts[#parts+1] = part.text end
  end
  return table.concat(parts)
end

local function tool_text(tools)
  return tools and #tools > 0 and json.encode(tools) or ''
end

-- A reader-only inventory, not an addition to the provider's prompt.
function M.skills()
  local lines = {}
  for _, skill in ipairs(dofile('lua/core/skills.lua').visible(true)) do
    lines[#lines+1] = skill.name .. ' — ' .. skill.description
  end
  return {name='skills', caption=M.number(#lines) .. (#lines == 1 and ' skill available' or ' skills available'),
    text=#lines > 0 and table.concat(lines, '\n') or 'No skills are visible to this session.'}
end

function M.start(system, tools)
  local definitions = tool_text(tools)
  return {name='session_start', text=system, definitions=definitions,
    detail=definitions ~= '' and 'instructions + tools' or 'instructions'}
end

-- Called only by the local editor. Once per message object, even on a retry;
-- the view also knows which durable seqs it already drew on a previous turn.
local shown = setmetatable({}, { __mode = 'k' })
function M.present(show, messages, tools)
  for i, message in ipairs(messages) do
    if not shown[message] then
      shown[message] = true
      if i == 1 and message.role == 'system' then
        show(M.start(message.content, tools))
      elseif message.role == 'system' then
        if message.content:find('source="resume_notice"',1,true) then
          show({name='recovery', text=message.content})
        end
      elseif message.role == 'user' then
        local origin = origins[message]
        if origin and origin.name then
          show({name=origin.name, detail=origin.detail, text=body(message), seq=origin.seq})
        end
      elseif message.role == 'tool' then
        local hook = body(message):match('\n\n(%[hook context%] .+)$')
        if hook then show({name='tool_hook', text=hook, seq=M.sequence(message)}) end
      end
    end
  end
end

-- The notes document is part of a wake's single message. Charge its text once,
-- leaving its framing, the prompt, event identity and probe with the wake.
local function wake_notes(text)
  local _, header = text:find('\n\nYour notes for this session, saved by you. Re-read them, keep them true, and update them before you stop:\n', 1, true)
  if not header then return 0 end
  local last = text:find('\n\nThe event that woke you (identity only;', header+1, true)
    or text:find('\n\nYour probe ran before this wake and reported:', header+1, true) or #text+1
  return M.chars(text:sub(header+1, last-1))
end

-- One cumulative snapshot, not a sum across requests. Count actual text and
-- JSON declarations/calls at the agent boundary, not transport framing.
function M.measure(messages, tools)
  local groups, total = {}, 0
  local function add(label, n)
    if n > 0 then groups[label], total = (groups[label] or 0) + n, total + n end
  end
  add('Tool definitions', M.chars(tool_text(tools)))
  for i, message in ipairs(messages) do
    local text = body(message)
    local count = M.chars(text)
    if message.role == 'system' then
      add(i == 1 and 'Session start' or (text:find('source="session.summary"',1,true) and 'Summary' or 'Recovery'), count)
    elseif message.role == 'assistant' then
      add('Assistant', count)
      if message.tool_calls and #message.tool_calls > 0 then add('Tool calls', M.chars(json.encode(message.tool_calls))) end
    elseif message.role == 'tool' then
      add('Tool results', count)
    elseif message.role == 'user' then
      local origin = origins[message] or {}
      local name = origin.name or source(origin.phase, text)
      if name == 'self_wake' then
        local notes = wake_notes(text)
        add('Notes', notes)
        add('Self wakes', count - notes)
      elseif name == 'inbox' then
        add(text:find('[inbox]', 1, true) and 'Inbox' or 'Notes', count)
      elseif name == 'session_update' then add('Session updates', count)
      elseif name == 'hook' then add('Hooks', count)
      elseif origin.phase == 'bash' then add('Shell', count)
      elseif name == 'steering' then add('Human messages', count)
      elseif name then add('Other injections', count)
      else add('Human messages', count) end
    end
  end
  return {groups=groups, total=total}
end

-- Only counts live beyond the request. No extra transcript row, no rebuild
-- (which would itself pin tools, consume updates and change session state).
local function key(session_id, user_id, role)
  -- Local views refresh before a session is attached. There is no snapshot
  -- to read or write then, and a missing first item is not a JSON array.
  if type(session_id) ~= 'string' or session_id == '' then return nil end
  return 'context-breakdown.v1:' .. host.sha256(json.encode({session_id, user_id or 'master', role or 'master'}))
end
function M.remember(bot, messages, tools, usage)
  local scope = key(bot.session_id, bot.user, bot.role)
  if not scope then return end
  local snapshot = M.measure(messages, tools)
  if usage and usage.known == true and not usage.issue and type(usage.prompt) == 'number'
      and usage.prompt >= 0 and usage.prompt % 1 == 0 then snapshot.tokens = usage.prompt end
  memory.meta_set(scope, json.encode(snapshot))
end

function M.lines(snapshot)
  if not snapshot or not snapshot.total or snapshot.total == 0 then
    return {'No request measured yet. Send a message to see its context.'}
  end
  local labels, groups = {}, snapshot.groups
  for name in pairs(groups) do labels[#labels+1] = name end
  table.sort(labels, function(a,b) return groups[a] > groups[b] or (groups[a] == groups[b] and a < b) end)
  local lines = {'Last model input · ' .. M.number(snapshot.total) .. ' chars'}
  if snapshot.tokens then lines[#lines+1] = 'Provider total · ' .. M.number(snapshot.tokens) .. ' input tokens' end
  lines[#lines+1] = ''
  lines[#lines+1] = string.format('%-16s  %-16s  %6s  %10s', 'Source', '', 'Share', 'Chars')
  for _, label in ipairs(labels) do
    local share = groups[label] / snapshot.total
    local filled = math.floor(share * 16 + 0.5)
    lines[#lines+1] = string.format('%-16s  %s%s  %5.1f%%  %10s', label, ('█'):rep(filled),
      ('░'):rep(16-filled), share * 100, M.number(groups[label]))
  end
  lines[#lines+1] = ''
  lines[#lines+1] = 'Shares by character · excludes images and private reasoning'
  return lines
end

function M.pages(ctx)
  local scope = ctx and key(ctx.session_id, ctx.user_id, ctx.role)
  local raw = scope and memory.meta_get(scope)
  local ok, snapshot = false, nil
  if raw then ok, snapshot = pcall(json.decode, raw) end
  return dofile('lua/core/balloon.lua').paged('Context usage', M.lines(ok and snapshot or nil), {per=20, preformatted=true})
end
return M
