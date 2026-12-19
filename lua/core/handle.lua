-- ONE HANDLE OWNER (mission peer-is-local, P2). Work that outlives a call is a handle: bash({command, wait_s:0}) - or
-- any bash that outlives its wait - answers {state:"pending", op}, and wait(op) / read(op) / cancel(op) / pending()
-- follow it (lua/core/codemode_pending.lua). Every one of those, and every other caller inside the node that asks the
-- supervisor about an op, comes HERE: this file says where an op lives and asks that node.
--
--   * An op id of THIS node is plain ("op-<micros>-<pid>-<n>"), and is answered by this node's supervisor through
--     lua/core/tools.lua `supervise` (the session-isolation grant, the status wait, the output budget).
--   * An op on a PEER carries its node: "<node>:op-...". A peer's answer is qualified at the one place it enters this
--     node (M.qualify_answer, called by the remote arm of lua/core/tools.lua), so the id a script holds names the
--     machine the work runs on, and wait/read/cancel need no second argument and no second executor.
--   * A peer op is asked over the signed handle route (lua/core/nodes.lua M.handle_call -> lua/core/server.lua
--     wa_peer_handle): the action and the id, nothing else, answered by the PEER's own supervisor in the peer
--     session that owns the op.
--
-- What this replaced: the `operation` tool (retired by name, lua/core/retired.lua), the `operation` and `remote`
-- executors of the pending layer, and the remote capability "operation" a caller relayed for a peer handle.
local M = {}

-- The supervisor actions a handle has, one verb each (law 18): the retired operation tool's `await` (the same bounded
-- wait as `wait`) and `background` (the re-nice below, M.demote - the pending layer's own step, never a caller's)
-- are not handle actions. `start` is not one either: work is started by bash, never through a handle.
M.ACTIONS = { status = true, wait = true, read = true, cancel = true, list = true }
M.ACTIONS_NOTE = "a handle answers status, wait, read, cancel and list; work starts with bash"

-- The tools module this owner answers local ids through. lua/core/tools.lua binds itself when it loads (so a node
-- process uses ONE instance); a caller that never loaded it gets it on first use.
local toolslib
function M.bind(tools) toolslib = tools end
local function tools() if not toolslib then toolslib = dofile("lua/core/tools.lua") end return toolslib end

local nodeslib
local function nodes() if not nodeslib then nodeslib = dofile("lua/core/nodes.lua") end return nodeslib end

function M.is_this_node(selector)
  if type(selector) ~= 'string' then return false end
  -- Stable ids are distinct from legacy display-name qualifiers, even if a
  -- node happens to use a peer's id as its display name.
  if #selector == 32 and selector:match('^%x+$') then
    local identity = nodes().identity() or {}
    return selector == identity.node_id
  end
  return selector == nodes().node_name()
end

-- "<node>:op-..." -> node, "op-..."; a plain id -> nil, id. The node part is what a peer answer named itself by.
function M.parse(id)
  local text = tostring(id or "")
  local node, op = text:match("^([^:%s]+):(op%-%S+)$")
  if node then return node, op end
  return nil, text
end

-- The id a caller on THIS node holds for <op> on <node>. Idempotent; this node's own ops stay plain.
function M.qualify(node, op)
  if type(op) ~= "string" or op == "" then return op end
  if M.parse(op) ~= nil then return op end
  if node == nil or node == "" or M.is_this_node(node) then return op end
  return tostring(node) .. ":" .. op
end

-- A peer's bash answer, as it enters this node: its op and operation_id name the peer. Everything else is the
-- peer's own bytes (the transport adds nothing but `node`).
function M.qualify_answer(answer, node)
  if type(answer) ~= "table" or node == nil then return answer end
  if type(answer.op) == "string" then answer.op = M.qualify(node, answer.op) end
  if type(answer.operation_id) == "string" then answer.operation_id = M.qualify(node, answer.operation_id) end
  local id = answer.op or answer.operation_id
  if type(id) == "string" then
    local _, plain = M.parse(id)
    if plain ~= id then
      for _, field in ipairs({ "next", "output_hint" }) do
        if type(answer[field]) == "string" then
          answer[field] = answer[field]:gsub('"' .. plain:gsub("%p", "%%%0") .. '"', function() return '"' .. id .. '"' end)
        end
      end
    end
  end
  return answer
end

-- The transport to a peer's handle route. One function, so an in-process two-node fixture (scripts/test-peer-is-local.lua,
-- scripts/test-remote-pending.lua) can stand in for the wire and nothing else about the route changes.
function M.peer(node, args) return nodes().handle_call(node, args) end

-- Ask about one op. <ctx> is the calling session's (its role, user and session own the op); <args> is the supervisor
-- request ({action, id, wait_ms, stream, offset, limit, ...}). Answers the supervisor's record, or a refusal table.
function M.call(ctx, args)
  ctx = type(ctx) == "table" and ctx or {}
  args = type(args) == "table" and args or {}
  local action = tostring(args.action or "status")
  if not M.ACTIONS[action] then
    return { error = "handle_action_unknown", action = action, effect = "none",
      note = M.ACTIONS_NOTE }
  end
  local node, op = M.parse(args.id)
  local copy = {}
  for key, value in pairs(args) do copy[key] = value end
  copy.action = action
  if args.id ~= nil then copy.id = op end
  if node ~= nil and not M.is_this_node(node) then
    local answer, diagnostic = M.peer(node, copy)
    if type(answer) == "table" then
      -- Pending snapshots retain only tostring(error). Include the local route diagnostic.
      if diagnostic and answer.error == "remote_refused" and (action == "status" or action == "read") then
        answer.error = answer.error .. ": " .. diagnostic
      end
      answer.node = answer.node or node
      if type(answer.operation_id) == "string" then answer.operation_id = M.qualify(node, answer.operation_id) end
    end
    return answer
  end
  return tools().supervise(nil, copy, ctx.role or "guest", ctx)
end

-- Put a running op of THIS node one step below the node's priority (the supervisor's `background` re-nice): the
-- pending layer's step at the end of a script that left the op behind (lua/core/codemode_pending.lua M.background).
-- An op on a peer is that node's process, at that node's priority: nothing is sent for it, and the answer says so -
-- the peer's own pending layer is the one that runs the op and the one that decides its priority.
function M.demote(ctx, id)
  ctx = type(ctx) == "table" and ctx or {}
  local node, op = M.parse(id)
  if node ~= nil and not M.is_this_node(node) then
    return { error = "handle_demote_on_its_node", node = node, effect = "none" }
  end
  return tools().supervise(nil, { action = "background", id = op }, ctx.role or "guest", ctx)
end

return M
