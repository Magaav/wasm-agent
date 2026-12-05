-- `wa` -- THE ONE CURSOR: a view draws from the ledger after the newest row it already drew, and two views
-- of one session end on the same seq (U1, measured 05/12: three TUIs of one session showed three transcripts,
-- because a wake's rows were in the ledger and in no view, and the resume path drew 400 rows while telling no
-- cursor anything).
local why_home = dofile("scripts/lib/scratch-home.lua").guard("test-view-tails-one-ledger.lua")
if why_home then print("REFUSED " .. why_home); os.exit(2) end
local memory = dofile("lua/core/memory.lua")
memory.setup()
local cli_view = dofile("lua/core/cli_view.lua")

local checks = 0
local function eq(actual, expected, label)
  checks = checks + 1
  if actual ~= expected then error(label .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2) end
end

-- A view with the REAL cursor methods and a stub renderer: what is under test is tail/mark_drawn.
local function viewer(start)
  local v = { last_seq = start or 0, drawn = {} }
  for name, fn in pairs(cli_view.methods or {}) do if type(fn) == "function" then v[name] = fn end end
  v.replay = function(self, rows) for _, r in ipairs(rows) do self.drawn[#self.drawn + 1] = r.seq end end
  v.line = function() end
  return v
end
local function say(session, text)
  memory.append_turn(session, { messages = {{ role = "user", content = text }} })
end

local sid = "view-tail-" .. tostring(os.time())
say(sid, "one"); say(sid, "two"); say(sid, "three")
local a = viewer(0)
eq(a:tail(sid), 3, "a view that has drawn nothing tails the three rows the ledger holds")
eq(a.last_seq, 3, "and its cursor is the newest row it drew")
eq(a:tail(sid), 0, "asking again draws nothing: the cursor is the question")
say(sid, "four")
eq(a:tail(sid), 1, "a row written by ANOTHER process is drawn on the next tail, once")
eq(a.drawn[#a.drawn], 4, "and it is the row that arrived, not a replay")
local b = viewer(2)
eq(b:tail(sid), 2, "a window that opened later draws only what it has not seen")
eq(b.last_seq, a.last_seq, "two views of one session end on the same cursor")
print("ok test-view-tails-one-ledger: " .. checks .. " checks")

