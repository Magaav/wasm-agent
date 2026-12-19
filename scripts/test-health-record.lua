-- WHAT DID FACTORY HEALTH JUDGE? One reader (lua/core/land.lua), three callers - and the cut that was
-- refused while the record said green (07/12 15:38Z, a376cbd97).
--
-- WHAT THIS CAN FAIL ON:
--   * a second answer to "what did health judge": the cut reading <git dir>/wa-factory/health.log, which
--     scripts/factory-health.sh writes minutes after the record, while `wa factory` and `wa factory release` read
--     the record;
--   * the record read as green when it says green in words but counts failed rows, or says nothing at all;
--   * a record about another commit answering for this one;
--   * the path rule drifting from scripts/lib/main-red-attribution.sh wa_health_record_path.
local land = dofile("lua/core/land.lua")
local json = dofile("lua/vendor/json.lua")

local checks, failed = 0, 0
local function check(ok, label)
  checks = checks + 1
  if not ok then failed = failed + 1; print("FAIL " .. tostring(label)) end
end
local function has(text, needle) return tostring(text):find(needle, 1, true) ~= nil end

local SHA = ("a"):rep(40)
local OTHER = ("b"):rep(40)

-- ---- the path rule, once ---------------------------------------------------------------------------------------
local function env_with(values)
  return function(name) return values[name] or "" end
end
local real_getenv, real_read = host.getenv, host.read_file
do
  host.getenv = env_with({WA_MAIN_HEALTH = "/explicit/main-health.json", HOME = "/home", WA_MISSIONS_ROOT = "/missions"})
  check(land.health_record_path() == "/explicit/main-health.json", "WA_MAIN_HEALTH names the record")
  host.getenv = env_with({HOME = "/home", WA_MISSIONS_ROOT = "/missions"})
  check(land.health_record_path() == "/missions/main-health.json", "WA_MISSIONS_ROOT,/main-health.json")
  host.getenv = env_with({HOME = "/home"})
  check(land.health_record_path() == "/home/Work/missions/main-health.json", "and $HOME/Work/missions/main-health.json by default")
end

-- ---- reading it: a missing or unreadable record is nil, never a guess -------------------------------------------
do
  local files = {}
  host.read_file = function(path) return files[path] end
  check(land.health_record("/none.json") == nil, "no record: nil")
  files["/bad.json"] = "not json"
  check(land.health_record("/bad.json") == nil, "a record that does not parse: nil")
  files["/green.json"] = json.encode({schema = 1, sha = SHA, at = "2026-12-07T15:38:48Z", ok = true, verdict = "green",
    counts = {checks = 742, passed = 740, failed = 0, skipped = 2}, failed = {}})
  local record = land.health_record("/green.json")
  check(type(record) == "table" and record.sha == SHA, "a record is decoded")
end

-- ---- which commit it is about: a prefix either way, and nothing under seven hex ---------------------------------
do
  local record = {sha = SHA}
  check(land.health_record_names(record, SHA), "the full sha is the commit")
  check(land.health_record_names(record, SHA:sub(1, 12)), "a sha12 is the commit")
  check(not land.health_record_names(record, OTHER:sub(1, 12)), "another commit is not")
  check(not land.health_record_names(record, "abcdef"), "and six hex is no evidence either way")
  check(land.health_record_names(record, SHA:sub(1, 12)), "a sha12 names its commit")
  check(not land.health_record_names(record, OTHER:sub(1, 12)), "and another commit is not it")
end

-- ---- green in words AND in numbers: anything else is not green --------------------------------------------------
do
  local function record_of(extra)
    local base = {sha = SHA, verdict = "green", ok = true, counts = {failed = 0}}
    for key, value in pairs(extra or {}) do base[key] = value end
    return base
  end
  check(land.health_record_green(record_of()), "green, ok, nothing failed: green")
  check(not land.health_record_green(record_of({counts = {failed = 2}})), "green in words with two failed rows is not green")
  check(not land.health_record_green(record_of({verdict = "red"})), "red is not green")
  check(not land.health_record_green(record_of({verdict = ""})), "a record that says no verdict is not green")
  check(not land.health_record_green(record_of({ok = false})), "and one that failed is not green even if it says green")
  check(not land.health_record_green({}), "an empty record is not green")
end

-- ---- the line every existing reader parses ------------------------------------------------------------
do
  local green = {sha = SHA, at = "2026-12-07T15:38:48Z", verdict = "green", ok = true, counts = {failed = 0}, failed = {}}
  local line = land.health_record_line(SHA, green)
  check(has(line, SHA:sub(1, 12) .. " judged:") and has(line, "0 blocking green"), "a green record is a green verdict line: " .. tostring(line))
  check(land.health_is_green(line), "which the cut's own predicate reads as green")
  check(land.health_verdict(line, SHA:sub(1, 12)) == line, "and finds by sha, as the log's lines do")
  local red = {sha = SHA, at = "t", verdict = "red", ok = false, counts = {failed = 2}, failed = {{name = "a"}, {name = "b"}}}
  local redline = land.health_record_line(SHA, red)
  check(has(redline, "2 blocking red") and not land.health_is_green(redline), "a red record says how many rows are blocking: " .. tostring(redline))
  check(land.health_record_line(OTHER, green) == nil, "a record about another commit is no line about this one")
end

-- ---- THE MEASURED CASE: the record names the commit green and the log has no line yet --------------------------
-- 07/12 15:38Z: `wa factory release --commit a376cbd97` refused release_commit_not_judged while the record said green.
do
  local missing = "/tmp/wa-health-record-" .. tostring(os.time()) .. "-missing.json"
  local dir = "/tmp/wa-health-record-" .. tostring(os.time())
  host.getenv = env_with({WA_MAIN_HEALTH = missing})
  check(land.health_verdict_text(dir, SHA) == "", "no record and a directory that is not a repo: no verdict text at all")
  check(land.health_verdict("", SHA:sub(1, 12)) == nil, "so the cut refuses (release_commit_not_judged)")

  local file = "/tmp/wa-health-record-" .. tostring(os.time()) .. ".json"
  local written = json.encode({sha = SHA, at = "2026-12-07T15:38:48Z", ok = true, verdict = "green", counts = {failed = 0}})
  host.getenv = env_with({WA_MAIN_HEALTH = file})
  -- The host's file read is the row's seam: the module asks it for the record, and this hands back the bytes
  -- scripts/main-health.sh would have written there.
  host.read_file = function(path) if path == file then return written end return nil end
  local text = land.health_verdict_text(dir, SHA)
  check(has(text, SHA:sub(1, 12) .. " judged:") and land.health_is_green(text),
    "THE RECORD ALONE GIVES THE CUT ITS VERDICT: the log has no line and the commit is judged green: " .. tostring(text))
  local other = land.health_verdict_text(dir, OTHER)
  check(other == "", "the same record is no verdict for another commit (the log is asked instead: empty here)")
  os.remove(file)
end

host.getenv, host.read_file = real_getenv, real_read

if failed > 0 then
  print("health record: " .. failed .. " of " .. checks .. " checks FAILED")
  os.exit(1)
end
print("health record ok (" .. checks .. " checks)")
