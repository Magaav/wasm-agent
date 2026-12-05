-- wa status "features unavailable": lua/core/feature_health.lua:390 attempt to perform arithmetic on a nil
-- value (local 'now'). The status page and features_cli call lines() with NO clock. M.lines read its own
-- argument raw while M.report and M.verdict resolve it through now_seconds, so a row with a real or canary
-- time subtracted from nil and the whole features row answered "unreadable" instead of its rows.
--
-- The row records one canary a half hour old, calls lines() with no argument, and expects the line to say
-- "canary 30m". It also calls lines(now) with an explicit clock and expects the same answer.
--
--   WASM_AGENT_LUA_ROOT=$PWD WASM_AGENT_HOME=<scratch> WA_SCRIPT=scripts/test-feature-lines-now.lua wa
--   -> prints "feature-lines-now ok (N checks)"
if not host then error("this test runs under the node (WA_SCRIPT), not plain Lua") end
local home_guard = dofile("scripts/lib/test-home-guard.lua")
local test_home = os.getenv("WASM_AGENT_HOME") or ""
local scratch_root = os.getenv("GATE_ROOT") or os.getenv("TMPDIR") or ""
local guard_reason = home_guard.reason({ home = test_home, scratch = scratch_root })
if guard_reason then error("this test writes state: it refuses to run (" .. guard_reason .. ")") end

local json = dofile("lua/vendor/json.lua")
local feature_health = dofile("lua/core/feature_health.lua")

local checks = 0
local function check(value, what)
  checks = checks + 1
  if not value then error(what, 2) end
end
local function contains(text, needle, what)
  checks = checks + 1
  if not tostring(text or ""):find(needle, 1, true) then
    error(what .. ": expected to find '" .. needle .. "' in: " .. tostring(text), 2)
  end
end

local registry = {
  schema = 1,
  features = {
    { name = 'chat', role = 'any', canary = 'chat', last_success = 'fixture', stale_after_s = 86400 },
  },
}
local registry_path = feature_health.installed_registry_path()
check(registry_path:sub(1, #test_home) == test_home, "the registry is inside this test home: " .. registry_path)
host.write_file(registry_path, json.encode(registry))

local now = os.time()
local written, why = feature_health.record('chat', true, { at = now - 1800, source = 'canary' })
check(written ~= nil, "the canary is recorded: " .. tostring(why))

-- 1. THE STATUS PAGE'S CALL: no clock argument. Must answer, not raise.
local ok, lines = pcall(feature_health.lines)
check(ok, "lines() with no clock must answer, not raise: " .. tostring(lines))
local text = table.concat(lines, "\n")
contains(text, 'canary 30m', "the canary's age is read against the resolved clock")

-- 2. AN EXPLICIT CLOCK GIVES THE SAME AGE.
local explicit = table.concat(feature_health.lines(now), "\n")
contains(explicit, 'canary 30m', "lines(now) names the same canary age")

print("feature-lines-now ok (" .. checks .. " checks)")
