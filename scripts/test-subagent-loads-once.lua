-- THE SUBAGENT CAPABILITY IS LOADED ONCE PER INTERPRETER (15/12, the placement leak).
--
-- MEASURED on the live node (v0.1.20): wa serve grew ~3.5 MB/s while idle - 4.1 GB after 16 minutes, ~20 GB
-- and an oomd kill the day before. The placement thread's tick (`wa_orchestrator_tick`, every 2 s) ran
-- `completions.tick` -> `dofile('lua/core/subagent.lua')` -> `dofile('lua/core/subagents.lua')`, which re-ran
-- completions.lua with an empty module cache and published a NEW global tick, so every tick loaded the whole
-- capability again and kept the old copy alive: +3.2 MB of live Lua heap per tick after a full collect.
--
-- This row pins both halves: a second `dofile` of the door answers the same table and leaves the tick global
-- alone, and twenty real ticks leave the live heap where it was.
if not host then error("this test runs under the node (WA_SCRIPT), not plain Lua") end
local home_guard = dofile("scripts/lib/test-home-guard.lua")
local guard_reason = home_guard.reason({ home = os.getenv("WASM_AGENT_HOME") or "",
  scratch = os.getenv("GATE_ROOT") or os.getenv("TMPDIR") or "" })
if guard_reason then error("this test writes a ledger: it refuses to run (" .. guard_reason .. ")") end

local memory = dofile("lua/core/memory.lua")
memory.setup()
dofile("lua/core/selfloop.lua").setup()

local checks = 0
local function check(v, label) checks = checks + 1; if not v then error(label, 2) end end

-- ---- 1. one copy: the door answers the same table, the tick global is not re-published --------------------
local first = dofile("lua/core/subagent.lua")
local tick = wa_orchestrator_tick
check(type(tick) == "function", "loading the capability publishes wa_orchestrator_tick")
local second = dofile("lua/core/subagent.lua")
check(rawequal(first, second), "a second dofile of lua/core/subagent.lua answers the same capability table")
check(rawequal(tick, wa_orchestrator_tick), "a second dofile does not publish a new wa_orchestrator_tick")

-- ---- 2. a tick does not load the capability again -------------------------------------------------------
local logs, real_log = {}, host.log
host.log = function(line) logs[#logs + 1] = tostring(line) end
wa_orchestrator_tick()
check(rawequal(tick, wa_orchestrator_tick), "a placement tick leaves the published tick in place (it did not reload the capability)")

-- ---- 3. twenty ticks leave the live heap where it was -----------------------------------------------------
for _ = 1, 3 do wa_orchestrator_tick() end
collectgarbage("collect"); collectgarbage("collect")
local before = collectgarbage("count")
local TICKS = 20
for _ = 1, TICKS do wa_orchestrator_tick() end
collectgarbage("collect"); collectgarbage("collect")
local grown = collectgarbage("count") - before
host.log = real_log
-- Before the fix this was ~3200 KB per tick (~64 MB here). The bound is far above noise and far below one copy.
check(grown < 1024, string.format("%d placement ticks grew the live Lua heap by %.0f KB (bound 1024 KB; a reloaded capability is ~3200 KB per tick)", TICKS, grown))

print(string.format("ok %d checks (heap delta over %d ticks: %.0f KB)", checks, TICKS, grown))
