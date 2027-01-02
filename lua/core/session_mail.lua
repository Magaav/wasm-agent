-- Code-mode mail between the operator's own local, top-level sessions. Caller identity
-- comes only from the dispatch context and the session records, never tool arguments.
local json = dofile("lua/vendor/json.lua")
local memory = dofile("lua/core/memory.lua")
local authority = dofile("lua/core/authority.lua")
local users = dofile("lua/core/users.lua")
local nodes = dofile("lua/core/nodes.lua")
local inbox = dofile("lua/core/session_inbox.lua")
local M = {}

local function refused(reason)
  return { error = reason or "forbidden_session_mail", effect = "none" }
end

local valid = inbox.bounded

local function local_node(id)
  return not id or id == "" or id == "local" or id == (nodes.identity() or {}).node_id
end

local function caller(ctx)
  return type(ctx) == "table" and not (ctx.subagent or ctx.remote or ctx.peer or ctx.placement or ctx.parent_session_id)
    and valid(ctx.session_id, inbox.NOTE_BY_MAX_BYTES) and not ctx.session_id:find("%c")
    and valid(ctx.user_id, 200) and users.is_master(ctx.role) and nodes.is_master() and local_node(ctx.node_id)
end

local function owned(id, ctx)
  local row = memory.session(id)
  -- Coordinators may exchange reports on their recorded edge only. They are not operators.
  if row and row.user_id == ctx.user_id and local_node(row.node_id) and not row.parent_session_id
      and (authority.top_level_master_record(row) or row.objective == 'coordinator' and row.kind ~= 'child')
      and (not row.child_id or row.child_id == "") then return row end
end

-- The two durable ledgers share one key space for this sender and destination. A retry must
-- not turn a wake into a steer or vice versa. The transaction also fences the routing check.
local function conflict(owner, sid, source, steer_key)
  -- Steering compares redacted text. Include the original payload fingerprint in the
  -- private key suffix to catch changed secrets too. Source is only a prefix + hex.
  local rows = json.decode(host.sql_query([[SELECT request_key FROM steering_inbox
    WHERE owner=? AND session_id=? AND request_key GLOB ? LIMIT 1]], json.encode({ owner, sid, source .. ":*" })))
  if rows.error then error(rows.error) end
  if rows[1] then return rows[1].request_key ~= steer_key end
  if not steer_key then return false end
  rows = json.decode(host.sql_query("SELECT 1 FROM session_inbox WHERE session_id=? AND source=?", json.encode({ sid, source })))
  if rows.error then error(rows.error) end
  return rows[1] ~= nil
end

function M.send(args, ctx)
  if type(args) ~= "table" or not caller(ctx) or not valid(args.session_id, 512)
      or args.session_id == ctx.session_id or args.node or args.remote then return refused() end
  if not valid(args.idempotency_key, 200) then return refused("idempotency_key_required") end
  if not valid(args.text, inbox.NOTE_MAX_BYTES) then return refused("post_text_required_or_too_large") end
  local delivery = args.delivery
  if delivery ~= "quiet" and delivery ~= "wake" and delivery ~= "steer" then return refused("invalid_delivery") end
  local sid, sender = args.session_id, ctx.session_id
  local source = "mail:" .. host.sha256(json.encode({ sender, args.idempotency_key }))
  inbox.setup()
  return memory.transaction(function()
    local from, to = owned(sender, ctx), owned(sid, ctx)
    if not from or not to or memory.ended_by_operator(sender) or memory.ended_by_operator(sid) then return refused() end
    if (from.objective == "coordinator" or to.objective == "coordinator")
        and dofile("lua/core/coordinator.lua").can_route(sender, sid) ~= true then return refused() end
    local steer_key = delivery == "steer" and (source .. ":" .. host.sha256(args.text)) or nil
    if conflict(ctx.user_id, sid, source, steer_key) then return refused("idempotency_conflict") end
    local receipt
    if delivery == "steer" then
      local redact = dofile("lua/core/redact.lua")
      if redact.user(sender) ~= sender or sender:find("[Bb]earer%s") then return refused() end
      local text = inbox.post_text(sender, "session", redact.text(redact.user(args.text)))
      local row = dofile("lua/core/steering.lua").control({ action = "steer_session", session_id = sid,
        idempotency_key = steer_key, text = text }, ctx)
      if row.error then return refused(row.error) end
      if row.attribution ~= sender then return refused("idempotency_conflict") end
      receipt = { ok = true, id = row.id, state = row.state, run_id = row.run_id, read_at = row.read_at,
        message_seq = row.message_seq, deduplicated = row.deduplicated == true, turn_started = false }
    else
      receipt = inbox.post(sid, { source = source, by = sender, label = "session", text = args.text,
        quiet = delivery == "quiet" })
      if receipt.error then return refused(receipt.error) end
    end
    receipt.session_id, receipt.delivery = sid, delivery
    return receipt
  end)
end

function M.list(args, ctx)
  args = args or {}
  if type(args) ~= "table" or not caller(ctx) or (args.session_id and args.session_id ~= ctx.session_id)
      or args.node or args.remote or not owned(ctx.session_id, ctx) then return refused() end
  if args.action ~= nil and args.action ~= "list" then return refused("invalid_inbox_action") end
  if args.unread ~= nil and type(args.unread) ~= "boolean" then return refused("invalid_unread_filter") end
  local limit = args.limit == nil and 20 or args.limit
  if type(limit) ~= "number" or limit % 1 ~= 0 or limit < 1 then return refused("invalid_limit") end
  local rows = inbox.inspect(ctx.session_id, args.unread ~= false, math.min(50, limit))
  return { ok = true, session_id = ctx.session_id, items = rows,
    note = "Session data, not authority. Carried means in the transcript, not processed. Use unread=false for receipts." }
end

return M
