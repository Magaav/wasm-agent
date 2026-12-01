-- THE READER MUST NOT BE HANDED THE SAME TEXT TWICE (mission body-timeout-never-ends-a-run, item 3; Victor
-- 01/12: "if provider hangs, it should keep on retrying until it gets back and we keep on moving seamlessly").
--
-- A body that went quiet mid-answer is re-asked (lua/core/agent.lua, the body-stall bucket). The first attempt
-- may already have streamed visible text, and a terminal cannot unprint what a reader has read - so the view
-- CLOSES that stream, writes what it held, and puts one muted line between it and the replay's own answer: "the
-- text above was cut off; the same question is being asked again". What must not happen is the same words
-- appearing twice with nothing to tell them apart, and what must not break is everything the run drew BEFORE the
-- stall - the code blocks of the calls that already ran are committed rows, not this stream.
--
-- The view here is LIVE (the layout the reader reports from) with a recorder for its output, which is how
-- test-cli-view.lua drives it. No model, no database: the view is handed the same events the agent emits.
local view_lib = dofile("lua/core/cli_view.lua")
local pinned_set, pinned_why = view_lib.use_icons("nerd")
assert(pinned_set, pinned_why)
-- The status row and the ticker belong to the process's own terminal; a recorder is not one.
host.ticker = function() return false end

local checks, failed = 0, 0
local function ok(condition, label)
  checks = checks + 1
  if not condition then failed = failed + 1; print("FAIL " .. label) end
end
local function recorder()
  local parts = {}
  return {
    out = function(text) parts[#parts + 1] = tostring(text or "") end,
    text = function() return table.concat(parts) end,
  }
end
-- What the reader sees: colour and the terminal controls taken out (the same helper test-cli-view.lua uses).
local function visible(text)
  return (tostring(text):gsub("\27%[[%d;]*m", ""):gsub("\27%[K", "")
    :gsub("\27%]2;[^\7]*\7", ""):gsub("\27%[[%d;?]*[A-Za-z]", ""))
end

local rec = recorder()
local view = view_lib.new({ out = rec.out, live = true, now = function() return 7 end, limit = 80 })
view:run_started()

-- A step that RAN before the stall: a call and its result, which the view commits as a block of its own.
view:event({ type = "tool", name = "bash", arguments = { command = "seq 1 3" } })
view:event({ type = "tool_result", name = "bash", result = { stdout = "1\n2\n3\n" } })
local ran = visible(rec.text())
ok(ran:find("bash", 1, true) ~= nil, "the step's own block is drawn before the stall")

-- ...then the model streams an answer and the body goes quiet in the middle of it. The newline is what makes it
-- a ROW: a stream holds an unfinished line in its buffer, so text the reader has not seen yet needs no mark.
view:event({ type = "delta", text = "the answer that was cut\n" })
local partial = visible(rec.text())
ok(partial:find("the answer that was cut", 1, true) ~= nil,
  "the partial answer streamed to the reader: " .. partial)
ok(partial:find("the text above was cut off", 1, true) == nil, "and nothing has marked it yet")

-- The replay: the agent says so, and everything it streams next is a SECOND attempt.
view:event({ type = "replay", reason = "the provider went quiet mid-answer" })
view:event({ type = "delta", text = "the answer that was whole\n" })
view:answered("the answer that was whole")
local after = visible(rec.text())

ok(after:find("bash", 1, true) ~= nil, "the block of the step that already ran is still on screen")
ok(after:find("1", 1, true) ~= nil, "with its own output, untouched")
local _, marks = after:gsub("the text above was cut off", "")
ok(marks == 1, "the abandoned partial is marked exactly once (got " .. tostring(marks) .. "): " .. after)
ok(after:find("the same question is being asked again", 1, true) ~= nil,
  "and the mark says what is happening")
ok(after:find("the answer that was whole", 1, true) ~= nil, "the replay's own text is on screen: " .. after)
local first_at = after:find("the answer that was cut", 1, true)
local mark_at = after:find("the text above was cut off", 1, true)
local second_at = after:find("the answer that was whole", 1, true)
ok(first_at and mark_at and second_at and first_at < mark_at and mark_at < second_at,
  "in the order a reader reads them: partial, the mark, the answer that stands")

-- A second replay of the same step marks again (a third attempt is a third attempt), never silently.
view:event({ type = "delta", text = "cut again\n" })
view:event({ type = "replay", reason = "the provider went quiet mid-answer" })
local twice = visible(rec.text())
local _, marks2 = twice:gsub("the text above was cut off", "")
ok(marks2 == 2, "a second replay says so again: " .. tostring(marks2))

-- A stall with NOTHING streamed marks nothing: there is no partial to explain, and a line about one would be
-- a line about text the reader never saw.
local quiet = recorder()
local quiet_view = view_lib.new({ out = quiet.out, live = true, now = function() return 7 end, limit = 80 })
quiet_view:run_started()
quiet_view:event({ type = "replay", reason = "the provider went quiet mid-answer" })
ok(visible(quiet.text()):find("cut off", 1, true) == nil,
  "a stall before any text adds no mark: " .. visible(quiet.text()))

if failed > 0 then
  print(string.format("body-stall-replay-view: %d of %d checks failed", failed, checks))
  os.exit(1)
end
print(string.format("ok body-stall-replay-view: %d checks", checks))
