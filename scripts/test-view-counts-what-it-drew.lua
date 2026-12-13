-- `wa` -- A VIEW COUNTS WHAT IT DREW (D2, 05/12): the checkpoint a turn emits is consumed, so the cursor
-- is the truth and a row another process wrote during this turn is DRAWN, not skipped.
--
-- MEASURED (U1 was half a fix): agent.lua's `record_turn` appends the turn's rows and emits
-- `checkpoint {seq}` - and NO view ever read that event. So a live turn drew its rows and advanced no
-- cursor; the only cursor moves were `view.tail` (rows after the cursor) and chat.lua's `mark_seen()`, a
-- blind jump to the newest row in the ledger. Anything ANOTHER process wrote while this one was in a turn
-- (a node wake, a second window, a deploy's host) was therefore jumped over in that window for good: three
-- windows of one session, three transcripts, each correct to itself.
--
-- This row pins the half that was missing: the view consumes the checkpoint, and what it has not drawn is
-- drawn once - which is what makes "already drawn" a fact the next tail can rely on.
local why_home = dofile("scripts/lib/scratch-home.lua").guard("test-view-counts-what-it-drew.lua")
if why_home then print("REFUSED " .. why_home); os.exit(2) end
local memory = dofile("lua/core/memory.lua")
memory.setup()
local cli_view = dofile("lua/core/cli_view.lua")

local checks = 0
local function eq(actual, expected, label)
  checks = checks + 1
  if actual ~= expected then error(label .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2) end
end
local function check(value, label)
  checks = checks + 1
  if not value then error(label, 2) end
end

-- A view with the REAL cursor/event methods and a stub renderer: what is under test is the cursor, not the art.
local function viewer()
  local v = { last_seq = 0, drawn = {} }
  for name, fn in pairs(cli_view.methods or {}) do if type(fn) == "function" then v[name] = fn end end
  v.replay = function(self, rows) for _, r in ipairs(rows) do self.drawn[#self.drawn + 1] = r.seq end end
  v.line = function() end
  v.warn = function() end
  v.markdown = function(self, text) return text end
  v.now = function() return os.time() end
  return v
end

local sid = "view-counts-" .. tostring(os.time())
local v = viewer()
-- 1. A turn's own rows: the checkpoint the agent emits carries the seq it just persisted.
local my_rows = memory.append_turn(sid, { messages = { { id = host.uuid(), role = "user", content = "my own line" } } })
v:event({ type = "checkpoint", seq = my_rows })
eq(v.last_seq, my_rows, "the checkpoint the turn emits IS the cursor: a live turn's own rows are counted")

-- 2. A row ANOTHER process wrote while that turn ran - the case the blind jump lost.
local foreign = memory.append_turn(sid, { messages = {
  { id = host.uuid(), role = "user", content = "written by the node while this window was in a turn" } } })
check(foreign > v.last_seq, "the foreign row is strictly newer than what this window drew")
local blind = viewer()
blind.last_seq = foreign -- what mark_seen() did: jump to the newest row in the ledger
-- and the view that made that jump has drawn nothing past it.
eq(#blind.drawn, 0, "the old behaviour drew nothing and jumped the cursor: that is the row that was lost")

-- 3. The one cursor, on the same rows: the tail draws exactly what was NOT drawn, once.
eq(v:tail(sid), 1, "the tail draws the row that was not drawn")
eq(v.drawn[#v.drawn], foreign, "and it is that row")
eq(v.last_seq, foreign, "and the cursor is now the newest row drawn")
eq(v:tail(sid), 0, "a second tail has nothing to do: the cursor is the question")

-- 4. Two windows of one session converge on the same cursor, and neither redraws what it drew.
local other = viewer()
other.last_seq = my_rows
eq(other:tail(sid), 1, "a second window draws only what it has not seen")
eq(other.last_seq, v.last_seq, "two windows of one session end on the same cursor")
eq(#other.drawn, 1, "and it drew one row, not two: nothing is drawn twice")

-- 5. The prompt no longer jumps the cursor: what this window has not drawn is read, not skipped.
local file = assert(io.open("lua/core/chat.lua", "r"))
local source = file:read("*a")
file:close()
-- While a node run of this session is FOLLOWED live (lua/core/run_follow.lua, console-stream end state 7) the follower
-- draws it and the tail waits for the run's end, where the follow hook catches up: a tail in the middle of the run
-- could draw a row whose checkpoint the follower has not read yet (a second copy). Otherwise the rule is unchanged.
check(source:find("if not following then catch_up() end\n        idle_refresh()", 1, true) ~= nil,
  "the idle prompt reads what it has not drawn (catch_up) before it waits for a line, unless it follows a node run")
check(source:find("pcall(view.run_finished, view, { ok = state == \"completed\", state = state, at = host.now() })\n      catch_up()", 1, true) ~= nil,
  "and a followed run's end reads what was not drawn (catch_up) before the prompt comes back")
check(source:find("Whatever the last command wrote (a turn, a `!` line, /new) is this CLI's own: already shown.", 1, true) == nil,
  "and the blind mark_seen() that jumped over a foreign row at the prompt is gone")

print("ok test-view-counts-what-it-drew: " .. checks .. " checks")
