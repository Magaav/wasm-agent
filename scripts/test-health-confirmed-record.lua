-- ONE ANSWER ABOUT A RECORD THAT WAS RED IN ITS FULL RUN AND GREEN ROW BY ROW ALONE (mission health-confirm-runs-rows, 14/12).
--
-- MEASURED 14/12 on avell: factory health logged "0 blocking green" for cf2e14cf6 and 2b8dceb51 while main-health.json
-- stayed red, so `wa factory status` read green and the release door read "main is red": two answers about one commit.
-- scripts/main-health.sh --confirmed-alone now turns the record green only when every red row has an alone
-- confirmation that RAN (green > 0 of ran > 0). WHAT THIS ROW PROVES: every reader of the record - land.lua's
-- health_record_green and health_record_line (the cut's admission, M.health_verdict_text), the cut's keep
-- (M.health_gate_keep's reds), the factory's seam (factory.health_record_green) and the release door - gives the
-- SAME answer for the same record: green with real confirmations, red with a 0/0 one, red with a partial one.
--
--   WA_SCRIPT=scripts/test-health-confirmed-record.lua wa --db /tmp/wa-hcr.db
local json = dofile("lua/vendor/json.lua")
local land = dofile("lua/core/land.lua")
local door = dofile("lua/core/factory_door.lua")
local factory = dofile("lua/core/factory.lua")

local checks, failed = 0, 0
local function check(ok, label, detail)
  checks = checks + 1
  if ok then print("ok - " .. label) else failed = failed + 1; print("FAIL " .. label .. (detail and (": " .. tostring(detail)) or "")) end
end
local function has(text, needle) return tostring(text):find(needle, 1, true) ~= nil end

local MAIN = ("b"):rep(40)
local function record(rows, confirmed, extra)
  local failed_rows = {}
  for _, name in ipairs(rows) do failed_rows[#failed_rows + 1] = { row = name, section = "checks", first_lines = { "x" } } end
  local r = { schema = 1, sha = MAIN, at = "2026-12-14T22:47:12Z", verdict = "green", ok = true,
    counts = { checks = 10, failed = #rows }, failed = failed_rows, full_run = { verdict = "red", failed = #rows },
    confirmed_alone = { at = "2026-12-14T22:47:12Z", by = "scripts/factory-health.sh", rows = confirmed } }
  for k, v in pairs(extra or {}) do r[k] = v end
  return r
end

local CASES = {
  { name = "every red row green alone", green = true,
    rec = record({ "install-front-door" }, { { row = "install-front-door", green = 1, ran = 1 } }) },
  { name = "two red rows, both green alone (1/1, 1/2)", green = true,
    rec = record({ "a", "b" }, { { row = "a", green = 1, ran = 1 }, { row = "b", green = 1, ran = 2 } }) },
  { name = "a 0/0 confirmation", green = false,
    rec = record({ "install-front-door" }, { { row = "install-front-door", green = 0, ran = 0 } }) },
  { name = "green with ran 0", green = false, rec = record({ "a" }, { { row = "a", green = 1, ran = 0 } }) },
  { name = "one of two red rows confirmed", green = false,
    rec = record({ "a", "b" }, { { row = "a", green = 1, ran = 1 } }) },
  { name = "a mass red", green = false,
    rec = record({ "a" }, { { row = "a", green = 1, ran = 1 } }, { mass_red = { rows = 30 } }) },
  { name = "a red record with no confirmation", green = false,
    rec = record({ "a" }, nil, { verdict = "red", ok = false, confirmed_alone = json.null or false, full_run = false }) },
}

-- The door's world: no release, no cut, nothing running; the record is the case's.
local function world(rec)
  local ran = {}
  local F = {
    now = function() return 1000 end, repo = function() return "/repo" end, data_dir = function() return "/data" end,
    read = function() return nil end, list = function() return {} end,
    health_record_path = function() return "/health.json" end,
    health_record = function() return rec end,
    health_record_green = factory.health_record_green,
  }
  local rules = {
    { "rev-parse origin/main", 0, MAIN }, { "wa_deploy_proven", 1 }, { "list-units 'wa-release-cut-", 0, "" },
    { "kill -0", 1 }, { "wa factory release --commit", 0, "release: queued release-9 for " .. MAIN:sub(1, 12) },
  }
  F.run = function(command)
    ran[#ran + 1] = command
    for _, rule in ipairs(rules) do
      if command:find(rule[1], 1, true) then return { code = rule[2], stdout = rule[3] or "", stderr = "" } end
    end
    return { code = 0, stdout = "", stderr = "" }
  end
  return F, ran
end

for _, case in ipairs(CASES) do
  local rec = case.rec
  if rec.confirmed_alone == false then rec.confirmed_alone = nil end
  if rec.full_run == false then rec.full_run = nil end
  local want = case.green and "green" or "not green"
  check(land.health_record_green(rec) == case.green, case.name .. ": land.health_record_green says " .. want)
  check(factory.health_record_green ~= nil and factory.health_record_green(rec) == case.green, case.name .. ": the factory's seam says " .. want)
  local line = land.health_record_line(MAIN, rec)
  local verdict = land.health_verdict(line, MAIN:sub(1, 12))
  check(land.health_is_green(verdict) == case.green, case.name .. ": the cut's admission line says " .. want, verdict)
  if case.green then
    local reds = land.health_run_reds(line, verdict)
    check(reds and reds.hole == false and #reds.rows == #rec.failed,
      case.name .. ": the cut's keep reads each confirmed row from the record, and no hole", line)
    check(has(line, "flaky (green alone ") and has(verdict, #rec.failed .. " flaky, 0 blocking green"),
      case.name .. ": the record's line names the confirmed rows in counts", line)
  end
  local F, ran = world(rec)
  local a = door.release(F, {})
  local cut = false
  for _, command in ipairs(ran) do if has(command, "wa factory release --commit") then cut = true end end
  if case.green then
    check(a.state == "cut started" and cut, case.name .. ": the release door starts the cut (" .. tostring(a.state) .. ")")
    check(has(table.concat(a.facts or {}, "\n"), "confirmed green alone"), case.name .. ": and says the reds were confirmed alone",
      table.concat(a.facts or {}, " | "))
  else
    check(a.state == "main is red" and not cut, case.name .. ": the release door says main is red and cuts nothing (" .. tostring(a.state) .. ")")
  end
end

if failed > 0 then
  print("health confirmed record: " .. failed .. " of " .. checks .. " checks FAILED")
  os.exit(1)
end
print("health confirmed record: " .. checks .. " checks, 0 failed")
