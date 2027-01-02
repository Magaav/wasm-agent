-- `wa session park <id> [--reason <text>]`, `wa session release <id>`, `wa session status [<id>]`
-- (22/11).
--
-- WHY. A mission was stopped on purpose - its unit stopped, a HOLD file written in its mission
-- directory - and its session kept working: 196 messages at the stop, 263 an hour later. Each install
-- had written a "deploy pending: resume after the node swap" wake (lua/core/deploy_pause.lua) and the
-- node's tick performed it, in a session that was running a 64-wide load test and saturating the
-- laptop during two landings. A stopped unit and a HOLD file are outside this program, so nothing in
-- it knew the session was parked, and there was no verb that could say so: `wa mission stop` is the
-- mission loop's, and it stops pids.
--
-- So a session can be PARKED. The state is the kernel's (`selfloop.park`: a `self_wake_pauses` row of
-- kind `park`), which is what makes every reader honour it without a second rule - the node's tick
-- dispatches none of that session's wakes and counts them held, the CLI's idle claim takes none, and
-- `selfloop.resume` (the door `wa chat --resume`, `wa resume --session` and a user message all go
-- through) lifts nothing but says it is parked. ONLY `wa session release <id>` lifts it, which is the
-- one promise a stop needs: a hold the session's own next visit undid is not a stop.
--
-- PARK STOPS NOW, LIKE ESC (session-control A2, Victor 16/12). A park also stops the run in flight through the
-- door Esc on an attached turn uses - the node's own `POST /runs {action:"cancel"}` (lua/core/turn_tail.lua,
-- M.stop_run below) - and a run another process holds reads the park at its next step (lua/core/agent.lua,
-- parked_during_run), unwinding as `run_cancelled` exactly as after Esc: an in-flight call is reported unknown and
-- never replayed, a background operation keeps running. The answer says what was observed: run cancelled (the
-- node accepted the stop, or it is the calling run), idle (nothing holds the session) or unknown. The reason is a
-- quiet note for the session's next turn (session_inbox.note, label Parked), by the ENTITY that parked it.
--
-- WHAT IT DOES NOT DO, said plainly so nobody reads more into it: it does not touch a subagent child's own
-- schedule, and it does not cancel a wake - the wake keeps its time, its order, its target and its prompt, and
-- fires once after the release. A user message, `wa chat --resume <id>` or another session's handover lifts it
-- (selfloop.resume with lift_park); the session's own wakes, the node's tick and the re-arm keeper never do.
--
-- This file is the verb only: which session, the words an operator reads, and the exit code. Every
-- decision is `selfloop`'s.
local json = dofile("lua/vendor/json.lua")

local M = {}

M.USAGE = "usage: wa session park <id> [--reason <text>] | wa session release <id> | wa session status [<id>] | wa session end <id> [--reason <text>] | wa session note <id> \"<text>\" [--by <entity>] [--label <word>] [--wake --key <key>] | wa session handover <from> [<to>] [--reason <text>] [--force]"

local function short(id)
  return tostring(id or ""):sub(1, 8)
end

-- Local wall clock, the node's own zone: an operator reads "since 00:10" and not an epoch.
local function at(seconds)
  if not tonumber(seconds) then return "?" end
  return os.date("%Y-%m-%d %H:%M", math.floor(tonumber(seconds)))
end

-- Which session a word means. An exact id first (an allow-list of one: the answer `wa sessions`
-- printed is the answer this takes), then a UNIQUE prefix, because an operator reads and types eight
-- characters. Two matches are refused by name with both ids: guessing which thread a stop meant is the
-- one mistake this verb must not make.
local PREFIX_SCAN = 500
local function resolve(memory, wanted)
  local word = tostring(wanted or "")
  if word == "" then return nil, "no_session_id" end
  local session = memory.session(word)
  if session then return session end
  local matches, seen = {}, {}
  for _, row in ipairs(memory.list_sessions(nil, PREFIX_SCAN) or {}) do
    local id = tostring(row.id or "")
    if id ~= "" and id:sub(1, #word) == word and not seen[id] then
      seen[id] = true
      matches[#matches + 1] = { id = id, title = tostring(row.title or "") }
    end
    if #matches > 1 then break end
  end
  if #matches == 1 then return memory.session(matches[1].id) end
  if #matches > 1 then
    local ids = {}
    for _, match in ipairs(matches) do ids[#ids + 1] = match.id end
    return nil, "ambiguous_session", ids
  end
  return nil, "no_such_session"
end

-- The notes a session has not read yet (session_inbox.note), said beside its wakes so a park can be explained.
local function notes_part(fact)
  local n = tonumber(fact and fact.notes) or 0
  if n == 0 then return "" end
  return "  " .. tostring(n) .. (n == 1 and " note waiting" or " notes waiting")
end

local function count_line(wakes, parked, fired)
  local total = tonumber(wakes) or 0
  local line = tostring(total) .. (total == 1 and " wake " or " wakes ") .. (parked and "held" or "pending")
  -- The delivered count is the one `selfloop.summary` reads for the footer and /wakes (R4): said only when there is one.
  if (tonumber(fired) or 0) > 0 then line = line .. " \194\183 " .. tostring(fired) .. " delivered" end
  return line
end

-- Who is acting, for the record a park, a release and a handover leave: the caller's own session when a tool
-- call names one, else the wa session this shell runs inside, else cli:<user>@<node>.
local function default_author()
  for _, name in ipairs({ "WASM_AGENT_SESSION_ID", "WA_SESSION_ID" }) do
    local value = tostring(host.getenv(name) or "")
    if value ~= "" then return value end
  end
  local ok, node = pcall(function() return dofile("lua/core/nodes.lua").node_name() end)
  node = ok and tostring(node or "") or ""
  if node == "" then node = "node" end
  return "cli:" .. tostring(host.getenv("USER") or host.getenv("USERNAME") or "user") .. "@" .. node
end
local function entity_of(opts)
  local by = tostring(opts.by or "")
  if by == "" then by = tostring(opts.caller_session or "") end
  if by == "" then by = default_author() end
  return by
end

-- THE STOP DOOR: the node's own cancel for the session's run (`POST /runs`, lua/core/turn_tail.lua - the one owner
-- of "ask the node to stop a run of this conversation"; Esc on an attached turn uses it). Replaceable by a row:
-- a test must never reach a live node's port.
function M.stop_run(session_id, opts)
  return dofile("lua/core/turn_tail.lua").cancel(session_id, nil,
    { port = tonumber(host.getenv("WASM_AGENT_PORT")), owner = opts and opts.user_id or nil })
end

-- What the stop observed: cancelled (the node accepted it, or the run is the caller's own and reads the park at
-- its next step), idle (the node has no run and no other process holds the session) or unknown. Never "stopped":
-- a cancel is a request, and the run settles on its own.
local function stop_in_flight(session_id, opts)
  if tostring(opts.caller_session or "") == session_id then
    return "cancelled", "the calling run: it stops at its next step"
  end
  local called, answer = pcall(M.stop_run, session_id, opts)
  if called and type(answer) == "table" and answer.ok and answer.cancel_requested then
    return "cancelled", "the node's run " .. tostring(answer.run_id or "?") .. " (" .. tostring(answer.state or "?")
      .. ") was asked to stop"
  end
  local why = called and type(answer) == "table" and tostring(answer.error or "") or tostring(answer)
  local memory = dofile("lua/core/memory.lua")
  local present_ok, presence = pcall(memory.presence, session_id)
  local me = memory.process_identity()
  if present_ok and type(presence) == "table" and (tonumber(presence.pid) ~= tonumber(me.pid)
      or tostring(presence.boot or "") ~= tostring(me.boot or "")) then
    return "unknown", "process " .. tostring(presence.pid) .. " holds this session; a run there stops at its next step"
  end
  if why == "run_not_found" or why == "cancel_unreachable" then return "idle", nil end
  return "unknown", why ~= "" and why or "the node's answer could not be read"
end

-- End a session by name (R3, Victor 03/12: "a wake never outlives its session"): every pending wake of it is
-- cancelled in this same act, with the reason, and an 'end' hold keeps a wake written later from firing. The
-- decision is `selfloop.end_session`'s; this is the words and the exit code. `wa session release <id>` opens it again.
function M.finish(opts)
  opts = opts or {}
  local memory, selfloop = dofile("lua/core/memory.lua"), dofile("lua/core/selfloop.lua")
  local id, why, ids = opts.session_id, nil, nil
  if not id or id == "" then id, why, ids = resolve(memory, opts.wanted) end
  if not id then
    if why == "ambiguous_session" then
      return { ok = false, code = 2, error = why, matches = ids, lines = {
        "that is not one session: " .. table.concat(ids or {}, ", "), "name it in full: wa session end <id>" } }
    end
    return { ok = false, code = 2, error = why or "no_such_session", lines = {
      "no such session: " .. tostring(opts.wanted or ""), "list them with: wa sessions" } }
  end
  local session_id = tostring(id.id or id)
  local reason = tostring(opts.reason or "")
  local answer = selfloop.end_session(session_id, { owner = opts.user_id, why = reason ~= "" and reason or nil })
  if type(answer) ~= "table" or answer.error then
    return { ok = false, code = 1, error = tostring(type(answer) == "table" and answer.error or answer),
      lines = { "could not end " .. session_id .. ": " .. tostring(type(answer) == "table" and answer.error or answer) } }
  end
  pcall(memory.finish_session, session_id)
  local n = tonumber(answer.cancelled) or 0
  return { ok = true, code = 0, ended = true, session_id = session_id, cancelled = n, lines = {
    "ended " .. session_id,
    "  " .. tostring(n) .. (n == 1 and " pending wake cancelled" or " pending wakes cancelled")
      .. "; no wake fires for this session until: wa session release " .. session_id,
  } }
end

-- Park. Answers `{ ok, code, lines }` plus the facts, so a caller (the CLI, or a test) prints nothing
-- it did not measure.
function M.park(opts)
  opts = opts or {}
  local memory, selfloop = dofile("lua/core/memory.lua"), dofile("lua/core/selfloop.lua")
  local owner = tostring(opts.user_id or "master")
  local by = entity_of(opts)
  local id, why, ids = opts.session_id, nil, nil
  if not id or id == "" then id, why, ids = resolve(memory, opts.wanted) end
  if not id then
    if why == "ambiguous_session" then
      return { ok = false, code = 2, error = why, matches = ids, lines = {
        "that is not one session: " .. table.concat(ids or {}, ", "),
        "name it in full: wa session park <id>",
      } }
    end
    return { ok = false, code = 2, error = why or "no_such_session", lines = {
      "no such session: " .. tostring(opts.wanted or ""),
      "list them with: wa sessions",
    } }
  end
  local session_id = tostring(id.id or id)
  -- The hold first, so no wake can be claimed between the stop and the hold; a run that observes the stop writes
  -- its interrupt hold under it (ON CONFLICT: the park stays).
  local answer = selfloop.park(session_id, owner, opts.reason, { by = by, now = opts.now })
  if type(answer) ~= "table" or answer.error then
    return { ok = false, code = 1, error = tostring(type(answer) == "table" and answer.error or answer),
      lines = { "could not park " .. session_id .. ": " .. tostring(type(answer) == "table" and answer.error or answer) } }
  end
  if answer.parked ~= true then
    -- The hold row was written and gone again inside this call (a release in another process). Saying
    -- "parked" here would be a claim this call cannot stand behind.
    return { ok = false, code = 1, error = "park_raced", session_id = session_id, lines = {
      session_id .. " was released while this call ran, so it is NOT parked; run it again",
    } }
  end
  local reason = tostring(opts.reason or ""):gsub("^%s+", ""):gsub("%s+$", "")
  local note_id = nil
  local run, run_detail = "idle", nil
  if not answer.already then
    -- The context row, no provider call: quiet, carried by the session's next turn.
    local noted = dofile("lua/core/session_inbox.lua").note(session_id, reason ~= "" and reason or "no reason given",
      { by = by, label = "Parked" })
    note_id = type(noted) == "table" and noted.ok and noted.id or nil
  end
  run, run_detail = stop_in_flight(session_id, opts)
  local lines = {}
  lines[#lines + 1] = (answer.already and "already parked " or "parked ") .. session_id .. " by " .. by
  lines[#lines + 1] = "  since " .. at(answer.since)
  lines[#lines + 1] = "  reason: " .. (tostring(answer.reason or "") ~= "" and tostring(answer.reason) or "no reason given")
  lines[#lines + 1] = "  run: " .. run .. (run_detail and (" (" .. run_detail .. ")") or "")
  lines[#lines + 1] = "  " .. count_line(answer.pending, true)
    .. ((tonumber(answer.overdue) or 0) > 0 and (" (" .. tostring(answer.overdue) .. " already due, fires once on release)") or "")
  lines[#lines + 1] = "  no turn runs for this session; release it with: wa session release " .. session_id
  return { ok = true, code = 0, parked = true, already = answer.already and true or false,
    upgraded = answer.upgraded and true or false, by = by, run = run, run_detail = run_detail, note = note_id,
    session_id = session_id, since = answer.since, reason = answer.reason,
    pending = answer.pending, overdue = answer.overdue, lines = lines }
end

-- Release. The wakes were never touched, so what is due is due again - once.
function M.release(opts)
  opts = opts or {}
  local memory, selfloop = dofile("lua/core/memory.lua"), dofile("lua/core/selfloop.lua")
  local id, why, ids = opts.session_id, nil, nil
  if not id or id == "" then id, why, ids = resolve(memory, opts.wanted) end
  if not id then
    if why == "ambiguous_session" then
      return { ok = false, code = 2, error = why, matches = ids, lines = {
        "that is not one session: " .. table.concat(ids or {}, ", "),
        "name it in full: wa session release <id>",
      } }
    end
    return { ok = false, code = 2, error = why or "no_such_session", lines = {
      "no such session: " .. tostring(opts.wanted or ""),
      "list them with: wa sessions",
    } }
  end
  local session_id = tostring(id.id or id)
  local answer = selfloop.release(session_id, opts)
  if type(answer) ~= "table" or answer.error then
    if type(answer) == "table" and answer.error == "session_held_by_interrupt" then
      -- Not a refusal of the operator's intent: an interrupt hold is lifted by coming back to the
      -- session, and deleting it here would re-arm a schedule the user stopped with Esc.
      return { ok = false, code = 1, error = "session_held_by_interrupt", session_id = session_id,
        held_kind = answer.held_kind, since = answer.since, lines = {
        session_id .. " is held by an interrupted run since " .. at(answer.since) .. ", not by a park:",
        "  there is nothing to release; coming back to the session re-arms it: wa chat --resume " .. session_id,
      } }
    end
    return { ok = false, code = 1, error = tostring(type(answer) == "table" and answer.error or answer),
      lines = { "could not release " .. session_id .. ": " .. tostring(type(answer) == "table" and answer.error or answer) } }
  end
  if answer.released ~= true then
    return { ok = false, code = 1, error = "not_parked", session_id = session_id, lines = {
      session_id .. " is not parked; nothing to release (" .. count_line(answer.pending, false) .. ")",
    } }
  end
  local lines = {
    "released " .. session_id,
    "  " .. count_line(answer.pending, false) .. " again"
      .. ((tonumber(answer.overdue) or 0) > 0
        and (" (" .. tostring(answer.overdue) .. " already due, fires once)")
        or (tonumber(answer.overdue_at) and (" (next due " .. at(answer.overdue_at) .. ")") or "")),
  }
  return { ok = true, code = 0, released = true, session_id = session_id, since = answer.since,
    reason = answer.reason, pending = answer.pending, overdue = answer.overdue, lines = lines }
end

-- What a reader -- `wa-sentinel status`, a stop recipe, an operator -- asks: is this session parked,
-- how many of its wakes are held, and since when. With no id: every parked session, which is the one
-- question "did anything get parked on this node" has.
function M.status(opts)
  opts = opts or {}
  local memory, selfloop = dofile("lua/core/memory.lua"), dofile("lua/core/selfloop.lua")
  local wanted = tostring(opts.wanted or "")
  local function one(session_id)
    local hold = selfloop.hold(session_id)
    local summary = selfloop.summary(session_id, opts) or {}
    local fired = tonumber(summary.fired) or 0
    -- What a hold is keeping, from the wake rows themselves: `summary` counts them the same way the
    -- tick does, so a reader here and a reader there cannot disagree.
    return { session_id = session_id, parked = (hold ~= nil and hold.kind == "park") or false,
      held = hold ~= nil, kind = hold and hold.kind or nil, since = hold and hold.since or nil,
      reason = hold and hold.reason or nil, pending = tonumber(summary.pending) or 0, fired = fired,
      notes = tonumber(summary.notes) or 0 }
  end
  if wanted ~= "" then
    local session, why, ids = resolve(memory, wanted)
    if not session then
      if why == "ambiguous_session" then
        return { ok = false, code = 2, error = why, matches = ids, lines = {
          "that is not one session: " .. table.concat(ids or {}, ", "),
          "name it in full: wa session status <id>",
        } }
      end
      return { ok = false, code = 2, error = why or "no_such_session", lines = {
        "no such session: " .. wanted, "list them with: wa sessions",
      } }
    end
    local id = tostring(session.id or session)
    local fact = one(id)
    local line
    if fact.parked then
      line = id .. "  parked since " .. at(fact.since)
        .. "  " .. count_line(fact.pending, true)
        .. "  reason: " .. (tostring(fact.reason or "") ~= "" and tostring(fact.reason) or "no reason given")
    elseif fact.kind == "end" then
      line = id .. "  ended since " .. at(fact.since) .. "  " .. count_line(fact.pending, true, fact.fired)
    elseif fact.held then
      line = id .. "  held by an interrupted run since " .. at(fact.since)
        .. "  " .. count_line(fact.pending, true, fact.fired)
    else
      line = id .. "  not parked  " .. count_line(fact.pending, false, fact.fired)
    end
    line = line .. notes_part(fact)
    -- The state view's facts under the line (session-control A2): the same answer `session {view:"state"}` gives.
    local view = dofile("lua/core/session_view.lua")
    local state_ok, state = pcall(view.state, memory, id)
    local lines = { line }
    if state_ok then
      for _, extra in ipairs(view.state_lines(state)) do lines[#lines + 1] = extra end
    else
      lines[#lines + 1] = "  state unreadable: " .. tostring(state)
    end
    return { ok = true, code = 0, sessions = { fact }, lines = lines, state = state_ok and state or nil,
      parked = fact.parked, session_id = id, pending = fact.pending, since = fact.since }
  end
  -- Every parked session, from the one table that holds them: no scan of the transcript, and a session
  -- that is held by an interrupt is NOT in this answer (the verb's own word is `parked`).
  local rows = host.sql_query("SELECT session_id, reason, paused_at FROM self_wake_pauses WHERE kind='park' ORDER BY paused_at",
    json.encode({}))
  if type(rows) == "string" then
    local decoded_ok, decoded = pcall(json.decode, rows)
    rows = decoded_ok and decoded or {}
  end
  local out, lines = {}, {}
  for _, row in ipairs(type(rows) == "table" and rows or {}) do
    local id = tostring(row.session_id or "")
    if id ~= "" then
      local fact = one(id)
      out[#out + 1] = fact
      lines[#lines + 1] = id .. "  parked since " .. at(fact.since)
        .. "  " .. count_line(fact.pending, true)
        .. "  reason: " .. (tostring(fact.reason or "") ~= "" and tostring(fact.reason) or "no reason given")
        .. notes_part(fact)
    end
  end
  if #lines == 0 then lines[1] = "no session is parked" end
  return { ok = true, code = 0, sessions = out, count = #out, lines = lines }
end

-- Explicitly keyed operator/lane delivery. Never infer a wake or authority from words,
-- --by or --label, resolve a prefix, steer, lift a hold, or start a turn here. Sessions
-- have their own scoped send tool. Only the ordinary inbox idle path can act on loud mail.
local function post_note(memory, opts)
  local sid = tostring(opts.session_id or opts.wanted or "")
  local function refuse(reason)
    return { ok = false, code = 2, error = reason, session_id = sid, lines = { "no note for " .. sid .. ": " .. reason } }
  end
  local key = tostring(opts.key or "")
  if #key > 128 or not key:match("^[%w_.:-]+$") then return refuse("note_key_required_or_invalid") end
  if host.getenv("WASM_AGENT_PROVENANCE") == "child" or host.getenv("WASM_AGENT_IN_TURN") == "1"
      or dofile("lua/core/authority.lua").env_session() or opts.caller_session then
    return refuse("note_requires_local_operator")
  end
  local session = memory.session(sid)
  if not session then return refuse("no_such_session") end
  if session.user_id ~= (opts.user_id or "master") or (session.node_id or "") ~= ""
      or not dofile("lua/core/keys.lua").top_level(session) then return refuse("note_target_forbidden") end
  local source = "cli-note:" .. key
  local quiet = not opts.wake
  local inbox = dofile("lua/core/session_inbox.lua")
  if not inbox.post then return refuse("inbox_post_unavailable") end
  local answer = inbox.post(sid, {
    source = source, text = opts.text, by = entity_of(opts), label = opts.label or "note", quiet = quiet,
  })
  if not answer.ok or not answer.id then return refuse(answer.error or "note_not_confirmed") end
  return { ok = true, code = 0, id = answer.id, session_id = sid, source = source, quiet = quiet,
    deduplicated = answer.deduplicated == true, turn_started = false, lines = {
      "note #" .. tostring(answer.id) .. " for " .. sid .. (answer.deduplicated and " (already posted)" or ""),
      quiet and "  carried at its next turn; no turn started" or "  posted for idle delivery; no turn started",
    } }
end

-- Note. Words for a session's next turn (lua/core/session_inbox.lua owns the item): it starts no turn, and a
-- parked or ended session still takes it - a park must be explainable by its notes.
function M.note(opts)
  opts = opts or {}
  local memory = dofile("lua/core/memory.lua")
  if opts.wake or opts.key ~= nil then return post_note(memory, opts) end
  local id, why, ids = opts.session_id, nil, nil
  if not id or id == "" then id, why, ids = resolve(memory, opts.wanted) end
  if not id then
    if why == "ambiguous_session" then
      return { ok = false, code = 2, error = why, matches = ids, lines = {
        "that is not one session: " .. table.concat(ids or {}, ", "), "name it in full: wa session note <id> \"<text>\"" } }
    end
    return { ok = false, code = 2, error = why or "no_such_session", lines = {
      "no such session: " .. tostring(opts.wanted or ""), "list them with: wa sessions" } }
  end
  local session_id = tostring(id.id or id)
  local session = type(id) == "table" and id or memory.session(session_id)
  if session and session.user_id ~= (opts.user_id or "master") then
    return { ok = false, code = 2, error = "note_target_forbidden", lines = { "no note for " .. session_id .. ": note_target_forbidden" } }
  end
  local by = tostring(opts.by or "")
  if by == "" then by = default_author() end
  local answer = dofile("lua/core/session_inbox.lua").note(session_id, opts.text, { by = by, label = opts.label })
  if type(answer) ~= "table" or not answer.ok then
    local reason = tostring(type(answer) == "table" and answer.reason or answer)
    return { ok = false, code = 2, error = reason, session_id = session_id,
      lines = { "no note for " .. session_id .. ": " .. reason } }
  end
  return { ok = true, code = 0, id = answer.id, source = answer.source, session_id = session_id, by = answer.by,
    label = answer.label, cut = answer.cut, turn_started = false, lines = {
    "note #" .. tostring(answer.id) .. " for " .. session_id .. " (by " .. tostring(answer.by) .. ")",
    "  carried at its next turn; no turn started" .. (answer.cut and " (its text was cut to fit)" or ""),
  } }
end

-- The refusal a word that names no single session gets, in the verb's own usage.
local function unresolved(why, ids, wanted, usage)
  if why == "ambiguous_session" then
    return { ok = false, code = 2, error = why, matches = ids, lines = {
      "that is not one session: " .. table.concat(ids or {}, ", "), "name it in full: " .. usage } }
  end
  return { ok = false, code = 2, error = why or "no_such_session", lines = {
    "no such session: " .. tostring(wanted or ""), "list them with: wa sessions" } }
end

local function trimmed(value) return (tostring(value or ""):gsub("^%s+", ""):gsub("%s+$", "")) end

-- HANDOVER (session-control A2, Victor 16/12): `to` (default: the caller) takes over `from`'s work. `from` is
-- parked (its run stopped, its wakes held, the [Parked] note), its notes are copied into `to` under a first line
-- naming the handover (from's are archived and left as they are), its pending wakes and op wake subscriptions
-- move to `to`, and each side gets a note. A park on `to` is lifted: an explicit handover is a resume. Refused
-- when `to` already has notes, unless `force` (then `to`'s are archived first). Answers facts only.
function M.handover(opts)
  opts = opts or {}
  local memory, selfloop = dofile("lua/core/memory.lua"), dofile("lua/core/selfloop.lua")
  local usage = "wa session handover <from> [<to>]"
  local by = entity_of(opts)
  local from, why, ids = resolve(memory, opts.from)
  if not from then return unresolved(why, ids, opts.from, usage) end
  local to_word = trimmed(opts.to)
  if to_word == "" then to_word = trimmed(opts.caller_session) end
  if to_word == "" then
    for _, name in ipairs({ "WASM_AGENT_SESSION_ID", "WA_SESSION_ID" }) do
      if to_word == "" then to_word = trimmed(host.getenv(name)) end
    end
  end
  if to_word == "" then
    return { ok = false, code = 2, error = "handover_needs_a_target", lines = {
      "no session to hand over to: name it (" .. usage .. ") or run this inside the session taking over" } }
  end
  local to, why_to, ids_to = resolve(memory, to_word)
  if not to then return unresolved(why_to, ids_to, to_word, usage) end
  local from_id, to_id = tostring(from.id or from), tostring(to.id or to)
  if from_id == to_id then
    return { ok = false, code = 2, error = "handover_to_itself", session_id = from_id, lines = {
      "a session cannot take itself over: " .. from_id } }
  end
  if trimmed(selfloop.notes_text(to_id)) ~= "" and not opts.force then
    return { ok = false, code = 2, error = "handover_target_has_notes", session_id = to_id, lines = {
      to_id .. " already has notes; nothing was handed over",
      "replace them (they are archived first) with: wa session handover " .. from_id .. " " .. to_id .. " --force" } }
  end
  local reason = trimmed(opts.reason)
  local parked = M.park({ session_id = from_id, by = by, user_id = opts.user_id, caller_session = opts.caller_session,
    reason = "handed over to " .. to_id .. (reason ~= "" and (": " .. reason) or "") })
  if not parked.ok then return parked end
  local first = "handed over from " .. from_id .. " at " .. at(host.now()) .. ": "
    .. (reason ~= "" and reason or "no reason given")
  local copied = selfloop.notes_handover(from_id, to_id, first, { force = true })
  local owner = tostring((memory.session(to_id) or {}).user_id or opts.user_id or "master")
  local wakes = selfloop.move_wakes(from_id, to_id, owner)
  local inbox = dofile("lua/core/session_inbox.lua")
  local ops = dofile("lua/core/handle_wake.lua").retarget(from_id, to_id)
  local results = inbox.move_results(from_id, to_id)
  inbox.note(from_id, "to " .. to_id .. (reason ~= "" and (": " .. reason) or ""), { by = by, label = "Handed-over" })
  inbox.note(to_id, "from " .. from_id .. (reason ~= "" and (": " .. reason) or ""), { by = by, label = "Took-over" })
  local lifted = selfloop.resume(to_id, owner, { lift_park = by })
  local lines = {
    "handed over " .. from_id .. " to " .. to_id .. " (by " .. by .. ")",
    "  run of " .. from_id .. ": " .. tostring(parked.run) .. (parked.run_detail and (" (" .. parked.run_detail .. ")") or ""),
    "  notes copied: " .. tostring(copied.bytes or 0) .. " bytes" .. (copied.cut and " (cut to fit)" or ""),
    "  moved: " .. tostring(wakes) .. (wakes == 1 and " wake, " or " wakes, ") .. tostring(ops)
      .. (ops == 1 and " op subscription, " or " op subscriptions, ") .. tostring(results) .. " unread result(s)",
  }
  if type(lifted) == "table" and lifted.released_park then
    lines[#lines + 1] = "  released park of " .. to_id .. " by " .. tostring(lifted.by ~= "" and lifted.by or "?")
  end
  return { ok = true, code = 0, from = from_id, to = to_id, by = by, run = parked.run, run_detail = parked.run_detail,
    wakes_moved = wakes, ops_moved = ops, results_moved = results, notes_bytes = copied.bytes or 0,
    notes_cut = copied.cut or false, archived_notes = copied.archived_from, replaced_notes = copied.archived_to,
    released_target_park = (type(lifted) == "table" and lifted.released_park) and true or false, lines = lines }
end

-- THE TOOLS (session_park, session_release, session_handover): the verbs' own semantics, called with the caller's
-- session as the acting entity. Answers the facts, never the CLI's lines or its exit code. The role check is the
-- dispatcher's (lua/core/tools.lua: they are M.admin tools, so a guest gets forbidden_for_role:guest).
function M.tool(name, args, ctx)
  args, ctx = args or {}, ctx or {}
  local base = { user_id = ctx.user_id, caller_session = ctx.session_id }
  local answer
  if name == "session_park" then
    base.wanted, base.reason = args.id, args.reason
    answer = M.park(base)
  elseif name == "session_release" then
    base.wanted = args.id
    answer = M.release(base)
  elseif name == "session_handover" then
    base.from, base.to, base.reason, base.force = args.from, args.to, args.reason, args.force == true
    answer = M.handover(base)
  else
    return { error = "unknown_session_control", effect = "none" }
  end
  local facts = {}
  for key, value in pairs(answer or {}) do if key ~= "lines" and key ~= "code" then facts[key] = value end end
  if not facts.ok then facts.effect = facts.effect or "none" end
  return facts
end

-- `--mission <name>`: the factory's stop recipe writes a HOLD file and stops a unit; the session id is
-- the one the mission directory already recorded (`wa mission status <name>` prints it), so the line
-- the recipe runs names the mission and not an id nobody has to hand.
local function from_mission(name)
  local mission = dofile("lua/core/mission.lua")
  local status = mission.status({ name = name })
  if type(status) ~= "table" or status.error then
    return nil, tostring(type(status) == "table" and (status.error or status.detail) or "mission_unreadable")
  end
  local session = tostring(status.session or "")
  if session == "" or session == "-" then
    return nil, "mission_no_session"
  end
  return session
end

-- The verb. `argv` is the words after `session park`/`session release`/`session status` as the CLI
-- passes them (no flags named twice, `--flag value` pairs). It prints the answer and returns the exit
-- code, and it prints NOTHING about a park it did not observe: `--json` carries the same facts.
function M.cli(verb, argv, ctx)
  argv = argv or {}
  local opts = { user_id = tostring((ctx or {}).user_id or "master"), reason = nil, json = false }
  if verb == "note" and ctx then opts.caller_session = ctx.session_id or ctx.remote or ctx.peer or ctx.subagent end
  local words, index = {}, 1
  while index <= #argv do
    local word = tostring(argv[index])
    if word == "--reason" then
      opts.reason = tostring(argv[index + 1] or "")
      index = index + 2
    elseif verb == "note" and word == "--" then
      for i = index + 1, #argv do words[#words + 1] = argv[i] end
      break
    elseif verb == "note" and word == "--wake" then
      opts.wake = true
      index = index + 1
    elseif verb == "note" and (word == "--by" or word == "--label" or word == "--key") then
      opts[word:sub(3)] = tostring(argv[index + 1] or "")
      index = index + 2
    elseif word == "--mission" then
      local name = tostring(argv[index + 1] or "")
      local session, why = from_mission(name)
      if not session then
        print("no session for mission " .. name .. ": " .. tostring(why))
        print("  a mission records its session in run.lock (SESSION=) or in its out.log (wa: session <id>)")
        return 2
      end
      opts.session_id = session
      index = index + 2
    elseif word == "--json" then
      opts.json = true
      index = index + 1
    elseif verb == "handover" and word == "--force" then
      opts.force = true
      index = index + 1
    elseif word == "--help" or word == "-h" then
      print(M.USAGE)
      return 0
    else
      words[#words + 1] = word
      index = index + 1
    end
  end
  if verb == "status" then
    opts.wanted = words[1]
  elseif verb == "handover" then
    opts.from, opts.to = opts.session_id or words[1], opts.session_id and words[1] or words[2]
    if not opts.from then
      print(M.USAGE)
      return 2
    end
  elseif verb == "note" then
    -- Everything after the session is the note, so its words need no quoting beyond the shell's own.
    if opts.session_id then
      opts.text = table.concat(words, " ")
    else
      opts.wanted = words[1]
      opts.text = table.concat(words, " ", 2)
    end
    if not (opts.wanted or opts.session_id) or opts.text == "" then
      print(M.USAGE)
      return 2
    end
  else
    if not opts.session_id then opts.wanted = words[1] end
    if not opts.wanted and not opts.session_id then
      print(M.USAGE)
      return 2
    end
  end
  local answer
  if verb == "park" then answer = M.park(opts)
  elseif verb == "release" then answer = M.release(opts)
  elseif verb == "status" then answer = M.status(opts)
  elseif verb == "end" then answer = M.finish(opts)
  elseif verb == "note" then answer = M.note(opts)
  elseif verb == "handover" then answer = M.handover(opts)
  else
    print(M.USAGE)
    return 2
  end
  if opts.json then
    local facts = {}
    for key, value in pairs(answer) do if key ~= "lines" then facts[key] = value end end
    print(json.encode(facts))
  else
    for _, line in ipairs(answer.lines or {}) do print(line) end
  end
  return tonumber(answer.code) or (answer.ok and 0 or 1)
end

M.resolve = resolve

return M
