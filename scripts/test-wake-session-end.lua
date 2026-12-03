-- BAR: RELIABILITY (no wake fires for an ended session) and TOKEN (the 59-turns-a-day leak class = 0).
-- A wake never outlives its session (R3, Victor 03/12; brief _queue/wake-behaves-like-claude-code.md, design 3).
--
-- MEASURED on avell 03/12 (read-only): session 7a5d6ea2 closed at 19:52:50Z with a repeating wake armed 28 s before,
-- and the node fired it 56 times in 22 hours, each a paid model turn; 802 of the 815 wake turns of 7 days ran in a
-- session whose `ended_at` was set. The promises pinned here, with no model, provider or node (the scheduler is a
-- counted stub and the clock is the test's):
--   * a process closing its session ends that session's REPEATING wakes in the same act, with the reason; a one-shot
--     wake (the node finishing what the turn started) is kept and still fires once;
--   * the tick retires a repeating wake of an ended session before it can plan it, and a one-shot wake of an ended
--     session more than a day overdue (the 24/11-01/12 stale rows), never by hand;
--   * `wa session end <id>` cancels every pending wake by name, and a wake written after it never fires; a release
--     opens the session again;
--   * a repeating wake whose session ended between its claim and its turn spends no turn.
local json = dofile("lua/vendor/json.lua")
local memory = dofile("lua/core/memory.lua")
memory.setup()
local selfloop = dofile("lua/core/selfloop.lua")
selfloop.setup()

local checks = 0
local function check(value, label)
  checks = checks + 1
  if not value then error(label, 2) end
end
local function eq(actual, expected, label)
  checks = checks + 1
  if actual ~= expected then error(label .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2) end
end
local function contains(text, needle, label)
  checks = checks + 1
  if type(text) ~= "string" or not text:find(needle, 1, true) then
    error(label .. ": expected to find " .. tostring(needle) .. " in " .. tostring(text), 2)
  end
end
local function rows(sql, params)
  local raw = host.sql_query(sql, json.encode(params or {}))
  if type(raw) == "string" then return json.decode(raw) end
  return raw
end
local function row(id) return rows("SELECT * FROM self_wakes WHERE id=?", { id })[1] end
local function exec(sql, params) return host.sql_exec(sql, json.encode(params or {})) end

local T0 = 1700000000
selfloop.set_test_clock(function() return T0 end)
local dispatched = {}
local function fake_dispatch(r) dispatched[#dispatched + 1] = r.id; return { accepted = true, run_id = 1 } end
local function new_session(id)
  local sid = memory.start_session("local", "chat", { id = id, user_id = "master", node_id = "test-node", title = id })
  return sid, { user_id = "master", role = "master", session_id = sid }
end

-- ---- 1. the close ends the cadence, keeps the one-shot ------------------------------------------------
local closing, ctx = new_session("wake-end-close")
local cadence = selfloop.schedule({ in_seconds = 60, every_seconds = 900, reason = "poll the landing" }, ctx).wake
local once = selfloop.schedule({ in_seconds = 60, reason = "read the verdict once" }, ctx).wake
check(cadence.id and once.id, "both wakes are scheduled: " .. json.encode({ cadence, once }))
eq(memory.finish_session(closing), true, "the process closes its session")
eq(row(cadence.id).status, "cancelled", "the close cancelled the repeating wake in the same act")
contains(row(cadence.id).last_error, "session ended: its process closed it", "and it says why")
eq(row(once.id).status, "pending", "the one-shot wake is kept: the node finishes what the turn started")
local first = selfloop.tick({ now = T0 + 61, dispatch = fake_dispatch })
eq(first.dispatched, 1, "the one-shot fires once")
eq(dispatched[#dispatched], once.id, "and it is the one-shot, not the cadence")

-- ---- 2. the tick retires a repeating wake of an ended session (a row from a build before this rule) ---------------
local stale, stale_ctx = new_session("wake-end-stale")
local loop = selfloop.schedule({ in_seconds = 10, every_seconds = 420, reason = "medium-slot runs finished?" }, stale_ctx).wake
exec("UPDATE sessions SET ended_at=? WHERE id=?", { T0 - 5, stale })   -- ended without this build's close
local before = #dispatched
local ticked = selfloop.tick({ now = T0 + 20, dispatch = fake_dispatch })
eq(#dispatched, before, "no turn for a repeating wake of an ended session")
eq(ticked.retired_ended, 1, "the tick names what it retired")
eq(row(loop.id).status, "cancelled", "the row is retired, not left pending")
contains(row(loop.id).last_error, "a repeating wake never fires for an ended session", "with the rule's own words")

-- ---- 3. the stale one-shots of an ended session, by the rule ---------------------------------------------------
local old, old_ctx = new_session("wake-end-overdue")
local overdue = selfloop.schedule({ in_seconds = 60, reason = "kept message from last week" }, old_ctx).wake
local recent = selfloop.schedule({ in_seconds = 60, reason = "a settle from an hour ago" }, old_ctx).wake
exec("UPDATE self_wakes SET due_at=? WHERE id=?", { T0 - 2 * 86400, overdue.id })
exec("UPDATE self_wakes SET due_at=? WHERE id=?", { T0 - 3600, recent.id })
exec("INSERT INTO self_wake_pauses(session_id, owner, reason, paused_at, kind) VALUES(?,?,?,?,'park')", { old, "master", "parked", T0 - 86400 })
exec("UPDATE sessions SET ended_at=? WHERE id=?", { T0 - 3 * 86400, old })
eq(selfloop.retire_ended({ now = T0 }), 1, "one row is more than a day overdue in an ended session")
eq(row(overdue.id).status, "cancelled", "the stale row is retired by the rule, held or not")
contains(row(overdue.id).last_error, "more than a day overdue", "with its reason")
eq(row(recent.id).status, "pending", "an hour-old one-shot is still the node's to finish")

-- ---- 4. ending a session by name -----------------------------------------------------------------------------
local named, named_ctx = new_session("wake-end-named")
local a = selfloop.schedule({ in_seconds = 30, reason = "a" }, named_ctx).wake
local b = selfloop.schedule({ in_seconds = 30, every_seconds = 60, reason = "b" }, named_ctx).wake
local park = dofile("lua/core/session_park.lua")
local printed = {}
local real_print = print
print = function(line) printed[#printed + 1] = tostring(line) end
local code = park.cli("end", { named, "--reason", "mission landed" }, { user_id = "master" })
print = real_print
eq(code, 0, "wa session end exits 0")
contains(table.concat(printed, "\n"), "2 pending wakes cancelled", "and says what it cancelled, by count")
eq(row(a.id).status, "cancelled", "the one-shot is cancelled by name")
eq(row(b.id).status, "cancelled", "the repeating one too")
contains(row(a.id).last_error, "session ended: mission landed", "with the operator's reason")
eq(selfloop.hold(named).kind, "end", "an end hold stays")
-- A call that settles after the end writes its wake (the node's sweep does not know the session ended).
local late = selfloop.schedule_settled("op-late", "master", named, "a pending call settled", "it settled")
check(late.ok, "the late settle is written")
eq(selfloop.claim_due(named, "master", { now = T0 + 100 }), nil, "the CLI claims nothing in an ended session")
local named_before = #dispatched
selfloop.tick({ now = T0 + 100, dispatch = fake_dispatch })
eq(#dispatched, named_before, "and the node dispatches nothing")
eq(row("handle:op-late").status, "cancelled", "the late wake is retired")
contains(row("handle:op-late").last_error, "ended by name", "named as ended by name")
eq(selfloop.release(named).released, true, "a release opens the session again")
eq(selfloop.hold(named), nil, "with no hold left")

-- ---- 5. the session ended between the claim and the turn ------------------------------------------------------
local racing, racing_ctx = new_session("wake-end-race")
local rep = selfloop.schedule({ in_seconds = 5, every_seconds = 300, reason = "race" }, racing_ctx).wake
local claimed = selfloop.claim_due(racing, "master", { now = T0 + 10, boot = "b1" })
eq(claimed and claimed.id, rep.id, "the cadence is claimed")
exec("UPDATE sessions SET ended_at=? WHERE id=?", { T0 + 11, racing })
local ran = selfloop.run_wake({ id = rep.id, owner = "master", session_id = racing })
eq(ran.error, "self_wake_session_ended", "the turn is refused by name")
eq(row(rep.id).status, "cancelled", "and the row is retired, not re-armed")

print(string.format("ok test-wake-session-end: %d checks", checks))
