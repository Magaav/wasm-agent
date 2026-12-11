-- BAR: THE SESSION READ'S `children` BLOCK (the spawned-agents strip's data half).
--
--   WASM_AGENT_LUA_ROOT=$PWD WA_SCRIPT=scripts/test-children-read.lua wa --db <scratch>/t.db
--
-- The window's strip above its status bar lists the agents THIS session spawned, one line each:
-- `<child id> | <state> | <last commentary>`. It reads them from the session read - the SAME read that
-- carries the wake fact - and never from a poller of its own, so this row pins the block it draws and the
-- precision of every field in it, with no model and no node:
--
--   * `children` is an ARRAY on the session read (`lua/core/server.lua`'s wa_session), sorted newest first -
--     newest by the last thing that HAPPENED to the child (its settlement, else its last step, else its
--     start), not by a row's update order;
--   * one entry per child of THAT parent only: a sibling session's child, or a grandchild, is not on this
--     session's strip;
--   * `state` is the state the child's own session row records, and a row with none reads `queued` - the same
--     word `lua/core/child_state.lua` answers;
--   * `commentary` is the newest thing the child SAID: its last assistant text on ONE line, whitespace
--     collapsed, cut to 300 characters with an ellipsis (never mid-character), and ABSENT when the child has
--     not spoken - because "it said nothing yet" and "it said an empty string" are not the same answer;
--   * a list that could not be read says so in `children_error` rather than answering "no children".
--
-- The ROW half - the three-slot window, the `...` affordance, the arrows that move it only while the strip
-- holds the focus, and the commentary's one-row carousel - is `rust/wa-term`: the unit rows beside
-- `rust/wa-term/src/session.rs`'s own (no_spawned_agents_draw_no_row,
-- more_agents_than_slots_draw_three_rows_the_third_the_affordance,
-- the_window_moves_one_agent_at_a_time_and_clamps_at_both_ends,
-- a_commentary_cell_is_one_row_and_advances_with_the_tick,
-- the_arrows_stay_the_drafts_until_the_strip_holds_the_focus, and a_read_that_failed_keeps_a_row_of_its_own),
-- run by `cargo test -p wa-term`. Its data half is this row.
local json = dofile("lua/vendor/json.lua")
local memory = dofile("lua/core/memory.lua")
memory.setup()
dofile("lua/core/server.lua")
assert(type(wa_session) == "function", "server.lua must define wa_session")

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
local function exec(sql, params)
  return host.sql_exec(sql, json.encode(params or {}))
end

local T0 = 1700000000
local function new_session(id, opts)
  return memory.start_session("local", "chat", {
    id = id, user_id = "master", node_id = "test-node", title = id,
    parent_session_id = (opts or {}).parent,
  })
end

-- One child session row, written the way the runtime writes one (`lua/core/child_state.lua`: kind='child',
-- child_id, state, and the instants the strip's order is derived from).
local function child_row(opts)
  local session_id = new_session(opts.session, { parent = opts.parent })
  -- Two statements, not one with a nil in the middle: a nil parameter makes the array sparse, and the JSON
  -- encoder drops the tail (the "invalid table: sparse array" this row hit first).
  exec("UPDATE sessions SET kind='child', child_id=?, state=?, started_at=?, run_started_at=?, " ..
       "last_progress_at=? WHERE id=?",
    { opts.child, opts.state, opts.started, opts.started, opts.progress or 0, session_id })
  if opts.settled then exec("UPDATE sessions SET settled_at=? WHERE id=?", { opts.settled, session_id }) end
  return session_id
end

-- One ledger row. `seq` is the transcript's own order, which is what "the newest thing it said" walks.
local seq = 0
local function say(session_id, role, content, at)
  seq = seq + 1
  exec([[INSERT INTO messages(id,session_id,seq,role,content,tool_calls,tool_call_id,tool_name,tokens,ms,ok,created_at)
         VALUES(?,?,?,?,?,'[]','','',0,0,1,?)]],
    { session_id .. ":" .. tostring(seq), session_id, seq, role, content, at })
end

local parent = new_session("strip-parent")
local other = new_session("strip-other")

-- Deliberately out of order in the inserts, so the order can only come from the read.
local running = child_row({ session = "strip-a", child = "child-running", state = "running",
  parent = parent, started = T0 + 300, progress = T0 + 360, settled = nil })
say(running, "assistant", "reading the tests", T0 + 320)
say(running, "tool", "ok", T0 + 330)
say(running, "assistant", "  the parser is the\n\n  next thing  ", T0 + 340)
local settled = child_row({ session = "strip-b", child = "child-settled", state = "completed",
  parent = parent, started = T0, progress = T0 + 50, settled = T0 + 90 })
say(settled, "assistant", "done and landed", T0 + 60)
local quiet = child_row({ session = "strip-c", child = "child-quiet", state = "queued",
  parent = parent, started = T0 + 500, progress = nil, settled = nil })
local blank = child_row({ session = "strip-d", child = "child-blank", state = "",
  parent = parent, started = T0 + 100, progress = nil, settled = nil })
local long = child_row({ session = "strip-e", child = "child-long", state = "running",
  parent = parent, started = T0 + 200, progress = T0 + 210, settled = nil })
say(long, "assistant", string.rep("a", 299) .. "\195\169" .. string.rep("b", 50), T0 + 205)
-- Not this parent's: a sibling session's child, and a grandchild under one of this parent's children.
child_row({ session = "strip-x", child = "child-sibling", state = "running",
  parent = other, started = T0 + 900, progress = T0 + 999, settled = nil })
child_row({ session = "strip-y", child = "child-grandchild", state = "running",
  parent = running, started = T0 + 950, progress = T0 + 999, settled = nil })

-- ---- the block on the session read ----------------------------------------
local body = json.decode(wa_session(parent, ""))
check(type(body.children) == "table", "the session read carries a `children` array")
check(body.children_error == nil, "a readable list has no error beside it")
eq(#body.children, 5, "five children of this parent, and nothing from a sibling or a grandchild")
local ids = {}
for index, entry in ipairs(body.children) do ids[index] = entry.id end
eq(table.concat(ids, ","), "child-quiet,child-running,child-long,child-blank,child-settled",
  "newest first: the last thing that happened to each child decides, not the insert order")

-- ---- one line per field ---------------------------------------------------
local byid = {}
for _, entry in ipairs(body.children) do byid[entry.id] = entry end
eq(byid["child-running"].state, "running", "a child's state is the one its own row records")
eq(byid["child-settled"].state, "completed", "and a settled child says so")
eq(byid["child-blank"].state, "queued", "a row with no state reads `queued`, the word child_state uses")
eq(byid["child-running"].session_id, running, "the entry names the child's session too")
eq(byid["child-running"].commentary, "the parser is the next thing",
  "the last assistant text, on ONE line: whitespace collapsed, both ends trimmed")
eq(byid["child-settled"].commentary, "done and landed",
  "the newest assistant text, not the first")
check(byid["child-running"].at > byid["child-settled"].at,
  "`at` is the same instant the order is derived from, so a reader can re-sort and agree")

-- A child that has not spoken: no commentary at all, and no empty string pretending to be one.
check(byid["child-quiet"].commentary == nil, "a child that has not spoken has no commentary field")

-- The cut is 300 characters, marked, and never mid-character.
local cut = byid["child-long"].commentary
eq(utf8.len(cut), 301, "a long commentary is cut to 300 characters plus the ellipsis")
eq(cut:sub(-3), "\226\128\166", "the cut is marked with an ellipsis, never silent")
check(utf8.len(cut:sub(1, -4)) == 300, "and the characters before it are exactly 300")
check(cut:find("\195\169", 1, true) ~= nil, "the multi-byte character at the cut survived whole")

-- ---- a read that could not answer says so --------------------------------
local empty = json.decode(wa_session(other, ""))
eq(#empty.children, 1, "the sibling session has its own child, and its own strip")
local nobody = new_session("strip-nobody")
eq(#json.decode(wa_session(nobody, "")).children, 0,
  "a session that spawned nothing has an empty list (and the window draws no row)")

-- `children_of` is where the block comes from, and its bounds are its own.
eq(#memory.children_of(parent, { limit = 2 }), 2, "the read is bounded by `limit`")
eq(#memory.children_of(parent, { limit = 0 }), 0, "a limit below one is no list, not the whole one")
eq(#memory.children_of(parent, { limit = 500 }), 5, "a large limit cannot invent children")
eq(#memory.children_of(""), 0, "no parent session is no list")
eq(#memory.children_of("not-a-session"), 0, "an unknown parent is no list")
eq(memory.CHILD_SAY_MAX, 300, "300 characters is the commentary's ceiling")

-- ---- the block is READ, not polled, and its failure is named --------------
local server = host.read_file("lua/core/server.lua") or ""
check(server:find("local children, children_error = {}, nil", 1, true) ~= nil,
  "server.lua builds the block it answers")
check(server:find("pcall(memory.children_of, session_id", 1, true) ~= nil,
  "through one guarded read of this session's children")
check(server:find("children_error = \"children_unavailable\"", 1, true) ~= nil,
  "and a read that failed is `children_unavailable`, so `none` and `unknown` stay apart")
check(server:find("children = children,", 1, true) ~= nil, "the block travels on the session read")

print("children read ok (" .. checks .. " checks)")
