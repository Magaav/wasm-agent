-- A DUE WAKE IS PROBED BEFORE IT BECOMES A TURN, AND THE WAKE'S OWN TURN MAY CANCEL IT (mission 02/12).
--
-- MEASURED on the live node (session 0cd8e139, wake e53f9116, every 600 s, WITH a probe): the wake's turn carried
-- no probe block and its row's `probe_result` was empty - the terminal's idle prompt claimed the row through
-- `selfloop.claim_due` and ran no probe - so a model turn was spent to learn nothing had changed; and the cancel
-- asked for in that same turn answered `wake_already_dispatching`, so the row stayed armed and its count stayed in
-- the footer. Four promises, one per section below:
--
--   * the chat path's claim runs the probe like the node's tick does: changed:false re-arms the row and spends
--     no turn, changed:true (or a broken probe) wakes the model with what it said;
--   * a no-change row cannot hide another row that is due now;
--   * the wake whose turn is running accepts a cancel, applied when that turn ends, and is never due again;
--   * any other dispatching wake - another session's, or another wake of this one - is still refused.
--
-- No model, provider, network or node: the clock is owned by the test, probes are injected except in the reload
-- fixture, and the run scheduler is a counted stub. Exercise the native wake state machine explicitly.
local json = dofile("lua/vendor/json.lua")
local memory = dofile("lua/core/memory.lua")
memory.setup()
local function load_selfloop()
  local loop = dofile("lua/core/selfloop.lua")
  loop.seam_override = function() return false end
  loop.setup()
  return loop
end
local selfloop = load_selfloop()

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
local function contains(text, needle, label)
  checks = checks + 1
  if type(text) ~= "string" or not text:find(needle, 1, true) then
    error(label .. ": expected to find " .. tostring(needle) .. " in " .. tostring(text), 2)
  end
end
local function decode(raw)
  if type(raw) == "string" then return json.decode(raw) end
  return raw
end
local function rows(sql, params)
  return decode(host.sql_query(sql, json.encode(params or {})))
end
local function row(id) return (rows("SELECT * FROM self_wakes WHERE id=?", { id })[1]) end

local T0 = 1700000000
selfloop.set_test_clock(function() return T0 end)
local probe = memory.start_session("local", "chat",
  { id = "wake-claim-probe", user_id = "master", node_id = "test-node", title = "probe claim" })
local cancelling = memory.start_session("local", "chat",
  { id = "wake-claim-cancel", user_id = "master", node_id = "test-node", title = "own-turn cancel" })
local stranger = memory.start_session("local", "chat",
  { id = "wake-claim-stranger", user_id = "master", node_id = "test-node", title = "another session" })
local function ctx_for(session) return { user_id = "master", role = "master", session_id = session } end
local function turn_of(session, wake_id)
  return { user_id = "master", role = "master", session_id = session,
    self_wake = { { kind = "self_wake", version = 1, id = wake_id } } }
end
local nothing = function() return { changed = false } end
local news = function() return { changed = true, detail = "a new log line" } end

-- ---- 1. the chat path probes before the turn: changed:false costs no turn ---------------------
local quiet = selfloop.schedule({ in_seconds = 0, every_seconds = 600, reason = "watch with a probe",
  prompt = "look again", probe = "return {changed=false}", now = T0 }, ctx_for(probe))
check(quiet.ok, "the probed wake is accepted: " .. json.encode(quiet))
eq(selfloop.claim_due(probe, "master", { now = T0, probe = nothing }), nil,
  "the chat path spends no turn when the probe says nothing changed")
local quiet_row = row(quiet.wake.id)
eq(quiet_row.status, "pending", "the row is re-armed, not claimed")
eq(tonumber(quiet_row.attempts), 0, "no claim was recorded for the skipped wake")
eq(tonumber(quiet_row.due_at), T0 + 600, "it is re-armed at the cadence the model asked for")

-- ---- 2. changed:true (and a broken probe) does wake the model, carrying the result -------------
local loud = selfloop.schedule({ in_seconds = 0, every_seconds = 600, reason = "watch with news",
  prompt = "look again", probe = "return {changed=true}", now = T0 }, ctx_for(probe))
check(loud.ok, "the second probed wake is accepted")
local claimed = selfloop.claim_due(probe, "master", { now = T0, probe = news })
check(claimed ~= nil, "a probe that reports news becomes a turn")
eq(claimed.id, loud.wake.id, "the turn is the wake whose probe ran")
contains(selfloop.turn_content(claimed), "Your probe ran before this wake", "the turn carries what the probe said")
contains(tostring(claimed.probe_result), "a new log line", "the row's probe_result is the probe's answer")
selfloop.finish(claimed, true, nil, { now = T0 + 1 })

local broken = selfloop.schedule({ in_seconds = 0, every_seconds = 600, reason = "watch with a broken probe",
  prompt = "look again", probe = "return {changed=true}", now = T0 + 1 }, ctx_for(probe))
local broken_claim = selfloop.claim_due(probe, "master", { now = T0 + 1, probe = function() error("no such column") end })
check(broken_claim ~= nil and broken_claim.id == broken.wake.id, "a probe that cannot answer wakes the model")
contains(tostring(broken_claim.probe_result), "probe_start_failed", "the failure travels to the model")
selfloop.finish(broken_claim, true, nil, { now = T0 + 2 })

-- ---- 3. a no-change row cannot hide a row that is due now -------------------------------------
local hidden_quiet = selfloop.schedule({ in_seconds = 0, every_seconds = 600, reason = "quiet first",
  prompt = "x", probe = "return {changed=false}", now = T0 + 3 }, ctx_for(probe))
local real = selfloop.schedule({ in_seconds = 0, reason = "the one with news", prompt = "x", now = T0 + 3 },
  ctx_for(probe))
local found = selfloop.claim_due(probe, "master", { now = T0 + 3, probe = nothing })
check(found ~= nil, "the claim still finds a wake that is due")
eq(found.id, real.wake.id, "the skipped probe does not swallow the next due wake")
eq(tonumber(row(hidden_quiet.wake.id).due_at), T0 + 3 + 600, "the quiet one was re-armed, not lost")
selfloop.finish(found, true, nil, { now = T0 + 4 })

-- ---- 4. the wake's own turn may cancel it; the cancel lands when the turn ends ----------------
local mine = selfloop.schedule({ in_seconds = 0, every_seconds = 600, reason = "cancel me in my own turn",
  prompt = "x", now = T0 + 10 }, ctx_for(cancelling))
local running = selfloop.claim_due(cancelling, "master", { now = T0 + 10 })
check(running ~= nil and running.id == mine.wake.id, "the wake is claimed by its own session")
contains(selfloop.footer_text(cancelling, { now = T0 + 10 }), "1 wake", "the footer counts the running wake")
local asked = selfloop.cancel({ id = running.id }, turn_of(cancelling, running.id))
eq(asked.ok, true, "the wake's own turn may cancel it: " .. json.encode(asked))
eq(asked.cancelled, running.id, "the answer names the wake the model cancelled")
eq(asked.applies, "when this turn ends", "the answer says when the cancel lands")
eq(row(mine.wake.id).status, "dispatching", "the row is still this turn's while the turn runs")
check(tonumber(row(mine.wake.id).cancel_requested) > 0, "the request is recorded on the row")
selfloop.finish(running, true, nil, { now = T0 + 11 })
local settled = row(mine.wake.id)
eq(settled.status, "cancelled", "the cancel applied when the turn ended")
eq(settled.due_at, nil, "a cancelled wake is not re-armed, whatever its cadence")
eq(selfloop.footer_text(cancelling, { now = T0 + 11 }), "", "the footer's wake count drops with the cancel")
eq(selfloop.claim_due(cancelling, "master", { now = T0 + 700 }), nil, "a cancelled wake is never due again")
local seen = {}
selfloop.tick({ now = T0 + 700, dispatch = function(r) seen[#seen + 1] = r.id; return { accepted = true } end })
eq(row(mine.wake.id).status, "cancelled", "the node's tick leaves the cancelled row settled")
eq(tonumber(row(mine.wake.id).attempts), 1, "the node's tick never claims it again")

-- A pending wake of the same turn is cancelled outright, as before (no marker involved).
local pending_one = selfloop.schedule({ in_seconds = 600, reason = "keep this one", prompt = "x", now = T0 + 12 },
  ctx_for(cancelling))
eq(selfloop.cancel({ id = pending_one.wake.id }, turn_of(cancelling, running.id)).ok, true,
  "a pending wake is still cancelled outright")

-- ---- 5. every other dispatching wake still refuses --------------------------------------------
local first = selfloop.schedule({ in_seconds = 0, every_seconds = 600, reason = "another wake of this session",
  prompt = "x", now = T0 + 20 }, ctx_for(cancelling))
local other_running = selfloop.claim_due(cancelling, "master", { now = T0 + 20 })
check(other_running ~= nil and other_running.id == first.wake.id, "a second wake is claimed")
local refused = selfloop.cancel({ id = other_running.id }, turn_of(cancelling, running.id))
eq(refused.error, "wake_already_dispatching", "another dispatching wake of the same session is still refused")
eq(row(other_running.id).status, "dispatching", "the refused cancel changed nothing")

-- The same row, from a turn that is NOT a wake's own turn (a plain user turn of that session).
local plain = selfloop.cancel({ id = other_running.id }, ctx_for(cancelling))
eq(plain.error, "wake_already_dispatching", "a plain turn of the session cannot cancel a dispatching wake")

-- Another session cannot cancel it either.
local foreign = selfloop.cancel({ id = other_running.id }, turn_of(stranger, other_running.id))
check(foreign.error ~= nil, "another session's cancel is refused: " .. json.encode(foreign))
eq(row(other_running.id).status, "dispatching", "and it changed nothing")
selfloop.finish(other_running, true, nil, { now = T0 + 21 })

-- ---- 6. fresh module instances see the last probe outcome, even after a turn settles ----------
local at = T0 + 1000
local watch = selfloop.schedule({ in_seconds = 0, every_seconds = 600, reason = "remember probe result",
  prompt = "x", now = at, probe = [[
    const count = last === null ? 1 : last.count + 1;
    return {changed: count > 1, count};
  ]] }, ctx_for(stranger))
check(watch.ok, "the reload probe is accepted")
local initial = selfloop.claim_due(stranger, "master", { now = at })
check(initial == nil, "initial last is null; no turn is spent: " .. tostring(initial and initial.probe_result))
eq(decode(row(watch.wake.id).probe_result).count, 1, "the skipped result is persisted")

selfloop = load_selfloop()
local second = selfloop.claim_due(stranger, "master", { now = at + 600 })
check(second and second.id == watch.wake.id, "the reloaded probe reports a change")
eq(decode(second.probe_result).count, 2, "the probe received the skipped result as last")
selfloop.finish(second, true, nil, { now = at + 601 })
eq(decode(row(watch.wake.id).probe_result).count, 2, "re-arming after the turn preserves last")

selfloop = load_selfloop()
eq(selfloop.claim_due(stranger, "master", { now = at + 1200 }), nil, "reload does not shorten the cadence")
local third = selfloop.claim_due(stranger, "master", { now = at + 1201 })
check(third and third.id == watch.wake.id, "the same wake fires after the second reload")
eq(decode(third.probe_result).count, 3, "the probe received the settled result as last")
local stop = selfloop.cancel({ id = third.id }, turn_of(stranger, third.id))
check(stop.ok, "a probed wake can still cancel itself")
selfloop.finish(third, true, nil, { now = at + 1202 })
eq(row(third.id).status, "cancelled", "cancel still wins over repeating")
eq(row(third.id).probe_result, "", "cancel still clears the probe result")

print(json.encode({ checks = checks, ok = true }))
