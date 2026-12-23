-- Who is asking: a master's own top-level session is the operator's surface.
--
-- Several doors in this node used to ask for a human terminal whenever a caller was not a person
-- sitting at one: the node_update approval requests (lua/core/approve.lua), binding controls
-- (lua/core/binding_cli.lua), MCP connector management (lua/core/mcp.lua, lua/core/mcp_cli.lua,
-- lua/core/mcp_token.lua) and creating a mask rule (lua/core/keys.lua). A master's own top-level
-- session - the conversation a master started for themselves, not a child, a guest or a remote
-- session - is the same operator surface, so those doors let it act without the human typing the
-- step again.
--
-- What is NOT a top-level session, and is refused by the doors that still ask:
--   * a child/subagent (WASM_AGENT_PROVENANCE=child, parent_session_id, objective=subagent);
--   * a guest or any session whose user is not a master;
--   * a remote/peer session (objective=remote, ctx.remote, ctx.peer);
--   * an unknown session id (a record that does not exist is never guessed to be the operator's).
local users = dofile('lua/core/users.lua')
local keys = dofile('lua/core/keys.lua')

local M = {}
local cached_memory

local function env_of(getenv, name)
  local fn = getenv or (type(host) == 'table' and host.getenv) or nil
  if type(fn) ~= 'function' then return nil end
  local ok, value = pcall(fn, name)
  if not ok then return nil end
  return value
end

--- Is this session record a master's own top-level conversation?
function M.top_level_master_record(record)
  if type(record) ~= 'table' then return false end
  if not keys.top_level(record) then return false end
  local user = users.find(tostring(record.user_id or 'master'))
  if not user then return false end
  return users.is_master(users.normalize(user.role))
end

--- The session record, read from the node store. `memory` is optional: a caller that already holds
--- the module passes it; a CLI command loads the store once for the check.
function M.session_record(session_id, memory)
  if type(session_id) ~= 'string' or session_id == '' then return nil end
  if type(memory) == 'table' and type(memory.session) == 'function' then
    local ok, record = pcall(memory.session, session_id)
    return ok and record or nil
  end
  if not cached_memory then
    cached_memory = dofile('lua/core/memory.lua')
    if type(cached_memory.setup) == 'function' then pcall(cached_memory.setup) end
  end
  local ok, record = pcall(cached_memory.session, session_id)
  return ok and record or nil
end

--- Is `session_id` a master's own top-level session? Unknown or unreadable is refused.
function M.session_is_top_level_master(session_id, memory)
  return M.top_level_master_record(M.session_record(session_id, memory))
end

--- The session id the current process runs for, when this process is a shell a session's tool call
--- started. The operations supervisor exports WA_OPERATION_SESSION; a child (subagent) never counts,
--- whatever the environment says.
function M.env_session(getenv)
  if tostring(env_of(getenv, 'WASM_AGENT_PROVENANCE') or '') == 'child' then return nil end
  for _, name in ipairs({ 'WA_OPERATION_SESSION', 'WASM_AGENT_SESSION_ID', 'WA_SESSION_ID' }) do
    local value = tostring(env_of(getenv, name) or ''):gsub('^%s+', ''):gsub('%s+$', '')
    if value ~= '' then return value end
  end
  return nil
end

--- The id of the master top-level session asking: from `ctx` (an in-process tool or slash call) or
--- from the environment of a command a session's shell started. nil for everyone else.
function M.asking_master_session(opts)
  opts = opts or {}
  local memory = opts.memory
  local ctx = opts.ctx
  if type(ctx) == 'table' and type(ctx.session_id) == 'string' and ctx.session_id ~= ''
      and not ctx.subagent and not ctx.remote and not ctx.peer then
    local role = ctx.role
    if (role == nil or role == '' or users.is_master(role))
        and M.session_is_top_level_master(ctx.session_id, memory) then
      return ctx.session_id
    end
  end
  local id = M.env_session(opts.getenv)
  if id and M.session_is_top_level_master(id, memory) then return id end
  return nil
end

return M
