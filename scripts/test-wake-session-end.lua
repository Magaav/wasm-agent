-- BAR: RELIABILITY (no wake fires for an ended session), TOKEN (the 59-turns-a-day leak class = 0) and
-- USEFULNESS 2 ("check every 15 min until it lands" survives its worker's exit).
-- A wake never outlives its session (R3, Victor 03/12; brief _queue/wake-behaves-like-claude-code.md, design 3).
--
-- MEASURED on avell 03/12 (read-only): session 7a5d6ea2 closed at 19:52:50Z with a repeating wake armed 28 s before,
-- and with no process in it the node fired that wake 56 times in 22 hours, each a paid model turn. A session is hosted
-- by the NODE, so a process closing it is not its end (Fable 03/12). The promises pinned here, with no model, provider
-- or node (the scheduler is a counted stub, the clock is the test's):
--   * a `wa chat --once` exit keeps its repeating wake, and the wake fires;
--   * a session that has had no live process for a day has every wake retired, with the reason (the bound);
--   * a session a process opens again is live again (agent.new clears ended_at), so its new cadence is kept - but a
--     wake's own turn does not reopen it;
--   * `wa session end <id>` cancels every pending wake by name, and a wake written after it never fires; a release
--     opens the session again;
--   * a wake whose session crossed the line between its claim and its turn spends no turn.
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

local DAY = selfloop.ENDED_OVERDUE_SECONDS

-- ---- 1. a --once exit keeps its cadence, and it fires -----------------------------------------------------
local worker, ctx = new_session("wake-end-once")
local cadence = selfloop.schedule({ in_seconds = 60, every_seconds = 900, reason = "check the landing until it lands" }, ctx).wake
check(cadence and cadence.id, "the cadence is scheduled")
eq(memory.finish_session(worker), true, "the worker exits and closes its session")
eq(row(cadence.id).status, "pending", "the close keeps the repeating wake: the node hosts the session")
exec("UPDATE sessions SET ended_at=? WHERE id=?", { T0 - 60, worker })   -- closed a minute ago on the test clock
local fired = selfloop.tick({ now = T0 + 61, dispatch = fake_dispatch })
eq(fired.dispatched, 1, "the cadence fires after the worker's exit")
eq(dispatched[#dispatched], cadence.id, "and it is that cadence")

-- ---- 2. the bound: a day with no live process retires every wake, with the reason -----------------------------
local stale, stale_ctx = new_session("wake-end-bound")
local loop = selfloop.schedule({ in_seconds = 10, every_seconds = 420, reason = "medium-slot runs finished?" }, stale_ctx).wake
local once = selfloop.schedule({ in_seconds = 10, reason = "read the verdict" }, stale_ctx).wake
local young, young_ctx = new_session("wake-end-young")
local kept = selfloop.schedule({ in_seconds = 10, every_seconds = 300, reason = "closed an hour ago" }, young_ctx).wake
exec("UPDATE sessions SET ended_at=? WHERE id=?", { T0 - DAY - 1, stale })
exec("UPDATE sessions SET ended_at=? WHERE id=?", { T0 - 3600, young })
local before = #dispatched
local ticked = selfloop.tick({ now = T0 + 20, dispatch = fake_dispatch })
eq(ticked.retired_ended, 2, "the tick retires both wakes of the session past the bound, and names the count")
eq(row(loop.id).status, "cancelled", "the repeating wake is retired")
eq(row(once.id).status, "cancelled", "and the one-shot")
eq(row(loop.id).last_error, "session ended: no live process in the session for a day", "with the bound's own words")
check(row(kept.id).status ~= "cancelled", "a session closed an hour ago keeps its cadence")
eq(#dispatched, before + 1, "only the young session's wake fired")

-- ---- 3. reopened is live: resume -> schedule repeating -> tick -> still pending ---------------------------------
local resumed, resumed_ctx = new_session("wake-end-resumed")
exec("UPDATE sessions SET ended_at=? WHERE id=?", { T0 - 2 * DAY, resumed })
local agentlib = dofile("lua/core/agent.lua")
-- U2 (measured 05/12): a wake turn DOES reopen a session its host died under - a restart is not an end - and
-- still does not reopen one an operator ended by name. The two ends differ only in a self_wake_pauses row.
agentlib.new(resumed, function() end, "master", "master", "", { self_wake = true })
eq(memory.session(resumed).ended_at, nil, "a wake's own turn reopens a session its host died under")
local operator_ended, operator_ctx = new_session("wake-end-by-operator")
exec("UPDATE sessions SET ended_at=? WHERE id=?", { T0 - 2 * DAY, operator_ended })
selfloop.end_session(operator_ended, { why = "the operator ended it" })
agentlib.new(operator_ended, function() end, "master", "master", "", { self_wake = true })
check(memory.session(operator_ended).ended_at ~= nil, "a wake's own turn does not reopen a session an operator ended")
agentlib.new(resumed, function() end, "master", "master", "")
eq(memory.session(resumed).ended_at, nil, "a process opening the session clears ended_at")
local renewed = selfloop.schedule({ in_seconds = 600, every_seconds = 900, reason = "loop in a resumed chat" }, resumed_ctx).wake
selfloop.tick({ now = T0 + 30, dispatch = fake_dispatch })
eq(row(renewed.id).status, "pending", "the resumed session's cadence is still pending after a tick")
eq(selfloop.retire_ended({ now = T0 + 30, session_id = resumed }), 0, "the bound does not touch a reopened session")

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
local late = selfloop.schedule_once("handle:op-late", "master", named, "a pending call settled", "it settled")
check(late.ok, "a call that settles after the end writes its wake")
eq(selfloop.claim_due(named, "master", { now = T0 + 100 }), nil, "the CLI claims nothing in an ended session")
local named_before = #dispatched
selfloop.tick({ now = T0 + 100, dispatch = fake_dispatch })
eq(#dispatched, named_before, "and the node dispatches nothing")
eq(row("handle:op-late").status, "cancelled", "the late wake is retired")
eq(row("handle:op-late").last_error, "session ended: ended by name", "named as ended by name")
eq(selfloop.release(named).released, true, "a release opens the session again")
eq(selfloop.hold(named), nil, "with no hold left")

-- ---- 4b. an end by name does not outlive a person coming back; a park does ---------------------------------------
local back, back_ctx = new_session("wake-end-back")
selfloop.end_session(back, { why = "mission landed" })
-- A late settled call with no opener: still never fires.
selfloop.schedule_once("handle:op-nobody", "master", back, "a pending call settled", "nobody came back")
local back_before = #dispatched
selfloop.tick({ now = T0 + 200, dispatch = fake_dispatch })
eq(#dispatched, back_before, "end by name, late settled call, no opener: nothing fires")
eq(row("handle:op-nobody").status, "cancelled", "and the late wake is retired")
-- A person comes back: the open lifts the end hold, and what the session schedules fires.
dofile("lua/core/agent.lua").new(back, function() end, "master", "master", "")
eq(selfloop.hold(back), nil, "the reopen lifts the end hold")
local again = selfloop.schedule({ in_seconds = 10, reason = "back at work" }, back_ctx).wake
selfloop.tick({ now = T0 + 300, dispatch = fake_dispatch })
eq(dispatched[#dispatched], again.id, "end by name, reopen, schedule: it fires")
-- A park is the operator's word: a reopen does not lift it.
local parked, parked_ctx = new_session("wake-end-parked")
selfloop.park(parked, "master", "operator stop", { now = T0 })
dofile("lua/core/agent.lua").new(parked, function() end, "master", "master", "")
eq(selfloop.hold(parked).kind, "park", "a reopen does not lift a park")

-- ---- 5. the session crossed the bound between the claim and the turn -----------------------------------------
local racing, racing_ctx = new_session("wake-end-race")
local rep = selfloop.schedule({ in_seconds = 5, every_seconds = 300, reason = "race" }, racing_ctx).wake
local claimed = selfloop.claim_due(racing, "master", { now = T0 + 10, boot = "b1" })
eq(claimed and claimed.id, rep.id, "the cadence is claimed")
exec("UPDATE sessions SET ended_at=? WHERE id=?", { T0 - DAY - 1, racing })
local ran = selfloop.run_wake({ id = rep.id, owner = "master", session_id = racing })
eq(ran.error, "self_wake_session_ended", "the turn is refused by name")
eq(row(rep.id).status, "cancelled", "and the row is retired, not re-armed")

print(string.format("ok test-wake-session-end: %d checks", checks))
