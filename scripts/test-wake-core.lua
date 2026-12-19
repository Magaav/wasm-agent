-- `wa` -- THE WAKE MODULE TELLS THE TRUTH AND A LOOP CAN END ITSELF (mission wake-core, 16/12; W1, W2, W4 and the
-- planner's amendment of 13:47:42Z).
--
-- MEASURED (`wa turns --since 30d`, avell): stale and stacked wakes of one promise fired one after another (T-f69146,
-- T-a711c5, T-0581cd: 29 notes); a session could not end its own loop because the node's D1 re-arm armed it again
-- (T-080ebb, T-1c2185, T-2b47da); wake_list from a wake's own turn counted that wake as still to come, and its prompt
-- read as cut at 400 bytes (T-1437d1, T-12a916). And on session b47565fd a re-arm was armed UNDER a 50-minute run
-- that wrote no message, failed `session_busy` 52 times, and was delivered after the run had armed its own wake.
--
-- Each numbered block is one acceptance line of the brief; each can fail on the base (the key, the close, the
-- `current` mark and the re-arm holds do not exist there). The component half of the same shapes is in
-- scripts/test-selfloop-component.lua (parity).
local why_home = dofile("scripts/lib/scratch-home.lua").guard("test-wake-core.lua")
if why_home then print("REFUSED " .. why_home); os.exit(2) end
local json = dofile("lua/vendor/json.lua")
local memory = dofile("lua/core/memory.lua")
memory.setup()
local selfloop = dofile("lua/core/selfloop.lua")
-- The native path, pinned: this file is about the rules, and the parity suite runs them through the component.
selfloop.seam_override = function() return false, "seam_disabled" end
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
local function rows(sql, params)
  local raw = host.sql_query(sql, json.encode(params or {}))
  if type(raw) == "string" then return json.decode(raw) end
  return raw
end
local function exec(sql, params) return host.sql_exec(sql, json.encode(params or {})) end

local OWNER = "master"
local function ctx(sid, wake_id)
  local out = { user_id = OWNER, role = "master", session_id = sid }
  if wake_id then out.self_wake = { { kind = "self_wake", id = wake_id } } end
  return out
end
local function session(title) return memory.start_session("test", "wake-core", { user_id = OWNER, title = title }) end
local function live(sid)
  return rows("SELECT * FROM self_wakes WHERE session_id=? AND status IN ('pending','dispatching') ORDER BY created_at", { sid })
end
local function pending(sid) return rows("SELECT * FROM self_wakes WHERE session_id=? AND status='pending'", { sid }) end
local function row_of(id) return rows("SELECT * FROM self_wakes WHERE id=?", { id })[1] end
local FREE = function() return "free" end
local HELD = function() return "held" end

-- 1. TWO WAKES WITH THE SAME KEY LEAVE ONE PENDING ROW, AND THE ANSWER NAMES `replaced` (W1).
local s1 = session("same key")
local first = selfloop.schedule({ in_seconds = 60, reason = "poll the gate", prompt = "look once" }, ctx(s1))
check(first.ok and first.replaced == nil, "the first wake of a key is a new row: " .. json.encode(first))
local second = selfloop.schedule({ in_seconds = 300, reason = "  poll the gate  ", prompt = "look again" }, ctx(s1))
check(second.ok, "the second wake is accepted: " .. json.encode(second))
eq(second.replaced, first.wake.id, "the second wake names the row it replaced (the key defaults to the trimmed reason)")
eq(second.same_id, true, "and says the replaced row kept its id")
eq(second.wake.id, first.wake.id, "the replaced row keeps its id")
eq(#pending(s1), 1, "two wakes with one key leave ONE pending row")
eq(row_of(first.wake.id).prompt, "look again", "the row carries the newer prompt")
check(math.abs(tonumber(row_of(first.wake.id).due_at) - (host.now() + 300)) < 5, "and the newer time")
-- An explicit key joins two different reasons; a different key is a different promise (the control).
local keyed = selfloop.schedule({ in_seconds = 30, every_seconds = 600, reason = "other words", key = "poll the gate" }, ctx(s1))
eq(keyed.replaced, first.wake.id, "an explicit key replaces the row whose reason is that key")
eq(keyed.wake.key, "poll the gate", "the view says the key")
eq(row_of(first.wake.id).every_seconds and tonumber(row_of(first.wake.id).every_seconds), 600, "the cadence is replaced too")
local other = selfloop.schedule({ in_seconds = 30, reason = "a different promise" }, ctx(s1))
check(other.ok and other.replaced == nil, "a different key adds a row: " .. json.encode(other))
eq(#pending(s1), 2, "so the session holds two")
local long_key = selfloop.schedule({ in_seconds = 30, reason = "x", key = string.rep("k", 201) }, ctx(s1))
eq(long_key.error, "wake_key_too_long", "a key over 200 bytes is refused by name")
-- An event wake with the key of a time wake replaces it: the promise moves from the clock to the event.
local evented = selfloop.schedule({ on = { "deploy.done" }, reason = "a different promise" }, ctx(s1))
eq(evented.replaced, other.wake.id, "an event wake replaces the pending time wake of its key")
check(row_of(other.wake.id).due_at == nil, "and the replaced row has no clock any more")

-- 2. SAME KEY WHILE THE ROW IS DISPATCHING: a new pending row, and the finished row does NOT re-arm (W1).
local s2 = session("dispatching")
local running = selfloop.schedule({ in_seconds = 0, every_seconds = 60, reason = "watch the build" }, ctx(s2))
exec("UPDATE self_wakes SET status='dispatching', attempts=1 WHERE id=?", { running.wake.id })
local beside = selfloop.schedule({ in_seconds = 120, reason = "watch the build", prompt = "the newer plan" }, ctx(s2))
check(beside.ok and beside.replaced == nil, "a dispatching row is not replaced: " .. json.encode(beside))
check(beside.wake.id ~= running.wake.id, "the new wake is its own row")
eq(row_of(running.wake.id).status, "dispatching", "and the running row is untouched")
local settled = selfloop.finish(row_of(running.wake.id), true, nil, {})
eq(settled.status, "delivered", "the running row settles instead of re-arming at its cadence")
eq(settled.superseded_by, beside.wake.id, "and names the row that superseded it")
eq(#live(s2), 1, "one live row is left: the newer one")
eq(live(s2)[1].id, beside.wake.id, "and it is the newer one")
-- The control: a repeating row with no successor re-arms exactly as before.
local alone = selfloop.schedule({ in_seconds = 0, every_seconds = 60, reason = "repeat alone" }, ctx(s2))
exec("UPDATE self_wakes SET status='dispatching', attempts=1 WHERE id=?", { alone.wake.id })
eq(selfloop.finish(row_of(alone.wake.id), true, nil, {}).status, "pending", "a repeating row with no successor re-arms")

-- A loop with notes and a delivered wake: the evidence the D1 re-arm reads.
local function loop_session(title, notes)
  local sid = session(title)
  -- The wake first, then the notes: a wake armed AFTER notes that start `done:` reopens the loop (review finding 1),
  -- so a session whose notes say done wrote them after its last wake.
  local made = selfloop.schedule({ in_seconds = 0, reason = "step 1", prompt = "continue" }, ctx(sid))
  exec("UPDATE self_wakes SET status='delivered', updated_at=? WHERE id=?", { host.now(), made.wake.id })
  selfloop.notes_write({ text = notes or "# mission\n- do the next thing" }, ctx(sid))
  return sid
end
local function held_reason(sid, opts)
  opts = opts or {}
  local out = selfloop.rearm_stopped_loops(host.now(), { idle_seconds = 0, claim_state = opts.claim_state or FREE,
    presence = opts.presence })
  for _, line in ipairs(out.reasons or {}) do
    if line:sub(1, #sid + 2) == sid .. ": " then return line:sub(#sid + 3), out end
  end
  return nil, out
end
local function rearms(sid) return rows("SELECT * FROM self_wakes WHERE session_id=? AND reason=?", { sid, selfloop.REARM_REASON }) end

-- 3. wake({done:true}) CANCELS THE PENDING ROWS, REPORTS THE RUNNING ONE, AND THE RE-ARM SAYS `the loop was closed` (W2).
local s3 = loop_session("done")
local p1 = selfloop.schedule({ in_seconds = 600, reason = "check later" }, ctx(s3))
local p2 = selfloop.schedule({ on = { "land.*" }, reason = "wait for the landing" }, ctx(s3))
local turn = selfloop.schedule({ in_seconds = 0, every_seconds = 60, reason = "this turn" }, ctx(s3))
exec("UPDATE self_wakes SET status='dispatching', attempts=1 WHERE id=?", { turn.wake.id })
local refused = selfloop.schedule({ done = true, reason = "x", in_seconds = 5 }, ctx(s3))
eq(refused.error, "wake_done_takes_no_schedule", "done with a time is refused by name, nothing cancelled")
eq(#pending(s3), 2, "and the refusal cancelled nothing")
local closed = selfloop.schedule({ done = true, reason = "the goal is met" }, ctx(s3, turn.wake.id))
check(closed.ok and closed.closed == true, "done closes the loop: " .. json.encode(closed))
eq(#closed.cancelled, 2, "both pending wakes are cancelled")
eq(#closed.still_dispatching, 1, "the running one is reported, not claimed cancelled")
eq(closed.still_dispatching[1], turn.wake.id, "and it is this turn's own row")
eq(row_of(p1.wake.id).status, "cancelled", "the time wake is cancelled")
eq(row_of(p2.wake.id).status, "cancelled", "the event wake is cancelled")
local own_end = selfloop.finish(row_of(turn.wake.id), true, nil, {})
eq(own_end.status, "cancelled", "this turn's repeating row ends with the turn instead of re-arming")
local why = held_reason(s3)
eq(why, "the loop was closed: the goal is met", "the re-arm holds back and says why")
eq(#rearms(s3), 0, "and arms nothing")
-- A repeating row of ANOTHER turn that ends while the loop is closed does not come back either.
local s3b = loop_session("done, other turn running")
local elsewhere = selfloop.schedule({ in_seconds = 0, every_seconds = 60, reason = "another turn" }, ctx(s3b))
exec("UPDATE self_wakes SET status='dispatching', attempts=1 WHERE id=?", { elsewhere.wake.id })
selfloop.schedule({ done = true, reason = "finished" }, ctx(s3b))
local after_close = selfloop.finish(row_of(elsewhere.wake.id), true, nil, {})
eq(after_close.status, "delivered", "a running repeating row does not re-arm into a closed loop")
eq(after_close.loop_closed, "finished", "and says the loop was closed")
-- Scheduling a new wake reopens the loop.
selfloop.schedule({ in_seconds = 600, reason = "new work" }, ctx(s3))
eq(selfloop.loop_closed_reason(s3), nil, "a new wake reopens a closed loop")

-- 4. NOTES THAT START WITH `done:` HOLD THE RE-ARM; REWRITING THEM WITHOUT IT REOPENS (W2).
local s4 = loop_session("done notes", "done: shipped in 1a2b3c\n# mission\n- land it")
local held4 = held_reason(s4)
eq(held4, "the loop was closed: shipped in 1a2b3c", "notes starting done: hold the re-arm, by name")
eq(#rearms(s4), 0, "and nothing is armed")
selfloop.notes_write({ text = "# mission\n- one more thing" }, ctx(s4))
selfloop.rearm_stopped_loops(host.now(), { idle_seconds = 0, claim_state = FREE })
eq(#rearms(s4), 1, "notes without the marker resume the re-arm")
check(tostring(rearms(s4)[1].prompt):find("wake({done:true", 1, true) ~= nil,
  "and the re-arm prompt names wake({done:true, reason}) as the way to stop: " .. tostring(rearms(s4)[1].prompt))
-- And a done:true close is lifted by a notes rewrite without the marker, too.
local s4b = loop_session("done then notes")
selfloop.schedule({ done = true, reason = "closed" }, ctx(s4b))
selfloop.notes_write({ text = "done: still closed" }, ctx(s4b))
check(selfloop.loop_closed_reason(s4b) ~= nil, "notes with the marker keep it closed")
selfloop.notes_write({ text = "# mission, reopened" }, ctx(s4b))
eq(selfloop.loop_closed_reason(s4b), nil, "notes without the marker reopen it")

-- 5. wake_list FROM A WAKE'S OWN TURN: that row is `current`, and `pending` does not count it (W4).
local s5 = session("current")
local mine = selfloop.schedule({ in_seconds = 0, reason = "my own turn" }, ctx(s5))
local next_one = selfloop.schedule({ in_seconds = 600, reason = "the next one" }, ctx(s5))
exec("UPDATE self_wakes SET status='dispatching', attempts=1 WHERE id=?", { mine.wake.id })
local listed = selfloop.list({}, ctx(s5, mine.wake.id))
local own_row, next_row
for _, wake in ipairs(listed.wakes) do
  if wake.id == mine.wake.id then own_row = wake end
  if wake.id == next_one.wake.id then next_row = wake end
end
check(own_row ~= nil and own_row.current == true, "the wake whose turn is asking is marked current: " .. json.encode(listed))
eq(own_row.note, "ends with this turn", "and says it ends with this turn")
check(next_row ~= nil and next_row.current == nil, "another wake is not marked")
eq(listed.pending, 1, "pending counts the next wake only")
-- A current row that reads `pending` (claimed by the CLI's own path, or settled back) is still not counted.
exec("UPDATE self_wakes SET status='pending' WHERE id=?", { mine.wake.id })
eq(selfloop.list({}, ctx(s5, mine.wake.id)).pending, 1, "a pending current row is not counted as pending")
eq(selfloop.list({}, ctx(s5)).pending, 2, "the control: from an ordinary turn both are pending")

-- 6. A PROMPT OVER 400 BYTES IS CUT IN THE VIEW ONLY, AND THE WAKE TURN RECEIVES IT WHOLE (W4).
local s6 = session("long prompt")
local whole = string.rep("a long instruction, ", 40) .. "AND THE LAST WORDS"
local long = selfloop.schedule({ in_seconds = 0, reason = "long", prompt = whole }, ctx(s6))
eq(long.wake.prompt_cut, true, "the view says it is cut")
eq(long.wake.prompt_bytes, #whole, "and how long the whole prompt is")
eq(#long.wake.prompt, 400, "the view is 400 bytes")
local short = selfloop.schedule({ in_seconds = 0, reason = "short", prompt = "brief" }, ctx(s6))
eq(short.wake.prompt_cut, nil, "a short prompt carries no cut flag")
local content = selfloop.turn_content(row_of(long.wake.id), {})
check(content:find(whole, 1, true) ~= nil, "the wake turn carries the whole prompt, last words included")

-- 7 (amendment a). A RUN IN FLIGHT THAT WRITES NO MESSAGE GETS NO RE-ARM.
local s7 = loop_session("long run")
local why7 = held_reason(s7, { claim_state = HELD })
eq(why7, "a run is in flight", "a held run claim holds the re-arm back, whatever the message recency")
eq(#rearms(s7), 0, "and arms nothing")
-- When the claim store cannot say, a live presence row answers.
local why7b = held_reason(s7, { claim_state = function() return "unknown" end, presence = function() return true end })
eq(why7b, "a run is in flight", "a live presence row holds it back when the claim is unknown")
-- The control: the run ended, the loop is re-armed.
held_reason(s7, { claim_state = FREE })
eq(#rearms(s7), 1, "with the claim free the stopped loop is re-armed")

-- 8 (amendment b). A RE-ARM WHOSE SESSION ARMED ITS OWN WAKE BEFORE DISPATCH SPENDS NO TURN.
local rearm_row = rearms(s7)[1]
selfloop.schedule({ in_seconds = 600, reason = "the run's own next step" }, ctx(s7))
exec("UPDATE self_wakes SET status='dispatching', attempts=1 WHERE id=?", { rearm_row.id })
local ran = selfloop.run_wake({ id = rearm_row.id, owner = OWNER, session_id = s7, claim_state = FREE })
check(ran.superseded == true and ran.skipped == true, "the stale re-arm is withdrawn without a turn: " .. json.encode(ran))
eq(row_of(rearm_row.id).status, "superseded", "its row is superseded")
check(tostring(row_of(rearm_row.id).last_error):find("armed its own wake", 1, true) ~= nil, "and says why")
-- And one whose session has a run in flight is withdrawn too, instead of failing session_busy for an hour.
local s8 = loop_session("rearm under a run")
held_reason(s8, { claim_state = FREE })
local r8 = rearms(s8)[1]
exec("UPDATE self_wakes SET status='dispatching', attempts=1 WHERE id=?", { r8.id })
local ran8 = selfloop.run_wake({ id = r8.id, owner = OWNER, session_id = s8, claim_state = HELD })
check(ran8.superseded == true, "a re-arm meeting a run in flight is withdrawn: " .. json.encode(ran8))
eq(row_of(r8.id).status, "superseded", "its row is superseded, not deferred")
-- The control: a re-arm that is still true is not withdrawn.
local s9 = loop_session("rearm still true")
held_reason(s9, { claim_state = FREE })
eq(selfloop.withdraw_stale_rearm(rearms(s9)[1], host.now(), { claim_state = FREE }), nil,
  "a re-arm with no other wake and no run is left to run")


-- 10 (review finding 1). NOTES STILL STARTING `done:` DO NOT KEEP A LOOP CLOSED AFTER A NEW WAKE REOPENED IT.
local s10 = loop_session("done notes then a new wake", "done: shipped\n# mission")
check(selfloop.loop_closed_reason(s10) ~= nil, "done: notes close the loop")
local again = selfloop.schedule({ in_seconds = 0, every_seconds = 60, reason = "new cadence" }, ctx(s10))
check(again.ok, "a new wake is accepted: " .. json.encode(again))
eq(selfloop.loop_closed_reason(s10), nil, "the new wake reopens the loop although the notes still start with done:")
exec("UPDATE self_wakes SET status='dispatching', attempts=1 WHERE id=?", { again.wake.id })
local rearmed = selfloop.finish(row_of(again.wake.id), true, nil, {})
eq(rearmed.status, "pending", "so its repeating row re-arms instead of settling as a closed loop")
eq(rearmed.loop_closed, nil, "and names no closed loop")
-- Notes rewritten with the marker AFTER that wake close it again.
selfloop.notes_write({ text = "done: really finished" }, ctx(s10))
eq(selfloop.loop_closed_reason(s10), "really finished", "done: notes written after the reopen close it again")

-- 11 (review finding 2). wake({done:true}) LEAVES THE NODE'S OWN PROMISES OWED.
local s11 = loop_session("done keeps node rows")
local mine = selfloop.schedule({ in_seconds = 600, reason = "model wake" }, ctx(s11))
selfloop.schedule_once("handle:operator-request:t11", OWNER, s11, "operator decision", "decided", {})
selfloop.schedule_once("inbox:t11", OWNER, s11, selfloop.INBOX_REASON, selfloop.INBOX_PROMPT, {})
local pause = dofile("lua/core/deploy_pause.lua")
local resume = selfloop.schedule({ in_seconds = 60, reason = pause.RESUME_REASON, prompt = "resume" }, ctx(s11))
local closed11 = selfloop.schedule({ done = true, reason = "goal met" }, ctx(s11))
check(closed11.ok, "done closes: " .. json.encode(closed11))
eq(#closed11.cancelled, 1, "only the model's own wake is cancelled")
eq(closed11.cancelled[1], mine.wake.id, "and it is that wake")
eq(#closed11.still_owed, 3, "the operator, inbox and resume rows are reported as owed")
eq(row_of("handle:operator-request:t11").status, "pending", "the operator decision row is untouched")
eq(row_of("inbox:t11").status, "pending", "the inbox row is untouched")
eq(row_of(resume.wake.id).status, "pending", "the deploy resume is untouched")

-- 12 (review finding 6). ONLY done:true CLOSES; A NON-BOOLEAN done IS REFUSED BY NAME.
local s12 = session("done must be boolean")
local p12 = selfloop.schedule({ in_seconds = 600, reason = "keep me" }, ctx(s12))
eq(selfloop.schedule({ done = "false", reason = "x" }, ctx(s12)).error, "wake_done_must_be_a_boolean", "done:'false' is refused")
eq(selfloop.schedule({ done = 0, reason = "x" }, ctx(s12)).error, "wake_done_must_be_a_boolean", "done:0 is refused")
eq(row_of(p12.wake.id).status, "pending", "and nothing was cancelled")
local not_done = selfloop.schedule({ done = false, in_seconds = 60, reason = "a plain wake" }, ctx(s12))
check(not_done.ok and not_done.closed == nil, "done:false schedules a plain wake: " .. json.encode(not_done))

-- 13 (review finding 3). WITHDRAWN RE-ARMS DO NOT USE UP THE RE-ARM LIMIT.
local s13 = loop_session("superseded rearms")
for i = 1, selfloop.REARM_LIMIT do
  exec([[INSERT INTO self_wakes(id,owner,session_id,status,reason,prompt,on_topics,probe,probe_result,event_json,fired_at,
    created_at,updated_at,attempts,last_error,boot) VALUES(?,?,?,'superseded',?,'','[]','','','',0,?,?,0,'withdrawn','')]],
    { "s13-" .. i, OWNER, s13, selfloop.REARM_REASON, host.now(), host.now() })
end
selfloop.rearm_stopped_loops(host.now(), { idle_seconds = 0, claim_state = FREE })
local live13 = rows("SELECT * FROM self_wakes WHERE session_id=? AND reason=? AND status='pending'", { s13, selfloop.REARM_REASON })
eq(#live13, 1, "a session whose earlier re-arms were all withdrawn is still re-armed")

print("ok test-wake-core: " .. checks .. " checks")
