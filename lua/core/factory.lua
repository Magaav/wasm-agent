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
-- status/history, the queue's sqlite store) and the release journals `wa land`/`wa factory release` write under
-- <data>/land. A lane with no record says so ("not measured") instead of inventing a number.
local M = {}

local json = dofile("lua/vendor/json.lua")
local exec_stdout = dofile("lua/core/exec_stdout.lua")
-- GO -> PUBLISHED has ONE owner, and this lane reads it from there: the factory had re-implemented the measure
-- beside lua/core/land.lua and the two had already drifted (Fable 02/12: this copy demanded
-- `publish.state == "published"` while land treated a missing state as published). "wa land status" and this
-- line now answer the same question the same way, by construction.
local measure = dofile("lua/core/release_measure.lua")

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
-- The who lines the screen shows (the newest branches acted on); --json carries every one of the last 24 h.
M.WHO_LINES = 2

local function trim(value) return (tostring(value or ""):gsub("^%s+", ""):gsub("%s+$", "")) end
local function quote(value) return "'" .. tostring(value or ""):gsub("'", "'\\''") .. "'" end

-- Seams: a test replaces these, production uses the host.
M.now = function() return os.time() end
M.run = function(command, cwd)
  local function failed(reason)
    return { code = 125, stdout = "", stderr = "host.exec: " .. trim(reason):sub(1, 400) }
  end
  local ran, raw = pcall(host.exec, command, cwd or "", 60)
  if not ran then return failed(raw) end
  local ok, answer = pcall(json.decode, raw)
  if not ok or type(answer) ~= "table" then return failed("invalid execution response") end
  if trim(answer.error) ~= "" then return failed(answer.error) end
  if not tonumber(answer.code) then
    return failed(trim(answer.stderr) ~= "" and answer.stderr or "missing exit code")
  end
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
  local dir = M.data_dir() .. "/tmp"
  local created = M.run("mkdir -p " .. quote(dir) .. " && mktemp " .. quote(dir .. "/factory-XXXXXXXXXX"), repo)
  local out = trim(created.stdout)
  if tonumber(created.code) ~= 0 or out == "" then
    return nil, "queue scratch unavailable: " .. trim(created.stderr):sub(1, 160)
  end
  local answer = M.run("node scripts/landing-queue.mjs " .. args .. " --json --repo " .. quote(repo) .. " > " .. quote(out), repo)
  local read, text = pcall(M.read, out)
  M.run("rm -f " .. quote(out), repo)
  if not read then return nil, "queue scratch read failed: " .. trim(text):sub(1, 160) end
  text = text or ""
  if tonumber(answer.code) ~= 0 then return nil, trim(answer.stderr ~= "" and answer.stderr or text):sub(1, 200) end
  local ok, value = pcall(json.decode, text)
  if not ok then return nil, "the queue answered no JSON" end
  return value
end

local function seconds(value)
  local n = tonumber(value)
  return n and n >= 0 and n < math.huge and n or nil
end

local function label(value)
  if type(value) ~= "string" then return nil end
  local text = trim(value:gsub("%s+", " "))
  return text ~= "" and text or nil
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

-- SHIP, from the queue's history: attempts in the window and measured enqueue-to-verdict times.
function M.ship(history, status, now)
  local attempts = {}
  for _, row in ipairs(history or {}) do
    local id = row.queue_id
    if id then
      local a = attempts[id] or { id = id, branch = row.branch }
      if row.action == "enqueued" then a.enqueued = seconds(row.at) end
      if row.action == "granted" then a.granted = seconds(row.at) end
      -- Where the attempt's seconds went (scripts/landing-queue.mjs logs one 'phases' row per outcome).
      if row.action == "phases" then
        local ok, p = pcall(json.decode, row.detail or "")
        if ok and type(p) == "table" then a.phases = p end
      end
      if row.action == "landed" or row.action == "refused" or row.action == "abandoned" then
        a.ended, a.verdict, a.detail = seconds(row.at), row.action, row.detail
      end
      attempts[id] = a
    end
  end
  local since = now - M.WINDOW_S
  local out = { attempts = 0, landed = 0, refused = 0, abandoned = 0, minutes = {}, reasons = {} }
  local last_landed, last_refused
  for _, a in pairs(attempts) do
    local start = a.enqueued or a.granted
    if start and start >= since and a.ended and a.verdict then
      out.attempts = out.attempts + 1
      out[a.verdict] = (out[a.verdict] or 0) + 1
      if a.enqueued and a.ended >= a.enqueued then
        out.minutes[#out.minutes + 1] = (a.ended - a.enqueued) / 60
      end
      if a.verdict == "refused" then
        local why = refusal_reason(a.detail)
        out.reasons[why] = (out.reasons[why] or 0) + 1
        if not last_refused or a.ended > last_refused.ended then last_refused = a end
      end
      if a.verdict == "landed" and (not last_landed or a.ended > last_landed.ended) then last_landed = a end
      if a.verdict == "landed" and a.phases then
        for name, s in pairs(a.phases) do
          local sample = seconds(s)
          if type(name) == "string" and sample then
            out.phase_samples = out.phase_samples or {}
            out.phase_samples[name] = out.phase_samples[name] or {}
            table.insert(out.phase_samples[name], sample)
          end
        end
      end
    end
  end
  local first, last = nil, nil
  for _, a in pairs(attempts) do
    local start = a.enqueued
    if start and start >= since and a.ended and a.ended >= start and a.verdict then
      first = math.min(first or start, start)
      last = math.max(last or a.ended, a.ended)
    end
  end
  local hours = (#out.minutes == out.attempts and first and last and last > first) and (last - first) / 3600 or nil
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
  if type(status) == "table" then
    local holder, recovery, dirt = status.holder, status.recovery, status.canonical_dirt
    if type(holder) == "table" then
      -- started_at is the queue's grant timestamp, not the start of any inner phase.
      local since_at = seconds(holder.started_at or holder.granted_at or holder.since)
      out.running = { branch = holder.branch, id = holder.id or holder.queue_id, since = since_at,
        owner = label(holder.owner), kind = label(holder.kind), phase = label(holder.phase), lease_held = holder.lease_held }
      out.blocker = label(holder.blocker) or label(holder.reason)
      if not out.blocker and holder.lease_held == false then out.blocker = "lease not held" end
      if since_at and holder.lease_held ~= false and now - since_at > M.STUCK_AFTER_S then out.stuck = out.running end
    elseif status.verdict == "free" then
      out.queue_free = true
    end
    if not out.blocker and type(recovery) == "table" and recovery.action == "refused" then
      out.blocker = label(recovery.reason) or label(recovery.code)
    end
    if not out.blocker and out.queue_free and type(dirt) == "table" and dirt.dirty == true then
      out.blocker = "canonical checkout dirty"
    end
    if type(status.waiting) == "table" then out.waiting = #status.waiting end
  end
  -- (The per-landing publish line left the ship lane on 30/11: a ship publishes nothing. The release lane's
  -- artifacts are their own line - M.artifacts.)
  out.minutes = nil
  return out
end

-- Sentinel runs independently of the release journal. Use its own request ID,
-- never the current installation or a commit inferred from a nearby release.
local function read_record(path)
  local ok, record = pcall(function() return json.decode(M.read(path) or "") end)
  if ok and type(record) == "table" then return record end
end

local function local_deploy(data, now)
  local root = data .. "/sentinel/"
  local dir = root .. "deploy-outcome"
  local latest, at
  for _, name in ipairs(M.list(dir)) do
    local id = tostring(name):match("^([%w%-]+)%.json$")
    local row = id and read_record(dir .. "/" .. name)
    local start = row and row.schema == 1 and row.id == id and seconds(row.requested_at)
    if start and (not at or start > at or (start == at and id > latest.id)) then
      latest, at = row, start
    end
  end
  if not latest then return { measured = false } end
  local id = latest.id
  local deploy = { measured = false, source = "sentinel", node = "local", request_id = id, at = at, state = "unknown" }
  if latest.state == "pending" then deploy.state = "pending"; return deploy end
  local settled, started = seconds(latest.settled_at), seconds(latest.started_at)
  if latest.state ~= "settled" or not settled or settled < at or (now and settled > now) then return deploy end
  deploy.state = label(latest.outcome) or "unknown"
  deploy.seconds, deploy.measured = settled - at, true
  if started and (started < at or started > settled) then return deploy end
  if started then deploy.queue_s = started - at end
  -- A notice can be lost or delayed. Neither its text nor its delivery time
  -- measures health. The installer receipt may already have been retired.
  local result = read_record(root .. "deploy-protocol/" .. id .. "/result.json")
    or read_record(root .. "deploy-protocol-retired/" .. id .. "/result.json")
  if not result or result.request_id ~= id then
    if latest.outcome == "success" then deploy.receipt_error = "no matching installer receipt" end
    return deploy
  end
  deploy.commit = label(result.commit)
  deploy.expected_sha = label(result.expected_sha)
  if deploy.expected_sha and (not deploy.commit or #deploy.expected_sha ~= 40 or #deploy.commit < 7
    or deploy.expected_sha:sub(1, #deploy.commit) ~= deploy.commit) then
    deploy.receipt_error = "target conflict"
  elseif latest.outcome == "success" and (result.ok ~= true or result.verdict ~= "installed") then
    deploy.receipt_error = "installer verdict conflict"
  end
  local written, healthy = seconds(result.at_epoch), seconds(result.healthy_epoch)
  if written and written >= (started or at) and written <= settled then
    deploy.installer_s = written - at
    if not deploy.receipt_error and latest.outcome == "success" and result.ok == true and result.verdict == "installed"
      and healthy and healthy >= (started or at) and healthy <= written then
      deploy.healthy_s = healthy - at
    end
  end
  return deploy
end

function M.release(data, now)
  local deploy = local_deploy(data, now)
  local dir = data .. "/land"
  local newest
  for _, name in ipairs(M.list(dir)) do
    -- release-lane and release-cut-v013.db sort after every dated run.
    if tostring(name):match("^release%-%d") and (not newest or name > newest) then newest = name end
  end
  local journal = newest and read_record(dir .. "/" .. newest .. "/journal.json")
  if not journal then return { measured = false, run = newest }, deploy end
  local checks_s
  if type(journal.gate) == "table" and #journal.gate > 0 then
    checks_s = 0
    for _, check in ipairs(journal.gate) do
      local elapsed = type(check) == "table" and seconds(check.seconds)
      if not elapsed then checks_s = nil; break end
      checks_s = checks_s + elapsed
    end
  end
  local gate = type(journal.steps) == "table" and journal.steps.gate
  local gate_s = type(gate) == "table" and seconds(gate.seconds) or nil
  if type(gate) == "table" then
    local first, last = seconds(gate.started_at), seconds(gate.finished_at)
    if first and last and last >= first then gate_s = last - first end
  end
  local release = { measured = true, run = newest, at = measure.go_at(journal), gate_s = gate_s or checks_s,
    gate_checks_s = checks_s, gate_source = gate_s and "step" or (checks_s and "check_sum" or nil),
    commit = tostring(journal.tree_commit or journal.base or ""):sub(1, 12), result = journal.result,
    finished = seconds(journal.finished_at or journal.done_at) }
  release.published_s = measure.go_to_published(journal)
  if journal.result == "done" then
    release.finished = release.finished or seconds(journal.updated_at)
    if release.finished and release.at and release.finished >= release.at then
      release.elapsed_s = release.finished - release.at
    end
  end
  for _, entry in ipairs(type(journal.deploy) == "table" and journal.deploy or {}) do
    local duration = type(entry) == "table" and seconds(entry.seconds)
    if duration and (not deploy.measured and not deploy.at or (seconds(entry.started_at) or 0) > (deploy.at or 0)) then
      deploy = { measured = true, seconds = duration, node = entry.node, at = seconds(entry.started_at), state = entry.state }
    end
  end
  return release, deploy
end

-- UPDATE and INSTALL, from the newest rows measure/update-install.sh recorded (wa factory measure): a fresh
-- install, the installer's own --update, and the update verb - which can refuse where the installer would not.
-- THE RELEASE LANE'S ARTIFACTS (scripts/factory-artifact.sh rows): the newest built or covered commit, the newest
-- request still waiting, the newest failure. A ship publishes nothing since 30/11; this is where binaries come from.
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
      elseif kind == "skipped" then state[sha] = "skipped" end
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

-- A LANE THAT CANNOT FAIL IS DECORATION (EVOLUTION-PLAN.md section 5, 12/12): a lane with no measurement never turns
-- red, so the screen NAMES it instead of leaving a green factory that judged nothing. One owner - the lanes' own
-- `measured` field - read by collect() (the JSON's `unmeasured`) and by the screen.
M.LANES = { "ship", "deploy", "release", "update", "install" }
function M.unmeasured(lanes)
  local names = {}
  for _, name in ipairs(M.LANES) do
    local lane = type(lanes) == "table" and lanes[name]
    if type(lane) ~= "table" or lane.measured == false or lane.error ~= nil then names[#names + 1] = name end
  end
  return names
end

function M.collect(opts)
  opts = opts or {}
  local now = M.now()
  local repo = opts.repo or M.repo()
  local report = { at = now, repo = repo, lanes = {} }
  if repo then
    local answer = M.run("node scripts/lib/queue/delivery.mjs " .. quote(opts.data or M.data_dir())
      .. " " .. quote(repo) .. " " .. tostring(now), repo)
    local decoded, delivery = pcall(json.decode, exec_stdout.full(answer, "delivery status") or "")
    if answer.code == 0 and decoded and type(delivery) == "table" and type(delivery.landed) == "number" then
      report.delivery = delivery
    else report.delivery = { unavailable = true } end
    local status, why = queue_json(repo, "status")
    local history, why2 = queue_json(repo, "history --limit 2000")
    if history then report.lanes.ship = M.ship(history, status, now)
    else report.lanes.ship = { error = why2 or why } end
    -- WHO PROVED, WHO APPROVED, WHO ACTED (session-control C): the queue's own answer, one entry per branch acted on in 24 h.
    report.who = type(status) == "table" and type(status.who) == "table" and status.who or nil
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
    report.verdict = M.health_verdict(repo, now)
  end
  -- Update and install keep no timing record yet (five-lanes step 2 measures them).
  report.lanes.update = report.lanes.update or { measured = false }
  report.lanes.install = report.lanes.install or { measured = false }
  report.unmeasured = M.unmeasured(report.lanes)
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
  -- THE LANES THAT CANNOT FAIL RIDE THE TITLE LINE (EVOLUTION-PLAN.md section 5): named, first, at no cost to the
  -- one-screen budget, because a green factory that judged nothing is the failure this line exists for.
  local unmeasured = report.unmeasured or M.unmeasured(L)
  if #unmeasured > 0 then
    out[1] = out[1] .. "   UNJUDGED " .. table.concat(unmeasured, ", ")
      .. " - no measurement, so a red in them is never seen (wa factory measure times install and update)"
  end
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
    local r = ship.running
    local now_line = ship.queue_free and "queue free" or "queue state unknown"
    if r then
      now_line = "holder #" .. tostring(r.id or "?") .. " " .. tostring(r.branch or "?")
        .. (r.kind and (" (" .. r.kind .. ")") or "")
        .. "; phase " .. (r.phase or "unknown") .. "; owner " .. (r.owner or "unknown")
        .. (r.since and ("; granted " .. brt(r.since)) or "")
    end
    out[#out + 1] = "         final lease now: " .. now_line .. ", " .. tostring(ship.waiting or "?") .. " waiting"
      .. (ship.blocker and ("; blocker: " .. ship.blocker:sub(1, 140)) or "")
      .. (ship.last_landed and ("; last landed #" .. ship.last_landed.id .. " " .. tostring(ship.last_landed.branch) .. " " .. ago(now, ship.last_landed.at)) or "")
      .. (ship.stuck and ("; STUCK: #" .. tostring(ship.stuck.id) .. " holds the queue since " .. brt(ship.stuck.since)) or "")
  end
  local delivery = report.delivery
  if delivery and delivery.unavailable then
    out[#out + 1] = "         requests unavailable (the final queue is separate)"
  elseif delivery then
    local timing = delivery.median_s and ("median " .. delivery.median_s .. "s, p90 " .. delivery.p90_s .. "s")
      or (delivery.proofs_unavailable and "proof records unavailable" or "not measured")
    out[#out + 1] = string.format("         requests: %d active%s, %d queued, %d need review, %d unknown; proof start -> landed (24h, %d/%d matched): %s",
      delivery.active, delivery.running_id and (" (#" .. delivery.running_id .. ")") or "", delivery.queued,
      delivery.review, delivery.unknown, delivery.matched, delivery.landed, timing)
    local stages = delivery.stage_median_s
    if stages then
      local warning = stages.admission > t.ship.minutes * 60 and "; admission alone exceeds attempt target" or ""
      out[#out + 1] = string.format("         stage medians (%d): proof %ss, handoff %ss, admission incl. review %ss, integration %ss%s",
        stages.samples, stages.proof, stages.handoff, stages.admission, stages.integration, warning)
    end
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
  -- ONE LINE PER BRANCH, WHO ACTED ON IT (session-control C, Victor 16/12: "just informative"): the two newest, so the
  -- screen stays one screen; the rest are in --json.
  local who = type(report.who) == "table" and report.who or {}
  for index = 1, math.min(M.WHO_LINES, #who) do
    local entry = who[index]
    out[#out + 1] = "who      " .. tostring(entry.branch) .. ": " .. tostring(entry.line)
      .. ((index == M.WHO_LINES and #who > M.WHO_LINES) and (" (+" .. (#who - M.WHO_LINES) .. " more: wa factory status --json)") or "")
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
  local v = report.verdict
  if v then
    out[#out] = out[#out] .. string.format(" | verdict %s %s, %s landing(s) behind, %s%s", tostring(v.sha):sub(1, 12),
      v.state == "red" and "RED" or tostring(v.state), v.behind and tostring(v.behind) or "?", v.age or "", v.phases and ("; " .. v.phases) or "")
  end
  local deploy = L.deploy or {}
  local function clock(value) return value and (value .. " s") or "not measured" end
  if deploy.source == "sentinel" then
    local phases = {}
    for _, field in ipairs({ "queue", "healthy", "installer" }) do
      if deploy[field .. "_s"] then phases[#phases + 1] = field .. " " .. clock(deploy[field .. "_s"]) end
    end
    phases[#phases + 1] = "settled " .. clock(deploy.seconds)
    if deploy.receipt_error then phases[#phases + 1] = deploy.receipt_error end
    out[#out + 1] = string.format("deploy   local %s %s, %s (target %d s)  %s", deploy.commit or deploy.request_id,
      deploy.state, table.concat(phases, ", "), t.deploy.seconds, ago(now, deploy.at))
  else
    out[#out + 1] = deploy.measured and string.format("deploy   last %d s to %s, %s (target %d s)  %s",
      deploy.seconds, tostring(deploy.node), tostring(deploy.state), t.deploy.seconds, ago(now, deploy.at))
      or string.format("deploy   not measured (target %d s)", t.deploy.seconds)
  end
  local release = L.release or {}
  out[#out + 1] = release.measured and string.format("release  last cut %s at %s, %s %s, go->published %s%s (target cut->published %d min)  %s",
    release.run, release.commit, release.gate_source == "check_sum" and "gate check sum" or "gate", clock(release.gate_s),
    clock(release.published_s), release.elapsed_s and (", elapsed " .. clock(release.elapsed_s)) or "", t.release.minutes, ago(now, release.at))
    or string.format("release  not measured (target %d min)", t.release.minutes)
  local art = report.artifacts
  if art then
    local parts = {}
    if art.published then
      parts[#parts + 1] = "newest recorded publication " .. art.published.sha:sub(1, 12)
        .. (art.published.behind and (", " .. art.published.behind .. " commit(s) behind main") or "") .. ", " .. ago(now, art.published.at)
    else parts[#parts + 1] = "no installable publication recorded" end
    if art.uninstallable and (not art.published or art.uninstallable.at > art.published.at) then
      parts[#parts + 1] = "NOT installable " .. art.uninstallable.sha:sub(1, 12) .. ": " .. tostring(art.uninstallable.why):sub(1, 60)
    end
    if art.waiting then parts[#parts + 1] = "request recorded for " .. art.waiting.sha:sub(1, 12) end
    if art.failed and (not art.published or art.failed.at > art.published.at) then
      parts[#parts + 1] = "FAILED " .. art.failed.sha:sub(1, 12) .. ": " .. tostring(art.failed.detail):sub(1, 60)
    end
    out[#out + 1] = "artifact ledger: " .. table.concat(parts, "; ") .. "; current guidance: wa factory next"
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
-- (30) minutes, has no verdict in the record health writes (main-health.json), and no health run is alive. nil when
-- health is fine or working.
-- THE VERDICT ON THE SCREEN IS THE RECORD'S (factory-boring item 4, measured 14/12: this line said "last green
-- 0557bf149", read from health.log, while main-health.json said red and `wa factory release` refused). The record
-- (M.health_record) is the one source, and lua/core/land.lua M.health_judgement the one reader - the same function
-- `wa factory next` and `wa factory release` ask: "verdict <sha> <green|RED|not judged>, N landings behind, age".
-- The phases ride along only when health.phases is about the same commit.
function M.utc_epoch(stamp)
  local y, mo, d, h, mi, se = tostring(stamp or ""):match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)Z")
  if not y then return nil end
  -- UTC to epoch without the local zone: os.time reads a table as local time, so the offset is taken back out.
  local loc = os.time({ year = tonumber(y), month = tonumber(mo), day = tonumber(d), hour = tonumber(h), min = tonumber(mi), sec = tonumber(se) })
  local utc_of_loc = os.time(os.date("!*t", loc))
  return loc + (loc - utc_of_loc)
end

function M.health_verdict(repo, now)
  local record = M.health_record()
  if type(record) ~= "table" or not tostring(record.sha or ""):match("^%x+$") then return nil end
  local ok, land = pcall(dofile, "lua/core/land.lua")
  if not ok or type(land) ~= "table" or not land.health_judgement then return nil end
  local v = { sha = tostring(record.sha), state = land.health_judgement(record, record.sha) or "unknown" }
  local r = M.run("git -C " .. quote(repo) .. " rev-list --count --first-parent " .. v.sha .. "..origin/main")
  v.behind = r and r.code == 0 and tonumber((r.stdout or ""):match("%d+")) or nil
  local at = M.utc_epoch(record.at)
  v.age = at and ago(now, at) or ("at " .. tostring(record.at or "an unknown time"))
  local ph = M.read(repo .. "/.git/wa-factory/health.phases")
  local ph_sha, ph_line = tostring(ph or ""):match("^%d+\t(%x+)\t([^\n]+)")
  if ph_sha and v.sha:sub(1, #ph_sha) == ph_sha then v.phases = ph_line end
  return v
end

-- THE RECORD HEALTH WRITES (07/12; measured: `wa factory` said STUCK for 8.5 h over a tip health had judged green).
-- One record, one writer: scripts/main-health.sh writes <missions>/main-health.json and the git dir holds no second
-- verdict since 02/12, so a `health.json` left there is a stale file about an old commit. Same order as
-- wa_health_record_path (scripts/lib/main-red-attribution.sh).
-- lua/core/land.lua owns the path and the reading of it (07/12, law 17: `wa factory`, `wa factory next` and
-- `wa factory release` ask one reader, and judge it with land.health_judgement).
function M.health_record_path()
  local ok, land = pcall(dofile, "lua/core/land.lua")
  if ok and type(land) == "table" and land.health_record_path then return land.health_record_path() end
  return (host.getenv("HOME") or "") .. "/Work/missions/main-health.json"
end

-- <record> -> is it green? ONE rule for every reader (mission health-confirm-runs-rows, 14/12): land.lua's
-- M.health_record_green, which accepts a record red in its full run only when it carries an alone confirmation that
-- ran for every red row. The door asks this, so the door, the cut and wa factory status give one answer.
function M.health_record_green(record)
  if type(record) ~= "table" then return false end
  local ok, land = pcall(dofile, "lua/core/land.lua")
  if ok and type(land) == "table" and land.health_record_green then return land.health_record_green(record) == true end
  local counts = type(record.counts) == "table" and record.counts or {}
  return record.verdict == "green" and record.ok ~= false and (tonumber(counts.failed or 0) or 0) == 0
end

-- The record itself, decoded, or nil. The factory's own seam: a row replaces this one function.
function M.health_record()
  local ok, land = pcall(dofile, "lua/core/land.lua")
  if ok and type(land) == "table" and land.health_record then return land.health_record() end
  return nil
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
  local judged = tostring((M.health_record() or {}).sha or "")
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

-- `wa factory artifact` IS GONE (04/12, one release path). It started a second builder (scripts/factory-artifact.sh
-- build, detached) beside the cut; a release is cut on command, by that one entry, and the verb refuses by
-- name instead of becoming a usage error nobody can read (M.cli).

-- ONE SPELLING PER VERB (EVOLUTION-PLAN.md section 5, 12/12). `--again` survives on land and deploy only, where
-- it means "re-prove and ignore the cached proof"; `--resume` is gone, because a verb asked again already continues
-- the same work. On every other verb both are refused BY NAME, never read as something else and never ignored.
local RETIRED_FLAGS = {
  ["--resume"] = "retired: a verb asked again continues the same work (a stopped cut, a running proof); on release, name a run with --run <id>",
  ["--again"] = "retired on this verb: --again survives on land and deploy only, where it means re-prove and ignore the cached proof",
}
local function retired_flag(args)
  for index = 3, #args do
    local word = tostring(args[index])
    if RETIRED_FLAGS[word] then return word end
  end
  return nil
end

-- THE CUT'S OWN FLAGS. This verb is the cut (it absorbs the retired second spelling), so a flag the door does not
-- decide means "cut, now": the whole argv goes to the one machine that cuts (lua/core/land.lua), with every
-- argument and every guard it had. No flag, or --commit alone, is the door: it reads factory health first.
local CUT_FLAGS = {
  ["--dry-run"] = true, ["--in-lane"] = true, ["--until"] = true, ["--no-deploy"] = true, ["--signer"] = true,
  ["--gate-full"] = true, ["--full"] = true, ["--no-precheck"] = true, ["--waive"] = true,
  ["--waive-reason"] = true, ["--run"] = true, ["--repo"] = true,
}

function M.cli(args)
  local verb = args[2] or "status"
  if verb ~= "land" and verb ~= "deploy" then
    local retired = retired_flag(args)
    if retired then
      io.stderr:write("wa factory " .. tostring(verb) .. ": " .. RETIRED_FLAGS[retired] .. "\n")
      return 2
    end
  end
  if verb == "release" then
    for index = 3, #args do
      if CUT_FLAGS[tostring(args[index])] then
        local code = dofile("lua/core/land.lua").release_cli(args)
        if code and code ~= 0 then return code end
        return 0
      end
    end
  end
  if verb == "artifact" then
    io.stderr:write("wa factory artifact: gone (one_release_path): nothing in the factory builds or publishes - a release is cut on command: wa factory release --commit <sha health judged green>\n")
    return 2
  end
  -- THE DOORS (lua/core/factory_door.lua): land | release | deploy do the one step that is due and name the next
  -- command; next names it without doing anything. They hold the order and call the owners - nothing else.
  if verb == "land" or verb == "release" or verb == "deploy" or verb == "next" then
    return dofile("lua/core/factory_door.lua").cli(M, args)
  end
  if verb == "measure" then return M.measure((args[3] == "--repo") and args[4] or nil) end
  if verb == "health" then
    local repo = (args[3] == "--repo") and args[4] or nil
    return M.health(repo)
  end
  if verb ~= "status" then
    -- THE SAME REFUSAL `wa factory <verb> --help` GIVES (lua/core/cli_help.lua owns the factory's verbs and their
    -- words): the verb is named, the verbs that exist are listed, and the exit is 2 - with or without the flag.
    io.stderr:write(dofile("lua/core/cli_help.lua").no_such_sub("factory", verb) .. "\n")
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
  -- THE SCREEN ENDS WITH THE ONE COMMAND THAT IS DUE (Victor 07/12: "plain wa factory prints the one next command").
  -- The JSON is the five lanes as it was; the line is for a reader, and wa factory next prints it alone.
  if not as_json and not opts.repo then
    local door = dofile("lua/core/factory_door.lua")
    local lines = door.lines(door.next(M))
    print(lines[#lines])
  end
  return 0
end

return M
