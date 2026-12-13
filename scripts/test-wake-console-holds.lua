-- WHILE AN OPEN CONSOLE BEATS A FRESH HOLD, ITS SESSION'S DUE WAKES ARE THE CONSOLE'S (mission console-stream, 13/12).
--
-- Read, not measured: for a session with an open console two processes claimed the same due self-wake rows every
-- 2 s - the console's idle prompt (lua/core/chat.lua `wake_if_due` -> selfloop.claim_due) and the node's tick
-- (selfloop.tick, both its component-plan path and its native row query). The claim is one compare-and-set, so
-- nothing ran twice, but when the node won, the open console only showed the turn afterwards. The rule, in both
-- directions:
--
--   1. fresh hold  -> the tick dispatches nothing for that session, counts it (out.console_held), the row stays
--                     pending, and the console's own claim_due then claims it;
--   2. stale hold  -> (the console is in a long turn, frozen or dead) the tick dispatches it as before;
--   3. no starving -> another session's due row is dispatched in the same tick, even behind 9 held rows
--                     (9 > the page of 8);
--   4. release     -> the console's release removes its own row only (pid+boot), and the tick takes the rows.
--
-- Both paths: the native instance is pinned (seam_override false), the component instance pinned true, and the
-- component half fails if ANY call fell back natively; with no reachable component it is SKIPPED and says so.
if not host then error("this test runs under the node (WA_SCRIPT), not plain Lua") end
local home_guard = dofile("scripts/lib/test-home-guard.lua")
local guard_reason = home_guard.reason({ home = os.getenv("WASM_AGENT_HOME") or "",
  scratch = os.getenv("GATE_ROOT") or os.getenv("TMPDIR") or "" })
if guard_reason then
  error("this test writes a ledger: it refuses to run (" .. guard_reason .. ")")
end

local json = dofile("lua/vendor/json.lua")
local memory = dofile("lua/core/memory.lua")
memory.setup()

local checks = 0
local function check(value, label)
  checks = checks + 1
  if not value then error(label, 2) end
end
local function eq(actual, expected, label)
  checks = checks + 1
  if actual ~= expected then
    error(label .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end
local function decode(raw)
  if type(raw) == "string" then return json.decode(raw) end
  return raw
end
local function rows(sql, params) return decode(host.sql_query(sql, json.encode(params or {}))) end

local T0 = 1700000000
-- Two console identities: what memory.process_identity() answers in a real console, injected so the test owns them.
local ME = { pid = 4242, boot = "boot-console-a" }
local OTHER = { pid = 4343, boot = "boot-console-b" }

local function run_all(module, tag)
  local base = "console-hold-" .. tag .. "-" .. tostring(host.uuid()):sub(1, 8)
  local seen = {}
  local function dispatch(row) seen[#seen + 1] = row.id; return { accepted = true, run_id = #seen } end
  local function session(name)
    local sid = memory.start_session("local", "chat", { id = base .. "-" .. name, user_id = "master",
      node_id = "test-node", title = "console hold " .. name })
    return sid, { user_id = "master", role = "master", session_id = sid }
  end
  local function schedule(ctx, reason)
    local answer = module.schedule({ in_seconds = 0, reason = reason }, ctx)
    check(answer and answer.ok and answer.wake and answer.wake.id, "a wake is scheduled: " .. json.encode(answer))
    return answer.wake.id
  end
  local function row_of(id) return rows("SELECT * FROM self_wakes WHERE id=?", { id })[1] end
  local function dispatched(id)
    for _, got in ipairs(seen) do if got == id then return true end end
    return false
  end
  -- 6 s is the rule (3 x cli_restart.CHECK_SECONDS); asserted on the module at the end, after the behaviour, so a
  -- tree without this change fails on what the tick DOES, not on a missing name.
  local FRESH = tonumber(module.CONSOLE_HOLD_FRESH_SECONDS) or 6
  -- The console's beat, through its own entry; a tree without it gets the same fact written as a console would, so
  -- the rows below say what that tree's tick does with a fresh hold.
  local function beat_as(sid, owner, now, who)
    if module.console_beat then return module.console_beat(sid, owner, { now = now, identity = who }) end
    host.sql_exec([[CREATE TABLE IF NOT EXISTS console_holds (session_id TEXT PRIMARY KEY, owner TEXT NOT NULL DEFAULT '',
      pid INTEGER NOT NULL DEFAULT 0, boot TEXT NOT NULL DEFAULT '', beat_at REAL NOT NULL)]], "[]")
    host.sql_exec("INSERT OR REPLACE INTO console_holds(session_id, owner, pid, boot, beat_at) VALUES(?,?,?,?,?)",
      json.encode({ sid, owner, who.pid, who.boot, now }))
    return { pid = who.pid, boot = who.boot, at = now }
  end

  -- ---- 1 + 3. a fresh hold: the tick leaves the console's rows, and still dispatches another session ------------
  local held_sid, held_ctx = session("held")
  local free_sid, free_ctx = session("free")
  local held_ids = {}
  for i = 1, 9 do held_ids[i] = schedule(held_ctx, "console row " .. i) end
  -- The free row is due LATER than all 9 held rows, so a page of the 8 earliest due rows is all held rows unless
  -- the hold is part of the page's own choice.
  module.set_test_clock(function() return T0 + 1 end)
  local free_id = schedule(free_ctx, "another session's row")
  module.set_test_clock(function() return T0 end)
  local beat = beat_as(held_sid, "master", T0 + 10, ME)
  check(beat and beat.pid == ME.pid, tag .. ": the console beats its hold: " .. json.encode(beat))

  local out = module.tick({ now = T0 + 12, dispatch = dispatch, boot = "node-boot" })
  for _, id in ipairs(held_ids) do
    check(not dispatched(id), tag .. ": a fresh hold keeps the tick off the console's row " .. id)
    eq(row_of(id).status, "pending", tag .. ": the console's row is still pending")
  end
  eq(tonumber(out.console_held), 9, tag .. ": the tick counts the rows it left to the console")
  check(dispatched(free_id), tag .. ": another session's due row is dispatched in the same tick (no starvation): "
    .. json.encode(out) .. " seen=" .. json.encode(seen))
  eq(#seen, 1, tag .. ": and nothing else was dispatched")
  eq(row_of(free_id).status, "dispatching", tag .. ": the free row is the node's")

  -- The console's own claim takes the row the tick left.
  local claimed = module.claim_due(held_sid, "master", { now = T0 + 12, boot = "console-boot" })
  check(claimed and claimed.id == held_ids[1], tag .. ": the console claims the row the tick left: " .. json.encode(claimed))
  eq(row_of(held_ids[1]).status, "dispatching", tag .. ": and it is the console's now")
  module.finish(claimed, true, nil, { now = T0 + 13 })

  -- ---- 2. a stale hold (no beat for longer than FRESH): the tick takes the rows as before -------------------------
  seen = {}
  out = module.tick({ now = T0 + 10 + FRESH + 1, dispatch = dispatch, boot = "node-boot" })
  eq(tonumber(out.console_held), 0, tag .. ": a stale hold holds nothing")
  check(dispatched(held_ids[2]), tag .. ": a stale hold: the tick dispatches the console's row: " .. json.encode(seen))

  -- ---- 4. release: only the console's OWN row, and the tick then takes the session's rows -------------------------
  beat_as(held_sid, "master", T0 + 30, OTHER) -- another console took the session
  check(not module.console_release(held_sid, { identity = ME }), tag .. ": a console does not release another's hold")
  eq(#rows("SELECT * FROM console_holds WHERE session_id=?", { held_sid }), 1, tag .. ": the newer hold stands")
  seen = {}
  out = module.tick({ now = T0 + 31, dispatch = dispatch, boot = "node-boot" })
  check(not dispatched(held_ids[9]), tag .. ": the newer console's fresh hold is honoured")
  check(module.console_release(held_sid, { identity = OTHER }), tag .. ": the console releases its own hold")
  eq(#rows("SELECT * FROM console_holds WHERE session_id=?", { held_sid }), 0, tag .. ": release removes the hold")
  seen = {}
  out = module.tick({ now = T0 + 32, dispatch = dispatch, boot = "node-boot" })
  eq(tonumber(out.console_held), 0, tag .. ": a released hold holds nothing")
  check(#seen > 0 and dispatched(held_ids[9]) or row_of(held_ids[9]).status ~= "pending",
    tag .. ": after release the tick dispatches the session's rows: " .. json.encode(seen))

  -- A hold for another owner holds nothing of this owner's rows: claim_due filters on owner, so the tick must not
  -- leave a row the console could never claim.
  local _, owner_ctx = session("owner")
  local owner_id = schedule(owner_ctx, "row of master")
  beat_as(owner_ctx.session_id, "someone-else", T0 + 40, ME)
  seen = {}
  module.tick({ now = T0 + 41, dispatch = dispatch, boot = "node-boot" })
  check(dispatched(owner_id), tag .. ": a hold of another owner does not keep this owner's row from the node")
  module.console_release(owner_ctx.session_id, { identity = ME })
  eq(tonumber(module.CONSOLE_HOLD_FRESH_SECONDS), 6, tag .. ": fresh is 3 x cli_restart.CHECK_SECONDS")
end

-- 5. ONE OWNER OF "WHICH DUE ROWS" (second reader 13/12, finding 3): the component path refills the slots its plan
-- spent on held rows through selfloop.dispatchable, so that read must select what the plan selects. Compared on the
-- component path only (the plan is the component's), on rows that differ in every field a backoff or an attempt limit
-- would read: a new condition in either query turns this red.
local function plan_equals_dispatchable(module)
  check(type(module.dispatchable) == "function", "one native read of the dispatchable rows (selfloop.dispatchable)")
  host.sql_exec("UPDATE self_wakes SET status='cancelled' WHERE status='pending'", "[]")
  local sid = memory.start_session("local", "chat", { id = "console-hold-parity-" .. tostring(host.uuid()):sub(1, 8),
    user_id = "master", node_id = "test-node", title = "console hold parity" })
  local ctx = { user_id = "master", role = "master", session_id = sid }
  local ids = {}
  for i = 1, 6 do
    module.set_test_clock(function() return T0 + 100 + i end)
    local answer = module.schedule({ in_seconds = 0, reason = "parity " .. i }, ctx)
    check(answer and answer.ok and answer.wake, "a parity wake is scheduled: " .. json.encode(answer))
    ids[i] = answer.wake.id
  end
  module.set_test_clock(function() return T0 end)
  host.sql_exec("UPDATE self_wakes SET attempts=9, last_error='failed before' WHERE id=?", json.encode({ ids[2] }))
  host.sql_exec("UPDATE self_wakes SET every_seconds=60, fired=5 WHERE id=?", json.encode({ ids[3] }))
  host.sql_exec("UPDATE self_wakes SET updated_at=? WHERE id=?", json.encode({ T0 + 199, ids[4] }))
  local now = T0 + 200
  local answer = decode(host.selfloop(json.encode({ op = "plan", now = now, stale_seconds = 1800 })))
  check(type(answer) == "table" and answer.ok and type(answer.result) == "table", "the component plans: " .. json.encode(answer))
  local planned, native = {}, {}
  for _, row in ipairs(answer.result.due or {}) do planned[#planned + 1] = tostring(row.id) end
  for _, row in ipairs(module.dispatchable(now, 8)) do native[#native + 1] = tostring(row.id) end
  eq(#planned, 6, "the plan takes every due parity row")
  eq(table.concat(native, ","), table.concat(planned, ","), "selfloop.dispatchable selects exactly what the plan selects")
end

local function instance(seam)
  local module = dofile("lua/core/selfloop.lua")
  module.setup()
  module.seam_override = seam and function() return true, "active_component" end
    or function() return false, "seam_disabled" end
  module.set_test_clock(function() return T0 end)
  return module
end

run_all(instance(false), "native")
print("wake console holds: the native path ok (" .. checks .. " checks)")

local reachable = nil
if type(host.selfloop) == "function" then
  local probe = decode(host.selfloop(json.encode({ op = "summary", session_id = "", now = 0 })))
  reachable = type(probe) == "table" and probe.ok == true
  if not reachable then
    print("note: the selfloop component did not answer: " .. tostring(type(probe) == "table" and probe.error or probe))
  end
end
if reachable then
  local logged, real_log = {}, host.log
  host.log = function(line) logged[#logged + 1] = tostring(line) end
  local called, failure = pcall(function()
    local module = instance(true)
    run_all(module, "component")
    plan_equals_dispatchable(module)
  end)
  host.log = real_log
  if not called then error(failure, 0) end
  for _, line in ipairs(logged) do
    check(not line:find("served natively", 1, true), "the component answered every call (no native fallback): " .. line)
  end
elseif (os.getenv("WA_SELFLOOP_COMPONENT_WASM") or "") ~= "" then
  error("the runner promised the selfloop component and it did not answer")
else
  print("SKIP wake console holds: the component half (no selfloop component reachable in this process)")
end
print("wake console holds ok: " .. checks .. " checks, native" .. (reachable and " + component" or " (component SKIPPED)"))
