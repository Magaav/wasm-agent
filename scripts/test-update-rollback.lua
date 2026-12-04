-- `wa update --rollback` on THIS node: real, and the work is scripts/rollback-node.sh's.
--
--   WA_SCRIPT=scripts/test-update-rollback.lua wa --db /tmp/wa-update-rollback.db
--
-- WHAT WAS MEASURED (03/12, STEP 0, avell): `wa update --rollback` typed on this node was read as a plain
-- `wa update` and queued a deploy - the command an operator reaches for after a bad install did the thing it
-- was meant to undo. Two facts are pinned here, and they are the same rule twice:
--
--   1. the flag is the local form's, and the answer is a refusal or a queue - never an update;
--   2. the thing that acts is the INSTALL's own scripts/rollback-node.sh, handed to the Sentinel. No copy of
--      the restore lives in Lua: not the swap, not the Lua tree, not the restart, not the pin.
--
-- Runs without building anything and touches nothing of this machine: a stub host answers the shell questions
-- over an in-memory file system, the way scripts/test-update-watcher.lua does, and every command the module
-- issues is recorded, so "nothing was queued" is checked rather than assumed.
local real_host = host
local update = dofile("lua/core/update.lua")
local args_mod = dofile("lua/core/update_args.lua")
local json = dofile("lua/vendor/json.lua")

local home = "fixture:/home"
local install = home .. "/.local/bin"
local sentinel_dir = home .. "/.wasm-agent/sentinel"
local sentinel = install .. "/wa-sentinel"
local script = install .. "/scripts/rollback-node.sh"

local vfs, issued, alive = {}, {}, {}
local verified_lock, inventory_verified = true, true

local function escaped(text)
  return (tostring(text or ""):gsub("\\", "\\\\"):gsub("\"", "\\\""):gsub("\r", "\\r"):gsub("\n", "\\n"))
end
local function wrapper(code, stdout, stderr)
  return '{"code":' .. tostring(code) .. ',"stdout":"' .. escaped(stdout) .. '","stderr":"' .. escaped(stderr) .. '"}'
end
local function listing(dir)
  local names, prefix = {}, dir .. "/"
  for path in pairs(vfs) do
    if path:sub(1, #prefix) == prefix then
      local name = path:sub(#prefix + 1)
      if name ~= "" and not name:find("/", 1, true) then names[#names + 1] = name end
    end
  end
  table.sort(names)
  return table.concat(names, "\n")
end

host = {
  platform = function()
    return { os = "linux", arch = "x86_64", shell = "sh -c", pathSeparator = "/", cwd = home }
  end,
  paths = function()
    return { home = home, config = home .. "/.wasm-agent", data = home, cache = home .. "/cache", temp = home }
  end,
  getenv = function(name) return os.getenv(name) end,
  now = function() return os.time() end,
  read_file = function(path) return vfs[path] end,
  write_file = function(path, text) vfs[path] = text; return true end,
  exec = function(command)
    issued[#issued + 1] = command
    local path = command:match('^test %-s "(.*)"$')
    if path then return wrapper((vfs[path] ~= nil and #vfs[path] > 0) and 0 or 1, "", "") end
    if command:find(" preflight", 1, true) then
      local pid = (vfs[sentinel_dir .. "/sentinel.pid"] or ""):match("(%d+)")
      return wrapper(0, json.encode({
        schema = 1, watcher = (alive[pid] and (verified_lock and "running" or "unverified")) or "not_running",
        watcher_pid = tonumber(pid), ownership = "watcher_lifetime_lock",
        stop_file = vfs[sentinel_dir .. "/stop"] ~= nil, pending_deploys = {},
        inventory_verified = inventory_verified,
        capabilities = { health_free = true, atomic_deploy_dedupe = true } }), "")
    end
    local dir = command:match("^ls %-1 %-%- '(.*)' 2>/dev/null$")
    if dir then return wrapper(0, listing(dir), "") end
    if command:find("request run", 1, true) then
      return wrapper(0, "  requested run: " .. sentinel_dir .. "/requests/1700000000-77.json\n", "")
    end
    if command:find("request deploy", 1, true) then
      error("a rollback must never write a deploy request: " .. command, 2)
    end
    return wrapper(1, "", "this test scripts no answer for: " .. command)
  end,
}
setmetatable(host, { __index = function(_, key) return real_host[key] end })

local checks = 0
local function ok(condition, label, detail)
  checks = checks + 1
  if not condition then error("FAIL " .. label .. (detail and (" - " .. tostring(detail)) or ""), 2) end
  print("  ok: " .. label)
end
local function asked(fragment)
  local found = 0
  for _, command in ipairs(issued) do
    if command:find(fragment, 1, true) then found = found + 1 end
  end
  return found
end
local function rollback(reason)
  issued = {}
  return update.rollback({ install = install, sentinel_dir = sentinel_dir, reason = reason })
end

-- ---- the flag ---------------------------------------------------------------------------------------
local parsed = args_mod.parse({ "update", "--rollback" })
ok(parsed.ok == true and parsed.rollback == true, "--rollback is a flag of THIS node's update")
parsed = args_mod.parse({ "update", "--rollback", "--reason", "the 7507789 install would not answer" })
ok(parsed.ok == true and parsed.rollback == true and parsed.values["--reason"] == "the 7507789 install would not answer",
  "--reason is captured for the rollback instead of being invented")
ok(args_mod.parse({ "update", "--rollbackx" }).ok == false, "a typo beside it is still refused")

-- ---- nothing to restore -----------------------------------------------------------------------------
vfs[install .. "/installed.txt"] = "commit=7507789abcdef\n"
vfs[sentinel] = "#!/bin/sh - the fixture's sentinel\n"
vfs[script] = "#!/usr/bin/env bash - the fixture's rollback script\n"
alive["4242"] = true
vfs[sentinel_dir .. "/sentinel.pid"] = "4242\n"
local report = rollback()
ok(report.ok == false and report.error == "rollback_unavailable", "no kept pair is a refusal, got " .. tostring(report.error))
ok(report.message:find("kept no previous pair", 1, true) ~= nil, "and it says there is nothing to put back", report.message)
ok(report.next:find("<install>/rollback/", 1, true) ~= nil, "and names where a pair comes from", report.next)
ok(asked("request") == 0, "no request was written for an install with no pair")

-- ---- a pair, but no script that restores it ----------------------------------------------------------
vfs[install .. "/rollback/wa"] = "the kept binary\n"
vfs[install .. "/rollback/wa-sentinel"] = "the kept sentinel\n"
vfs[install .. "/rollback/installed.txt"] = "commit=81611d2af2f9\nvia=deploy.sh\n"
vfs[script] = nil
report = rollback()
ok(report.error == "rollback_script_missing", "an install with the pair but not the script is refused, got " .. tostring(report.error))
ok(report.observed:find(script, 1, true) ~= nil, "and the refusal names the missing path", report.observed)
ok(report.next:find("bash <checkout>/scripts/rollback-node.sh --install " .. install, 1, true) ~= nil,
  "and the command that does it from a checkout", report.next)
ok(asked("request") == 0, "nothing was queued")

-- ---- the pair and the script, but no watcher ----------------------------------------------------------
vfs[script] = "#!/usr/bin/env bash - the fixture's rollback script\n"
alive["4242"] = nil
report = rollback("the 7507789 install would not answer")
ok(report.error == "no_watcher", "no watcher is refused, got " .. tostring(report.error))
ok(report.manual == "bash " .. script .. " --install " .. install .. " --reason '<why>'",
  "and the restore the operator can perform NOW is named first-class, not buried in advice", report.manual)
ok(report.pair == install .. "/rollback", "the refusal still reports the pair it found", report.pair)
ok(asked("request") == 0, "nothing was queued")

-- ---- the pair, the script and a watcher: ONE request, for THAT script ---------------------------------
alive["4242"] = true
report = rollback("the 7507789 install would not answer")
ok(report.ok == true and report.queued == true and report.status == "queue",
  "a running watcher queues the rollback, got " .. tostring(report.status))
ok(asked("request run --script '" .. script .. "'") == 1, "exactly one run request, naming the INSTALL's own script")
ok(asked("request deploy") == 0, "and never a deploy")
ok(asked("request run --script '" .. script .. "' --reason '/update: the 7507789 install would not answer'") == 1,
  "the operator's reason travels into the sentinel's own record")
ok(report.request == sentinel_dir .. "/requests/1700000000-77.json", "the answer names the durable request", report.request)
ok(report.restores_commit == "81611d2af2f9", "it names the commit the kept pair restores", report.restores_commit)
ok(report.message:find("81611d2af2f9", 1, true) ~= nil and report.message:find(install .. "/rollback", 1, true) ~= nil,
  "and says from where to where, in the one line", report.message)
ok(report.message:find("restarts the node and proves the serving pid executes the restored file", 1, true) ~= nil,
  "and what the script will do", report.message)
ok(report.next:find(sentinel_dir .. "/done/", 1, true) ~= nil, "and where the record lands", report.next)

-- The SCRIPT is the one that acts: this module must not carry a copy of the restore.
local source = tostring(host.read_file("lua/core/update.lua") or "")
if source == "" then
  local real = real_host.read_file("lua/core/update.lua")
  source = tostring(real or "")
end
ok(source:find("ROLLBACK_SCRIPT = \"scripts/rollback-node.sh\"", 1, true) ~= nil,
  "update.lua names the one script that restores a pair")
ok(source:find("cp -p", 1, true) == nil and source:find("systemctl", 1, true) == nil,
  "and carries no swap and no restart of its own")

print("update rollback ok: " .. checks .. " checks")
