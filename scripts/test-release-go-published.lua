-- `wa factory release` -- GO -> PUBLISHED, WRITTEN WHERE IT HAPPENS AND READ BY THE STATUS LINE (Fable 01/12,
-- item 4).
--
-- WHY. `wa factory status` has printed a target of "cut -> published" minutes for months (`release  last cut ...
-- gate 630 s (target cut->published 10 min)`) while the journal held only the gate's seconds - so the lane's real
-- cost, the one number the operator waits on, was folklore. Measured on 01/12: the v0.1.3 cut was run by hand, and
-- whether a clean scratch home installs and updates TO that version was checked by hand too (hand step 9).
--
-- WHAT THIS ROW PROVES: the publish step records `at` and `seconds_from_go` (measured from the run's own opening,
-- never from a clock read later), the release status line and the factory's release lane read it back, and a run
-- that published nothing prints NO number - absent is absent, never a zero.
--
--   WA_SCRIPT=scripts/test-release-go-published.lua wa --db /tmp/wa-gopub.db

local why_home = dofile("scripts/lib/scratch-home.lua").guard("test-release-go-published.lua")
if why_home then print("REFUSED " .. why_home); os.exit(2) end

local land = dofile("lua/core/land.lua")
local factory = dofile("lua/core/factory.lua")
local failed, n = 0, 0
local function ok(cond, what, detail)
  n = n + 1
  if cond then print("ok - " .. what)
  else failed = failed + 1; print("FAIL " .. what .. (detail and (": " .. tostring(detail)) or "")) end
end
local function contains(text, want) return tostring(text or ""):find(want, 1, true) ~= nil end
local function evidence_of(id) local f = io.open(land.evidence_path(id, "publish"), "r")
  local t = f and f:read("a") or ""; if f then f:close() end; return t end

-- ---------------------------------------------------------------- the readers
local go = 1796000000
local published = { run = "r1", created_at = go, publish = { tag = "node-644df5530000", state = "published",
  at = go + 90, seconds_from_go = 90 } }
ok(land.go_at(published) == go, "go is the run's own opening (created_at)", land.go_at(published))
ok(land.go_to_published(published) == 90, "go -> published is the recorded measurement", land.go_to_published(published))
ok(land.go_to_published({ created_at = go, publish = { state = "published", at = go + 120 } }) == 120,
  "and a journal that carries only the epoch still answers (a run recorded by an older tree)")
ok(land.go_to_published({ created_at = go, publish = { state = "already_present", at = go + 5 } }) == nil,
  "a release that was already published is not a measurement of THIS cut")
ok(land.go_to_published({ publish = { state = "published", at = go } }) == nil, "no go, no number")
ok(land.go_to_published({}) == nil, "a landing has no release measurement at all")

-- ---------------------------------------------------------------- the release status line
local status = land.status_text(published)
ok(contains(status, "go -> published 1m30s"), "`wa land status` prints go -> published on its first line", status)
ok(contains(status, "node-644df5530000"), "naming the release it measured", status)
local quiet = land.status_text({ run = "r2", result = "in_progress" })
ok(not contains(quiet, "go -> published"), "a run with no publication prints no number", quiet)
-- A run nobody has written for days is named stale, never shown as running (factory-unjam 15/12: an 11/12 run read
-- "gate running" four days later); a run written a minute ago is not.
local old = land.status_text({ run = "r3", result = "in_progress", updated_at = math.floor(host.now()) - 4 * 86400 })
ok(contains(old, "stale: nothing has written this journal for"), "an in_progress run silent for days is named stale", old)
local live = land.status_text({ run = "r4", result = "in_progress", updated_at = math.floor(host.now()) - 60 })
ok(not contains(live, "stale:"), "a run written a minute ago is not", live)
local finished = land.status_text({ run = "r5", result = "done", updated_at = math.floor(host.now()) - 4 * 86400 })
ok(not contains(finished, "stale:"), "a finished run is never stale", finished)

-- ---------------------------------------------------------------- the publish step WRITES it
-- With the publisher's own seams stubbed: no release exists yet (so it publishes), gh is signed in, the shipp\.ed
-- ref extracts PUBLISH.sh, and the publisher exits 0. What this row is about is the journal, not the network.
local sha = "644df55300000000000000000000000000000000"
local run_dir = land.run_dir("gopub")
land.exec("mkdir -p " .. "'" .. run_dir .. "/evidence'", "", 60)
local saved_exec = land.exec
land.exec = function(command, cwd, timeout)
  local text = tostring(command)
  if text:find("gh release view", 1, true) then return { code = 1, stdout = "absent", stderr = "" } end
  if text:find("api.github.com", 1, true) then return { code = 1, stdout = "", stderr = "offline" } end
  if text:find("gh auth status", 1, true) then return { code = 0, stdout = "yes", stderr = "" } end
  if text:find("archive FETCH_HEAD", 1, true) then
    local dir = text:match("tar %-x %-C '([^']+)'")
    if dir then
      saved_exec("mkdir -p '" .. dir .. "' && printf '%s\\n' '#!/bin/sh' 'exit 0' > '" .. dir .. "/PUBLISH.sh'", "", 60)
    end
    return { code = 0, stdout = "", stderr = "" }
  end
  if text:find("PUBLISH.sh", 1, true) then return { code = 0, stdout = "published", stderr = "" } end
  return { code = 0, stdout = "", stderr = "" }
end
local run = { id = "gopub", tree = land.root(), journal = { run = "gopub", release = true,
  tree_commit = sha, created_at = os.time() - 900, started_at = os.time() - 900,
  artifacts = { ref = "release/abc", signed = true, key_id = "test-key" } } }
local passed, answer = land.impl.publish(run, {})
land.exec = saved_exec
ok(passed == true, "the publish step publishes (" .. tostring(answer and (answer.error or answer.detail)) .. ")")
local record = run.journal.publish or {}
ok(record.state == "published" and record.tag == "node-" .. sha:sub(1, 12), "the journal records the release it made", record.state)
ok(tonumber(record.at) ~= nil, "with the moment it was published")
local seconds = tonumber(record.seconds_from_go)
ok(seconds and seconds >= 898 and seconds <= 905, "and go -> published, measured from the run's own opening", seconds)
ok(contains(tostring(answer.detail), "from go"), "the step's detail carries it on the status line", answer.detail)
ok(contains(evidence_of("gopub"), "publish: go -> published"), "and the publish evidence says it in words", evidence_of("gopub"))

-- ---------------------------------------------------------------- the factory's release lane reads it
local data = host.paths().config
local dir = data .. "/land/release-20261201T000000Z-gopub"
land.exec("mkdir -p '" .. dir .. "'", "", 60)
local json = dofile("lua/vendor/json.lua")
local journal = { run = "release-20261201T000000Z-gopub", result = "done", created_at = os.time() - 3600,
  base = sha, gate = { { name = "fast", seconds = 0, kept = true, kept_from = "health" } },
  publish = { tag = "node-" .. sha:sub(1, 12), state = "published", at = os.time() - 2700, seconds_from_go = 900 } }
local handle = io.open(dir .. "/journal.json", "w")
handle:write(json.encode(journal)); handle:close()
local release = factory.release(data, os.time())
ok(release.measured == true and release.run == "release-20261201T000000Z-gopub", "the factory reads the newest release journal", release.run)
ok(release.published_s == 900, "and takes go -> published from it", release.published_s)
local report = { at = os.time(), lanes = { ship = { error = "no checkout" }, release = release,
  deploy = { measured = false }, update = { measured = false }, install = { measured = false } } }
local text = factory.render(report)
ok(contains(text, "go->published 900 s") and contains(text, "target cut->published"),
  "the release status line prints the seconds against its target", text)
local unpublished = factory.release(data .. "/nothing-here", os.time())
ok(unpublished.measured == false, "a data root with no release journal measures nothing")
local neither = factory.render({ at = os.time(), lanes = { ship = { error = "no checkout" },
  release = { measured = true, run = "release-x", commit = sha:sub(1, 12), gate_s = 0, at = os.time() },
  deploy = { measured = false } } })
ok(contains(neither, "go->published not measured"), "and a release that published nothing says 'not measured', never 0 s", neither)

print("release-go-published: " .. n .. " checks, " .. failed .. " failed")
os.exit(failed == 0 and 0 or 1)
