-- The reader's full-screen session picker. Never use a roster name, a row number
-- or a session prefix as an address. Only a local row can queue a /session line.
-- Each step reads at most one peer, off the console lock and the run's Lua state.
local json = dofile('lua/vendor/json.lua')
local nodes = dofile('lua/core/nodes.lua')
local watch = dofile('lua/core/session_watch.lua')
local redact = dofile('lua/core/redact.lua')
local balloon = dofile('lua/core/balloon.lua')
local M = {}

local function clean(text)
  text = tostring(text or ''):gsub('%c', ' '):gsub('\194[\128-\159]', ' ')
  return utf8.len(text) and redact.text(text) or '[invalid text]'
end

local function valid_id(id)
  return type(id) == 'string' and #id <= 256 and id:match('^[%w_.:%-]+$')
end

local function read(node, args)
  local ok, answer
  if node.local_node then ok, answer = pcall(watch.watch, args)
  else ok, answer = pcall(nodes.remote_call, node.node_id, 'session_watch', args, {node_id_only=true}) end
  if not ok or type(answer) ~= 'table' then return nil, 'watch unavailable' end
  if answer.error then return nil, balloon.fit(clean(answer.reason or answer.error), 60) end
  if answer.ok ~= true or (answer.node_id and answer.node_id ~= node.node_id) then return nil, 'invalid watch reply' end
  return answer
end

local function inventory(node)
  local answer, problem = read(node, {action='running'})
  if not answer then return nil, problem end
  if answer.node_id ~= node.node_id or type(answer.sessions) ~= 'table' then return nil, 'inventory unsupported' end
  for _, row in ipairs(answer.sessions) do
    if type(row) ~= 'table' or not valid_id(row.id) then
      return nil, 'invalid session id'
    end
  end
  return answer.sessions
end

-- Nodes with no selectable sessions still get a row, including those we could
-- not ask. Refreshes are keyed by (node, session), never by display order.
function M.page(list, current, notice)
  local options, running, selected = {}, 0, 1
  for _, node in ipairs(list) do
    local name = balloon.fit(clean(node.name), 45)
    local sessions = node.sessions or {}
    local state = node.problem or (#sessions == 0 and 'idle' or #sessions .. ' running')
    local heading = name .. (node.local_node and ' · here' or ' · ' .. node.node_id:sub(1,8)) .. ' · ' .. state
    local function add(row, label, hint)
      local target = {node=node.node_id, id=row and row.id, local_node=node.local_node == true}
      options[#options+1] = {heading=heading, label=label, hint=hint, target=target}
      heading = nil
    end
    if node.local_node then
      local busy = false
      for _, row in ipairs(sessions) do if row.id == current then busy = true end end
      add({id=current}, current:sub(1,8) .. '  This session', busy and 'running' or '')
      selected = #options
    elseif #sessions == 0 then
      add(nil, state, '')
    end
    running = running + #sessions
    for _, row in ipairs(sessions) do
      if not (node.local_node and row.id == current) then
        local title = clean(row.title)
        add(row, row.id:sub(1,8) .. '  ' .. balloon.fit(title, 120), node.local_node and 'open' or 'watch')
      end
    end
  end
  return {fullscreen=true, numbered=false, selected=selected, options=options,
    title=('Fleet  ·  %d nodes  ·  %d running'):format(#list, running) .. (notice and '  ·  '..notice or ''),
    hint='↑↓ Move   Enter Open   Esc Back'}
end

local function board(current)
  return coroutine.wrap(function()
    local here = {local_node=true, node_id=(nodes.identity() or {}).node_id or 'local', name=nodes.node_name()}
    local known = {}
    while true do
      here.sessions, here.problem = inventory(here)
      local list, pending = {here}, {}
      if not next(known) then coroutine.yield(M.page(list, current, 'reading directory…')) end
      local peers = {}
      for _, peer in ipairs(nodes.peers({fresh=true})) do
        if type(peer) == 'table' and valid_id(peer.node_id) then peers[#peers+1] = peer end
      end
      local notice = nodes.roster_last_read and not nodes.roster_last_read.ok and 'directory unavailable' or nil
      table.sort(peers, function(a,b) return tostring(a.name)..a.node_id < tostring(b.name)..b.node_id end)
      local previous = known
      known = {}
      for _, peer in ipairs(peers) do
        local id = peer.node_id
        if id ~= here.node_id and not known[id] then
          local node = {node_id=id, name=peer.name or id}
          list[#list+1], known[id] = node, node
          if peer.roster_stale then node.problem = 'stale roster'
          elseif not peer.online then node.problem = 'offline'
          else
            pending[#pending+1] = node
            node.sessions = previous[id] and previous[id].sessions
            node.problem = node.sessions and 'refreshing…' or 'loading…'
          end
        end
      end
      for _, node in ipairs(pending) do
        coroutine.yield(M.page(list, current, notice))
        node.sessions, node.problem = inventory(node)
      end
      local page = M.page(list, current, notice)
      page.delay_ms = 5000
      coroutine.yield(page)
    end
  end)
end

-- Replay the bounded watch projection with the chat's renderer. The peer never
-- supplies control bytes, panel actions or terminal markup.
function M.replay(events)
  local pieces, rows = {}, {}
  local view = dofile('lua/core/cli_view.lua').new({live=false, out=function(s) pieces[#pieces+1]=s end})
  for _, event in ipairs(events) do
    if event.kind ~= 'state' then
      local text = event.kind == 'tool' and watch.event_line(event) or event.text
      if event.kind == 'compacted' then text = 'Summary: ' .. tostring(text or '') end
      rows[#rows+1] = {role=event.kind == 'prompt' and 'user' or 'assistant', phase=event.phase,
        content=clean(text) .. (event.truncated and ' … [truncated]' or '')}
    end
  end
  view:replay(rows, {rule=false})
  local lines = {}
  for line in table.concat(pieces):gmatch('[^\r\n]+') do lines[#lines+1]=clean(line) end
  return lines
end

local function follow(target)
  local after
  return function()
    local reply, problem = read({node_id=target.node}, {session_id=target.id, tail=not after, after=after,
      limit=80, wait_ms=after and 3000 or 0})
    local page = {fullscreen=true,watch=true,hint='↑↓ Scroll   Enter Live   ← Fleet   Esc Back'}
    if reply and (reply.session_id ~= target.id or type(reply.events) ~= 'table'
        or type(reply.state) ~= 'table' or type(reply.next_cursor) ~= 'number'
        or reply.next_cursor < (after or 0)) then
      reply, problem = nil, 'wrong session or invalid reply'
    end
    local state = problem or clean((reply.state or {}).state)
    page.title = ('Watch · read-only · %s / %s · %s'):format(target.node:sub(1,8),target.id:sub(1,8),state)
    if reply then
      after = reply.next_cursor
      page.lines = M.replay(reply.events)
      if not reply.done then page.delay_ms = reply.has_more and 0 or 250 end
    end
    return page
  end
end

function M.reader(current, choice)
  local target = json.decode(choice)
  local step = target and target.id and follow(target) or board(current)
  return function()
    if not nodes.is_master() then
      return json.encode({fullscreen=true,title='Fleet · master required',hint='Esc Back'})
    end
    if target and (not valid_id(target.node) or not valid_id(target.id)) then
      return json.encode({fullscreen=true,title='Fleet · invalid target',hint='Esc Back'})
    end
    return json.encode(step())
  end
end
return M
