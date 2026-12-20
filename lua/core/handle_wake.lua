-- A settled pending handle is NEWS for its session (21/11; R1 of the wake mission, 03/12 and 15/12).
-- docs/CODEMODE.md, "A settled handle wakes the session".
--
-- WHY. A script that hands back a handle is telling the model "this work outlives my budget". The work then
-- finishes while the model is idle, and the answer must reach it without the model polling.
--
-- HOW. This module is only the SWEEP: for every scope of pending handles whose records name a live session,
-- poll each open handle with no wait (codemode_pending.wake_settled), and put one item per settle in the
-- session's inbox (lua/core/session_inbox.lua). The inbox owns delivery: the next turn boundary carries every
-- unread item, and an idle session gets ONE turn for its loud items. A read by any path (wait, announce,
-- results.get) closes the item first, so a result already read is never delivered.
--
-- QUIET OR LOUD (Victor 15/12). A call whose command only READS (orchestration_mode.read_only_command, judged
-- when the handle opened) or only waits (the `sleep` tool) has no answer anybody is blocked on: its item rides
-- the next boundary and never starts a turn by itself. Anything the classifier does not know is loud.
local json = dofile("lua/vendor/json.lua")
local M = {}

-- The core modules this file calls, cached per interpreter (the sweep runs on a 2 s tick).
local deps = {}
local function dep(name)
  if not deps[name] then deps[name] = dofile("lua/core/" .. name .. ".lua") end
  return deps[name]
end

-- How much of one settled answer a delivered item carries (lua/core/bash_result.lua, wake_view). Past this
-- the item names the handle and the way to read the rest; it is never cut shorter than this.
M.PROMPT_BYTES = 8 * 1024

-- The words for "work is still running": every handle with its op, its tool, its STATE and its age.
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

-- Is this settle quiet news? The `sleep` tool, or a command the record marked read-only when it opened.
function M.quiet(record)
  if type(record) ~= "table" then return false end
  if tostring(record.tool or "") == "sleep" then return true end
  return record.read_only == true
end

-- One inbox item for one settled handle. Answers true when the item exists (this process made it, or an
-- earlier one already had), so the sweep marks the record and does not poll it again.
function M.schedule(session_id, scope, record)
  local ok, answer = pcall(dep("session_inbox").add, session_id, "result", record.op,
    { scope = scope, quiet = M.quiet(record) })
  if not ok or type(answer) ~= "table" or answer.ok == false then
    pcall(host.log, "handle sweep: inbox item not written: " .. tostring(type(answer) == "table" and answer.reason or answer))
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

-- The placement thread loads both modules anew. Pass only the latest loud start per session from this
-- sweep to the following selfloop tick. No second operation poll or walk of pending files. A missing,
-- failed or stale sweep leaves the stopped-loop watchdog free to recover.
local RESULT_TICK = "__wa_handle_wake_result_tick"
local RESULT_TTL_S = 2 -- one placement interval

-- Reuse the supervisor observations made by this console's existing sweep. A
-- redraw never walks handle files or polls processes. Replace, don't accumulate:
-- a settled handle disappears on the very sweep that delivers its result.
function M.bash_deadlines(session_id, now)
  local tick = rawget(_G, RESULT_TICK)
  if not tick or not tick.deadlines or now < tick.at or now - tick.at > 2 * RESULT_TTL_S then return {} end
  return tick.deadlines[session_id] or {}
end
function M.expected_result_since(session_id, now)
  local tick = rawget(_G, RESULT_TICK)
  if not tick or now < tick.at or now - tick.at > RESULT_TTL_S then return nil end
  if tick.starts[session_id] then return tick.starts[session_id] end
  -- Between settlement and the inbox's idle turn another tick (or another process) can see neither
  -- a running handle nor an armed row. Only bridge the gather window, never wait on a stuck item.
  local inbox = dep("session_inbox")
  local ok, rows = pcall(inbox.unread, session_id, { loud = true })
  local at = ok and type(rows) == "table" and rows[1] and tonumber(rows[1].created_at)
  if at and now >= at and now - at < inbox.GATHER_S then return at end
end

-- The sweep: one poll per open handle, one wake per settle. Answers
-- {scopes, settled, skipped} so a caller (or a test) can see what it did.
function M.sweep(opts)
  opts = opts or {}
  rawset(_G, RESULT_TICK, nil)
  local pending, memory, tools = dep("codemode_pending"), dep("memory"), dep("tools")
  local out = { scopes = 0, settled = 0, skipped = 0 }
  local starts, deadlines = {}, {}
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
        -- A pending file alone is not evidence. Only a fresh, session-matched supervisor answer
        -- for this exact handle can stand in for a recovery wake. Quiet results never arm a turn.
        local function observe_running(record, answer, op)
          local at = tonumber(record.started_at)
          if record.tool == 'bash' and record.session == session_id and answer.operation_id == op
              and answer.session == session_id and not answer.error and tonumber(answer.remaining_ms) then
            local list = deadlines[session_id] or {}
            list[#list+1] = {id=record.op, due_at=now + answer.remaining_ms / 1000, quiet=M.quiet(record)}
            deadlines[session_id] = list
          end
          if not answer.error and answer.operation_id == op and answer.session == session_id
            and answer.overdue == false and (tonumber(answer.remaining_ms) or 0) > 0
            and at and at > 0 and at <= now and record.session == session_id
            and record.state == "running" and not M.quiet(record) then
            starts[session_id] = math.max(starts[session_id] or 0, at)
          end
        end
        out.scopes = out.scopes + 1
        local woken = pending.wake_settled(dispatch,
          { scope = scope, session = session_id, ctx = ctx, dispatch = dispatch }, scope,
          function(record) return M.schedule(session_id, scope, record) end, observe_running)
        out.settled = out.settled + (tonumber(woken) or 0)
      else
        out.skipped = out.skipped + 1
      end
    end
  end
  -- Door (b) of the inbox, on the same tick: an idle session whose loud items have gathered gets its one turn.
  local idle_ok, idle = pcall(function() return dep("session_inbox").idle() end)
  if idle_ok and type(idle) == "table" then
    out.inbox_turns = idle.scheduled
    rawset(_G, RESULT_TICK, { at = now, starts = starts, deadlines = deadlines })
  elseif not idle_ok then pcall(host.log, "inbox idle door failed: " .. tostring(idle)) end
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

-- A HANDOVER MOVES THE WAKE SUBSCRIPTION (session-control A2): every open handle whose record names `from` names
-- `to` instead, so its settlement is news for the session that took the work over. The record, its scope and
-- the work itself are untouched. Answers how many handles were moved.
function M.retarget(from, to)
  from, to = tostring(from or ""), tostring(to or "")
  if from == "" or to == "" then return 0 end
  local pending = dep("codemode_pending")
  local listing = host.list_dir and host.list_dir(pending.dir()) or nil
  if type(listing) == "string" then
    local decoded_ok, decoded = pcall(json.decode, listing)
    listing = decoded_ok and decoded or nil
  end
  local moved = 0
  for _, item in ipairs(type(listing) == "table" and (listing.entries or {}) or {}) do
    local name = tostring(type(item) == "table" and item.name or "")
    if name:match("%.json$") then
      local scope = (name:gsub("%.json$", ""))
      local index, here = pending.open(scope), 0
      for _, handle in ipairs(pending.open_handles(nil, index)) do
        local record = (index.ops or {})[handle.op]
        if record and tostring(record.session or "") == from then
          record.session = to
          here = here + 1
        end
      end
      if here > 0 and pending.save(scope, index) then moved = moved + here end
    end
  end
  return moved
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
