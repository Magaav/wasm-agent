-- `wa` -- A LINK THAT REFUSES IN MILLISECONDS IS A WALL, NOT AN OUTAGE (D4, 05/12).
--
-- MEASURED (session 23e10898, this node): six `io: Broken pipe (os error 32)` failures in 32 s, each
-- answered in 7-16 ms, every one of them classified `connection_lost` - the class whose policy is
-- "wait for the network until it returns". The run sat in that wait and the session answered nothing; the
-- reader's only way out was Esc, three times, and then a fresh session. The wait is right for an outage and
-- wrong for a refusal: nothing about waiting turns a refused connection into a served one.
--
-- Pinned here: the predicate that ends the run by name (and the count it needs), plus the wiring that makes
-- the agent call it on a lost link - asserted from the source, because the number alone proves nothing.
local why_home = dofile("scripts/lib/scratch-home.lua").guard("test-provider-refusal-is-a-wall.lua")
if why_home then print("REFUSED " .. why_home); os.exit(2) end
local provider = dofile("lua/core/provider.lua")

local checks = 0
local function check(value, label)
  checks = checks + 1
  if not value then error(label, 2) end
end
local function eq(actual, expected, label)
  checks = checks + 1
  if actual ~= expected then error(label .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2) end
end

-- 1. The threshold is a number a reader can check, not a hidden constant.
check(tonumber(provider.INSTANT_REFUSAL_MS) ~= nil and provider.INSTANT_REFUSAL_MS > 0,
  "the instant-refusal window is a number of milliseconds")
check(provider.INSTANT_REFUSAL_MS <= 1000,
  "and it is a REFUSAL window: a second or more is already an outage's timing, not a refusal's")
eq(provider.INSTANT_REFUSALS_TO_A_WALL, 3, "three in a row is the wall")

-- 2. Below the count it is still a wait: one instant failure is not a verdict.
eq(provider.instant_refusal_wall(1, 567634), nil, "one instant refusal is still a retry")
eq(provider.instant_refusal_wall(2, 567634), nil, "two are still a retry")
eq(provider.instant_refusal_wall(0, 567634), nil, "no refusal at all is nothing to say")
eq(provider.instant_refusal_wall(nil, nil), nil, "and a nil count is not a wall either")

-- 3. At the count it is a wall, in words that say WHY, what the context was, and what to do.
local wall = provider.instant_refusal_wall(3, 567634)
check(type(wall) == "string" and #wall > 0, "three in a row end the run by name")
check(wall:find("provider_refuses_at_once", 1, true) ~= nil, "the name is the one a log can be searched for")
check(wall:find("refusal, not an outage", 1, true) ~= nil, "it says the difference out loud")
check(wall:find("567k tokens", 1, true) ~= nil, "it carries the context size, which is the usual cause")
check(wall:find("Start a fresh thread", 1, true) ~= nil, "and it names the way out")
-- The context is optional fact, never a reason to refuse to speak.
check(provider.instant_refusal_wall(4, nil):find("unknown", 1, true) ~= nil,
  "with no context reading it says unknown instead of guessing")
eq(provider.instant_refusal_wall(4, nil):find("4 attempts", 1, true) ~= nil, true,
  "and the count is the real one")

-- 4. AN OUTAGE IS NOT A REFUSAL (this is the half the prove rung had to teach me: the first cut counted
--    every instant lost link, and ended scripts/test-network-outage-recovery.lua's two-minute outage and the
--    rate-limit row with it). A connection that never carried the request keeps the patient policy.
check(provider.is_instant_refusal("io: Broken pipe (os error 32)"),
  "the measured failure IS a refusal: the connection was established and closed on us")
check(provider.is_instant_refusal("provider_error: connection reset by peer"),
  "a reset by the peer is the same fact")
check(not provider.is_instant_refusal('provider_http_502: {"error": {"code": "vault_upstream_unreachable", "message": "ConnectionRefusedError"}}'),
  "an upstream that cannot be reached is an OUTAGE, and it must keep waiting")
check(not provider.is_instant_refusal("network is unreachable"), "so is a dead local link")
check(not provider.is_instant_refusal("dial tcp: lookup opencode.ai: temporary failure in name resolution"),
  "and so is a name that does not resolve")
check(not provider.is_instant_refusal("provider_http_429: rate limited"), "a status refusal is neither")

-- 5. The WAIT is untouched: a lost link that took seconds is still the patient policy, so this change
--    cannot have turned an outage into a dead run. The predicate is only reached by the agent when an
--    attempt came back inside INSTANT_REFUSAL_MS; assert that wiring from the source (a number alone
--    proves nothing, and a row that trusts it would pass with the call deleted).
local file = assert(io.open("lua/core/agent.lua", "r"))
local source = file:read("*a")
file:close()
check(source:find("provider.instant_refusal_wall(instant_refusals, context_tokens)", 1, true) ~= nil,
  "the agent asks the predicate, with the count and the context")
check(source:find("attempt_ms <= (tonumber(provider.INSTANT_REFUSAL_MS) or 0) and provider.is_instant_refusal(tostring(result))", 1, true) ~= nil,
  "and only counts an attempt that came back inside the refusal window AND was a closed connection, never an outage")
check(source:find("instant_refusals = 0", 1, true) ~= nil,
  "and resets the count on any attempt that is not an instant refusal, so an outage never inherits a wall")
check(source:find("ok, result = false, wall break", 1, true) ~= nil,
  "and the wall ENDS the run with its own words instead of waiting again")

print("ok test-provider-refusal-is-a-wall: " .. checks .. " checks")
