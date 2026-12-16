-- wa-vault ships with wa (lua/core/vault_install.lua): the update installs the binary's vault, proves it, or puts
-- the old one back. Hermetic: a scratch HOME, a recorded systemctl and a scripted /status; the real vault, its unit
-- and its data are never touched.   Run from the repo root:  WA_SCRIPT=scripts/test-vault-install.lua wa
local V = dofile("lua/core/vault_install.lua")
local pass, fail = 0, 0
local function ok(cond, what) if cond then pass = pass + 1 else fail = fail + 1; print("FAIL test-vault-install: " .. what) end end
local function sh(cmd) return host.exec(cmd, "", 30) end
local function q(v) return "'" .. tostring(v):gsub("'", "'\\''") .. "'" end
local function read(p) local f = io.open(p, "rb"); if not f then return nil end; local s = f:read("a"); f:close(); return s end
local function put(p, s) sh("mkdir -p " .. q(p:match("^(.*)/[^/]+$"))); local f = assert(io.open(p, "wb")); f:write(s); f:close() end

local base = (host.getenv("TMPDIR") or "/tmp") .. "/wa-vault-install-" .. tostring(os.time()) .. "-" .. tostring(math.random(1e6))
local n = 0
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
  local deps = {
    home = home, sha = host.sha256,
    embedded = opts.embedded or { ["vault/wa_vault.py"] = "new vault", ["vault/page/index.html"] = "new page", ["vault/Dockerfile"] = "FROM x", ["lua/core/x.lua"] = "--" },
    exec = function(cmd) if cmd:match("systemctl") then calls[#calls + 1] = cmd; return "" end; return sh(cmd) end,
    systemctl = "systemctl --user", sleep = function() end, tries = 3,
    status = function() local s = table.remove(statuses, 1); return s end,
  }
  return home, deps, calls
end
local GOOD = { providers = { anthropic = { configured = true, enabled = true, accounts = { { account = "account-1", signed_in = true } } }, ["opencode-go"] = { configured = true, enabled = true } } }

-- 1. a hand-installed vault older than the binary's: installed, proven, old folder kept, data untouched
do
  local home, deps, calls = scene({ statuses = { GOOD, GOOD } })
  local r = V.run(deps)
  ok(r.action == "installed", "an older vault is installed (" .. tostring(r.action) .. ": " .. tostring(r.why) .. ")")
  ok(r.dir and read(r.dir .. "/wa_vault.py") == "new vault" and read(r.dir .. "/page/index.html") == "new page", "the new folder holds the binary's vault and page")
  ok(r.dir and read(r.dir .. "/Dockerfile") == nil, "the Dockerfile is not installed")
  ok((read(home .. "/.config/systemd/user/wa-vault.service.d/version.conf") or ""):find(r.dir .. "/wa_vault.py", 1, true) ~= nil, "version.conf points at the new folder")
  ok(read(home .. "/.local/lib/wa-vault/old/wa_vault.py") == "old vault", "the old folder is kept")
  ok(read(home .. "/.wasm-agent/secrets/wa-vault/data/keys/k.key") == "SECRET", "the vault's data is untouched")
  ok(#calls == 1 and calls[1]:find("daemon-reload", 1, true) and calls[1]:find("restart wa-vault.service", 1, true), "one reload and restart")
  -- 2. the same binary again: nothing to do, no restart
  local deps2 = {}; for k, v in pairs(deps) do deps2[k] = v end
  local calls2 = {}; deps2.exec = function(cmd) if cmd:match("systemctl") then calls2[#calls2 + 1] = cmd; return "" end; return sh(cmd) end
  local r2 = V.run(deps2)
  ok(r2.action == "current" and #calls2 == 0, "a vault already the binary's is left running (" .. tostring(r2.action) .. ")")
end

-- 3. the new vault does not answer: the old version.conf goes back and the vault restarts on it
do
  local home, deps, calls = scene({ statuses = { GOOD } })
  local before = read(home .. "/.config/systemd/user/wa-vault.service.d/version.conf")
  local r = V.run(deps)
  ok(r.action == "rolled_back" and (r.why or ""):find("did not answer", 1, true), "a silent new vault is rolled back (" .. tostring(r.action) .. ")")
  ok(read(home .. "/.config/systemd/user/wa-vault.service.d/version.conf") == before, "version.conf is the old one again")
  ok(#calls == 2, "restarted twice: on the new folder, then back on the old")
end

-- 4. the new vault answers but lost a signed-in account: rolled back, naming it
do
  local lost = { providers = { anthropic = { configured = true, enabled = true, accounts = { { account = "account-1", signed_in = false } } }, ["opencode-go"] = { configured = true, enabled = true } } }
  local _, deps = scene({ statuses = { GOOD, lost } })
  local r = V.run(deps)
  ok(r.action == "rolled_back" and (r.why or ""):find("anthropic/account-1", 1, true), "a vault that lost a sign-in is rolled back, naming it (" .. tostring(r.why) .. ")")
end

-- 5. no drop-in yet (the unit's own ExecStart): installed, and a rollback would remove the drop-in again
do
  local home, deps = scene({ dropin = false, statuses = { GOOD } })
  put(home .. "/.local/lib/wa-vault/first/wa_vault.py", "first vault")
  put(home .. "/.local/lib/wa-vault/first/page/index.html", "first page")
  local r = V.run(deps)
  ok(r.action == "rolled_back" and read(home .. "/.config/systemd/user/wa-vault.service.d/version.conf") == nil, "a rollback with no drop-in before leaves none")
end

-- 6. left alone: no unit; a vault that is not a hand-installed python file; a binary with no vault
do
  local _, d1, c1 = scene({ unit = false }); local r1 = V.run(d1)
  ok(r1.action == "none" and #c1 == 0, "no wa-vault.service: nothing touched")
  local _, d2, c2 = scene({ exec = "/usr/bin/docker run wa-vault", dropin = false }); local r2 = V.run(d2)
  ok(r2.action == "none" and #c2 == 0 and (r2.why or ""):find("left alone", 1, true), "a docker vault: left alone, said")
  local _, d3, c3 = scene({ embedded = { ["lua/core/x.lua"] = "--" } }); local r3 = V.run(d3)
  ok(r3.action == "none" and #c3 == 0, "a binary with no vault: nothing touched")
end

-- 7. the binary really carries the tree's vault (absent before rust/wa-host/build.rs embedded it)
do
  local tree = read("vault/wa_vault.py")
  ok(tree ~= nil and EMBEDDED and EMBEDDED["vault/wa_vault.py"] == tree, "EMBEDDED['vault/wa_vault.py'] is the tree's file")
end

sh("rm -rf " .. q(base))
if fail > 0 then print(("vault-install FAILED (%d of %d)"):format(fail, pass + fail)); os.exit(1) end
print(("vault-install ok (%d checks)"):format(pass))
