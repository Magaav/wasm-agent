-- `wa factory`: the five lanes that take a change from a branch to every node, read in ONE call
-- (mission five-lanes, step 0; Victor 30/11).
--
--   ship     a branch onto main           target: under 4 min enqueue -> main, 10 an hour, no noise refusals
--   deploy   main onto one node           target: under 60 s, no running turn interrupted
--   release  a proven commit to the channel `wa update` reads   target: under 10 min cut -> published
--   update   a node to the latest release target: under 30 s, swaps back by itself on error
--   install  a fresh home to a first prompt target: under 60 s
--
-- `wa factory status` answers one screen: per lane, its number against its target, what is running now and
-- what is stuck and since when. It only READS: the landing queue's own records (scripts/landing-queue.mjs
-- status/history, the queue's sqlite store) and the release journals `wa land`/`wa release cut` write under
-- <data>/land. A lane with no record says so ("not measured") instead of inventing a number.
local M = {}

local json = dofile("lua/vendor/json.lua")

M.TARGETS = {
  ship = { minutes = 4, per_hour = 10 },
  deploy = { seconds = 60 },
  release = { minutes = 10 },
  update = { seconds = 30 },
  install = { seconds = 60 },
}
-- A ship attempt that holds the queue longer than this is reported as STUCK (the queue's own lease is 1800 s).
M.STUCK_AFTER_S = 30 * 60
M.WINDOW_S = 24 * 3600

local function trim(value) return (tostring(value or ""):gsub("^%s+", ""):gsub("%s+$", "")) end
local function quote(value) return "'" .. tostring(value or ""):gsub("'", "'\\''") .. "'" end

-- Seams: a test replaces these, production uses the host.
M.now = function() return os.time() end
M.run = function(command, cwd)
  local ok, answer = pcall(json.decode, host.exec(command, cwd or "", 60))
  if not ok or type(answer) ~= "table" then return { code = 1, stdout = "", stderr = "no answer" } end
  return answer
end
M.read = function(path) return host.read_file and host.read_file(path) end
M.list = function(dir)
  local ok, value = pcall(function() return host.list_dir(dir) end)
  if not ok then return {} end
  if type(value) == "string" then
    local decoded_ok, decoded = pcall(json.decode, value)
    value = decoded_ok and decoded or {}
  end
  local names = {}
  if type(value) == "table" and type(value.entries) == "table" then value = value.entries end
  for _, entry in ipairs(type(value) == "table" and value or {}) do
    names[#names + 1] = type(entry) == "table" and (entry.name or entry[1]) or entry
  end
  return names
end

-- The checkout the queue lands on: WA_FACTORY_REPO, else the landing machine's own answer.
function M.repo()
  local explicit = trim(host.getenv and host.getenv("WA_FACTORY_REPO") or "")
  if explicit ~= "" then return explicit end
  local ok, land = pcall(dofile, "lua/core/land.lua")
  if ok and type(land) == "table" and land.repo then return land.repo() end
  return nil
end

function M.data_dir()
  local ok, paths = pcall(dofile, "lua/core/paths.lua")
  if ok and paths and paths.data then return paths.data() end
  return (host.getenv("HOME") or "") .. "/.wasm-agent"
end

-- The queue's answer goes through a FILE: host.exec keeps a bounded view of stdout (24 KB), and a day of queue
-- history is several times that.
local function queue_json(repo, args)
  local out = M.data_dir() .. "/tmp/factory-" .. tostring(host.getenv("USER") or "") .. "-" .. tostring(M.now()) .. ".json"
  M.run("mkdir -p " .. quote(M.data_dir() .. "/tmp"), repo)
  local answer = M.run("node scripts/landing-queue.mjs " .. args .. " --json --repo " .. quote(repo) .. " > " .. quote(out), repo)
  local text = M.read(out) or ""
  M.run("rm -f " .. quote(out), repo)
  if tonumber(answer.code) ~= 0 then return nil, trim(answer.stderr ~= "" and answer.stderr or text):sub(1, 200) end
  local ok, value = pcall(json.decode, text)
  if not ok then return nil, "the queue answered no JSON" end
  return value
end

local function median(list)
  if #list == 0 then return nil end
  table.sort(list)
  local mid = math.floor((#list + 1) / 2)
  if #list % 2 == 1 then return list[mid] end
  return (list[mid] + list[mid + 1]) / 2
end

-- The failing check a refusal names, short: "checks_failed: ... on the merged tree: esc-stops-pty (...)".
local function refusal_reason(detail)
  detail = tostring(detail or "")
  local names = detail:match("on the merged tree: ([^(;]+)")
  if names then return "checks: " .. trim(names) end
  return trim(detail:match("^([^:]+)") or detail):sub(1, 60)
end

-- SHIP, from the queue's history: every attempt (one queue id) that was granted in the window, its time from
-- grant to verdict, and how it ended.
function M.ship(history, status, now)
  local attempts = {}
  for _, row in ipairs(history or {}) do
    local id = row.queue_id
    if id then
      local a = attempts[id] or { id = id, branch = row.branch }
      if row.action == "enqueued" then a.enqueued = row.at end
      if row.action == "granted" then a.granted = row.at end
      -- Where the attempt's seconds went (scripts/landing-queue.mjs logs one 'phases' row per outcome).
      if row.action == "phases" then
        local ok, p = pcall(json.decode, row.detail or "")
        if ok and type(p) == "table" then a.phases = p end
      end
      if row.action == "landed" or row.action == "refused" or row.action == "abandoned" then
        a.ended, a.verdict, a.detail = row.at, row.action, row.detail
      end
      attempts[id] = a
    end
  end
  local since = now - M.WINDOW_S
  local out = { attempts = 0, landed = 0, refused = 0, abandoned = 0, minutes = {}, reasons = {} }
  local last_landed, last_refused
  for _, a in pairs(attempts) do
    local start = a.enqueued or a.granted
    if start and start >= since and a.verdict then
      out.attempts = out.attempts + 1
      out[a.verdict] = (out[a.verdict] or 0) + 1
      out.minutes[#out.minutes + 1] = (a.ended - start) / 60
      if a.verdict == "refused" then
        local why = refusal_reason(a.detail)
        out.reasons[why] = (out.reasons[why] or 0) + 1
        if not last_refused or a.ended > last_refused.ended then last_refused = a end
      end
      if a.verdict == "landed" and (not last_landed or a.ended > last_landed.ended) then last_landed = a end
      if a.verdict == "landed" and a.phases then
        for name, s in pairs(a.phases) do
          out.phase_samples = out.phase_samples or {}
          out.phase_samples[name] = out.phase_samples[name] or {}
          table.insert(out.phase_samples[name], tonumber(s) or 0)
        end
      end
    end
  end
  local first, last = nil, nil
  for _, a in pairs(attempts) do
    local start = a.enqueued or a.granted
    if start and start >= since and a.verdict then
      first = math.min(first or start, start)
      last = math.max(last or a.ended, a.ended)
    end
  end
  local hours = (first and last and last > first) and (last - first) / 3600 or nil
  out.per_hour = hours and hours > 0 and out.landed / hours or nil
  out.median_minutes = median(out.minutes)
  -- The median seconds of each phase over the landed attempts that recorded one.
  if out.phase_samples then
    out.phases = {}
    for name, samples in pairs(out.phase_samples) do out.phases[name] = median(samples) end
    out.phase_samples = nil
  end
  out.last_landed = last_landed and { branch = last_landed.branch, at = last_landed.ended, id = last_landed.id } or nil
  out.last_refused = last_refused and { branch = last_refused.branch, at = last_refused.ended, id = last_refused.id,
    why = refusal_reason(last_refused.detail) } or nil
  local holder = status and status.holder
  if type(holder) == "table" then
    local since_at = tonumber(holder.granted_at or holder.since or holder.at)
    out.running = { branch = holder.branch, id = holder.id or holder.queue_id, since = since_at }
    if since_at and now - since_at > M.STUCK_AFTER_S then out.stuck = out.running end
  end
  out.waiting = type(status and status.waiting) == "table" and #status.waiting or 0
  -- (The per-landing publish line left the ship lane on 30/11: a ship publishes nothing. The release lane's
  -- artifacts are their own line - M.artifacts.)
  out.minutes = nil
  return out
end

-- RELEASE and DEPLOY, from the newest release journal under <data>/land.
function M.release(data, now)
  local dir = data .. "/land"
  local newest
  for _, name in ipairs(M.list(dir)) do
    if tostring(name):match("^release%-") and (not newest or name > newest) then newest = name end
  end
  if not newest then return { measured = false }, { measured = false } end
  local ok, journal = pcall(json.decode, M.read(dir .. "/" .. newest .. "/journal.json") or "")
  if not ok or type(journal) ~= "table" then return { measured = false, run = newest }, { measured = false } end
  local gate_s = 0
  for _, check in ipairs(type(journal.gate) == "table" and journal.gate or {}) do gate_s = gate_s + (tonumber(check.seconds) or 0) end
  local release = { measured = true, run = newest, at = tonumber(journal.created_at), gate_s = gate_s,
    commit = tostring(journal.base or ""):sub(1, 12), finished = journal.finished_at or journal.done_at }
  local deploy = { measured = false }
  for _, entry in ipairs(type(journal.deploy) == "table" and journal.deploy or {}) do
    local seconds = tonumber(entry.seconds)
    if seconds and (not deploy.seconds or (tonumber(entry.started_at) or 0) > (deploy.at or 0)) then
      deploy = { measured = true, seconds = seconds, node = entry.node, at = tonumber(entry.started_at), state = entry.state }
    end
  end
  return release, deploy
end

-- UPDATE and INSTALL, from the newest rows measure/update-install.sh recorded (wa factory measure): a fresh
-- install, the installer's own --update, and the update verb - which can refuse where the installer would not.
-- THE RELEASE LANE'S ARTIFACTS (scripts/factory-artifact.sh rows): the newest built or covered commit, the newest
-- request still waiting, the newest failure. A ship publishes nothing since 30/11; this is where binaries come from.
-- Where this node's install record is: WA_INSTALL_DIR, else ~/.local/bin (the live install). Read only.
function M.install_dir()
  local dir = os.getenv("WA_INSTALL_DIR")
  if dir and dir ~= "" then return dir end
  return (os.getenv("HOME") or ".") .. "/.local/bin"
end

function M.artifacts(text)
  local out = {}
  local state = {}
  for line in tostring(text or ""):gmatch("[^\n]+") do
    local at, kind, sha, detail = line:match("^(%d+)\t(%a+)\t(%x+)\t?(.*)$")
    if at then
      at = tonumber(at)
      -- A PUBLISHED NODE NOBODY CAN INSTALL BY DOWNLOAD IS NOT PUBLISHED (Fable 30/11): only a row that says
      -- "installable by download: yes" counts; any other built/covered row is the newest uninstallable one.
      if (kind == "built" or kind == "covered") and detail:find("installable by download: yes", 1, true) then
        out.published = { sha = sha, at = at, detail = detail }; state[sha] = "done"
      elseif kind == "built" or kind == "covered" then
        out.uninstallable = { sha = sha, at = at, why = detail:match("installable by download: no %((.-)%); code %x+$") or detail:match("installable by download: no %((.-)%)$") or "the row says nothing about installability" }
        state[sha] = "uninstallable"
      elseif kind == "requested" then if state[sha] ~= "done" then state[sha] = "waiting"; out.waiting = { sha = sha, at = at } end
      elseif kind == "failed" then out.failed = { sha = sha, at = at, detail = detail }; state[sha] = "failed"
      elseif kind == "skipped" then state[sha] = "skipped"
      -- THE ARTIFACT ROW'S DEPLOYS (Fable 30/11, option D): scripts/deploy-proven-trigger.sh writes one row per node:
      -- "<node>: running in <s>s (artifact row -> running)" or "<node>: failed <why>". The newest ten are kept.
      elseif kind == "deploy" then
        local node, rest = detail:match("^([^:]+): (.*)$")
        local seconds = rest and tonumber(rest:match("^running in (%d+)s"))
        -- A covered sha swapped nothing: it is not a deploy, so it stays out of the last ten.
        if not (rest and rest:find("^covered")) then
          out.deploys = out.deploys or {}
          out.deploys[#out.deploys + 1] = { sha = sha, at = at, node = node or "?", ok = seconds ~= nil, seconds = seconds,
            waiting = rest and rest:find("^waiting for idle") ~= nil or nil,
            why = seconds and nil or ((rest or detail):gsub("^failed ", "")) }
          if #out.deploys > 10 then table.remove(out.deploys, 1) end
        end
      end
    end
  end
  if out.waiting and state[out.waiting.sha] ~= "waiting" then out.waiting = nil end
  return out
end

-- THE LIVE STORE'S LONGEST WRITE HOLD in the last 24 h, from scripts/store-lock-watch.sh's rows (wa-always-opens,
-- 30/11): <start> <held ms> <pid> held|holding <command> ... . Victor's "wa will not open" was a hold of ~70 s.
function M.store_locks(text, now)
  local best
  for line in tostring(text or ""):gmatch("[^\n]+") do
    local at, ms, pid, _, cmd = line:match("^(%d+)\t(%d+)\t(%d+)\t(%a+)\t([^\t]*)")
    at, ms = tonumber(at), tonumber(ms)
    if at and ms and now - at <= 86400 and (not best or ms > best.ms) then
      best = { ms = ms, at = at, pid = tonumber(pid), cmd = cmd }
    end
  end
  return best
end

function M.measured(text)
  local rows = {}
  for line in tostring(text or ""):gmatch("[^\n]+") do
    local at, name, seconds, code = line:match("^(%d+)\t([%w-]+)\t([%d.]+)\t(%-?%d+)")
    if at then rows[name] = { at = tonumber(at), seconds = tonumber(seconds), code = tonumber(code) } end
  end
  local update = { measured = false }
  if rows["update-installer-1"] then
    update = { measured = true, seconds = rows["update-installer-1"].seconds, code = rows["update-installer-1"].code,
      at = rows["update-installer-1"].at, verb = rows["update"] }
  end
  local install = { measured = false }
  if rows.install then install = { measured = true, seconds = rows.install.seconds, code = rows.install.code, at = rows.install.at } end
  return update, install
end

function M.items(text, now)
  local out = { flaky = {}, ["main-red"] = {}, ["suite-budget"] = 0 }
  for line in tostring(text or ""):gmatch("[^\n]+") do
    local at, kind, name = line:match("^(%d+)\t([%w-]+)\t([^\t]*)")
    if at and now - tonumber(at) <= M.WINDOW_S then
      if kind == "suite-budget" then out["suite-budget"] = out["suite-budget"] + 1
      elseif out[kind] then out[kind][name] = (out[kind][name] or 0) + 1 end
    end
  end
  return out
end

function M.collect(opts)
  opts = opts or {}
  local now = M.now()
  local repo = opts.repo or M.repo()
  local report = { at = now, repo = repo, lanes = {} }
  if repo then
    local status, why = queue_json(repo, "status")
    local history, why2 = queue_json(repo, "history --limit 2000")
    if history then report.lanes.ship = M.ship(history, status, now)
    else report.lanes.ship = { error = why2 or why } end
  else
    report.lanes.ship = { error = "no checkout: set WA_FACTORY_REPO to the checkout the landing queue lands on" }
  end
  report.lanes.release, report.lanes.deploy = M.release(opts.data or M.data_dir(), now)
  -- The factory's own items (<repo>/.git/wa-factory/items.tsv, written by scripts/ship-check.sh and fast.sh): what a
  -- ship did NOT charge to a branch - flaky rows, rows already red on main, the suite past its budget.
  if repo then report.lanes.update, report.lanes.install = M.measured(M.read(repo .. "/.git/wa-factory/measure.tsv") or "") end
  if repo then
    report.artifacts = M.artifacts(M.read(repo .. "/.git/wa-factory/artifacts.tsv") or "")
    local p = report.artifacts.published
    if p then
      local r = M.run("git -C '" .. repo .. "' rev-list --count " .. p.sha .. "..origin/main")
      p.behind = r and r.code == 0 and tonumber((r.stdout or ""):match("%d+")) or nil
      -- THIS NODE IS ASK (Fable 30/11): it is never sent a request; status says how far the newest proven build is ahead
      -- of what it runs, read only from installed.txt and git.
      local installed = (M.read(M.install_dir() .. "/installed.txt") or ""):match("commit=(%x+)")
      if installed and #installed == 40 then
        report.installed = { sha = installed }
        if installed ~= p.sha then
          local a = M.run("git -C '" .. repo .. "' rev-list --count " .. installed .. ".." .. p.sha)
          report.installed.behind = a and a.code == 0 and tonumber((a.stdout or ""):match("%d+")) or nil
        else report.installed.behind = 0 end
      end
    end
  end
  if repo then
    local text = M.read(repo .. "/.git/wa-factory/store-locks.tsv")
    report.store = { watched = text ~= nil, longest = M.store_locks(text or "", now) }
  end
  if repo then report.items = M.items(M.read(repo .. "/.git/wa-factory/items.tsv") or "", now) end
  -- The last thing health said (scripts/factory-health.sh writes one line per step).
  if repo then
    local last
    for line in tostring(M.read(repo .. "/.git/wa-factory/health.log") or ""):gmatch("[^\n]+") do
      if line:find(" factory%-health: ") then last = line end
    end
    report.health = last
    report.stuck = M.health_stuck(repo, now)
    report.green = M.health_green(repo, now)
  end
  -- Update and install keep no timing record yet (five-lanes step 2 measures them).
  report.lanes.update = report.lanes.update or { measured = false }
  report.lanes.install = report.lanes.install or { measured = false }
  return report
end

-- ---------------------------------------------------------------- the one screen
local function brt(at)
  if not at then return "-" end
  return os.date("!%d/%m %H:%M", math.floor(at) - 3 * 3600)
end
local function ago(now, at)
  if not at then return "" end
  local s = now - at
  if s < 3600 then return math.floor(s / 60) .. " min ago" end
  if s < 48 * 3600 then return string.format("%.1f h ago", s / 3600) end
  return math.floor(s / 86400) .. " d ago"
end
local function fmt(n, digits) if not n then return "-" end return string.format("%." .. (digits or 1) .. "f", n) end

function M.render(report)
  local now, L, t = report.at, report.lanes, M.TARGETS
  local out = { "wa factory status  " .. brt(now) .. " BRT" }
  -- STUCK LEADS THE SCREEN (Fable 30/11): main red or a verdict nobody can reach stops release, update and install,
  -- and nothing else is worked until it clears - so it is the first line, not a word in the health line.
  if report.stuck then out[#out + 1] = "STUCK    " .. tostring(report.stuck):sub(1, 140) end
  local ship = L.ship or {}
  if ship.error then
    out[#out + 1] = "ship     unreadable: " .. ship.error
  else
    out[#out + 1] = string.format("ship     %s landed/h (target %d)  median %s min/attempt (target %d)  24h: %d attempts, %d landed, %d refused",
      fmt(ship.per_hour), t.ship.per_hour, fmt(ship.median_minutes), t.ship.minutes, ship.attempts or 0, ship.landed or 0, ship.refused or 0)
    local reasons = {}
    for why, n in pairs(ship.reasons or {}) do reasons[#reasons + 1] = { why = why, n = n } end
    table.sort(reasons, function(a, b) return a.n > b.n end)
    if #reasons > 0 then
      local parts = {}
      for i = 1, math.min(3, #reasons) do parts[#parts + 1] = reasons[i].n .. "x " .. reasons[i].why:sub(1, 50) end
      out[#out + 1] = "         refusals: " .. table.concat(parts, "; ")
    end
    if ship.phases then
      local order, parts = { "merge", "checks", "deploy_gate", "push", "rest" }, {}
      local seen = {}
      for _, name in ipairs(order) do
        if ship.phases[name] then parts[#parts + 1] = name .. " " .. math.floor(ship.phases[name] + 0.5) .. "s"; seen[name] = true end
      end
      for name, s in pairs(ship.phases) do if not seen[name] then parts[#parts + 1] = name .. " " .. math.floor(s + 0.5) .. "s" end end
      out[#out + 1] = "         median landed attempt: " .. table.concat(parts, ", ") .. " (the publish runs beside the train)"
    end
    local now_line = ship.running and ("running #" .. tostring(ship.running.id) .. " " .. tostring(ship.running.branch)
      .. " since " .. brt(ship.running.since)) or "queue free"
    out[#out + 1] = "         now: " .. now_line .. ", " .. tostring(ship.waiting or 0) .. " waiting"
      .. (ship.last_landed and ("; last landed #" .. ship.last_landed.id .. " " .. tostring(ship.last_landed.branch) .. " " .. ago(now, ship.last_landed.at)) or "")
    if ship.stuck then out[#out + 1] = "         STUCK: #" .. tostring(ship.stuck.id) .. " holds the queue since " .. brt(ship.stuck.since) end
  end
  local items = report.items
  if items then
    local function list(set)
      local parts = {}
      for name, n in pairs(set) do parts[#parts + 1] = name .. (n > 1 and (" x" .. n) or "") end
      table.sort(parts)
      return #parts > 0 and table.concat(parts, ", ") or "none"
    end
    out[#out + 1] = "         not charged (24h): flaky " .. list(items.flaky) .. "; main-red " .. list(items["main-red"])
      .. "; suite past budget " .. tostring(items["suite-budget"]) .. "x"
  end
  -- The live store rides on the health line (one screen, at most 12 lines): its longest write hold in 24 h.
  local store = ""
  if report.store then
    local s = report.store.longest
    -- the verb, not the path: "idle-reads", "serve"
    local verb = s and (s.cmd:match("wa%S*%s+.-%-%-db%s+%S+%s+(%S+)") or s.cmd:match("wa%S*%s+(%S+)") or s.cmd:sub(1, 30))
    store = " | " .. (not report.store.watched and "live store not watched"
      or not s and "live store: no write held 1 s+ in 24 h"
      or string.format("live store longest write 24 h: %d ms (%s, pid %d)", s.ms, tostring(verb), s.pid))
  end
  out[#out + 1] = "health   " .. (report.stuck and ("STUCK: " .. report.stuck):sub(1, 120)
    or report.health and report.health:gsub("^%S+ factory%-health: ", ""):sub(1, 80)
    or "never run (wa factory health; every landing starts it)") .. store
  local g = report.green
  if g then
    out[#out + 1] = string.format("         last green %s, %s landing(s) behind, verdict %s%s", tostring(g.sha):sub(1, 12),
      g.behind and tostring(g.behind) or "?", g.age or "", g.phases and ("; " .. g.phases) or "")
  end
  local deploy = L.deploy or {}
  out[#out + 1] = deploy.measured and string.format("deploy   last %d s to %s, %s (target %d s)  %s",
    deploy.seconds, tostring(deploy.node), tostring(deploy.state), t.deploy.seconds, ago(now, deploy.at))
    or string.format("deploy   not measured (target %d s)", t.deploy.seconds)
  local release = L.release or {}
  out[#out + 1] = release.measured and string.format("release  last cut %s at %s, gate %d s (target cut->published %d min)  %s",
    release.run, release.commit, release.gate_s, t.release.minutes, ago(now, release.at))
    or string.format("release  not measured (target %d min)", t.release.minutes)
  local art = report.artifacts
  if art then
    local parts = {}
    if art.published then
      parts[#parts + 1] = "newest published " .. art.published.sha:sub(1, 12)
        .. (art.published.behind and (", " .. art.published.behind .. " commit(s) behind main") or "") .. ", " .. ago(now, art.published.at)
    else parts[#parts + 1] = "nothing installable published yet" end
    if art.uninstallable and (not art.published or art.uninstallable.at > art.published.at) then
      parts[#parts + 1] = "NOT installable " .. art.uninstallable.sha:sub(1, 12) .. ": " .. tostring(art.uninstallable.why):sub(1, 60)
    end
    if art.waiting then parts[#parts + 1] = "waiting " .. art.waiting.sha:sub(1, 12) .. " (wa factory artifact)" end
    if art.failed and (not art.published or art.failed.at > art.published.at) then
      parts[#parts + 1] = "FAILED " .. art.failed.sha:sub(1, 12) .. ": " .. tostring(art.failed.detail):sub(1, 60)
    end
    -- deploy: the artifact row -> canary running S, the last ten, and how far this (ask) node is behind the newest proven.
    local d, parts2 = art.deploys, {}
    if d and #d > 0 then
      local last = d[#d]
      parts2[#parts2 + 1] = last.waiting and string.format("%s %s waiting for idle %s", last.node, last.sha:sub(1, 12), ago(now, last.at))
        or last.ok and string.format("%s %s running in %d s (artifact row -> running) %s", last.node, last.sha:sub(1, 12), last.seconds, ago(now, last.at))
        or string.format("%s %s FAILED: %s %s", last.node, last.sha:sub(1, 12), tostring(last.why):sub(1, 60), ago(now, last.at))
      local tens = {}
      for _, row in ipairs(d) do tens[#tens + 1] = row.ok and (row.seconds .. "s") or (row.waiting and "wait" or "fail") end
      parts2[#parts2 + 1] = "last " .. #d .. ": " .. table.concat(tens, " ")
    else parts2[#parts2 + 1] = "no artifact has been deployed by its row yet" end
    local inst = report.installed
    if inst and art.published then
      parts2[#parts2 + 1] = (inst.behind == 0) and ("this node runs the newest proven " .. art.published.sha:sub(1, 12))
        or string.format("this node: proven %s is %s commit(s) ahead of installed (ask)", art.published.sha:sub(1, 12), tostring(inst.behind or "?"))
    end
    -- One screen (at most 12 lines): the deploy facts close the artifact line rather than opening a new one.
    out[#out + 1] = "artifact " .. table.concat(parts, "; ") .. " | deploy: " .. table.concat(parts2, "; ")
  end
  local upd, ins = L.update or {}, L.install or {}
  local verb = upd.verb and (upd.verb.code == 0 and (", wa update " .. fmt(upd.verb.seconds) .. " s")
    or (", wa update REFUSED (exit " .. tostring(upd.verb.code) .. ") where no sentinel runs")) or ""
  out[#out + 1] = upd.measured
    and string.format("update   %s s installer --update%s (target %d s)  %s", fmt(upd.seconds), verb, t.update.seconds, ago(now, upd.at))
    or string.format("update   not measured (target %d s; wa factory measure)", t.update.seconds)
  out[#out + 1] = ins.measured
    and string.format("install  %s s fresh, from the public channel%s (target %d s)  %s", fmt(ins.seconds),
      ins.code == 0 and "" or (" FAILED exit " .. tostring(ins.code)), t.install.seconds, ago(now, ins.at))
    or string.format("install  not measured (target %d s; wa factory measure)", t.install.seconds)
  return table.concat(out, "\n")
end

-- `wa factory health`: start scripts/factory-health.sh beside everything (detached, nice 19): the full suite on
-- the newest main, then confirm / bisect / revert a landing that turned a row red. Every landing starts it too;
-- this is the by-hand door. It answers at once and names the log.
-- STUCK (Fable 30/11): health has no verdict for the tip and nothing is going to give one. Either health said so
-- itself (<items>/health.stuck: two measurements judged nothing), or the tip is older than WA_HEALTH_STUCK_MIN
-- (30) minutes, has no verdict in health.json, and no health run is alive. nil when health is fine or working.
-- THE LAST GREEN (Fable 30/11): "health: last green <sha>, N landings behind, verdict age". Read from health.log's own
-- verdict lines ("<sha12> green..." at an ISO time) and the phases of the latest verdict (health.phases).
function M.last_green(log_text)
  local at, sha
  for line in tostring(log_text or ""):gmatch("[^\n]+") do
    local stamp, s = line:match("^(%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ) factory%-health: (%x+) green")
    if s then at, sha = stamp, s end
  end
  if not sha then return nil end
  local y, mo, d, h, mi, se = at:match("(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)Z")
  -- UTC to epoch without the local zone: os.time reads a table as local time, so the offset is taken back out.
  local t = { year = tonumber(y), month = tonumber(mo), day = tonumber(d), hour = tonumber(h), min = tonumber(mi), sec = tonumber(se) }
  local loc = os.time(t)
  local utc_of_loc = os.time(os.date("!*t", loc))
  return { sha = sha, at = loc + (loc - utc_of_loc) }
end

function M.health_green(repo, now)
  local items = repo .. "/.git/wa-factory/"
  local g = M.last_green(M.read(items .. "health.log"))
  if not g then return nil end
  local r = M.run("git -C " .. quote(repo) .. " rev-list --count --first-parent " .. g.sha .. "..origin/main")
  g.behind = r and r.code == 0 and tonumber((r.stdout or ""):match("%d+")) or nil
  local ph = M.read(items .. "health.phases")
  g.phases = ph and ph:match("^%d+\t%x+\t([^\n]+)") or nil
  g.age = ago(now, g.at)
  return g
end

function M.health_stuck(repo, now)
  local items = repo .. "/.git/wa-factory/"
  local s = M.read(items .. "health.stuck")
  if s and s ~= "" then
    local at, sha, why = s:match("^(%d+)\t(%x+)\t([^\n]*)")
    if sha then return string.format("no verdict for %s (said %s): %s", sha:sub(1, 12), ago(now, tonumber(at)), why) end
  end
  local tip = M.run("git -C " .. quote(repo) .. " log -1 --format='%H %ct' origin/main")
  if not (tip and tip.code == 0) then return nil end
  local sha, ct = (tip.stdout or ""):match("^(%x+) (%d+)")
  if not sha then return nil end
  local judged = (M.read(items .. "health.json") or ""):match('"sha"%s*:%s*"(%x+)"')
  if judged == sha then return nil end
  local limit = (tonumber(os.getenv("WA_HEALTH_STUCK_MIN") or "") or 30) * 60
  if now - tonumber(ct) < limit then return nil end
  local pg = (M.read(items .. "health.pid") or ""):match("%d+")
  if pg then
    local alive = M.run("kill -0 -- -" .. pg .. " 2>/dev/null")
    if alive and alive.code == 0 then return nil end
  end
  return string.format("no verdict for %s, landed %s, and no health run is alive (wa factory health)", sha:sub(1, 12), ago(now, tonumber(ct)))
end

function M.health(repo)
  repo = repo or M.repo()
  if not repo then io.stderr:write("wa factory health: no checkout (name one with --repo or WA_FACTORY_REPO)\n"); return 2 end
  local q = function(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
  local r = M.run("setsid -f nice -n 19 bash " .. q(repo .. "/scripts/factory-health.sh") .. " --repo " .. q(repo)
    .. " >/dev/null 2>&1 < /dev/null; echo started")
  if not r or r.code ~= 0 then io.stderr:write("wa factory health: could not start: " .. tostring(r and r.stderr) .. "\n"); return 1 end
  print("health started beside the train; follow " .. repo .. "/.git/wa-factory/health.log")
  return 0
end

-- `wa factory measure`: time a fresh install and an update from the public channel in a scratch home
-- (measure/update-install.sh, detached); the rows land in <git dir>/wa-factory/measure.tsv for status.
function M.measure(repo)
  repo = repo or M.repo()
  if not repo then io.stderr:write("wa factory measure: no checkout (name one with --repo or WA_FACTORY_REPO)\n"); return 2 end
  local q = function(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
  local r = M.run("cd " .. q(repo) .. " && setsid -f bash measure/update-install.sh >/dev/null 2>&1 < /dev/null; echo started")
  if not r or r.code ~= 0 then io.stderr:write("wa factory measure: could not start: " .. tostring(r and r.stderr) .. "\n"); return 1 end
  print("measuring install and update in a scratch home; the rows land in " .. repo .. "/.git/wa-factory/measure.tsv")
  return 0
end

-- `wa factory artifact`: the release lane builds and signs the newest health-green commit (scripts/factory-artifact.sh
-- build, detached). Run it where the release environment is: the ship queue never carries signing access.
function M.artifact(repo)
  repo = repo or M.repo()
  if not repo then io.stderr:write("wa factory artifact: no checkout (name one with --repo or WA_FACTORY_REPO)\n"); return 2 end
  local q = function(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
  local r = M.run("setsid -f bash " .. q(repo .. "/scripts/factory-artifact.sh") .. " --repo " .. q(repo) .. " build >/dev/null 2>&1 < /dev/null; echo started")
  if not r or r.code ~= 0 then io.stderr:write("wa factory artifact: could not start: " .. tostring(r and r.stderr) .. "\n"); return 1 end
  print("building the newest health-green commit; rows in " .. repo .. "/.git/wa-factory/artifacts.tsv")
  return 0
end

function M.cli(args)
  local verb = args[2] or "status"
  if verb == "artifact" then return M.artifact((args[3] == "--repo") and args[4] or nil) end
  if verb == "measure" then return M.measure((args[3] == "--repo") and args[4] or nil) end
  if verb == "health" then
    local repo = (args[3] == "--repo") and args[4] or nil
    return M.health(repo)
  end
  if verb ~= "status" then
    io.stderr:write("usage: wa factory status [--json] [--repo <checkout>] | wa factory health|measure|artifact [--repo <checkout>]\n")
    return 2
  end
  local opts, as_json = {}, false
  local i = 3
  while args[i] do
    if args[i] == "--json" then as_json = true
    elseif args[i] == "--repo" then opts.repo = args[i + 1]; i = i + 1
    else io.stderr:write("wa factory status: unknown argument " .. tostring(args[i]) .. "\n"); return 2 end
    i = i + 1
  end
  local report = M.collect(opts)
  print(as_json and json.encode(report) or M.render(report))
  return 0
end

return M
