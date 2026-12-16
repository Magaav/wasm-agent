-- WA-VAULT SHIPS WITH WA (15/12, _queue/vault-ships-with-wa.md). The vault's code rides in the signed binary
-- (rust/wa-host/build.rs: VAULT_FILES, a table of its own that no installed Lua tree overlays), and the update
-- installs it: scripts/upgrade.sh runs this with the NEW binary right after its swap, while the node is idle.
-- Before this, every copy under ~/.local/lib/wa-vault/<dir> was put there by hand, and a vault fix that was
-- landed, released and updated stayed not live (session 3378fedb, 15/12).
--
-- What it touches, and only that: a new folder under ~/.local/lib/wa-vault/, the unit's drop-in version.conf,
-- and a restart of wa-vault.service. NEVER the vault's data or secrets (WA_VAULT_DATA, ~/.wasm-agent/secrets).
-- It acts only on the shape a hand install made - a user unit whose effective ExecStart is
-- '<python3> [flags] ~/.local/lib/wa-vault/<dir>/wa_vault.py'; any other vault (Docker, none) is left alone.
-- THE SECURITY READ (15/12) shaped the rest:
--   * the folder is built in a fresh mktemp dir, read back, made read-only, then moved to its name; an existing
--     folder of that name is used only when it holds exactly the vault's files, all regular (no symlink, no
--     extra file a python import could pick up), else it is moved aside, never trusted and never deleted;
--   * python runs isolated (-I: no script-dir or environment imports) and unbuffered without bytecode (-u -B,
--     which -I would otherwise drop from the unit's PYTHON* variables);
--   * PROVEN OR PUT BACK: the vault must have answered before (else: left alone), answer /status within 10 s
--     after, and keep every provider and account signed in before; otherwise the old version.conf goes back,
--     the vault restarts on the old folder, and the answer says whether it answers again. Every write and every
--     systemctl call is checked. The old folder is always kept: rollback is one line.
local M = {}
local json = dofile("lua/vendor/json.lua")
local exec_stdout = dofile("lua/core/exec_stdout.lua")

local function q(v) return "'" .. tostring(v):gsub("'", "'\\''") .. "'" end
local function read(path)
  local f = io.open(path, "rb"); if not f then return nil end
  local s = f:read("a"); f:close(); return s
end
local function write(path, data)
  local f, err = io.open(path, "wb"); if not f then return nil, err end
  local ok, werr = f:write(data); f:close()
  if not ok then return nil, werr end
  return true
end

-- The vault's files this binary carries, by their name under vault/ (sorted: the digest is order-free).
function M.files(carried)
  local names = {}
  for name in pairs(carried or {}) do
    local rel = name:match("^vault/(.+)$")
    if rel and rel ~= "Dockerfile" and not rel:find("%.%.") and not rel:find("^/") then names[#names + 1] = rel end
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

-- '<python> [-flags...] <script>' -> python, script; anything else -> nil.
function M.parse_exec(value)
  local words = {}
  for w in tostring(value or ""):gmatch("%S+") do words[#words + 1] = w end
  if #words < 2 or not words[1]:match("python3?$") then return nil end
  for i = 2, #words - 1 do if words[i]:sub(1, 1) ~= "-" then return nil end end
  return words[1], words[#words]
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

local function answers(s) return type(s) == "table" and type(s.providers) == "table" end

function M.run(deps)
  local home, sha, carried = tostring(deps.home or ""), deps.sha, deps.carried or {}
  -- deps.exec(cmd) -> exit code, stdout: every call is checked.
  local function sh(cmd)
    local rc, out = deps.exec(cmd)
    return tonumber(rc) or 1, tostring(out or "")
  end
  local names = M.files(carried)
  if not carried["vault/wa_vault.py"] then
    return { action = "none", why = "this binary carries no vault (no vault/wa_vault.py in VAULT_FILES)" }
  end
  if home == "" or home:find("[%s'\"\\]") then
    return { action = "none", why = "HOME is empty or holds whitespace or quotes: left alone" }
  end
  local unit_path = home .. "/.config/systemd/user/wa-vault.service"
  local dropin_dir = home .. "/.config/systemd/user/wa-vault.service.d"
  local dropin_path = dropin_dir .. "/version.conf"
  local libroot = home .. "/.local/lib/wa-vault"
  local unit_text = read(unit_path)
  if not unit_text then return { action = "none", why = "no wa-vault.service on this node: no hand-installed vault to update" } end
  local dropin_text = read(dropin_path)
  local exec_start = M.current(unit_text, dropin_text)
  local python, script = M.parse_exec(exec_start)
  local cur_dir = script and script:match("^(.*)/wa_vault%.py$")
  if not python or not cur_dir or cur_dir:sub(1, #libroot + 1) ~= libroot .. "/" or cur_dir:find("%.%.") then
    return { action = "none", why = "wa-vault.service does not run " .. libroot .. "/<dir>/wa_vault.py (" .. tostring(exec_start) .. "): left alone" }
  end
  local want = M.digest(names, function(rel) return carried["vault/" .. rel] end, sha)
  local have = M.digest(names, function(rel) return read(cur_dir .. "/" .. rel) end, sha)
  if have == want then return { action = "current", dir = cur_dir, digest = want:sub(1, 12) } end

  local before_status = deps.status()
  if not answers(before_status) then
    return { action = "none", dir = cur_dir, why = "the running vault does not answer /status, so a switch could not be proven: left alone" }
  end
  local before = M.signed(before_status)

  -- EXACTLY the vault's files, all regular: '<type> <path>' per entry, symlinks never followed.
  local function exact(dir)
    local rc, out = sh("find -P " .. q(dir) .. " -mindepth 1 -printf '%y %P\\n' 2>/dev/null")
    if rc ~= 0 then return false end
    local want_files, want_dirs, seen = {}, {}, 0
    for _, rel in ipairs(names) do
      want_files[rel] = true
      local parent = rel:match("^(.*)/[^/]+$")
      while parent do want_dirs[parent] = true; parent = parent:match("^(.*)/[^/]+$") end
    end
    for line in (out .. "\n"):gmatch("([^\n]*)\n") do
      if line ~= "" then
        local kind, rel = line:match("^(%S) (.+)$")
        if kind == "f" and want_files[rel] then seen = seen + 1
        elseif not (kind == "d" and want_dirs[rel]) then return false end
      end
    end
    return seen == #names and M.digest(names, function(rel) return read(dir .. "/" .. rel) end, sha) == want
  end

  local new_dir = libroot .. "/" .. want:sub(1, 12)
  if not exact(new_dir) then
    local rc, stage = sh("mkdir -p " .. q(libroot) .. " && mktemp -d " .. q(libroot .. "/.stage-XXXXXX"))
    stage = stage:match("([^\n]+)%s*$")
    if rc ~= 0 or not stage or stage:sub(1, #libroot + 1) ~= libroot .. "/" then
      return { action = "failed", dir = cur_dir, why = "could not make a staging folder under " .. libroot }
    end
    for _, rel in ipairs(names) do
      local path = stage .. "/" .. rel
      local parent = path:match("^(.*)/[^/]+$")
      local ok, err
      if sh("mkdir -p " .. q(parent)) == 0 then ok, err = write(path, carried["vault/" .. rel]) else err = "mkdir failed" end
      if not ok then sh("rm -rf " .. q(stage)); return { action = "failed", dir = cur_dir, why = "could not write " .. path .. ": " .. tostring(err) } end
    end
    if not exact(stage) or sh("chmod -R a-w " .. q(stage)) ~= 0 then
      sh("chmod -R u+w " .. q(stage) .. "; rm -rf " .. q(stage))
      return { action = "failed", dir = cur_dir, why = "the staged vault does not read back as this binary's; nothing switched" }
    end
    local aside = ""
    if sh("test -e " .. q(new_dir) .. " -o -L " .. q(new_dir)) == 0 then
      aside = new_dir .. ".aside-" .. tostring(os.time())
      if sh("mv -T " .. q(new_dir) .. " " .. q(aside)) ~= 0 then
        sh("chmod -R u+w " .. q(stage) .. "; rm -rf " .. q(stage))
        return { action = "failed", dir = cur_dir, why = new_dir .. " exists, is not this vault, and could not be moved aside" }
      end
    end
    if sh("mv -T " .. q(stage) .. " " .. q(new_dir)) ~= 0 or not exact(new_dir) then
      return { action = "failed", dir = cur_dir, why = "could not move the staged vault to " .. new_dir }
    end
  end

  local function switch(text)
    if sh("mkdir -p " .. q(dropin_dir)) ~= 0 then return false, "could not make " .. dropin_dir end
    if text == nil then
      os.remove(dropin_path)
      if read(dropin_path) ~= nil then return false, "could not remove " .. dropin_path end
    else
      local ok, err = write(dropin_path, text)
      if not ok or read(dropin_path) ~= text then return false, "could not write " .. dropin_path .. ": " .. tostring(err) end
    end
    local rc, out = sh("timeout 30 " .. deps.systemctl .. " daemon-reload && timeout 30 " .. deps.systemctl .. " restart wa-vault.service")
    if rc ~= 0 then return false, "systemctl failed (" .. tostring(rc) .. "): " .. out:sub(1, 200) end
    return true
  end
  local function await_status()
    for _ = 1, deps.tries or 20 do
      deps.sleep(500)
      local s = deps.status()
      if answers(s) then return s end
    end
  end
  local function back(why)
    local ok, err = switch(dropin_text)
    local again = ok and await_status() or nil
    return { action = ok and "rolled_back" or "rollback_failed", dir = cur_dir, tried = new_dir,
      why = why .. (ok and (again and "; the old vault answers again" or "; the old vault does NOT answer") or ("; " .. tostring(err))) }
  end
  local ok, err = switch("[Service]\nExecStart=\nExecStart=" .. python .. " -I -u -B " .. new_dir .. "/wa_vault.py\n")
  if not ok then return back("the switch failed: " .. tostring(err)) end
  local after = await_status()
  if not after then return back("the new vault did not answer /status within 10 s") end
  local now = M.signed(after)
  for key in pairs(before) do
    if not now[key] then return back("the new vault lost " .. key) end
  end
  return { action = "installed", from = cur_dir, dir = new_dir, digest = want:sub(1, 12) }
end

-- The real node: upgrade.sh runs the NEW wa with WA_SCRIPT naming a one-line caller; one line, never a failed update.
function M.main()
  local port = host.getenv("WA_VAULT_PROXY_PORT") or ""
  if not port:match("^%d+$") then port = "8810" end
  local answer = M.run({
    home = host.getenv("HOME") or "", sha = host.sha256, carried = VAULT_FILES,
    exec = function(cmd)
      local okr, raw = pcall(host.exec, cmd, "", 70)
      local okj, r = pcall(json.decode, okr and raw or "")
      if not okj or type(r) ~= "table" then return 1, "" end
      return tonumber(r.code) or 1, exec_stdout.full(r, "vault install") or ""
    end,
    systemctl = "systemctl --user",
    sleep = function(ms) host.sleep(ms) end,
    status = function()
      local okr, raw = pcall(host.exec, "curl -s -m 2 http://127.0.0.1:" .. port .. "/status", "", 10)
      local okj, r = pcall(json.decode, okr and raw or "")
      if not okj or type(r) ~= "table" or tonumber(r.code) ~= 0 then return nil end
      local okv, value = pcall(json.decode, exec_stdout.full(r, "vault /status") or "")
      return okv and value or nil
    end,
  })
  print("vault: " .. answer.action .. ": " .. (answer.why or ((answer.from and (answer.from .. " -> ") or "") .. tostring(answer.dir))))
  return answer
end

return M
