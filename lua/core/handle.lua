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

-- The supervisor actions a handle has. `start` is not one: work is started by bash, never through a handle.
M.ACTIONS = { status = true, wait = true, await = true, read = true, cancel = true, list = true, background = true }

-- The tools module this owner answers local ids through. lua/core/tools.lua binds itself when it loads (so a node
-- process uses ONE instance); a caller that never loaded it gets it on first use.
local toolslib
function M.bind(tools) toolslib = tools end
local function tools() if not toolslib then toolslib = dofile("lua/core/tools.lua") end return toolslib end

local nodeslib
local function nodes() if not nodeslib then nodeslib = dofile("lua/core/nodes.lua") end return nodeslib end

local function this_node()
  local ok, name = pcall(function() return nodes().node_name() end)
  return ok and type(name) == "string" and name ~= "" and name or nil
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
  if node == nil or node == "" or node == this_node() then return op end
  return tostring(node) .. ":" .. op
end

-- A peer's bash answer, as it enters this node: its op and operation_id name the peer. Everything else is the
-- peer's own bytes (the transport adds nothing but `node`).
function M.qualify_answer(answer, node)
  if type(answer) ~= "table" or node == nil then return answer end
  if type(answer.op) == "string" then answer.op = M.qualify(node, answer.op) end
  if type(answer.operation_id) == "string" then answer.operation_id = M.qualify(node, answer.operation_id) end
  if type(answer.next) == "string" and type(answer.op) == "string" then
    local _, plain = M.parse(answer.op)
    if plain ~= answer.op then answer.next = answer.next:gsub("\"" .. plain:gsub("%p", "%%%0") .. "\"", "\"" .. answer.op .. "\"") end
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
      note = "a handle answers status, wait, await, read, cancel, list and background; work starts with bash" }
  end
  local node, op = M.parse(args.id)
  local copy = {}
  for key, value in pairs(args) do copy[key] = value end
  copy.action = action
  if args.id ~= nil then copy.id = op end
  if node ~= nil and node ~= this_node() then
    local answer = M.peer(node, copy)
    if type(answer) == "table" then
      answer.node = answer.node or node
      if type(answer.operation_id) == "string" then answer.operation_id = M.qualify(node, answer.operation_id) end
    end
    return answer
  end
  return tools().supervise(nil, copy, ctx.role or "guest", ctx)
end

return M
