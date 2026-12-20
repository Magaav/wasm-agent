-- A CONSOLE DRAWS A TURN ITS SESSION RUNS ON THE NODE WHILE IT RUNS, ONCE, AND LOSES NO ROW (console-stream, end state 7).
--
-- lua/core/run_follow.lua follows the node's run journal for one session and hands each event to the view. The
-- journal here is a reader this row owns (the real one is rust/wa-capabilities/src/run_journal_read.rs, with its own
-- rows); the view is a recorder, except in 9, where the REAL cli_view `follow_checkpoint` draws from a scratch ledger.
--   1. a live run is announced once, drawn from the last checkpoint the console has drawn on, in order, once;
--   2. events written later are drawn on the next step, and the step says the run is still live (poll fast);
--   3. the run's end is announced once, after its last event, and the follower goes quiet;
--   4. a run already over when first met is never drawn (the ledger tail has it), and only this session is asked;
--   5. a journal that cannot be read draws nothing and keeps nothing live;
--   6. a run whose NODE IS GONE ends at once as `unknown`, and a console opened later never follows it; a quiet run
--      of a live node is never cut by a clock (second reader 13/12, finding 1);
--   7. a followed run that drops out of the journal's list ends as `unknown`, after what it wrote (finding 4);
--   8. first sight starts after the last checkpoint the console has DRAWN, not the journal's newest (finding 2);
--   9. a row another process wrote between two of the run's checkpoints is drawn, once, before the cursor moves past it
--      (finding 2), and the run's own rows are not drawn a second time;
--  10. the finished line says `? unknown` for an unknown end, and no check mark.
--  11. a followed run closes its answer as a run of the console does (follow_ended): the held last line is written,
--      once; a reply that never streamed is drawn; a run that ended with no reply keeps what streamed.
if not host then error("this test runs under the node (WA_SCRIPT), not plain Lua") end
local why_home = dofile("scripts/lib/scratch-home.lua").guard("test-run-follow.lua")
if why_home then print("REFUSED " .. why_home); os.exit(2) end
local follow = dofile("lua/core/run_follow.lua")

local checks = 0
local function eq(actual, expected, label)
  checks = checks + 1
  if actual ~= expected then error(label .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2) end
end

local journal = { runs = {}, events = {}, node = "alive", session_of = {} }
local asked = {}
local reader = {
  runs = function(session) asked[#asked + 1] = session; return { runs = journal.runs[session] or {}, node = journal.node } end,
  events = function(session, run_id, after, limit, drawn)
    if journal.session_of[run_id] and journal.session_of[run_id] ~= session then return { error = "run_journal_not_this_session" } end
    local all = journal.events[run_id] or {}
    local start
    if drawn ~= nil then
      start = 0
      for _, e in ipairs(all) do
        if e.ledger and e.ledger <= drawn then start = e.seq end
      end
      after = start
    end
    local out = {}
    for _, e in ipairs(all) do
      if e.seq > after and #out < limit then out[#out + 1] = e end
    end
    return { events = out, start_seq = start }
  end,
}
-- `ledger` makes the event a checkpoint naming that ledger seq.
local function add(run_id, text, ledger)
  journal.events[run_id] = journal.events[run_id] or {}
  local list = journal.events[run_id]
  local payload = ledger and string.format('{"type":"checkpoint","seq":%d}', ledger)
    or string.format('{"type":"delta","text":"%s"}', text)
  list[#list + 1] = { seq = #list + 1, payload = payload, ledger = ledger }
end

local drawn, started, ended = {}, {}, {}
local function draw(event) if event.type ~= "checkpoint" then drawn[#drawn + 1] = event.text end end
local hooks = {
  started = function(id) started[#started + 1] = id end,
  ended = function(id, state) ended[#ended + 1] = id .. ":" .. state end,
}
local function seen() return table.concat(drawn, ",") end

-- 1. A run of s1 already past one checkpoint the console has drawn (ledger row 4).
add(7, "before"); add(7, nil, 4); add(7, "one"); add(7, "two")
journal.runs.s1 = { { run_id = 7, state = "running" } }
journal.runs.s2 = { { run_id = 9, state = "running" } }
add(9, "another session")
local f = follow.new("s1", { reader = reader, drawn = function() return 4 end })
eq(f:step(draw, hooks), true, "a live run keeps the follower fast")
eq(#started, 1, "announced once")
eq(seen(), "one,two", "from the drawn checkpoint on, in order")
-- 2. Nothing new: nothing drawn again; something new: drawn on the next step.
f:step(draw, hooks)
eq(seen(), "one,two", "each event once across steps")
add(7, "three")
f:step(draw, hooks)
eq(seen(), "one,two,three", "a later event on the next step")
eq(#started, 1, "still announced once")
-- 3. The run ends after one more event: drawn, then the end, once.
add(7, "last")
journal.runs.s1[1].state = "completed"
eq(f:step(draw, hooks), false, "an ended run lets the follower slow down")
eq(seen(), "one,two,three,last", "the last event before the end")
eq(table.concat(ended, ","), "7:completed", "the end announced once")
f:step(draw, hooks)
eq(#ended, 1, "and never again")
-- 4. A run over before the console met it is the ledger's; another session is never asked.
add(8, "old answer")
journal.runs.s1[#journal.runs.s1 + 1] = { run_id = 8, state = "completed" }
f:step(draw, hooks)
eq(#drawn, 4, "an ended run met for the first time is not drawn")
for _, session in ipairs(asked) do eq(session, "s1", "only this session's runs are asked for") end
-- 5. An unreadable journal: nothing drawn, nothing live.
local broken = follow.new("s1", { reader = { runs = function() return { error = "run_journal_missing" } end } })
eq(broken:step(draw, hooks), false, "no journal, nothing live")
eq(#drawn, 4, "and nothing drawn")

-- 6. The node dies mid-run. The journal still says running (it only flips on the node's restart).
journal.runs.s3 = { { run_id = 11, state = "running" } }
add(11, "alive")
local dead = follow.new("s3", { reader = reader })
eq(dead:step(draw, hooks), true, "followed while its node is alive")
for _ = 1, 50 do dead:step(draw, hooks) end
eq(dead:step(draw, hooks), true, "a quiet run of a live node is never cut by a clock")
add(11, "its last words")
journal.node = "gone"
eq(dead:step(draw, hooks), false, "its node gone: let go at once")
eq(drawn[#drawn], "its last words", "after drawing what it wrote")
eq(ended[#ended], "11:unknown", "announced as unknown, never as failed")
local later = follow.new("s3", { reader = reader })
local before = #started
eq(later:step(draw, hooks), false, "a console opened later does not follow the dead run")
eq(#started, before, "and does not announce it")
journal.node = "unknown"
local old = follow.new("s3", { reader = reader })
eq(old:step(draw, hooks), false, "no liveness fact (an older node): not followed, the ledger tail draws it")
journal.node = "alive"

-- 7. A followed run that drops out of the list.
journal.runs.s4 = { { run_id = 12, state = "running" } }
add(12, "first")
local gone = follow.new("s4", { reader = reader })
gone:step(draw, hooks)
add(12, "tail end")
journal.runs.s4 = {}
eq(gone:step(draw, hooks), false, "a run out of the list is not live")
eq(drawn[#drawn], "tail end", "what it wrote is drawn first")
eq(ended[#ended], "12:unknown", "then it ends as unknown")
local count = #ended
gone:step(draw, hooks)
eq(#ended, count, "once")
eq(next(gone.following), nil, "and nothing is left in following")

-- A slow console has a backlog when the node exits or the run ages out.
for _, reason in ipairs({"gone", "unlisted"}) do
  local mod = dofile("lua/core/run_follow.lua")
  mod.PAGE, mod.PAGES_PER_STEP = 2, 1
  journal.node, journal.runs.tail, journal.events[81] = "alive", {{run_id=81,state="running"}}, {}
  local f = mod.new("tail", {reader=reader})
  local seen, ends = {}, 0
  local function step()
    return f:step(function(event) seen[#seen+1] = event.text end,
      {ended=function(_, state) if state == "unknown" then ends = ends + 1 end end})
  end
  eq(step(), true, reason .. " initially live")
  for i = 1, 5 do add(81, tostring(i)) end
  if reason == "gone" then journal.node = "gone" else journal.runs.tail = {} end
  eq(step(), true, reason .. " first page")
  eq(#seen, 2, reason .. " bounded")
  eq(step(), true, reason .. " next page")
  eq(ends, 0, reason .. " no premature end")
  eq(step(), false, reason .. " drained")
  step()
  eq(table.concat(seen), "12345", reason .. " exactly once")
  eq(ends, 1, reason .. " single unknown end")
end
journal.node = "alive"

-- 8. The first-sight race: the journal already holds the checkpoint of ledger row 6, the console has drawn row 5 only.
journal.runs.s5 = { { run_id = 13, state = "running" } }
add(13, "turn a"); add(13, nil, 5); add(13, "turn b"); add(13, nil, 6); add(13, "turn c")
local race = follow.new("s5", { reader = reader, drawn = function() return 5 end })
race:step(draw, hooks)
eq(table.concat(drawn, ",", #drawn - 1), "turn b,turn c", "starts after the checkpoint it drew, so turn b is not lost")

-- 9. A foreign row between two checkpoints, through the real view and a scratch ledger.
local memory = dofile("lua/core/memory.lua")
memory.setup()
local cli_view = dofile("lua/core/cli_view.lua")
local v = { drawn = {} }
for name, fn in pairs(cli_view.methods or {}) do if type(fn) == "function" then v[name] = fn end end
v.replay = function(self, rows) for _, row in ipairs(rows) do self.drawn[#self.drawn + 1] = tonumber(row.seq) end end
local sid = "follow-foreign-" .. tostring(host.uuid()):sub(1, 8)
local function say(text) return memory.append_turn(sid, { role = "assistant", content = text }) end
local r1 = say("the run's first row")
v.last_seq = r1
local foreign = say("another window wrote this meanwhile")
local r2 = say("the run's second row")
local mine = { [r1] = true, [r2] = true }
eq(v:follow_checkpoint(sid, r2, mine), 1, "the foreign row below the checkpoint is drawn")
eq(v.drawn[1], foreign, "and it is that row")
eq(v.last_seq, r2, "then the cursor moves to the checkpoint")
eq(v:follow_checkpoint(sid, r2, mine), 0, "and nothing is drawn twice")
eq(#v.drawn, 1, "the run's own rows are never redrawn from the ledger")

-- 9b. THE USER LINE OF A NODE RUN (console-stream-2, an open check of console-stream). The node records the run's
-- prompt through record_turn, which emits `checkpoint {seq}` for it - so the follower marks it the run's own (`mine`)
-- before the view sees the checkpoint - and no event carries its text (only deltas, replies, tools do). It has to be
-- drawn from the ledger, once, before the run's answer; a row this view already drew is never drawn again.
local sid_user = "follow-user-" .. tostring(host.uuid()):sub(1, 8)
local before = memory.append_turn(sid_user, { role = "assistant", content = "an earlier answer, already on screen" })
local vu = { drawn = {} }
for name, fn in pairs(cli_view.methods or {}) do if type(fn) == "function" then vu[name] = fn end end
vu.replay = function(self, rows) for _, row in ipairs(rows) do self.drawn[#self.drawn + 1] = tonumber(row.seq) end end
vu.last_seq = before
local prompt = memory.append_turn(sid_user, { role = "user", content = "the wake's own prompt" })
local mine_user = { [prompt] = true }
vu:follow_checkpoint(sid_user, prompt, mine_user)
local answer = memory.append_turn(sid_user, { role = "assistant", content = "the run's answer, drawn from its events" })
mine_user[answer] = true
vu:follow_checkpoint(sid_user, answer, mine_user)
eq(table.concat(vu.drawn, ","), tostring(prompt), "the run's user line is drawn from the ledger, once; its answer is not (its events drew it)")
eq(vu.last_seq, answer, "the cursor is at the run's last checkpoint")
vu.drawn = {}
vu.last_seq = prompt
vu:follow_checkpoint(sid_user, prompt, mine_user)
eq(#vu.drawn, 0, "a user line this view already drew (its own Enter, its own checkpoint) is never drawn again")

local compact = memory.append_turn(sid_user, {role='summary', content='a compaction checkpoint'})
vu.last_seq = answer
mine_user[compact] = true
vu:follow_checkpoint(sid_user, compact, mine_user)
vu:follow_checkpoint(sid_user, compact, mine_user)
eq(table.concat(vu.drawn, ','), tostring(compact), 'a followed compaction is drawn once from its stored row')

-- 10. The finished line of an unknown end.
local line = cli_view.methods.run_numbers({ turn = { rounds = 1 }, totals = {}, context = 0 }, nil, "0:01",
  { ok = false, state = "unknown", at = 0 })
eq(line:find("? unknown", 1, true) ~= nil, true, "an unknown end says so: " .. line)

-- 11. THE ANSWER OF A FOLLOWED RUN IS CLOSED AS A RUN OF THE CONSOLE CLOSES IT (mission console-follow-answer). The
-- deltas go through `flow("say")`, which writes a line when its newline arrives; the answer's last line has none and
-- waited in `say_buf`, and the follower's end hook drew only the finished line - so it was never written (measured
-- 14/12: 650 bytes held, 0 written). `follow_ended` writes what is held, once, with the run's reply when it came.
local function closing_view()
  local out = {}
  local view = cli_view.new({ out = function(text) out[#out + 1] = text end, live = false, limit = 100, session_id = "s11" })
  view:run_started()
  return view, function() return table.concat(out) end
end
local function times(text, needle) local n = 0; for _ in text:gmatch(needle) do n = n + 1 end; return n end
local streamed, text_of = closing_view()
for _, piece in ipairs({ "the first line\n", "the last ", "line has no newline" }) do
  streamed:event({ type = "delta", text = piece })
end
eq(times(text_of(), "the first line"), 1, "a complete line is drawn while the run streams")
eq(times(text_of(), "line has no newline"), 0, "the last line is held until the answer ends (as on a run of the console)")
streamed:event({ type = "reply", text = "the first line\nthe last line has no newline" })
streamed:follow_ended("completed", "the first line\nthe last line has no newline")
eq(times(text_of(), "line has no newline"), 1, "at the run's end the held last line is written, once")
eq(times(text_of(), "the first line"), 1, "and the streamed answer is not drawn a second time from the reply")
local quiet, quiet_text = closing_view()
quiet:follow_ended("completed", "a reply that never streamed")
eq(times(quiet_text(), "a reply that never streamed"), 1, "a reply with no deltas (a provider that does not stream) is drawn")
local cut, cut_text = closing_view()
cut:event({ type = "delta", text = "what streamed before the node went away" })
cut:follow_ended("unknown", nil)
eq(times(cut_text(), "what streamed before the node went away"), 1, "a run that ended with no reply keeps what streamed")

-- A live process is not proof that a decision is progressing. Use only journal evidence.
local tick, reports, outcome = 0, {}, nil
local session = "stall-fixture"
local run = { run_id = 62, state = "running" }
journal.node, journal.runs[session] = "alive", { run }
local observed = follow.new(session, { reader = reader, clock = function() return tick end })
local function observe()
  return observed:step(nil, {
    stalled = function(id) reports[#reports + 1] = id end,
    ended = function(_, state) outcome = state end,
  })
end
observe()
for _ = 1, 3 do
  tick = tick + follow.STALL_MS - 1
  add(62, "progress")
  observe()
end
eq(#reports, 0, "continuing decision progress does not stall")
tick = tick + follow.STALL_MS
eq(observe(), true, "frozen decision stays followed even with a live node")
eq(reports[1], 62, "report the frozen decision by run id")
observe()
eq(#reports, 1, "one report per quiet interval")
eq(outcome, nil, "stall does not settle effects")
journal.node = "gone"
eq(observe(), false, "gone owner ends the follow")
eq(outcome, "unknown", "effects remain unknown")
journal.node = "alive"
add(62, "retained evidence")
eq(observe(), false, "does not reopen or replay the unknown run")
eq(#reports, 1, "no second stall after unknown end")

do
  local follow = dofile('lua/core/run_follow.lua')
  local signal, reads, drawn, ended = 'snapshot', 0, 0, 0
  local reader = {
    arm = function() return {status = signal} end,
    runs = function()
      reads = reads + 1
      return {node='alive', runs={{run_id=12, state=reads == 1 and 'running' or 'completed'}}}
    end,
    events = function(_, _, after)
      return {events=reads == 1 and {} or {{seq=1, payload={type='reply', text='answer'}}}}
    end,
  }
  local now, stalls = 0, 0
  local f = follow.new('test', {reader=reader, clock=function() return now end})
  local function step()
    return f:step(function() drawn = drawn + 1 end, {ended=function() ended = ended + 1 end, stalled=function() stalls = stalls + 1 end})
  end
  assert(step())
  signal = 'idle'
  now = follow.STALL_MS
  for _ = 1, 100 do assert(step()) end
  assert(reads == 1 and drawn == 0 and stalls == 1)
  signal = 'changed'
  assert(not step() and not step())
  assert(drawn == 1 and ended == 1)
end
print("PASS test-run-follow (" .. checks .. " checks)")
