-- Input typed while this interpreter is blocked is not lost.
--
-- The bug this pins: `wa chat` read its input with `io.read("*l")` between turns, so while a run
-- was in flight nothing read stdin at all. A reader typing their next message typed into a stream
-- nobody was looking at - the terminal echoed it, and the line got no further. pi and codex do not
-- lock their input, and the reader compared them to this.
--
-- Observed through a real child process, like `scripts/test-cli-ticker.lua` and for the same
-- reason: the reader is a thread, so the only honest evidence is what that process does. The
-- producer on its stdin writes the second line *while this script is asleep* - which is the one
-- arrangement that tells a reader thread apart from a read in the REPL. With `io.read` that line
-- would have arrived to nobody, and no assertion below could have passed.
local cli_input = dofile("lua/core/cli_input.lua")

local failed = 0
local checks = 0
local function ok(condition, label)
  checks = checks + 1
  if not condition then
    print("FAIL " .. label)
    failed = failed + 1
  end
end

-- The capability is there at all. Without this, every assertion below would be satisfied by the
-- fallback read and the test would pass on the binary it is supposed to fail on.
ok(cli_input.available(), "this binary reads stdin for its caller")

local input = cli_input.new()

-- The line the producer writes immediately.
local first = input:poll(2000)
ok(first == "first", "the line already typed comes back, got " .. tostring(first))

-- Blocked the way a run blocks. Nothing on this side reads stdin for three seconds; the producer
-- writes the next line into exactly that window.
host.sleep(3000)

-- What the host collected while this interpreter was elsewhere. This is the assertion the whole
-- change exists for: the line is here, in order, and nobody lost it.
local arrived, arrived_eof, arrived_running, arrived_kinds, arrived_ats = cli_input.arrived(0)
ok(type(arrived) == "table" and arrived[1] == "typed while blocked",
  "a line typed while this process was blocked is waiting for it, got "
  .. tostring(type(arrived) == "table" and arrived[1] or arrived))
-- This binary speaks the two kinds: the answer carries a "now" array beside its lines, and a line
-- that arrived through a PIPE is queued - there is no chord on a pipe, and a queued line never ends a
-- run (docs/HOST.md, "A line typed during a run"). Asserted on the real host here, not on a stub.
ok(type(arrived_kinds) == "table" and arrived_kinds[1] == false,
  "the real take answer carries the line kind, and a pipe line is queued: "
  .. tostring(type(arrived_kinds) == "table" and tostring(arrived_kinds[1]) or type(arrived_kinds)))

-- WHEN THE HOST SAW THE LINE travels beside it (change/chat-start-guard, item 3): a stamp on the same
-- clock as host.now(), taken where the line was taken FROM THE READER - not here, where the interpreter
-- finally got round to it. That is the only clock a turn's wait BEFORE its own first record is visible
-- on, so an answer without it would silently fall back to measuring from the run. The line above was
-- written while this process slept 3 s, so a stamp taken now would be a lie the arithmetic catches.
ok(type(arrived_ats) == "table" and type(arrived_ats[1]) == "number" and arrived_ats[1] > 1.0e9,
  "the real take answer carries when the host saw each line, in epoch seconds: "
  .. tostring(type(arrived_ats) == "table" and arrived_ats[1] or arrived_ats))
ok(type(arrived_ats) == "table" and type(arrived_ats[1]) == "number"
  and (host.now() - arrived_ats[1]) >= 1,
  "the stamp is the moment the host queued it, not the moment this side asked: "
  .. tostring(type(arrived_ats) == "table" and arrived_ats[1] or arrived_ats)
  .. " vs now " .. tostring(host.now()))

-- The producer has closed the pipe by now. The end of input is an answer - nil plus `eof` - and
-- never a hang, because a REPL that cannot be told the input ended cannot ever exit cleanly.
local line, eof = input:poll(1000)
ok(line == nil and eof == true, "a closed stdin reads as the end of input")

input:stop()

-- The native editor is an opt-in for a real terminal; a pipe stays line-oriented.
local selected = cli_input.new({ editor = true, deps = {
  start = function(enabled) return '{"started":true,"editor":' .. (enabled == 1 and 'true' or 'false') .. '}' end,
  take = function() return '{"lines":[],"eof":true,"running":false}' end,
} })
ok(selected.editor == true, "a terminal can request the native editor")
local pipe = cli_input.new({ deps = {
  start = function(enabled) return '{"started":true,"editor":' .. (enabled == 1 and 'true' or 'false') .. '}' end,
} })
ok(pipe.editor == false, "a pipe does not request terminal raw mode")

-- A line the reader sends that is empty is a line, not an exit: the REPL treats it as "keep
-- prompting". Asserted on the queue rather than on a terminal, which needs no terminal at all.
local blank = cli_input.new({ deps = {
  start = function() return "{\"started\":true}" end,
  take = function() return "{\"lines\":[\"\"],\"eof\":false,\"running\":true}" end,
} })
local kept, closed = blank:poll(0)
ok(kept == "" and closed == false, "an empty line is a line, not the end of input")

-- A running model only takes complete ordinary lines. Commands remain for the
-- REPL, and nothing behind a command is allowed to jump ahead of it.
local supplied = 0
local held_reports = {}
local steering = cli_input.new({ deps = {
  start = function() return '{"started":true}' end,
  take = function()
    supplied = supplied + 1
    if supplied == 1 then return '{"lines":["first note","  ","/new","after command"],"eof":false,"running":true}' end
    return '{"lines":[],"eof":false,"running":true}'
  end,
  held = function(text) held_reports[#held_reports + 1] = text end,
} })
steering:interrupt()
ok(steering:has_steering() and steering:waiting() == 4, "a pending check does not take the line")
local notes = steering:take_steering()
ok(not steering:has_steering(), "a queued command fences subsequent steering")
ok(#notes == 1 and notes[1] == "first note", "a waiting message steers the next model round")
-- The editor lists what is still queued above the status line; what Lua took but holds is told back.
ok(held_reports[1] == '["/new","after command"]', "the held command stays listed as queued: " .. tostring(held_reports[1]))
ok(steering:poll(0) == "/new" and steering:poll(0) == "after command",
  "commands and later text stay ordered for the REPL")
ok(held_reports[#held_reports] == "[]", "and once used, nothing is listed: " .. tostring(held_reports[#held_reports]))

-- A `!command` typed during a run is the reader's own (bash mode): it waits for the run, like a
-- slash command, and is never handed to the model as a steer.
local other = cli_input.new({read=false})
other.pending = {{text='  '}, {text='another thread',for_session='other'}, {text='later'}}
ok(not other:has_steering() and #other:take_steering()==0, "a different session cannot preempt inference")
local bang_supplied = 0
local bang = cli_input.new({ deps = {
  start = function() return '{"started":true}' end,
  take = function()
    bang_supplied = bang_supplied + 1
    if bang_supplied == 1 then return '{"lines":["!git status","later"],"eof":false,"running":true}' end
    return '{"lines":[],"eof":false,"running":true}'
  end,
  held = function() end,
} })
bang:interrupt()
ok(not bang:has_steering(), "a bang line cannot preempt inference on behalf of later text")
ok(#bang:take_steering() == 0, "a ! line is not steered into the run")
ok(bang:poll(0) == "!git status", "it stays queued for the REPL, in order")

-- A line sent with Ctrl+Enter (send now) is the reader's own kind, not something inferred from its
-- text: the host records it beside the line, the queue keeps them together, and now_lines() names
-- the waiting ones that asked to be delivered early. At a context boundary both kinds steer the
-- model the same way - the kind decides what may END a run, never what is delivered.
local kinds = cli_input.new({ deps = {
  start = function() return '{"started":true}' end,
  take = function() return '{"lines":["queued please","now please"],"now":[false,true],"eof":false,"running":true}' end,
  held = function() end,
} })
ok(kinds:poll(0) == "queued please", "a queued line comes back in order")
ok(#kinds:now_lines() == 1 and kinds:now_lines()[1] == "now please",
  "and only the Ctrl+Enter line is named as send-now, got " .. table.concat(kinds:now_lines(), ","))
ok(kinds:poll(0) == "now please", "the send-now line is still delivered as ordinary input")
ok(#kinds:now_lines() == 0, "and once it is used it is no longer waiting")

-- A binary older than the chord answers no now array: every line it hands over is queued, which is
-- what that binary behaves like, and it is asserted rather than assumed.
local old_binary = cli_input.new({ deps = {
  start = function() return '{"started":true}' end,
  take = function() return '{"lines":["from an older binary"],"eof":false,"running":true}' end,
  held = function() end,
} })
local old_line = old_binary:poll(0)
ok(old_line == "from an older binary" and #old_binary:now_lines() == 0,
  "a take answer without a now array is a queued line, never a send-now one")

-- An older binary: no capability, no reader thread, and the blocking read this replaced. The
-- condition is not an error, and it must not hang waiting for something that will never answer.
-- The stub runs out of lines the way a real stdin does, so the end of input is asserted too.
local remaining = { "from the fallback" }
local fallback = cli_input.new({ deps = { start = function() return nil end },
  read_line = function() return table.remove(remaining, 1) end })
ok(cli_input.start({ start = function() error("no capability") end }) == false,
  "a capability that raises is absent, not fatal")
ok(fallback:poll(0) == "from the fallback", "and an absent capability reads the old way")
local no_more, closed = fallback:poll(0)
ok(no_more == nil and closed == true, "and the old read answering nil ends the input, not the REPL's wait")

if failed > 0 then
  print(string.format("cli input: %d failed of %d checks", failed, checks))
  os.exit(1)
end
print(string.format("cli input ok (%d checks)", checks))
