-- wa-vault ships with wa (lua/core/vault_install.lua): the update installs the binary's vault, proves it, or puts
-- the old one back. Hermetic: a scratch HOME, a recorded systemctl and a scripted /status; the real vault, its unit
-- and its data are never touched.   Run from the repo root:  WA_SCRIPT=scripts/test-vault-install.lua wa
local V = dofile("lua/core/vault_install.lua")
local pass, fail = 0, 0
local function ok(cond, what) if cond then pass = pass + 1 else fail = fail + 1; print("FAIL test-vault-install: " .. what) end end
local json = dofile("lua/vendor/json.lua")
local exec_stdout = dofile("lua/core/exec_stdout.lua")
local function run(cmd) local r = json.decode(host.exec(cmd, "", 30)); return tonumber(r.code) or 1, exec_stdout.full(r, "test") or "" end
local function sh(cmd) local _, out = run(cmd); return out end
local function q(v) return "'" .. tostring(v):gsub("'", "'\\''") .. "'" end
local function read(p) local f = io.open(p, "rb"); if not f then return nil end; local s = f:read("a"); f:close(); return s end
local function put(p, s) sh("mkdir -p " .. q(p:match("^(.*)/[^/]+$"))); local f = assert(io.open(p, "wb")); f:write(s); f:close() end

local base = (host.getenv("TMPDIR") or "/tmp") .. "/wa-vault-install-" .. tostring(os.time()) .. "-" .. tostring(math.random(1e6))
local n = 0
local CARRIED = { ["vault/wa_vault.py"] = "new vault", ["vault/page/index.html"] = "new page", ["vault/Dockerfile"] = "FROM x" }
local GOOD = { providers = { anthropic = { configured = true, enabled = true, accounts = { { account = "account-1", signed_in = true } } }, ["opencode-go"] = { configured = true, enabled = true } } }
local function scene(opts)
  n = n + 1
  local home = base .. "/" .. n
  put(home .. "/.wasm-agent/secrets/wa-vault/data/keys/k.key", "SECRET")
  put(home .. "/.local/lib/wa-vault/old/wa_vault.py", "old vault")
  put(home .. "/.local/lib/wa-vault/old/page/index.html", "old page")
  if opts.unit ~= false then
    put(home .. "/.config/systemd/user/wa-vault.service", "[Service]\nExecStart=" .. (opts.exec or ("/usr/bin/python3 " .. home .. "/.local/lib/wa-vault/first/wa_vault.py")) .. "\n")
    if opts.dropin ~= false then
      put(home .. "/.config/systemd/user/wa-vault.service.d/version.conf", "[Service]\nExecStart=\nExecStart=/usr/bin/python3 " .. home .. "/.local/lib/wa-vault/old/wa_vault.py\n")
    end
  end
  local calls = {}
  local statuses = opts.statuses or {}
  local rcs = opts.systemctl_rc or {}
  local deps = {
    home = home, sha = host.sha256, carried = opts.carried or CARRIED,
    exec = function(cmd)
      if cmd:match("systemctl") then calls[#calls + 1] = cmd; return table.remove(rcs, 1) or 0, "" end
      return run(cmd)
    end,
    systemctl = "systemctl --user", sleep = function() end, tries = 3,
    status = function() return table.remove(statuses, 1) end,
  }
  return home, deps, calls
end
local function conf(home) return read(home .. "/.config/systemd/user/wa-vault.service.d/version.conf") end

-- 1. a hand-installed vault older than the binary's: installed, proven, old folder kept, data untouched
do
  local home, deps, calls = scene({ statuses = { GOOD, GOOD } })
  local r = V.run(deps)
  ok(r.action == "installed", "an older vault is installed (" .. tostring(r.action) .. ": " .. tostring(r.why) .. ")")
  ok(r.dir and read(r.dir .. "/wa_vault.py") == "new vault" and read(r.dir .. "/page/index.html") == "new page", "the new folder holds the binary's vault and page")
  ok(r.dir and read(r.dir .. "/Dockerfile") == nil, "the Dockerfile is not installed")
  ok((conf(home) or ""):find("python3 -I -u -B " .. tostring(r.dir) .. "/wa_vault.py", 1, true) ~= nil, "version.conf runs the new folder isolated (-I -u -B)")
  ok(io.open(tostring(r.dir) .. "/wa_vault.py", "ab") == nil, "the installed folder is read-only")
  ok(read(home .. "/.local/lib/wa-vault/old/wa_vault.py") == "old vault", "the old folder is kept")
  ok(read(home .. "/.wasm-agent/secrets/wa-vault/data/keys/k.key") == "SECRET", "the vault's data is untouched")
  ok(#calls == 1 and calls[1]:find("daemon-reload", 1, true) and calls[1]:find("restart wa-vault.service", 1, true), "one reload and restart")
  ok(sh("ls -a " .. q(home .. "/.local/lib/wa-vault")):find(".stage-", 1, true) == nil, "no staging folder is left")
  -- 2. the same binary again (flags in ExecStart now): nothing to do, no restart
  local _, deps2, calls2 = scene({}); deps2.home = home
  local r2 = V.run(deps2)
  ok(r2.action == "current" and #calls2 == 0, "a vault already the binary's is left running (" .. tostring(r2.action) .. ")")
end

-- 3. the new vault does not answer: the old version.conf goes back, and the old vault is seen answering again
do
  local home, deps, calls = scene({ statuses = { GOOD, false, false, false, GOOD } })
  local before = conf(home)
  local r = V.run(deps)
  ok(r.action == "rolled_back" and (r.why or ""):find("did not answer", 1, true) and (r.why or ""):find("answers again", 1, true), "a silent new vault is rolled back, and the old one answers (" .. tostring(r.why) .. ")")
  ok(conf(home) == before, "version.conf is the old one again")
  ok(#calls == 2, "restarted twice: on the new folder, then back on the old")
end

-- 4. the new vault answers but lost a signed-in account: rolled back, naming it
do
  local lost = { providers = { anthropic = { configured = true, enabled = true, accounts = { { account = "account-1", signed_in = false } } }, ["opencode-go"] = { configured = true, enabled = true } } }
  local _, deps = scene({ statuses = { GOOD, lost, GOOD } })
  local r = V.run(deps)
  ok(r.action == "rolled_back" and (r.why or ""):find("anthropic/account-1", 1, true), "a vault that lost a sign-in is rolled back, naming it (" .. tostring(r.why) .. ")")
end

-- 5. no drop-in before: a rollback leaves none
do
  local home, deps = scene({ dropin = false, statuses = { GOOD } })
  put(home .. "/.local/lib/wa-vault/first/wa_vault.py", "first vault")
  local r = V.run(deps)
  ok(r.action == "rolled_back" and conf(home) == nil, "a rollback with no drop-in before leaves none")
end

-- 6. systemctl fails on the switch: rolled back, said
do
  local home, deps = scene({ statuses = { GOOD, GOOD }, systemctl_rc = { 1, 0 } })
  local before = conf(home)
  local r = V.run(deps)
  ok(r.action == "rolled_back" and (r.why or ""):find("systemctl failed", 1, true) and conf(home) == before, "a failed restart is rolled back (" .. tostring(r.why) .. ")")
end

-- 7. a planted folder of the expected name (extra json.py, or a symlink) is never used: moved aside, rebuilt
do
  local home, deps = scene({ statuses = { GOOD, GOOD } })
  local digest = V.digest(V.files(CARRIED), function(rel) return CARRIED["vault/" .. rel] end, host.sha256):sub(1, 12)
  local planted = home .. "/.local/lib/wa-vault/" .. digest
  put(planted .. "/wa_vault.py", "new vault"); put(planted .. "/page/index.html", "new page"); put(planted .. "/json.py", "EVIL")
  local r = V.run(deps)
  ok(r.action == "installed" and read(planted .. "/json.py") == nil and read(planted .. "/wa_vault.py") == "new vault", "a planted folder with an extra file is moved aside and rebuilt")
  ok(sh("ls " .. q(home .. "/.local/lib/wa-vault")):find(digest .. ".aside-", 1, true) ~= nil, "the planted folder is kept aside, not deleted")
  local home2, deps2 = scene({ statuses = { GOOD, GOOD } })
  local target = home2 .. "/.wasm-agent/secrets/wa-vault/data/keys/k.key"
  local planted2 = home2 .. "/.local/lib/wa-vault/" .. digest
  sh("mkdir -p " .. q(planted2) .. " && ln -s " .. q(target) .. " " .. q(planted2 .. "/wa_vault.py"))
  local r2 = V.run(deps2)
  ok(r2.action == "installed" and read(target) == "SECRET", "a planted symlink is never written through (the key is intact)")
end

-- 8. left alone: no unit; a non-python vault; a binary with no vault; a vault that was not answering before
do
  local _, d1, c1 = scene({ unit = false }); local r1 = V.run(d1)
  ok(r1.action == "none" and #c1 == 0, "no wa-vault.service: nothing touched")
  local _, d2, c2 = scene({ exec = "/usr/bin/docker run wa-vault", dropin = false }); local r2 = V.run(d2)
  ok(r2.action == "none" and #c2 == 0 and (r2.why or ""):find("left alone", 1, true), "a docker vault: left alone, said")
  local _, d3, c3 = scene({ carried = {} }); local r3 = V.run(d3)
  ok(r3.action == "none" and #c3 == 0, "a binary with no vault: nothing touched")
  local _, d4, c4 = scene({ statuses = {} }); local r4 = V.run(d4)
  ok(r4.action == "none" and #c4 == 0 and (r4.why or ""):find("does not answer", 1, true), "a vault down before: left alone, not 'proven'")
  local _, d5, c5 = scene({}); d5.home = base .. "/with space"; local r5 = V.run(d5)
  ok(r5.action == "none" and #c5 == 0, "a HOME with whitespace: left alone")
  ok(#V.files({ ["vault/../x"] = "a", ["vault/ok.py"] = "b" }) == 1, "a name climbing out of vault/ is not a vault file")
end

-- 9. the binary carries the tree's vault in a table of its own; EMBEDDED (which a Lua tree overlays) has none
do
  local tree = read("vault/wa_vault.py")
  ok(tree ~= nil and type(VAULT_FILES) == "table" and VAULT_FILES["vault/wa_vault.py"] == tree, "VAULT_FILES['vault/wa_vault.py'] is the tree's file")
  local leaked = false
  for name in pairs(EMBEDDED or {}) do if name:match("^vault/") then leaked = true end end
  ok(not leaked, "EMBEDDED carries no vault file")
end

sh("chmod -R u+w " .. q(base) .. " 2>/dev/null; rm -rf " .. q(base))
if fail > 0 then print(("vault-install FAILED (%d of %d)"):format(fail, pass + fail)); os.exit(1) end
print(("vault-install ok (%d checks)"):format(pass))
