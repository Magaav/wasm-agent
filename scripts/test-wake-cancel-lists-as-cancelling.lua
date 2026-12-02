-- A MODEL THAT CANCELS ITS OWN WAKE AND THEN LISTS IT MUST NOT READ THE CANCEL AS HAVING FAILED
-- (amendment 02/12 13:02Z, Fable).
--
-- The wake whose own turn is running is cancelled by `wake_cancel` - accepted, applied when the turn ends
-- (`lua/core/selfloop.lua`, `M.cancel` -> `cancel_requested` -> `M.finish`). Inside that turn the row is still
-- `dispatching` (its turn IS running) and its count is still in the footer, so a `wake_list` that showed the row
-- unchanged would tell the model the cancel did not take. The list says which: `cancel_pending == "cancelling at
-- turn end"`, and never `pending`, which is a wake still armed.
--
-- RED on the base, where the cancel itself is refused (`wake_already_dispatching`) before any of this can be read.
-- No model, provider, network or node: the clock is a number this test owns.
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
  if actual ~= expected then
    error(label .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end

-- THE DESCRIPTION THE MODEL READS IS THE APPROVED SENTENCE, WORD FOR WORD (Fable 02/12 13:10Z).
local tools = dofile("lua/core/tools.lua")
local approved = "Cancel one of your wakes by id (from wake_list). You can cancel the wake that started this "
  .. "turn: it stops when the turn ends. A different wake that is running right now refuses; cancel it from "
  .. "its own turn."
local described
for _, item in ipairs(tools.all("master")) do
  if item["function"].name == "wake_cancel" then described = item["function"].description end
end
check(described ~= nil, "wake_cancel is advertised to the model")
eq(described, approved, "the wake_cancel description is the approved wording")

local T0 = 1700000000
selfloop.set_test_clock(function() return T0 end)
local sid = memory.start_session("local", "chat",
  { id = "wake-cancel-lists", user_id = "master", node_id = "test-node", title = "cancel and list" })
local ctx = { user_id = "master", role = "master", session_id = sid }
local made
local function listed(all)
  local answer = selfloop.list({ all = all and true or nil, now = T0 + 1 }, ctx)
  for _, wake in ipairs(answer.wakes or {}) do if wake.id == made.wake.id then return wake end end
end

-- A quiet neighbour, still armed: its row must not gain the sentence.
local neighbour = selfloop.schedule({ in_seconds = 600, reason = "a wake nobody cancelled", prompt = "x", now = T0 }, ctx)
check(neighbour.ok, "the neighbour wake is accepted")

made = selfloop.schedule({ in_seconds = 0, every_seconds = 600, reason = "cancel me and list me",
  prompt = "x", now = T0 }, ctx)
check(made.ok, "the wake is accepted: " .. json.encode(made))
local running = selfloop.claim_due(sid, "master", { now = T0 })
check(running ~= nil and running.id == made.wake.id, "the wake is claimed by its own session")

-- The footer counts both before the cancel (the row is dispatching, the neighbour pending).
local before_footer = selfloop.footer_text(sid, { now = T0 })
check(tostring(before_footer):find("2 wakes", 1, true) ~= nil, "the footer counts both wakes before the cancel: " .. tostring(before_footer))

-- The turn cancels its own wake.
local asked = selfloop.cancel({ id = running.id },
  { user_id = "master", role = "master", session_id = sid, self_wake = { { kind = "self_wake", id = running.id } } })
check(asked.ok, "the wake's own turn may cancel it: " .. json.encode(asked))

-- AND THE LIST, IN THAT SAME TURN, SAYS SO.
local during = listed(false)
check(during ~= nil, "the wake is still listed while its turn runs")
eq(during.cancel_pending, "cancelling at turn end", "wake_list says the cancel is pending, not that it failed")
check(during.status ~= "pending", "a cancelled-at-turn-end wake does not read as pending (it is running): "
  .. tostring(during.status))
check(listed(true).cancel_pending == "cancelling at turn end", "all = true says it too")

local quiet = nil
local answer = selfloop.list({ now = T0 + 1 }, ctx)
for _, wake in ipairs(answer.wakes or {}) do if wake.id == neighbour.wake.id then quiet = wake end end
check(quiet ~= nil and quiet.cancel_pending == nil, "a wake nobody cancelled gained no such sentence")

-- When the turn ends, the row settles and the sentence is gone with it.
selfloop.finish(running, true, nil, { now = T0 + 2 })
eq(listed(true).status, "cancelled", "the cancel applied when the turn ended")
eq(listed(true).cancel_pending, nil, "a settled wake carries no pending-cancel sentence")
local after_footer = selfloop.footer_text(sid, { now = T0 + 2 })
check(after_footer ~= before_footer, "the footer's wake count drops with the cancel")
check(tostring(after_footer):find("1 wake", 1, true) ~= nil, "the cancelled wake left the footer's count: " .. tostring(after_footer))
check(tostring(after_footer):find("2 wakes", 1, true) == nil, "the cancelled wake is gone from the footer's count")

print(json.encode({ checks = checks, ok = true }))
