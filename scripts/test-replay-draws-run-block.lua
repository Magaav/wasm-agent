-- A STORED CODE-MODE STEP IS REDRAWN AS THE STEP IT WAS (Victor 07/12: "the TUI is broken ... it gets broken
-- after wake, after deploy, after many events it lost track. 2 TUIs to same session never have the same
-- information").
--
-- MEASURED 07/12, two screenshots of the same day. A live turn drew each step as its script, the script's own
-- calls (`✓ bash · 58ms`) and `script output · 11,409 chars`. A window that REDREW the session (a restart after a
-- deploy, --continue, a node-run wake, a second window tailing the ledger) drew no script at all, the SAME three
-- call rows under every step (`bash / operation / notes_append` - the calls of an older block) and
-- "(the script returned nothing)" for scripts that had returned plenty. Three causes, one row each below:
--
--   1. memory.session_messages answers `tool_calls` DECODED, and the replay read it only as JSON text - so no
--      stored call was ever drawn (scripts/test-restart-redraw.lua hands the text, which is why it stayed green);
--   2. a result whose call was not drawn settled the block BEFORE it, and rewrote the newest rows of the
--      transcript (the sentence above it) with that block's calls;
--   3. the stored row of a script is the model's view of it (a header line and text), which the block read as a
--      result with no value.
-- And a fourth, the "lost track" one: a tail more than one page behind drew the newest page and skipped the rest.
--
-- THE ROWS COME FROM THE LEDGER: they are written with memory.append_turn and read back with the reader the CLI
-- uses, and the tool rows are what tool_output.project stores - a hand-made row is how cause 1 hid.
if not host then error("this test runs under the node (WA_SCRIPT), not plain Lua") end
local why_home = dofile("scripts/lib/scratch-home.lua").guard("test-replay-draws-run-block.lua")
if why_home then print("REFUSED " .. why_home); os.exit(2) end

local json = dofile("lua/vendor/json.lua")
local memory = dofile("lua/core/memory.lua")
memory.setup()
local view_lib = dofile("lua/core/cli_view.lua")
local tool_output = dofile("lua/core/tool_output.lua")
local pinned_set, pinned_why = view_lib.use_icons("nerd")
assert(pinned_set, pinned_why)
host.ticker = function() return false end

local checks, failed = 0, 0
local function check(ok, label)
  checks = checks + 1
  if not ok then failed = failed + 1; print("FAIL " .. label) end
end
local function has(text, needle) return tostring(text):find(needle, 1, true) ~= nil end
local function count(text, needle)
  local n, from = 0, 1
  while true do
    local at, to = tostring(text):find(needle, from, true)
    if not at then return n end
    n, from = n + 1, to + 1
  end
end
local function visible(text)
  return (tostring(text):gsub("\27%[[%d;?]*[A-Za-z]", ""):gsub("\27%]2;[^\7]*\7", ""):gsub("[\1-\8]", ""))
end

-- The transcript double: the host's own rules (rust/wa-term/src/transcript.rs), as scripts/test-raw-view-stream.lua
-- keeps them - a write appends rows to the newest block, a rewrite replaces a row counted from its end.
local function screen()
  local blocks = { { lines = {} } }
  local function last() return blocks[#blocks] end
  host.transcript_block = function(topic, code)
    if #last().lines == 0 then last().topic, last().code = topic, code == true
    else blocks[#blocks + 1] = { topic = topic, code = code == true, lines = {} } end
    return true
  end
  host.transcript_write = function(text)
    for line in (tostring(text):gsub("\n$", "") .. "\n"):gmatch("([^\n]*)\n") do
      last().lines[#last().lines + 1] = line
    end
    return true
  end
  host.transcript_rewrite = function(offset, text)
    local index = #last().lines + offset + 1
    if not last().lines[index] then return false end
    last().lines[index] = tostring(text or "")
    return true
  end
  host.transcript_live = function() return true end
  host.transcript_head = function() return true end
  host.transcript_fold = function() return true end
  host.transcript_expand = function() return true end
  host.transcript_copy_first = function() return true end
  host.transcript_hold = nil
  host.input_editor = function() return true end
  local view = view_lib.new({ live = true, stdout = true, limit = 100, rows = function() return 40 end,
    out = function() end, now = function() return 100 end })
  view.screen = view_lib.screen_rows(40, true)
  view.editor, view.editor_ready = true, true
  view:prompt("wa> ")
  return view, function()
    local out = {}
    for _, block in ipairs(blocks) do
      for _, line in ipairs(block.lines) do out[#out + 1] = visible(line) end
    end
    return table.concat(out, "\n")
  end
end

-- ---- the turn: two steps, each a script with its own calls, then the answer -------------------------------
local SCRIPT_1 = "const listing = await tools.bash({command: 'ls lua/core'});\nreturn listing.stdout;"
local SCRIPT_2 = "await tools.operation({action: 'status'});\nawait tools.notes_append({text: 'both read'});\nreturn {done: true};"
local SAY_1, SAY_2 = "Listing the core first.", "Recording what the listing showed."
local ANSWER = "Both steps are finished."
local function evidence(letter) return { sha256 = string.rep(letter, 64), bytes = 12 } end
local RESULT_1 = { ok = true, status = 200, summary = "bash 200", value = json.encode("agent.lua\nchat.lua\ncli_view.lua"),
  items = {}, attempts = {}, unexecuted = {},
  calls = { { id = "c1", name = "bash", ok = true, status = 200, evidence = evidence("a") } } }
local RESULT_2 = { ok = true, status = 200, summary = "operation 200 \194\183 notes_append 200", value = '{"done":true}',
  items = {}, attempts = {}, unexecuted = {},
  calls = { { id = "c2", name = "operation", ok = true, status = 200, evidence = evidence("b") },
    { id = "c3", name = "notes_append", ok = true, status = 200, evidence = evidence("c") } } }

-- LIVE: the events lua/core/agent.lua and lua/core/codemode.lua emit while the turn runs.
local function draw_live()
  local view, text = screen()
  view:accepted("read the core and note it")
  view:run_started()
  view:event({ type = "commentary", text = SAY_1 })
  view:event({ type = "tool", name = "run", id = "call_1", arguments = { code = SCRIPT_1 } })
  view:event({ type = "codemode_call", id = "c1", name = "bash", arguments = { command = "ls lua/core" }, state = "running" })
  view:event({ type = "codemode_call", id = "c1", name = "bash", state = "ok", ms = 58 })
  view:event({ type = "tool_result", name = "run", result = RESULT_1 })
  view:event({ type = "commentary", text = SAY_2 })
  view:event({ type = "tool", name = "run", id = "call_2", arguments = { code = SCRIPT_2 } })
  view:event({ type = "codemode_call", id = "c2", name = "operation", arguments = { action = "status" }, state = "running" })
  view:event({ type = "codemode_call", id = "c2", name = "operation", state = "ok", ms = 38 })
  view:event({ type = "codemode_call", id = "c3", name = "notes_append", arguments = { text = "both read" }, state = "running" })
  view:event({ type = "codemode_call", id = "c3", name = "notes_append", state = "ok", ms = 4 })
  view:event({ type = "tool_result", name = "run", result = RESULT_2 })
  view:answered(ANSWER)
  return text()
end

-- STORED: the same turn as the ledger keeps it. The tool rows are the model's view, made by the projector.
local sid = "replay-run-block-" .. tostring(os.time())
local function call_of(id, script)
  return { { id = id, type = "function", ["function"] = { name = "run", arguments = json.encode({ code = script }) } } }
end
local VIEW_1, VIEW_2 = tool_output.project("run", RESULT_1), tool_output.project("run", RESULT_2)
check(type(VIEW_1) == "string" and VIEW_1:find("^status 200") ~= nil,
  "the stored row of a script is the header form the ledger really holds: " .. tostring(VIEW_1):sub(1, 80))
memory.append_turn(sid, { role = "user", content = "read the core and note it" })
memory.append_turn(sid, { role = "assistant", phase = "commentary", content = SAY_1, tool_calls = call_of("call_1", SCRIPT_1) })
memory.append_turn(sid, { role = "tool", tool_name = "run", tool_call_id = "call_1", content = VIEW_1 })
memory.append_turn(sid, { role = "assistant", phase = "commentary", content = SAY_2, tool_calls = call_of("call_2", SCRIPT_2) })
memory.append_turn(sid, { role = "tool", tool_name = "run", tool_call_id = "call_2", content = VIEW_2 })
memory.append_turn(sid, { role = "assistant", phase = "answer", content = ANSWER })
local stored = memory.session_messages(sid, { limit = 400 }) or {}
check(#stored == 6, "the ledger holds the six rows of the turn: " .. #stored)
check(type(stored[2].tool_calls) == "table",
  "and it answers tool_calls DECODED - the shape the replay could not read: " .. type(stored[2].tool_calls))

local live = draw_live()
if host.getenv("WA_SHOW") == "1" then print("---- LIVE\n" .. live) end

-- What every redraw must show, named so a failure says which half of the screenshot came back.
local function same_step(drawn, path)
  check(has(drawn, "tools.bash({command: 'ls lua/core'})"), path .. " draws the first step's script")
  check(has(drawn, "tools.notes_append({text: 'both read'})"), path .. " draws the second step's script")
  check(has(drawn, SAY_1) and has(drawn, SAY_2),
    path .. " keeps the sentence above each step (it was overwritten by another block's call rows)")
  check(count(drawn, "\226\156\147 bash") == 1, path .. " draws the bash call once, under its own step: "
    .. count(drawn, "\226\156\147 bash"))
  check(count(drawn, "\226\156\147 operation") == 1 and count(drawn, "\226\156\147 notes_append") == 1,
    path .. " draws the second step's own two calls, once")
  check(not has(drawn, "returned nothing"), path .. " never says a script that answered returned nothing")
  check(has(drawn, "cli_view.lua") or has(drawn, "script output"), path .. " draws what the first script returned")
  check(has(drawn, ANSWER), path .. " draws the answer")
  check(has(drawn, "read the core and note it"), path .. " draws the reader's own line")
  -- THE ORDER IS THE TURN'S: sentence, script, call, the next sentence, its script, its calls, the answer.
  local order = { SAY_1, "tools.bash(", "\226\156\147 bash", SAY_2, "tools.operation(", "\226\156\147 operation",
    "\226\156\147 notes_append", ANSWER }
  local from, in_order = 1, true
  for _, needle in ipairs(order) do
    local at = drawn:find(needle, from, true)
    if not at then in_order = false; break end
    from = at + 1
  end
  check(in_order, path .. " draws the rows in the order the turn happened")
end
same_step(live, "the live turn")

-- 1. THE RESTART / --continue: the newest rows of the thread, in one replay.
do
  local view, text = screen()
  view:replay(stored, {})
  local drawn = text()
  if host.getenv("WA_SHOW") == "1" then print("---- RESTART\n" .. drawn) end
  same_step(drawn, "a restart")
end

-- 2. A SECOND WINDOW TAILING THE LEDGER, one row at a time - how a node-run wake's rows really land. The cursor
--    is the view's own, and a page of ONE row makes the tail walk the whole thread forward.
local tailed
do
  local view, text = screen()
  view.last_seq = 0
  local drew = view:tail(sid, { limit = 1 })
  tailed = text()
  if host.getenv("WA_SHOW") == "1" then print("---- TAIL\n" .. tailed) end
  check(drew == 6, "a tail that is six rows behind with a page of one draws all six: " .. tostring(drew))
  check(view.last_seq == stored[#stored].seq, "and its cursor ends on the newest row of the ledger")
  check(view:tail(sid, { limit = 1 }) == 0, "asking again draws nothing")
  same_step(tailed, "a window tailing the ledger")
end

-- 3. TWO WINDOWS OF ONE SESSION SHOW THE SAME ROWS: one that restarted and one that tailed. Not "similar" - the
--    same text, because both are the one renderer over the one ledger.
do
  local view, text = screen()
  view:replay(stored, { rule = false, answer = true })
  check(text() == tailed, "a window that replayed the thread and a window that tailed it draw the same rows")
end

-- 3b. AND THEY SHOW WHAT THE WINDOW THAT RAN THE TURN SHOWS. Two things a redraw cannot have are taken out of
--     the live screen, by name, before the comparison - nothing else is:
--       * a call's duration (`· 58ms`): the ledger row of a script does not hold its inner calls' clocks;
--       * the run's own numbers row (steps, tokens, the clock): it belongs to the process that ran the turn.
do
  local function comparable(text)
    local out = {}
    for line in (text .. "\n"):gmatch("([^\n]*)\n") do
      line = line:gsub("^(%s*\226\156\147 %S+) \194\183 [%d%.]+m?s$", "%1"):gsub("%s+$", "")
      local numbers = line:find("\206\148\226\134\145", 1, true) ~= nil   -- the run row's `Δ↑`
      if not numbers and not (line == "" and (out[#out] == "" or #out == 0)) then out[#out + 1] = line end
    end
    while out[#out] == "" do out[#out] = nil end
    return table.concat(out, "\n")
  end
  local a, b = comparable(live), comparable(tailed)
  check(a == b, "the window that ran the turn and a window that redrew it show the same transcript")
  if a ~= b and host.getenv("WA_SHOW") == "1" then print("---- LIVE, comparable\n" .. a .. "\n---- REDRAWN, comparable\n" .. b) end
end

-- 4. A RESULT WHOSE CALL WAS NEVER DRAWN TOUCHES NO ROW THAT IS NOT ITS OWN. The block before it has settled;
--    the orphan opens a block of its own instead of rewriting the transcript's newest rows.
do
  local view, text = screen()
  view:run_started()
  view:event({ type = "tool", name = "run", id = "call_1", arguments = { code = SCRIPT_1 } })
  view:event({ type = "codemode_call", id = "c1", name = "bash", arguments = { command = "ls lua/core" }, state = "running" })
  view:event({ type = "codemode_call", id = "c1", name = "bash", state = "ok", ms = 58 })
  view:event({ type = "tool_result", name = "run", result = RESULT_1 })
  view:answered("A sentence that must survive.")
  view:event({ type = "tool_result", name = "run", result = RESULT_2 })
  local drawn = text()
  check(has(drawn, "A sentence that must survive."), "an orphan result does not overwrite the row above it")
  check(count(drawn, "\226\156\147 bash") == 1, "and does not draw the previous block's call a second time: "
    .. count(drawn, "\226\156\147 bash"))
  check(has(drawn, "\226\156\147 operation"), "it draws the calls its own result names")
end

-- The saved turn has the result digests, not the live events. Each same-name row must open
-- its own answer, not the previous one, and an unavailable artifact must never be trusted.
do
  local view, text = screen()
  local opened = {}
  host.transcript_expand = function(payload)
    opened[#opened + 1] = visible(json.decode(payload)[1].text)
    return true
  end
  local secret = 'sk-' .. string.rep('Z', 30)
  local first = tool_output.store(json.encode({content = 'first line\nnext line ' .. secret .. '\27]52;c;not-a-command\7'}))
  local second = tool_output.store(json.encode({content = 'second answer'}))
  local calls = {
    {name = 'skill', status = 200, evidence = first},
    {name = 'skill', status = 200, evidence = second},
    {name = 'read', status = 404, evidence = evidence('d')},
  }
  local saved = tool_output.project('run', {ok = true, value = '42', calls = calls})
  view:replay({
    {role = 'assistant', tool_calls = call_of('nested', 'return 42')},
    {role = 'tool', tool_name = 'run', tool_call_id = 'nested', content = saved},
  })
  check(count(text(), '✓ skill') == 2 and not has(text(), 'first line'), 'same-name results get separate folded rows')
  check(has(opened[1], '✓ skill') and has(opened[1], '    first line\n    next line') and not has(opened[1], secret)
    and not has(opened[1], 'not-a-command'),
    'first click has readable content with credentials masked')
  check(has(opened[2], 'second answer') and not has(opened[2], 'first line'), 'second click has only its own result')
  check(has(opened[3], 'Output unavailable') and has(opened[3], 'read'), 'missing local evidence is explicit on click')
end

if failed == 0 then
  print(string.format("replay run block ok (%d checks)", checks))
else
  print(string.format("replay run block: %d failed of %d checks", failed, checks))
  os.exit(1)
end
