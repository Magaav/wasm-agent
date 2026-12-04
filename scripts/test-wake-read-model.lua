-- BAR: CONTROL (the footer is never different from the list).
-- One read model for a session's wakes (R4, Victor 03/12; brief _queue/wake-behaves-like-claude-code.md, design 6).
--
-- Victor saw "1 wake" in the footer beside "no pending wakes" from /wakes (v0.1.3, twice). Traced: both read the
-- same `selfloop.summary`/`list` rows, but the CLI's wake turn ended the run - and drew the footer - BEFORE it settled
-- the wake (lua/core/chat.lua wake_turn: view:answered, then selfloop.finish), so the footer counted the row still
-- 'dispatching' and nothing drew it again. Pinned here, with no model or node:
--   * one sentence (`selfloop.count_text`) from one `summary` is what the footer, /wakes, `wa session status` and
--     wake_list say, and the count of wakes DELIVERED is in it, from the ledger (a repeating row counts each firing;
--     a row a build before the `fired` column settled 'delivered' counts once), so it survives a restart;
--   * a wake that is settled is no longer counted, and the footer redrawn after the settle says so;
--   * nothing pending is no footer row: the delivered count rides the footer only beside a pending wake, and
--     /wakes, wake_list and `wa session status` keep it always; the parked footer is the same sentence.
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
local function contains(text, needle, label)
  checks = checks + 1
  if type(text) ~= "string" or not text:find(needle, 1, true) then
    error(label .. ": expected to find " .. tostring(needle) .. " in " .. tostring(text), 2)
  end
end
local function rows(sql, params)
  local raw = host.sql_query(sql, json.encode(params or {}))
  if type(raw) == "string" then return json.decode(raw) end
  return raw
end
local function row(id) return rows("SELECT * FROM self_wakes WHERE id=?", { id })[1] end
local function exec(sql, params) return host.sql_exec(sql, json.encode(params or {})) end

local T0 = 1700000000
selfloop.set_test_clock(function() return T0 end)
local dispatched = {}
local function fake_dispatch(r) dispatched[#dispatched + 1] = r.id; return { accepted = true, run_id = 1 } end
local function new_session(id)
  local sid = memory.start_session("local", "chat", { id = id, user_id = "master", node_id = "test-node", title = id })
  return sid, { user_id = "master", role = "master", session_id = sid }
end

local cli_view = dofile("lua/core/cli_view.lua")
local sid, ctx = new_session("wake-read-model")
eq(selfloop.footer_text(sid), "", "a session that never had a wake has no footer fact")

-- A repeating wake fires twice; a one-shot fires once.
local rep = selfloop.schedule({ in_seconds = 5, every_seconds = 60, reason = "poll" }, ctx).wake
local function fire(now)
  local claimed = selfloop.claim_due(sid, "master", { now = now, boot = "b" })
  check(claimed, "a wake is due at " .. tostring(now))
  -- Mid-turn: the row is 'dispatching'. Every reader counts it the same way at this instant.
  local mid = selfloop.summary(sid, { now = now })
  local listed = selfloop.list({ now = now }, ctx)
  eq(mid.total, listed.count, "mid-turn: the footer's count and /wakes' rows agree")
  selfloop.finish(claimed, true, "done", { now = now })
  return claimed
end
fire(T0 + 5)
fire(T0 + 65)
local summary = selfloop.summary(sid, { now = T0 + 70 })
eq(summary.fired, 2, "a repeating row counts each firing")
eq(summary.total, 1, "and is pending again")
local once = selfloop.schedule({ in_seconds = 100, reason = "once" }, ctx).wake
fire(T0 + 101)
-- After the settle the one-shot is gone from the count: this is the instant the footer used to miss.
local after = selfloop.summary(sid, { now = T0 + 102 })
eq(after.fired, 3, "three wakes delivered")
eq(after.total, 1, "only the repeating one is pending after the settle")
eq(selfloop.count_text(after), "1 wake \194\183 3 delivered", "the one sentence")
contains(selfloop.footer_text(sid, { now = T0 + 102 }), "1 wake \194\183 3 delivered", "the footer says it")
eq(selfloop.list({ now = T0 + 102 }, ctx).fired, 3, "wake_list carries the same count")
eq(cli_view.wake_text(sid), selfloop.footer_text(sid), "the CLI's footer row is the same text")

-- A legacy row, settled 'delivered' by a build before the column: counted once.
exec([[INSERT INTO self_wakes(id, owner, session_id, status, reason, created_at, updated_at) VALUES(?,?,?,?,?,?,?)]],
  { "legacy-delivered", "master", sid, "delivered", "old", T0, T0 })
eq(selfloop.summary(sid).fired, 4, "a legacy delivered row counts once")

-- A parked session: the footer's held branch is the same sentence.
selfloop.park(sid, "master", "test", { now = T0 + 103 })
eq(selfloop.footer_text(sid), "\226\143\176 1 wake held (session parked) \194\183 4 delivered", "the parked footer is count_text too")
selfloop.release(sid)

-- Nothing pending any more: no footer row (it is about what is still to come); /wakes keeps the delivered count.
selfloop.cancel({ id = rep.id }, ctx)
local idle = selfloop.summary(sid)
eq(selfloop.footer_text(sid), "", "nothing pending: no footer row")
eq(selfloop.count_text(idle, { empty = "no pending wakes" }), "no pending wakes \194\183 4 delivered",
  "/wakes' words for the same instant")

-- wa session status reads the same summary.
local status = dofile("lua/core/session_park.lua").status({ wanted = sid })
contains(table.concat(status.lines, "\n"), "0 wakes pending \194\183 4 delivered", "wa session status says the same count")

-- The count survives a new interpreter: it is the ledger's, not this process's.
local fresh = dofile("lua/core/selfloop.lua")
eq(fresh.summary(sid).fired, 4, "a new interpreter reads the same count")

print(string.format("ok test-wake-read-model: %d checks", checks))
