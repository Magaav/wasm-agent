-- THE ONE RESULT LINE OF AN UPDATE, SAID ONCE (C3, Fable 03/12).
--
-- An update ends on ONE line that says what happened, counted from the person's command to the node answering
-- on the new build:
--   "updated from v0.1.3 (81611d2a) to v0.1.4 (75077892) in 1:23, of which 0:40 waiting for a running turn"
--   "not updated: the new binary did not come up; put back v0.1.3 (81611d2a) after 0:52"
-- and it is said ONCE: on `wa update --follow` (or the `wa update` that follows inline) OR in the restarted chat
-- of the session that asked (/update) - whichever reaches it first - and nothing the second time.
--
-- WHERE EACH FACT IS (no Rust: everything here is a file Lua reads):
--   * start - THIS module's sidecar, <data>/update-asked/<id>.json, written by the asking command right after the
--     request exists, carrying the moment the command STARTED (before the backup and the request): the
--     sentinel's queued_at is later than the person's Enter by the backup's seconds;
--   * end, idle wait - the deploy's own result: <config>/sentinel/deploy-protocol/<id>/result.json, else the shared
--     <install>/deploy-result.json when its request_id is this id. healthy_epoch is the moment the new build
--     answered (scripts/lib/update-times.sh, written by upgrade.sh), at_epoch the moment the result was written;
--   * to - <install>/installed.txt;
--   * from - the pair the install kept: <install>/rollback/ (a tree install) or <install>/.prev/ (a release
--     install), believed only when its kept.txt says replaced_by = the commit installed.txt names now; else
--     the sidecar's own "from", read when the command started.
-- A request with no sidecar (an older build queued it) gets the line WITHOUT seconds: never a wrong number.
-- The words are lua/core/update_screen.lua's (M.result); this module only gathers.
local M = {}

local json = dofile("lua/vendor/json.lua")
local paths = dofile("lua/core/paths.lua")

local function trim(text) return (tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", "")) end
local function slashes(path) return (tostring(path or ""):gsub("\\", "/")) end
local function read(path)
  if not path or path == "" then return nil end
  local ok, text = pcall(host.read_file, path)
  if not ok or type(text) ~= "string" then return nil end
  return text
end
local function decode(path)
  local text = read(path)
  if not text then return nil end
  local ok, value = pcall(json.decode, text)
  if not ok or type(value) ~= "table" then return nil end
  return value
end
local function fields(text)
  local out = {}
  for line in tostring(text or ""):gmatch("[^\r\n]+") do
    local key, value = line:match("^([^=]+)=(.*)$")
    if key then out[trim(key)] = trim(value) end
  end
  return out
end
local function number(value)
  local n = tonumber(value)
  if n and n == n and n >= 0 then return math.floor(n) end
  return nil
end
local function same_commit(a, b)
  a, b = trim(a):gsub("^node%-", ""), trim(b):gsub("^node%-", "")
  if #a < 7 or #b < 7 then return false end
  local n = math.min(#a, #b)
  return a:sub(1, n) == b:sub(1, n)
end
-- "2026-12-03T13:44:41Z" -> epoch seconds (UTC), nil for anything else: deploy.sh's `at`, for a result an older
-- deploy.sh wrote without at_epoch.
local function iso_epoch(text)
  local y, mo, d, h, mi, s = tostring(text or ""):match("^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)Z$")
  if not y then return nil end
  y, mo, d = tonumber(y), tonumber(mo), tonumber(d)
  y = mo <= 2 and y - 1 or y
  local era = (y >= 0 and y or y - 399) // 400
  local yoe = y - era * 400
  local doy = (153 * (mo + (mo > 2 and -3 or 9)) + 2) // 5 + d - 1
  local doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
  local days = era * 146097 + doe - 719468
  return days * 86400 + tonumber(h) * 3600 + tonumber(mi) * 60 + tonumber(s)
end
local function now() return math.floor(tonumber(host.now and host.now() or os.time()) or 0) end

-- Every path, named once; `options` may point any of them at a fixture.
function M.paths(options)
  local o = options or {}
  local config = slashes(o.config or paths.config())
  local data = slashes(o.data or paths.data())
  local install = slashes(o.install or (function()
    local ok, module = pcall(dofile, "lua/core/update.lua")
    if ok and type(module) == "table" then return module.install_dir() end
    return slashes(paths.home()) .. "/.local/bin"
  end)())
  local sentinel = slashes(o.sentinel_dir or (config .. "/sentinel"))
  return {
    asked = slashes(o.asked or (data .. "/update-asked")),
    install = install,
    sentinel = sentinel,
    protocol = sentinel .. "/deploy-protocol",
    shared = install .. "/deploy-result.json",
    installed = install .. "/installed.txt",
  }
end

-- "…/requests/1800000000-abc.json" or "1800000000-abc" -> "1800000000-abc"; nil for anything else.
function M.id_of(request)
  local value = trim(request)
  local id = value:match("([^/\\]+)%.json$") or value
  if id == "" or not id:match("^[%w%-]+$") then return nil end
  return id
end

-- ---- pruning: the directory does not grow forever (Fable 03/12) -------------------------------------------------
-- A sidecar and its said-marker are evidence for a week, like the sentinel's settled records; then they go. Run by
-- record(), so the only writer is also the only pruner, with bounded work: at most PRUNE_SCAN entries are read and
-- PRUNE_MAX pairs removed per call. Age is the sidecar's started_at, else the marker's `at`; an entry that says
-- neither is left alone (never a guess).
M.KEEP_SECONDS = 7 * 86400
M.PRUNE_SCAN = 128
M.PRUNE_MAX = 32
function M.prune(options)
  local o = options or {}
  local p = o.paths or M.paths(o)
  if not host.list_dir or not host.remove_file then return 0 end
  local listing = host.list_dir(p.asked)
  if type(listing) == "string" then
    local ok, decoded = pcall(json.decode, listing)
    listing = ok and decoded or nil
  end
  local cutoff = (tonumber(o.now) or now()) - M.KEEP_SECONDS
  local scanned, removed, seen = 0, 0, {}
  for _, item in ipairs(type(listing) == "table" and (listing.entries or {}) or {}) do
    if scanned >= M.PRUNE_SCAN or removed >= M.PRUNE_MAX then break end
    local name = tostring(type(item) == "table" and item.name or item or "")
    local id = name:match("^([%w%-]+)%.json$") or name:match("^([%w%-]+)%.said$")
    if id and not seen[id] then
      seen[id] = true
      scanned = scanned + 1
      local asked = decode(p.asked .. "/" .. id .. ".json")
      local said = decode(p.asked .. "/" .. id .. ".said")
      local at = (asked and number(asked.started_at)) or (said and number(said.at))
      if at and at < cutoff then
        pcall(host.remove_file, p.asked .. "/" .. id .. ".json")
        pcall(host.remove_file, p.asked .. "/" .. id .. ".said")
        removed = removed + 1
      end
    end
  end
  return removed
end

-- ---- the sidecar: written by the asking command ----------------------------------------------------------------
-- `started_at` is the moment the command STARTED, which the caller took before anything else; `session` is the chat
-- session that asked (/update), "" for a shell's `wa update`.
function M.record(options)
  local o = options or {}
  local id = M.id_of(o.request)
  if not id or not host.write_file then return nil, "no request id" end
  local p = o.paths or M.paths(o)
  local body = {
    schema = 1, id = id, started_at = number(o.started_at), session = trim(o.session_id),
    from_commit = trim(o.from_commit), from_version = trim(o.from_version), surface = trim(o.surface),
  }
  local ok = host.write_file(p.asked .. "/" .. id .. ".json", json.encode(body))
  pcall(M.prune, { paths = p })
  return ok == true and (p.asked .. "/" .. id .. ".json") or nil
end

-- ---- the facts ----------------------------------------------------------------------------------------------
local function result_of(p, id)
  local own = decode(p.protocol .. "/" .. id .. "/result.json")
  if own then return own end
  local shared = decode(p.shared)
  if shared and trim(shared.request_id) == id then return shared end
  return nil
end

-- A release install names its release; a tree install's version is lua/core/build_identity.lua AT that commit, read
-- from the runtime tree's objects (update.lua M.version_at: no network).
local function version_of(p, record, commit)
  local release = trim(record and record.release)
  if release ~= "" then return (release:gsub("^v", "")) end
  local tree = trim((read(p.install .. "/runtime-worktree.txt") or ""):match("[^\r\n]+"))
  if tree ~= "" and commit ~= "" then
    local ok, updater = pcall(dofile, "lua/core/update.lua")
    if ok and type(updater) == "table" and updater.version_at then
      local got_ok, version = pcall(updater.version_at, tree, commit)
      if got_ok and version then return version end
    end
  end
  return nil
end

-- The pair the install kept, believed only when kept.txt names THIS install as the one that replaced it.
local function kept_from(p, installed_commit)
  for _, name in ipairs({ "rollback", ".prev" }) do
    local dir = p.install .. "/" .. name
    local kept = fields(read(dir .. "/kept.txt"))
    if kept.replaced_by and same_commit(kept.replaced_by, installed_commit) then
      local record = fields(read(dir .. "/installed.txt"))
      if trim(record.commit) ~= "" then return { commit = record.commit, record = record } end
    end
  end
  return nil
end

-- Everything the line needs, or { final = false } while the deploy has not written its result.
function M.facts(options)
  local o = options or {}
  local id = M.id_of(o.id or o.request)
  if not id then return { final = false, why = "no request id" } end
  local p = o.paths or M.paths(o)
  local result = result_of(p, id)
  if not result or trim(result.verdict) == "" and result.ok == nil then return { final = false, id = id, why = "no result yet" } end
  local asked = decode(p.asked .. "/" .. id .. ".json")
  local installed = fields(read(p.installed))
  local installed_commit = trim(installed.commit)
  local verdict = trim(result.verdict)
  if verdict == "" then verdict = result.ok == true and "installed" or "failed" end
  local out = { final = true, id = id, verdict = verdict, detail = trim(result.detail), sidecar = asked ~= nil }
  out.now_commit = installed_commit
  out.now_version = version_of(p, installed, installed_commit)
  local kept = kept_from(p, installed_commit)
  if verdict ~= "failed" and kept then
    out.from_commit, out.from_version = kept.commit, version_of(p, kept.record, kept.commit)
  elseif asked and trim(asked.from_commit) ~= "" then
    out.from_commit = trim(asked.from_commit)
    out.from_version = trim(asked.from_version) ~= "" and trim(asked.from_version) or nil
  end
  -- "from X to X" says nothing: a from that IS what runs now is dropped (a failure names it as what was put back)
  if verdict ~= "failed" and out.from_commit and same_commit(out.from_commit, installed_commit) then
    out.from_commit, out.from_version = nil, nil
  end
  -- did the swap happen? the idle wait is recorded only by upgrade.sh, and the installing phase only once it starts
  local swapped = number(result.idle_wait_s) ~= nil or number(result.healthy_epoch) ~= nil
  for _, phase in ipairs(type(result.phases) == "table" and result.phases or {}) do
    if type(phase) == "table" and phase.name == "installing" then swapped = true end
  end
  out.swapped = swapped
  -- seconds: from the command's start to the node answering (a failure: to the result). No sidecar, no number.
  local started = asked and number(asked.started_at) or nil
  local ended = (verdict ~= "failed" and number(result.healthy_epoch)) or number(result.at_epoch) or iso_epoch(result.at)
  if started and ended and ended >= started then
    out.seconds = ended - started
    local idle = number(result.idle_wait_s)
    if idle and idle > 0 and idle <= out.seconds then out.idle_seconds = idle end
  end
  return out
end

-- ---- said once ----------------------------------------------------------------------------------------------
local function said_path(p, id) return p.asked .. "/" .. id .. ".said" end

function M.said(options)
  local o = options or {}
  local id = M.id_of(o.id or o.request)
  if not id then return false end
  local p = o.paths or M.paths(o)
  return read(said_path(p, id)) ~= nil
end

-- The line, once: (line, facts) the first time a final result is asked for; (nil, why) when it was already said
-- ("said"), or there is no result yet ("not final"). `surface` is recorded in the marker.
function M.once(options)
  local o = options or {}
  local p = o.paths or M.paths(o)
  local id = M.id_of(o.id or o.request)
  if not id then return nil, "no request id" end
  if M.said({ id = id, paths = p }) then return nil, "said" end
  local facts = M.facts({ id = id, paths = p })
  if not facts.final then return nil, "not final" end
  local screen = dofile("lua/core/update_screen.lua")
  local line = screen.result(facts)
  if host.write_file then
    host.write_file(said_path(p, id), json.encode({ surface = trim(o.surface), at = now(), line = line }))
  end
  return line, facts
end

-- The requests a chat session asked for whose line is still owed, newest first (bounded: a day, 32 entries).
function M.owed(session_id, options)
  local o = options or {}
  local sid = trim(session_id)
  if sid == "" or not host.list_dir then return {} end
  -- only the sidecar directory is needed to know whether anything is owed: a chat start pays no more than one listing
  local p = o.paths or { asked = slashes(o.asked or (slashes(o.data or paths.data()) .. "/update-asked")) }
  local listing = host.list_dir(p.asked)
  if type(listing) == "string" then
    local ok, decoded = pcall(json.decode, listing)
    listing = ok and decoded or nil
  end
  local out, seen = {}, 0
  for _, item in ipairs(type(listing) == "table" and (listing.entries or {}) or {}) do
    local name = tostring(type(item) == "table" and item.name or item or "")
    local id = name:match("^([%w%-]+)%.json$")
    if id then
      seen = seen + 1
      if seen > 32 then break end
      local asked = decode(p.asked .. "/" .. name)
      local fresh = asked and number(asked.started_at) and (now() - number(asked.started_at)) < 86400
      if asked and trim(asked.session) == sid and fresh and not M.said({ id = id, paths = p }) then
        out[#out + 1] = { id = id, started_at = number(asked.started_at) }
      end
    end
  end
  table.sort(out, function(a, b) return (a.started_at or 0) > (b.started_at or 0) end)
  return out
end

-- The chat's surface: every owed line for this session that is final now, each said once.
function M.say_owed(session_id, options)
  local lines = {}
  for _, entry in ipairs(M.owed(session_id, options)) do
    local line = M.once({ id = entry.id, surface = "chat", paths = options and options.paths, data = options and options.data })
    if line then lines[#lines + 1] = line end
  end
  return lines
end

return M
