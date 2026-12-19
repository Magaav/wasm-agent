-- lua/core/update_banner.lua running_stale - a live process names itself stale when the install moved under it.
--
-- WHAT THIS CAN FAIL ON (factory-steps-1-3 item A; measured 08/12: a session started before a deploy ran the OLD
-- Lua against the NEW codemode component and nothing said so):
--   * a process whose loaded modules differ from the installed tree is NOT called stale, or the module is not named;
--   * a process that runs the installed tree IS called stale;
--   * a module the installed tree does not list (a test file, a vendored path) counts as a difference;
--   * dev mode, a node with no installed tree, or a process with no record of its sources is guessed at instead of
--     answered "not stale" WITH its reason.
--
--   WA_SCRIPT=scripts/test-running-stale.lua wa --db /tmp/wa-rs.db
local banner = dofile("lua/core/update_banner.lua")
local failed, n = 0, 0
local function ok(cond, what, detail)
  n = n + 1
  if not cond then failed = failed + 1; print("FAIL " .. what .. (detail and (": " .. tostring(detail)) or "")) end
end
local A, B, C = ("a"):rep(64), ("b"):rep(64), ("c"):rep(64)
local manifest = table.concat({
  "capabilities " .. ("d"):rep(64),
  "commit e77432a30",
  A .. "  lua/core/codemode.lua",
  B .. "  lua/core/chat.lua",
  C .. "  AGENTS.orchestrator.md",
}, "\n") .. "\n"

ok(type(banner.running_stale) == "function", "update_banner answers running_stale")

-- 1. fresh: every loaded module the tree lists matches.
local r = banner.running_stale({ loaded = { ["lua/core/codemode.lua"] = A, ["lua/core/chat.lua"] = B }, manifest_text = manifest })
ok(r.stale == false and r.checked == 2 and r.installed == "e77432a30", "a process running the installed tree is not stale", r.why)
ok(tostring(r.why):find("runs the installed tree", 1, true) ~= nil, "and says it runs it", r.why)

-- 2. stale: one module differs, and it is named, with the way out.
r = banner.running_stale({ loaded = { ["lua/core/codemode.lua"] = B, ["lua/core/chat.lua"] = B }, manifest_text = manifest })
ok(r.stale == true and #r.changed == 1 and r.changed[1] == "lua/core/codemode.lua", "a module older than the installed one makes the process stale", r.why)
ok(tostring(r.why):find("lua/core/codemode.lua", 1, true) and tostring(r.why):find("restart this session", 1, true), "the module is named, and so is the way out", r.why)
ok(tostring(r.why):find("e77432a30", 1, true) ~= nil, "and the installed commit", r.why)

-- 3. a loaded module the installed tree does not list is not a difference (it was never installed).
r = banner.running_stale({ loaded = { ["scripts/test-x.lua"] = A, ["lua/core/chat.lua"] = B }, manifest_text = manifest })
ok(r.stale == false and r.checked == 1, "a module outside the installed tree is not counted", r.why)

-- 4. unknown is answered by name, never as stale.
r = banner.running_stale({ loaded = { ["lua/core/chat.lua"] = B }, manifest_text = "" })
ok(r.stale == false and tostring(r.why):find("no installed tree", 1, true), "no installed tree: not stale, and why", r.why)
local saved = LOADED_SOURCES
LOADED_SOURCES = nil
r = banner.running_stale({ manifest_text = manifest })
ok(r.stale == false and tostring(r.why):find("no loaded sources", 1, true), "no record of loaded sources: not stale, and why", r.why)
LOADED_SOURCES = saved
-- This row runs with WASM_AGENT_LUA_ROOT (a dev tree): asked with no seam, it names dev mode.
if (host.getenv and host.getenv("WASM_AGENT_LUA_ROOT") or "") ~= "" then
  r = banner.running_stale()
  ok(r.stale == false and tostring(r.why):find("dev mode", 1, true), "dev mode re-reads the tree: not stale, and why", r.why)
end

if failed > 0 then print("running stale: " .. failed .. " of " .. n .. " checks FAILED"); os.exit(1) end
print("running stale ok (" .. n .. " checks)")
