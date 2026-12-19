-- `/options`: every switch this node has, its value, and WHERE the value came from - a balloon like
-- `/login` and `/status` open, and the same lines typed at the prompt (docs/EVOLUTION-PLAN.md section 2).
--
--   /options                     the balloon: one row per switch, its value and its provenance
--   /options dev on|off          flip it (no argument flips it)
--
-- A ROW IS A SWITCH, NOT A SETTING: the value shown is the one that is IN FORCE for this session, and the
-- words beside it say which of the three places answered - `session`, `node default` or `env` - so an
-- experiment on a node is visible in the page that changed it as well as in `wa status` afterwards.
--
-- WHAT A FLIP DOES is the switch's own file's business (`lua/core/dev_mode.lua` for dev: this session at
-- once, the node default in ~/.wasm-agent/env for the sessions this node starts after it, and one block
-- appended to this session's context). This file only draws and parses, exactly as `/orchestration`'s does.
-- A flip is an EFFECT that waits for the turn (`lua/core/commands.lua`: `after_turn`): a mid-run page opens
-- from the published snapshot and its row queues the line, which this file then answers after the turn.
local balloon = dofile('lua/core/balloon.lua')
local M = {}

-- THE SWITCHES, in the order the page lists them. `dev` is first because it is the one a node is put into
-- deliberately: everything else about this node's harness is a consequence of it.
M.SWITCHES = {
  { name = 'dev',
    what = 'this node is evolving its own harness: the checkout is the repo that builds wa' },
}

local function reader() return dofile('lua/core/dev_mode.lua') end
local function trim(text) return tostring(text or ''):gsub('^%s+', ''):gsub('%s+$', '') end
local function onoff(value) return tostring(value or 'off') end

-- One row's worth of one switch: its value, the words that place it, and the line that flips it.
function M.row(entry, ctx)
  local dev = reader()
  local state = dev.resolve(ctx.session_id, ctx)
  local hint = dev.describe(state)
  local flip = state.value == 'on' and 'off' or 'on'
  return { label = entry.name .. ': ' .. onoff(state.value), hint = hint,
    run = '/options ' .. entry.name .. ' ' .. flip, state = state, name = entry.name }
end

function M.views(ctx)
  ctx = ctx or { role = 'master' }
  local dev = reader()
  -- Unknown is never guessed: a store this page cannot read draws itself with that said, and offers no row
  -- that would change what it could not read.
  local read_ok, state = pcall(dev.resolve, ctx.session_id, ctx)
  if not read_ok or type(state) ~= 'table' then
    return { balloon.page({ title = 'Options',
      lines = { 'this node: unknown - its switches could not be read (' .. tostring(state) .. ')', 'Esc closes' },
      options = {} }) }
  end
  local options = {}
  for _, entry in ipairs(M.SWITCHES) do options[#options + 1] = M.row(entry, ctx) end
  local root = balloon.page({
    title = 'Options',
    lines = {
      'One row per switch: its value, and where the value came from (session, node default, env).',
      'Enter flips it: this session at once, and this node\'s default for the sessions it starts after this one.',
      '/options dev on|off typed at the prompt does the same thing.',
      'Dev is an envelope, not a permission: it appends what this harness is, and grants nothing.',
    },
    options = options,
    selected = 1,
  })
  return { root }
end

local function usage(emit)
  emit('  usage: /options [<switch> on|off]   switches: dev')
end

-- Say what a flip did, in the order a reader needs it: the value, where it now comes from, and what
-- happened to the two places it was written.
local function report(emit, result, opts)
  if not result.ok then
    emit('  ' .. tostring(result.error or 'options_refused'))
    return result
  end
  local state = result.state
  emit(string.format('  %s %s (%s)', 'dev:', onoff(state.value), reader().describe(state)))
  if result.written then
    emit('  node default written to ' .. tostring(result.written.file)
      .. ' (' .. onoff(state.value) .. ') - for the sessions this node starts after this one')
  end
  if result.appended then
    local text = state.value == 'on' and reader().block(state) or reader().off_note(state)
    emit('  ' .. reader().NOTE_PREFIX .. ' appended (' .. #text
      .. ' bytes): the session\'s context has it, and the prompt prefix is unchanged')
  else
    emit('  this session was already told ' .. onoff(state.value) .. ': nothing appended, nothing rebuilt')
  end
  return result
end

-- Run one `/options ...` line. `opts.io` is the balloon writer between turns; `opts.print` the plain one a
-- row and a pipe use; `opts.ctx` carries the session (and whether this is a child or a peer's call).
function M.run(argument, opts)
  opts = opts or {}
  local ctx = opts.ctx or { role = 'master' }
  local io = opts.io
  local emit = opts.print or (io and io.say) or print
  local rest = trim(argument)

  if rest == '' then
    local views = M.views(ctx)
    if io and io.publish then io.publish('/options', views, host.now()) end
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

  local name, value = rest:match('^(%S+)%s*(.-)$')
  value = trim(value)
  local known = false
  for _, entry in ipairs(M.SWITCHES) do if entry.name == name then known = true end end
  if not known then
    emit('  ' .. tostring(name) .. ': no such switch')
    usage(emit)
    return { error = 'options_unknown_switch', input = rest }
  end

  local dev = reader()
  local current = dev.resolve(ctx.session_id, ctx)
  local want = value
  if want == '' then want = current.value == 'on' and 'off' or 'on' end
  local result = dev.set(ctx.session_id, want, { subagent = ctx.subagent, remote = ctx.remote,
    config_file = ctx.config_file, getenv = ctx.getenv })
  return report(emit, result, opts)
end

return M
