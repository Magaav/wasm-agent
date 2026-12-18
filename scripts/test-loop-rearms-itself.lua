-- `wa` -- A LOOP THAT DIED BECAUSE ITS LAST TURN ARMED NO NEXT WAKE IS RE-ARMED BY THE NODE (D1, 05/12).
--
-- MEASURED (session 23e10898, this node, 05/12): the turn at 16:56:48 recorded a completed ANSWER and
-- armed no wake. Every row in `self_wakes` is one-shot, so the loop existed only because each turn was
-- about to arm the next one; it did not, and for 3 h 04 m the session had no wake and no run while
-- /health read GREEN (due=6 was six parked test fixtures, dispatchable=0). A promise with no keeper.
--
-- This row pins the keeper: the node re-arms a session that OWNS NOTES and was driving a loop and now has
-- no wake armed, once per gap, in words that name what happened - and it holds back, by name, for a
-- session that has a wake armed, a session on hold, an ended session, a subagent, and a loop it has
-- already re-armed REARM_LIMIT times in the window.
local why_home = dofile("scripts/lib/scratch-home.lua").guard("test-loop-rearms-itself.lua")
if why_home then print("REFUSED " .. why_home); os.exit(2) end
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
local function rows(sql, params)
  local raw = host.sql_query(sql, json.encode(params or {}))
  if type(raw) == "string" then return json.decode(raw) end
  return raw
end
local function exec(sql, params) return host.sql_exec(sql, json.encode(params or {})) end

local OWNER = "master"
local function ctx(sid) return { user_id = OWNER, session_id = sid } end

-- A session that owns notes and whose own wake was DELIVERED: the node's evidence of a loop in progress.
local function loop_session(text)
  local sid = memory.start_session("test", "loop-rearm", { user_id = OWNER, title = "loop re-arm" })
  local wrote = selfloop.notes_write({ text = text or "# mission\n- do the next thing" }, ctx(sid))
  check(wrote and wrote.ok ~= false, "notes_write must land: " .. tostring(wrote and wrote.error))
  local made = selfloop.schedule({ session_id = sid, reason = "step 1", prompt = "continue", in_seconds = 0 }, ctx(sid))
  check(made and made.ok, "the loop's own wake must be armed: " .. tostring(made and made.error))
  -- delivered = it fired once. Written by hand because this row never runs a turn.
  exec("UPDATE self_wakes SET status='delivered', updated_at=? WHERE id=?", { host.now(), made.wake.id })
  return sid, made.wake.id
end
local function armed(sid)
  return rows("SELECT * FROM self_wakes WHERE session_id=? AND status IN ('pending','dispatching')", { sid })
end
local function rearmed(sid)
  return rows("SELECT * FROM self_wakes WHERE session_id=? AND reason=?", { sid, selfloop.REARM_REASON })
end

-- 1. THE GAP: notes + a delivered wake + nothing armed -> the node arms exactly one.
local sid, fired = loop_session()
eq(#armed(sid), 0, "the loop starts with no wake armed (the defect's precondition)")
local out = selfloop.rearm_stopped_loops(host.now(), { idle_seconds = 0 })
eq(out.rearmed, 1, "one session in the gap is re-armed")
eq(#armed(sid), 1, "and its wake is armed again")
local row = rearmed(sid)[1]
check(row ~= nil, "the re-armed row carries the reason this defect is named by")
eq(row.reason, selfloop.REARM_REASON, "the reason names the defect")
eq(row.status, "pending", "the re-armed row is pending, not dispatching: the tick claims it, this function does not")
check(tonumber(row.due_at) > host.now(), "the row is due in the future, so it cannot fire inside this turn")
check(tostring(row.prompt):find("WITHOUT arming a wake", 1, true) ~= nil,
  "the prompt names what happened, so the next turn starts from the fact")
check(tostring(row.prompt):find("arm the next wake yourself", 1, true) ~= nil,
  "and it asks for the arm that was missing")
-- factory-boring item 31: the end that really stops a finished loop is named, with this session's id - a cancelled
-- wake is re-armed again while the notes hold a goal - and so is the way to wait on the operator without polling.
check(tostring(row.prompt):find("wa session end " .. sid, 1, true) ~= nil,
  "and it names the end that stops a finished loop, with this session's id: " .. tostring(row.prompt))
check(tostring(row.prompt):find("waiting-on-operator:", 1, true) ~= nil,
  "and how to wait on the operator without being re-armed")

-- 2. ONE PER GAP: a second tick while the wake is armed adds nothing.
local again = selfloop.rearm_stopped_loops(host.now(), { idle_seconds = 0 })
eq(again.rearmed, 0, "a session with a wake armed is left alone")
eq(#armed(sid), 1, "and it still has exactly one")

-- 3. HELD BY NAME, NOT BY GUESS: each refusal is the one it says it is.
local function refusal(s)
  for _, line in ipairs(selfloop.rearm_stopped_loops(host.now(), { idle_seconds = 0 }).reasons or {}) do
    if line:sub(1, #s) == s then return line end
  end
  return nil
end
check(refusal(sid) ~= nil, "the armed session is reported, so a reader sees why it was not touched")
check(tostring(refusal(sid)):find("a wake is armed", 1, true) ~= nil, "and the reason is the wake it has")

local parked, _ = loop_session()
exec("INSERT INTO self_wake_pauses(session_id,owner,reason,paused_at,kind) VALUES(?,?,?,?,'park')",
  { parked, OWNER, "row fixture: a parked session is never re-armed", host.now() })
local parked_out = selfloop.rearm_stopped_loops(host.now(), { idle_seconds = 0 })
eq(#rearmed(parked), 0, "a held session is not re-armed: the hold is the operator's")

local ended = memory.start_session("test", "loop-rearm", { user_id = OWNER, title = "ended" })
selfloop.notes_write({ text = "# done\n- nothing left" }, ctx(ended))
local made = selfloop.schedule({ session_id = ended, reason = "last", prompt = "x", in_seconds = 0 }, ctx(ended))
exec("UPDATE self_wakes SET status='delivered', updated_at=? WHERE id=?", { host.now(), made.wake.id })
memory.finish_session(ended)
eq(#rearmed(ended), 0, "an ended session is never re-armed, whatever its notes say")

-- 4. THE BOUND: a loop that keeps dying stops instead of spending turns for ever.
local dead, _ = loop_session()
for _ = 1, selfloop.REARM_LIMIT do
  selfloop.rearm_stopped_loops(host.now(), { idle_seconds = 0 })
  -- settle the row the node just armed, exactly as a turn that armed nothing again would leave it
  exec([[UPDATE self_wakes SET status='delivered', updated_at=? WHERE session_id=? AND status='pending' AND reason=?]],
    { host.now(), dead, selfloop.REARM_REASON })
end
eq(#rearmed(dead), selfloop.REARM_LIMIT, "the loop was re-armed up to the bound, once per gap")
local bounded = selfloop.rearm_stopped_loops(host.now(), { idle_seconds = 0 })
eq(#rearmed(dead), selfloop.REARM_LIMIT, "and the " .. selfloop.REARM_LIMIT .. "th re-arm is the last one")
check(#armed(dead) == 0, "nothing is armed for a loop the node has stopped keeping")

-- 5. WAITING ON THE OPERATOR (factory-boring item 31): notes that start with the marker hold the re-arm back by
-- name, the session stays alive (not ended), and rewriting the notes without it resumes the loop.
local waiting = loop_session("waiting-on-operator: which branch should land first?\n# mission\n- land it")
local held = selfloop.rearm_stopped_loops(host.now(), { idle_seconds = 0 })
eq(#armed(waiting), 0, "a session waiting on the operator is not re-armed")
local named = false
for _, reason in ipairs(held.reasons or {}) do
  if reason == waiting .. ": the session waits on the operator" then named = true end
end
check(named, "and the hold is named: " .. json.encode(held.reasons))
check(rows("SELECT ended_at FROM sessions WHERE id=?", { waiting })[1].ended_at == nil, "the session stays alive")
selfloop.notes_write({ text = "# mission\n- land it (operator answered)" }, ctx(waiting))
selfloop.rearm_stopped_loops(host.now(), { idle_seconds = 0 })
eq(#armed(waiting), 1, "notes without the marker resume the loop")

-- 6. The placement tick sweeps handles immediately before the keeper. A live operation that will give
-- the session a loud result is already its next event. Real scope files and inbox, fake supervisor and time.
local pending = dofile("lua/core/codemode_pending.lua")
local inbox = dofile("lua/core/session_inbox.lua")
local now = host.now()
local snapshots, polls = {}, 0
local function working(label, quiet)
  local s = loop_session()
  local op = "op-" .. label
  local record = { op = op, tool = "bash", kind = "operation", state = "running", session = s,
    started_at = now - 120, reported = false, read_only = quiet }
  check(pending.save(label, { ops = { [op] = record } }), "scratch scope " .. label)
  snapshots[op] = { operation_id = op, session = s, state = "running", settled = false, overdue = false, remaining_ms = 60000 }
  return s, snapshots[op]
end
local loud, build = working("build")
local unavailable, lost = working("unavailable")
local quiet = working("read", true)
local other, foreign = working("foreign")
foreign.session = loud
local mismatched, wrong = working("mismatched")
wrong.operation_id = build.operation_id
local stuck, overdue = working("overdue")
overdue.overdue = true
local later = working("later")
memory.append_turn(later, { role = "user", content = "an unrelated request" })
local manual = working("manual")
selfloop.schedule_once("handle:operator-request:answer", OWNER, manual, "decision", "operator's answer")
for _, key in ipairs({ "a", "b" }) do
  selfloop.schedule({ in_seconds = 0, reason = "same label", key = key, prompt = "different task " .. key }, ctx(manual))
end
local real_operation, real_now = host.operation, host.now
now = math.ceil(real_now()) + selfloop.REARM_IDLE_SECONDS + 1
host.now = function() return now end
host.operation = function(action, raw)
  local args = json.decode(raw)
  if action == "status" and args.wait_ms == 0 and snapshots[args.id] then
    polls = polls + 1
    return json.encode(snapshots[args.id])
  end
  error("unexpected operation request: " .. tostring(action))
end
local function tick()
  local sweep = dofile("lua/core/handle_wake.lua").sweep()
  dofile("lua/core/selfloop.lua").rearm_stopped_loops(now, { claim_state = function() return "free" end })
  return sweep
end
tick()
eq(polls, 8, "one existing zero-wait status read per operation, no second polling path")
eq(#armed(loud), 0, "no watchdog poll for a running operation with a settlement turn")
eq(#rearmed(quiet), 1, "a quiet result will not wake the session")
eq(#rearmed(other), 1, "a status for another session is not evidence")
eq(#rearmed(mismatched), 1, "a status for another handle is not evidence")
eq(#rearmed(stuck), 1, "an overdue supervisor cannot promise a turn")
eq(#rearmed(later), 1, "the older operation cannot hold recovery of a newer user request")
local prompts = {}
for _, r in ipairs(armed(manual)) do prompts[r.prompt] = true end
check(prompts["operator's answer"] and prompts["different task a"] and prompts["different task b"],
  "an operator request and two separately keyed prompts survive intact")
eq(#armed(unavailable), 0, "another session waits on its own live operation")
eq(dofile("lua/core/handle_wake.lua").expected_result_since(loud, now + 10), nil, "a missed sweep expires")
snapshots[lost.operation_id] = { error = "operation_supervisor_unreachable" }
now = now + 10
tick()
eq(#rearmed(unavailable), 1, "lost evidence restores normal recovery next tick")
eq(#armed(loud), 0, "a second tick still waits for the event")
build.state, build.settled, build.code = "completed", true, 0
eq(tick().settled, 1, "the result enters the inbox")
eq(#armed(loud), 0, "no watchdog during the inbox gather window")
tick()
eq(#armed(loud), 0, "a second sweep inside the gather window still waits")
now = now + inbox.GATHER_S
eq(tick().inbox_turns, 1, "the sweep reports the one event turn it scheduled")
eq(tick().inbox_turns, 0, "another sweep schedules nothing")
eq(#armed(loud), 1, "just one wake for the whole operation")
check(armed(loud)[1].id:match("^inbox:"), "the wake is for the actual result")
host.operation, host.now = real_operation, real_now

print("ok test-loop-rearms-itself: " .. checks .. " checks")
