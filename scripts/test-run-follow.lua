-- A CONSOLE DRAWS A TURN ITS SESSION RUNS ON THE NODE WHILE IT RUNS, AND NEVER TWICE (console-stream, end state 7).
--
-- lua/core/run_follow.lua follows the node's run journal for one session and hands each event to the view. The
-- journal here is a reader this row owns (the real one is rust/wa-capabilities/src/run_journal_read.rs, with its own
-- rows); the view is a recorder. Five promises:
--   1. a live run is announced once, drawn from its LAST CHECKPOINT on, in order, each event once across steps;
--   2. events written later are drawn on the next step, and the step says the run is still live (poll fast);
--   3. the run's end is announced once, after its last event, and the follower goes quiet;
--   4. a run already over when first met is never drawn (the ledger tail has it), and another session's runs are
--      never asked for;
--   5. a journal that cannot be read draws nothing and keeps nothing live.
if not host then error("this test runs under the node (WA_SCRIPT), not plain Lua") end
local follow = dofile("lua/core/run_follow.lua")

local checks = 0
local function eq(actual, expected, label)
  checks = checks + 1
  if actual ~= expected then error(label .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2) end
end

local journal = { runs = {}, events = {} }
local asked = {}
local reader = {
  runs = function(session) asked[#asked + 1] = session; return { runs = journal.runs[session] or {} } end,
  events = function(run_id, after, limit)
    local all = journal.events[run_id] or {}
    local checkpoint, last, out = 0, 0, {}
    for _, e in ipairs(all) do
      last = e.seq
      if e.payload:find('"checkpoint"', 1, true) then checkpoint = e.seq end
      if e.seq > after and #out < limit then out[#out + 1] = e end
    end
    return { events = out, checkpoint_seq = checkpoint, last_seq = last }
  end,
}
local function add(run_id, text, kind)
  journal.events[run_id] = journal.events[run_id] or {}
  local list = journal.events[run_id]
  list[#list + 1] = { seq = #list + 1, payload = string.format('{"type":"%s","text":"%s"}', kind or "delta", text) }
end

local drawn, started, ended = {}, {}, {}
local function draw(event) drawn[#drawn + 1] = event.text or event.type end
local hooks = {
  started = function(id) started[#started + 1] = id end,
  ended = function(id, state) ended[#ended + 1] = id .. ":" .. state end,
}

-- 1. A run of s1 already past one checkpoint: what came before it is the ledger's.
add(7, "before"); add(7, "cp", "checkpoint"); add(7, "one"); add(7, "two")
journal.runs.s1 = { { run_id = 7, state = "running" } }
journal.runs.s2 = { { run_id = 9, state = "running" } }
add(9, "another session")
local f = follow.new("s1", { reader = reader })
eq(f:step(draw, hooks), true, "a live run keeps the follower fast")
eq(#started, 1, "announced once")
eq(table.concat(drawn, ","), "one,two", "from the last checkpoint on, in order")
-- 2. Nothing new: nothing drawn again; something new: drawn on the next step.
f:step(draw, hooks)
eq(table.concat(drawn, ","), "one,two", "each event once across steps")
add(7, "three")
f:step(draw, hooks)
eq(table.concat(drawn, ","), "one,two,three", "a later event on the next step")
eq(#started, 1, "still announced once")
-- 3. The run ends after one more event: drawn, then the end, once.
add(7, "last")
journal.runs.s1[1].state = "completed"
eq(f:step(draw, hooks), false, "an ended run lets the follower slow down")
eq(table.concat(drawn, ","), "one,two,three,last", "the last event before the end")
eq(table.concat(ended, ","), "7:completed", "the end announced once")
f:step(draw, hooks)
eq(#ended, 1, "and never again")
-- 4. A run over before the console met it is the ledger's; another session is never asked.
add(8, "old answer")
journal.runs.s1[#journal.runs.s1 + 1] = { run_id = 8, state = "completed" }
f:step(draw, hooks)
eq(#drawn, 4, "an ended run met for the first time is not drawn")
for _, session in ipairs(asked) do eq(session, "s1", "only this session's runs are asked for") end
-- 6. A run the journal still calls running but that wrote nothing for STALE_SECONDS (a node that died mid-run) is let
-- go, announced as stale, so the console's tail and wakes are not held for as long as the node stays down.
local clock = 1000
local quiet = follow.new("s3", { reader = reader, now = function() return clock end })
journal.runs.s3 = { { run_id = 11, state = "running" } }
add(11, "cp", "checkpoint")
eq(quiet:step(draw, hooks), true, "a live run is followed")
clock = clock + follow.STALE_SECONDS - 1
eq(quiet:step(draw, hooks), true, "still followed just before the bound")
clock = clock + 2
eq(quiet:step(draw, hooks), false, "let go after STALE_SECONDS of silence")
eq(ended[#ended], "11:stale", "announced as stale")
add(11, "late")
quiet:step(draw, hooks)
eq(#drawn, 4, "and never drawn again")
-- 5. An unreadable journal: nothing drawn, nothing live.
local broken = follow.new("s1", { reader = { runs = function() return { error = "run_journal_missing" } end } })
eq(broken:step(draw, hooks), false, "no journal, nothing live")
eq(#drawn, 4, "and nothing drawn")

print("PASS test-run-follow (" .. checks .. " checks)")
