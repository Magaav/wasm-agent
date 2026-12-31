-- `/orchestration`: a screen like `/login` (Victor, 08/12) - the node's own default and this session's
-- setting, on one balloon, changed by its rows. The rows queue the lines below, which are also what a
-- reader types:
--
--   /orchestration                      the screen
--   /orchestration node on|off          the NODE's default for new top-level sessions
--   /orchestration limit <n>            children one session may have running at once (1..12)
--   /orchestration session on|off       this session only (the deadlock guard applies to `on`)
--   /orchestration toggle               this session, flipped (the command's old behaviour)
--
-- The node's setting is lua/core/orchestration_mode.lua's (node_default / set_node_default); this file
-- only draws it and parses the reader's line.
local balloon = dofile('lua/core/balloon.lua')
local M = {}

local function onoff(value) return value and 'on' or 'off' end
local function children(n) return tostring(n) .. (n == 1 and ' child' or ' children') end

-- The session's own row, in words: where its value came from.
local function session_words(state)
  if state.source == 'node_default' then return onoff(state.enabled) .. ' (from the node default when it started)' end
  if state.revision and state.revision > 0 then return onoff(state.enabled) .. ' (set for this session)' end
  return onoff(state.enabled) .. ' (started before the node default, or not a wa chat session)'
end

function M.views(ctx)
  ctx = ctx or { role = 'master' }
  local mode = dofile('lua/core/orchestration_mode.lua')
  -- Unknown is never guessed: a store this view cannot read (a prefetch before the ledger is set up) draws the
  -- screen with that said, and no row that would change what it could not read.
  local read_ok, node = pcall(mode.node_default)
  if not read_ok or type(node) ~= 'table' then
    return { balloon.page({ title = 'Orchestration',
      lines = { 'This node: unknown - its setting could not be read (' .. tostring(node) .. ')', 'Esc closes' },
      options = {} }) }
  end
  local session = { enabled = false, revision = 0 }
  if type(ctx.session_id) == 'string' and ctx.session_id ~= '' then
    local ok, value = pcall(mode.read, ctx.session_id)
    if ok and type(value) == 'table' then session = value end
  end
  local root = balloon.page({
    title = 'Orchestration',
    lines = {
      'This node: ' .. onoff(node.enabled) .. ' for new top-level sessions, '
        .. children(node.limit) .. ' running at once per session',
      'This session: ' .. session_words(session),
      'The limit applies to the next start in every session.',
      'Enter applies \194\183 Esc closes',
    },
    options = {
      { label = node.enabled and 'Turn the node default off' or 'Turn the node default on',
        hint = 'new top-level sessions on this node', run = '/orchestration node ' .. onoff(not node.enabled) },
      { label = 'Subagent limit: ' .. tostring(node.limit), hint = 'children running at once in one session', page = 2 },
      { label = session.enabled and 'Turn it off for this session' or 'Turn it on for this session',
        hint = 'this session only, after this turn', run = '/orchestration session ' .. onoff(not session.enabled) },
    },
    selected = 1,
  })
  local limits = {}
  for n = 1, math.min(4, mode.NODE_LIMIT_MAX) do
    limits[#limits + 1] = { label = children(n) .. (n == node.limit and ' \194\183 current' or ''),
      hint = n == 1 and 'one delegation at a time' or 'a script may fan out to ' .. n,
      run = '/orchestration limit ' .. n }
  end
  local limit_page = balloon.page({
    title = 'Subagent limit',
    lines = {
      'How many children one session may have running at once.',
      'A start inside a script and a direct start draw on the same limit.',
      '`/orchestration limit <n>` sets up to ' .. mode.NODE_LIMIT_MAX .. '.',
    },
    options = limits,
    selected = math.min(node.limit, #limits),
  })
  return { root, limit_page }
end

local function usage(emit)
  emit('  usage: /orchestration [node on|off | limit <1-' .. dofile('lua/core/orchestration_mode.lua').NODE_LIMIT_MAX
    .. '> | session on|off | toggle]')
end

function M.run(argument, opts)
  opts = opts or {}
  local ctx = opts.ctx or { role = 'master' }
  local io = opts.io
  local emit = opts.print or (io and io.say) or print
  local mode = dofile('lua/core/orchestration_mode.lua')
  local rest = tostring(argument or ''):gsub('^%s+', ''):gsub('%s+$', '')
  local verb, value = rest:match('^(%S+)%s*(.-)$')
  verb = verb or ''

  if rest == '' then
    local views = M.views(ctx)
    if io and io.publish then io.publish('/orchestration', views, host.now()) end
    if io and (io.show or io.panel) then
      local answer = balloon.drive(io, views, { start = opts.start or 1 })
      if answer and answer.action == 'run' then
        emit(string.format('  %s: queued - it runs after this turn', tostring(answer.line)))
      end
      return { ok = true, views = views, answer = answer }
    end
    emit(balloon.text(views, balloon.WIDTH))
    return { ok = true, views = views }
  end

  if verb == 'node' and (value == 'on' or value == 'off') then
    local result = mode.set_node_default({ enabled = value == 'on' }, ctx)
    if result.ok then
      emit('  node default: orchestration ' .. onoff(result.node_default.enabled) .. ', '
        .. children(result.node_default.limit) .. ' at once - for top-level sessions started from now on')
    else emit('  ' .. tostring(result.error)) end
    return result
  end
  if verb == 'limit' then
    local result = mode.set_node_default({ limit = tonumber(value) or value }, ctx)
    if result.ok then
      emit('  subagent limit: ' .. children(result.node_default.limit) .. ' running at once per session, on this node')
    else emit('  ' .. tostring(result.error)) end
    return result
  end
  if (verb == 'session' and (value == 'on' or value == 'off')) or verb == 'toggle' then
    local current = mode.read(ctx.session_id)
    local args = verb == 'toggle' and { mode_action = 'toggle', revision = current.revision }
      or { mode_action = 'set', revision = current.revision, enabled = value == 'on' }
    local result = mode.control(args, ctx)
    if result.ok then emit('  this session: orchestration ' .. onoff(result.orchestration.enabled))
    else emit('  ' .. tostring(result.error)) end
    return result
  end
  usage(emit)
  return { error = 'orchestration_usage', input = rest }
end

return M
