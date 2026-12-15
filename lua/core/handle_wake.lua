-- A settled pending handle wakes its session (21/11). docs/CODEMODE.md, "A settled handle wakes the
-- session".
--
-- WHY. A script that hands back a handle is telling the model "this work outlives my budget". The
-- work then finishes while the model is idle, and until 21/11 the answer reached it only by luck: the
-- next script in the same scope announced it (pending_settled), so a model that had nothing else to
-- do never learned its build was done. Victor's rule (21/11, copying Claude Code) is that a settled
-- handle starts a model step by itself - with the terminal open OR with only the node serving.
--
-- HOW, and nothing new: the node already has one way to start a turn with nobody typing - a
-- self_wakes row claimed by the node's placement tick (lua/core/selfloop.lua) or by the interactive
-- CLI's idle prompt (lua/core/chat.lua). A settled handle creates one such row, once, with
-- schedule_settled's derived id, and the two surfaces that already claim wakes do the rest. So this
-- module is only the SWEEP: for every scope of pending handles whose records name a live session,
-- poll each open handle with no wait (codemode_pending.wake_settled), and schedule one durable wake
-- per settle.
--
-- EXACTLY ONCE. Two writers are ordinary here (a node serving the session and a terminal on it, or
-- two processes after a restart): the row's id is derived from the operation id, so the second insert
-- is a no-op, and the handle record is marked woke_at only after the insert answered. A process that
-- dies between the two leaves a reconcile case, never a lost answer or a second turn for one settle.
--
-- WHAT THE ROW SAYS. The answer itself, in the same flat shape wait(op) answers (docs/CODEMODE.md,
-- "one result shape"), and the list of handles that are STILL pending with their age - so a model
-- that restarts or has its context compacted needs no memory of what it left running.
local json = dofile("lua/vendor/json.lua")
local M = {}

-- The core modules this file calls, cached per interpreter (the sweep runs on a 2 s tick).
local deps = {}
local function dep(name)
  if not deps[name] then deps[name] = dofile("lua/core/" .. name .. ".lua") end
  return deps[name]
end

-- How much of a settled answer the wake row carries. The full stdout can be 24 KiB and the row is a
-- turn's first user message; past this the row names the handle and the way to read the rest.
M.PROMPT_BYTES = 8 * 1024

local function clip(text, limit)
  limit = limit or M.PROMPT_BYTES
  text = tostring(text or "")
  if #text <= limit then return text end
  return text:sub(1, limit) .. string.format("\n[clipped at %d bytes of %d; the whole answer is the handle's own, read it with results.get(op)]", limit, #text)
end

-- The words for "work is still running", shared by BOTH kinds of wake (item 5 of the seat list, 22/11:
-- pending work listed on every wake). Every handle with its op, its tool, its STATE and its age - the
-- state is named rather than implied by the header, because `running` and `unknown` are both open and
-- they are not the same news: the one whose state was lost is exactly the one a model must not read as
-- healthy. One line for a wake row, one block for a turn (M.pending_text).
local function pending_words(still)
  local parts = {}
  for _, handle in ipairs(still) do
    parts[#parts + 1] = string.format("%s (%s, %s, %ds)", tostring(handle.op),
      tostring(handle.tool or "call"), tostring(handle.state or "unknown"), tonumber(handle.age_s) or 0)
  end
  return {
    string.format("Still pending (%d): %s", #still, table.concat(parts, ", ")),
    "wait(op) resumes one, cancel(op) stops one, results.get(op) re-reads an answer.",
  }
end

-- The words of one wake row: the answer, then what is still running. Read-only and pure, so a test can
-- hold it without a node, a model or a tick.
function M.prompt_for(record, value, still)
  record, still = type(record) == "table" and record or {}, type(still) == "table" and still or {}
  local lines = {}
  lines[#lines + 1] = string.format("%s %s finished while no script was waiting for it (it is %s).",
    tostring(record.tool or "a call"), tostring(record.op or "?"), tostring(record.state or "settled"))
  lines[#lines + 1] = ""
  if value ~= nil then
    lines[#lines + 1] = "Its answer, in the same shape the call itself answers:"
    lines[#lines + 1] = clip(json.encode(value))
  else
    lines[#lines + 1] = string.format(
      "Its answer could not be read back (%s). The handle is kept: results.get(%s) may still answer it.",
      tostring(record.result_error or record.error or "no_retained_result"), tostring(record.op or "op"))
  end
  lines[#lines + 1] = ""
  if #still == 0 then
    lines[#lines + 1] = "No handle is pending any more."
  else
    for _, line in ipairs(pending_words(still)) do lines[#lines + 1] = line end
  end
  return table.concat(lines, "\n")
end

-- Schedule the one durable wake for one settled handle. Answers true when the wake exists (this
-- process made it, or an earlier one already had).
-- A TIMER IS NOT NEWS (factory-boring item 31, measured 13-14/12: a backgrounded `sleep` settled and woke the
-- session for a turn about nothing). A call whose whole work is waiting - the `sleep` tool, or a shell command
-- that is only `sleep <n>` - has no answer anybody waits on, so its settle schedules no wake. It answers true so
-- the sweep marks it once and does not poll it again; `reported` stays false, so the next script in the scope is
-- still told it finished (codemode_pending.announce).
function M.timer_only(record)
  if type(record) ~= "table" then return false end
  local tool = tostring(record.tool or "")
  if tool == "sleep" then return true end
  if tool ~= "bash" and tool ~= "operation" then return false end
  local command = tostring(record.command or ""):gsub("^%s+", ""):gsub("[%s;]+$", "")
  return command:match("^sleep%s+[%d%.]+[smhd]?$") ~= nil
end

function M.schedule(session_id, scope, record, value)
  if M.timer_only(record) then return true end
  local memory, pending, selfloop = dep("memory"), dep("codemode_pending"), dep("selfloop")
  local session = memory.session(session_id)
  if not session then return false end
  local still = pending.open_handles(scope)
  local prompt = M.prompt_for(record, value, still)
  local ok, answer = pcall(selfloop.schedule_settled, record.op, session.user_id, session_id,
    "a pending call settled", prompt)
  if not ok or type(answer) ~= "table" or answer.error or answer.ok == false then
    pcall(host.log, "handle wake: " .. tostring(type(answer) == "table" and (answer.error or answer.reason) or answer))
    return false
  end
  return true
end

-- A SCOPE FILE THAT HOLDS NOTHING TO WAKE IS NOT READ AGAIN UNTIL IT CHANGES (29/11). The sweep runs on the
-- node's 2 s placement tick and used to read and decode EVERY scope index under codemode-pending, and a scope is
-- never deleted - MEASURED on the live node: 27 MB of JSON in hundreds of files, most closed for days, decoded in
-- pure Lua every tick; its wa-placement thread held ~46 % of a core from the first minute after a restart (1.9 s
-- of CPU per tick in a copy of that home, almost all of it here). The memo is process-wide (the tick reloads this
-- file with dofile) and keyed by the file's modified time and size from the listing; it remembers only the one
-- fact that depends on the file alone - "no record here is a running/unknown handle that has not woken, with a
-- session". A file modified within the last RECENT_S seconds is always read: the listing's time is whole seconds,
-- and a write in the same second must not hide behind the memo.
local SCOPE_MEMO = "__wa_handle_wake_scope_memo"
local RECENT_S = 3
local function scope_memo()
  local memo = rawget(_G, SCOPE_MEMO)
  if type(memo) ~= "table" then memo = {}; rawset(_G, SCOPE_MEMO, memo) end
  return memo
end
M.scope_memo = scope_memo

-- The sweep: one poll per open handle, one wake per settle. Answers
-- {scopes, settled, skipped} so a caller (or a test) can see what it did.
function M.sweep(opts)
  opts = opts or {}
  local pending, memory, tools = dep("codemode_pending"), dep("memory"), dep("tools")
  local out = { scopes = 0, settled = 0, skipped = 0 }
  local listing = host.list_dir and host.list_dir(pending.dir()) or nil
  if type(listing) == "string" then
    local decoded_ok, decoded = pcall(json.decode, listing)
    listing = decoded_ok and decoded or nil
  end
  local entries = type(listing) == "table" and (listing.entries or {}) or {}
  local memo, now = scope_memo(), tonumber(host.now and host.now()) or 0
  for _, item in ipairs(entries) do
    local name = tostring(type(item) == "table" and item.name or "")
    local modified = type(item) == "table" and tonumber(item.modified) or nil
    local size = type(item) == "table" and tonumber(item.size) or nil
    local known = memo[name]
    if name:match("%.json$") and known and modified and size and known.modified == modified and known.size == size
      and now - modified > RECENT_S then
      out.skipped = out.skipped + 1
    elseif name:match("%.json$") then
      memo[name] = nil
      local scope = name:gsub("%.json$", "")
      local index = pending.open(scope)
      -- Which session this scope's open handles belong to: a record carries it, and a scope whose
      -- handles name no session (a caller that could not be named) is not woken - there is nobody to
      -- tell, and inventing a session would be a turn in somebody else's conversation.
      local session_id
      for _, record in pairs(index.ops or {}) do
        if record.woke_at == nil and (record.state == "running" or record.state == "unknown")
          and tostring(record.session or "") ~= "" then
          session_id = tostring(record.session)
        end
      end
      if session_id == nil and modified and size and now - modified > RECENT_S then
        memo[name] = { modified = modified, size = size }
      end
      local session = session_id and memory.session(session_id) or nil
      if session and tostring(session.objective or "") ~= "subagent" and session.parent_session_id == nil then
        local role = session.role or "master"
        local ctx = { session_id = session_id, user_id = session.user_id, role = role }
        local function dispatch(tool_name, args, raw)
          return tools.dispatch(memory, tool_name, args, role, ctx, raw)
        end
        out.scopes = out.scopes + 1
        local woken = pending.wake_settled(dispatch,
          { scope = scope, session = session_id, ctx = ctx, dispatch = dispatch }, scope,
          function(record, value) return M.schedule(session_id, scope, record, value) end)
        out.settled = out.settled + (tonumber(woken) or 0)
      else
        out.skipped = out.skipped + 1
      end
    end
  end
  return out
end

-- Every handle a SESSION still holds, across every scope it owns, oldest first: what a wake that is not
-- a settlement has to say as well (M.pending_text). A settlement's own row is built from the sweep,
-- which already has the scope in hand; a timer, an event or a probe wake has only the session id, so the
-- scopes are walked here - the same read the sweep does on its 2 s tick, never a write.
function M.pending_for(session_id)
  session_id = tostring(session_id or "")
  if session_id == "" then return {} end
  local pending = dep("codemode_pending")
  local listing = host.list_dir and host.list_dir(pending.dir()) or nil
  if type(listing) == "string" then
    local decoded_ok, decoded = pcall(json.decode, listing)
    listing = decoded_ok and decoded or nil
  end
  local entries = type(listing) == "table" and (listing.entries or {}) or {}
  local out, seen = {}, {}
  for _, item in ipairs(entries) do
    local name = tostring(type(item) == "table" and item.name or "")
    if name:match("%.json$") then
      local index = pending.open((name:gsub("%.json$", "")))
      for _, handle in ipairs(pending.open_handles(nil, index)) do
        local record = (index.ops or {})[handle.op]
        -- A handle belongs to the session its own record names: a scope can be shared, and a wake must
        -- never read another conversation's work into this one.
        if record and tostring(record.session or "") == session_id and not seen[handle.op] then
          seen[handle.op] = true
          out[#out + 1] = handle
        end
      end
    end
  end
  table.sort(out, function(a, b)
    if (tonumber(a.age_s) or 0) ~= (tonumber(b.age_s) or 0) then
      return (tonumber(a.age_s) or 0) > (tonumber(b.age_s) or 0)
    end
    return tostring(a.op) < tostring(b.op)
  end)
  return out
end

-- The block a wake that is NOT a settlement adds to its turn: what this session still has running.
-- "" when nothing is open, so a session with no pending work reads exactly as it did before (parity:
-- an empty block is no block).
function M.pending_text(session_id)
  local still = M.pending_for(session_id)
  if #still == 0 then return "" end
  local lines = { "Your earlier calls are still running; each one wakes this session when it settles:" }
  for _, line in ipairs(pending_words(still)) do lines[#lines + 1] = line end
  return table.concat(lines, "\n")
end

return M
