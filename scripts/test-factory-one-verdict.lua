-- ONE VERDICT ON THREE DOORS (docs/missions/factory-boring.md item 4, law 17). Measured 14/12: `wa factory status`
-- said "last green 0557bf149" (read from health.log) while main-health.json said red and `wa factory release` refused.
-- `wa factory status`, `wa factory next` and `wa factory release` must read ONE record through ONE function
-- (lua/core/land.lua M.health_judgement), so a red record is red on all three and a green one green on all three.
--
-- Hermetic: the factory's seams (run, read, list, health_record) answer; no queue, checkout or node is touched.
local json = dofile("lua/vendor/json.lua")
local door = dofile("lua/core/factory_door.lua")
local factory = dofile("lua/core/factory.lua")
local land = dofile("lua/core/land.lua")

local checks, failed = 0, 0
local function check(ok, label)
  checks = checks + 1
  if not ok then failed = failed + 1; print("FAIL " .. tostring(label)) end
end

local MAIN = ("b"):rep(40)
door.installed = function()
  return ("c"):rep(40), "/install", { same_commit = function(a, b) return a == b end, sentinel_name = function() return "wa-sentinel" end }
end

local function world(record, fetch_code)
  local F = {
    now = function() return 1000 end,
    repo = function() return "/repo" end,
    data_dir = function() return "/data" end,
    read = function() return nil end,
    list = function() return {} end,
    health_record = function() return record end,
  }
  F.run = function(command)
    if command:find("rev-parse origin/main", 1, true) then return { code = 0, stdout = MAIN } end
    if command:find("rev-list --count", 1, true) then return { code = 0, stdout = "0" } end
    if command:find("wa factory release --commit", 1, true) then return { code = 0, stdout = "release: queued in wa-release-cut-1" } end
    -- This world is reachable and idle. A failed probe now means unknown,
    -- not the absence of a release. Keep unrecognised commands failing.
    if command:find("fetch -q origin", 1, true) then return { code = fetch_code or 0, stdout = "" } end
    for _, probe in ipairs({ "list-units 'wa-release-cut-", "find land", "for dir in release-lane claims", "wa_release_latest_client_gap", ":releases/index-linux.json" }) do
      if command:find(probe, 1, true) then return { code = 0, stdout = "" } end
    end
    -- nothing is proven, nothing runs, nothing loads the same
    return { code = 1, stdout = "", stderr = "" }
  end
  return F
end

local function status_of(record)
  factory.health_record = function() return record end
  factory.read = function() return nil end
  factory.run = function() return { code = 0, stdout = "0" } end
  return factory.health_verdict("/repo", 1000)
end

-- RED: a record that says red - including the 14/12 shape, a red record beside a health.log that said green.
local red = { sha = MAIN, verdict = "red", ok = false, at = "2026-12-14T12:22:00Z", failed = { { row = "scripts/test-x.lua" } } }
check(land.health_judgement(red, MAIN) == "red", "the one function judges the record red")
local rel, nxt, st = door.release(world(red), {}), door.next(world(red)), status_of(red)
check(rel.state == "main is red", "release: a red record is red: " .. rel.state)
check(nxt.state == "main is red" and nxt.next == "wa factory status", "next: a red record is red: " .. nxt.state .. " / " .. nxt.next)
check(st and st.state == "red", "status: a red record is red: " .. tostring(st and st.state))
check(factory.render({ at = 1000, lanes = {}, verdict = st, unmeasured = {} }):find("verdict bbbbbbbbbbbb RED", 1, true), "status: and the screen says RED")

-- A record that says green in words but not in numbers is not green anywhere (unknown is never yes).
local half = { sha = MAIN, verdict = "green", ok = false, at = "2026-12-14T12:22:00Z" }
check(door.release(world(half), {}).state == "main is red" and door.next(world(half)).state == "main is red"
  and status_of(half).state == "red", "a verdict that cannot say green in numbers is red on all three")

-- GREEN on all three.
local green = { sha = MAIN, verdict = "green", ok = true, counts = { failed = 0 }, at = "2026-12-14T12:26:00Z" }
-- Even a green verdict cannot establish the current tip after a failed fetch.
for _, reply in ipairs({ door.release(world(green, 128), {}), door.next(world(green, 128)) }) do
  check(reply.state == "main unknown" and reply.next == "wa factory status", "fetch failure permits only inspection")
end
rel, nxt, st = door.release(world(green), {}), door.next(world(green)), status_of(green)
check(rel.state == "cut started", "release: a green record is cut: " .. rel.state)
check(nxt.state == "main is not released" and nxt.next == "wa factory release", "next: a green unreleased main names release: " .. nxt.state)
check(st and st.state == "green", "status: a green record is green")

-- A record about ANOTHER commit is no answer about this one, on any door.
local other = { sha = ("d"):rep(40), verdict = "red", ok = false, at = "t" }
check(land.health_judgement(other, MAIN) == nil, "a record about another commit judges nothing about this one")
check(door.next(world(other)).state == "main is not released", "next does not call main red for another commit's verdict")

if failed > 0 then
  print("factory one verdict: " .. failed .. " of " .. checks .. " checks FAILED")
  os.exit(1)
end
print("factory one verdict ok (" .. checks .. " checks)")
