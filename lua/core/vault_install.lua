-- WA-VAULT SHIPS WITH WA (15/12, _queue/vault-ships-with-wa.md). The vault's code rides in the signed binary
-- (rust/wa-host/build.rs embeds vault/wa_vault.py and vault/page/*, read here as EMBEDDED['vault/...']), and the
-- update installs it: scripts/upgrade.sh runs this with the NEW binary right after its swap, while the node is
-- idle. Before this, every copy under ~/.local/lib/wa-vault/<dir> was put there by hand, and a vault fix that was
-- landed, released and updated stayed not live (session 3378fedb, 15/12).
--
-- What it touches, and only that: a new folder under ~/.local/lib/wa-vault/, the unit's drop-in version.conf,
-- and a restart of wa-vault.service. NEVER the vault's data or secrets (WA_VAULT_DATA, ~/.wasm-agent/secrets).
-- It acts only on the shape a hand install made - a user unit whose effective ExecStart is
-- '<python3> ~/.local/lib/wa-vault/<dir>/wa_vault.py'; any other vault (Docker, none) is left alone, said once.
-- PROVEN OR PUT BACK: after the restart the vault must answer /status within 10 s and every provider signed in
-- before must still be; otherwise the old version.conf goes back, the vault restarts on the old folder, and the
-- answer says why. The old folder is always kept: rollback is one line.
local M = {}
local json = dofile("lua/vendor/json.lua")

local function q(v) return "'" .. tostring(v):gsub("'", "'\\''") .. "'" end
local function read(path)
  local f = io.open(path, "rb"); if not f then return nil end
  local s = f:read("a"); f:close(); return s
end
local function write(path, data)
  local f, err = io.open(path, "wb"); if not f then return nil, err end
  f:write(data); f:close(); return true
end

-- The vault's files this binary carries, by their name under vault/ (sorted: the digest is order-free).
function M.files(embedded)
  local names = {}
  for name in pairs(embedded or {}) do
    if name:sub(1, 6) == "vault/" and name ~= "vault/Dockerfile" then names[#names + 1] = name:sub(7) end
  end
  table.sort(names)
  return names
end

-- One digest over (name, content) pairs; reader(rel) answers a file's bytes or nil.
function M.digest(names, reader, sha)
  local parts = {}
  for _, rel in ipairs(names) do
    local data = reader(rel)
    if data == nil then return nil end
    parts[#parts + 1] = rel .. "\0" .. sha(data)
  end
  return sha(table.concat(parts, "\n"))
end

-- The effective ExecStart: the drop-in's last ExecStart= wins over the unit's, as systemd reads them.
function M.current(unit_text, dropin_text)
  local found
  for _, text in ipairs({ unit_text or "", dropin_text or "" }) do
    for line in (text .. "\n"):gmatch("([^\n]*)\n") do
      local value = line:match("^ExecStart=(.*)$")
      if value then found = value end
    end
  end
  return found
end

-- The set a restart must keep: every configured+enabled provider, and every signed-in account.
function M.signed(status)
  local set = {}
  local providers = type(status) == "table" and type(status.providers) == "table" and status.providers or {}
  for name, p in pairs(providers) do
    if type(p) == "table" then
      if p.configured == true and p.enabled ~= false then set[name] = true end
      for _, a in ipairs(type(p.accounts) == "table" and p.accounts or {}) do
        if type(a) == "table" and a.signed_in == true then set[name .. "/" .. tostring(a.account)] = true end
      end
    end
  end
  return set
end

function M.run(deps)
  local home, sha, exec, embedded = deps.home, deps.sha, deps.exec, deps.embedded or {}
  local names = M.files(embedded)
  if not embedded["vault/wa_vault.py"] then
    return { action = "none", why = "this binary carries no vault (no vault/wa_vault.py in EMBEDDED)" }
  end
  local unit_path = home .. "/.config/systemd/user/wa-vault.service"
  local dropin_dir = home .. "/.config/systemd/user/wa-vault.service.d"
  local dropin_path = dropin_dir .. "/version.conf"
  local libroot = home .. "/.local/lib/wa-vault"
  local unit_text = read(unit_path)
  if not unit_text then return { action = "none", why = "no wa-vault.service on this node: no hand-installed vault to update" } end
  local dropin_text = read(dropin_path)
  local exec_start = M.current(unit_text, dropin_text)
  local python, script = tostring(exec_start or ""):match("^(%S*python3?)%s+(%S+)%s*$")
  local cur_dir = script and script:match("^(.*)/wa_vault%.py$")
  if not python or not cur_dir or cur_dir:sub(1, #libroot + 1) ~= libroot .. "/" then
    return { action = "none", why = "wa-vault.service does not run " .. libroot .. "/<dir>/wa_vault.py (" .. tostring(exec_start) .. "): left alone" }
  end
  local want = M.digest(names, function(rel) return embedded["vault/" .. rel] end, sha)
  local have = M.digest(names, function(rel) return read(cur_dir .. "/" .. rel) end, sha)
  if have == want then return { action = "current", dir = cur_dir, digest = want:sub(1, 12) } end

  local new_dir = libroot .. "/" .. want:sub(1, 12)
  if M.digest(names, function(rel) return read(new_dir .. "/" .. rel) end, sha) ~= want then
    for _, rel in ipairs(names) do
      local path = new_dir .. "/" .. rel
      exec("mkdir -p " .. q(path:match("^(.*)/[^/]+$")))
      local ok, err = write(path, embedded["vault/" .. rel])
      if not ok then return { action = "failed", why = "could not write " .. path .. ": " .. tostring(err), dir = cur_dir } end
    end
    if M.digest(names, function(rel) return read(new_dir .. "/" .. rel) end, sha) ~= want then
      return { action = "failed", why = new_dir .. " does not read back as this binary's vault; nothing switched", dir = cur_dir }
    end
  end

  local before = M.signed(deps.status())
  local function switch(text)
    exec("mkdir -p " .. q(dropin_dir))
    if text == nil then os.remove(dropin_path) else write(dropin_path, text) end
    exec(deps.systemctl .. " daemon-reload && " .. deps.systemctl .. " restart wa-vault.service")
  end
  switch("[Service]\nExecStart=\nExecStart=" .. python .. " " .. new_dir .. "/wa_vault.py\n")
  local after, lost
  for _ = 1, deps.tries or 20 do
    deps.sleep(500)
    local answer = deps.status()
    if type(answer) == "table" and type(answer.providers) == "table" then after = answer; break end
  end
  if after then
    local now = M.signed(after)
    for key in pairs(before) do if not now[key] then lost = key; break end end
  end
  if not after or lost then
    switch(dropin_text)
    return { action = "rolled_back", dir = cur_dir, tried = new_dir,
      why = not after and "the new vault did not answer /status within 10 s" or ("the new vault lost " .. lost) }
  end
  return { action = "installed", from = cur_dir, dir = new_dir, digest = want:sub(1, 12) }
end

-- The real node: upgrade.sh runs the NEW wa with WA_SCRIPT naming this file; one line, never a failed update.
function M.main()
  local port = host.getenv("WA_VAULT_PROXY_PORT") or "8810"
  local answer = M.run({
    home = host.getenv("HOME") or "", sha = host.sha256, embedded = EMBEDDED,
    exec = function(cmd) return host.exec(cmd, "", 60) end,
    systemctl = "systemctl --user",
    sleep = function(ms) host.sleep(ms) end,
    status = function()
      local ok, out = pcall(host.exec, "curl -s -m 2 http://127.0.0.1:" .. port .. "/status", "", 10)
      local okj, value = pcall(json.decode, ok and out or "")
      return okj and value or nil
    end,
  })
  print("vault: " .. answer.action .. ": " .. (answer.why or ((answer.from and (answer.from .. " -> ") or "") .. tostring(answer.dir))))
  return answer
end

return M
