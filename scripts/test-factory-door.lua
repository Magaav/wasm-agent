-- THE FACTORY'S DOORS (lua/core/factory_door.lua): wa factory land | release | deploy | next.
--
-- WHAT THIS CAN FAIL ON:
--   * a door that does a step that is not due: a proof started while one runs, while a release cut builds, or for
--     a commit that is already proved; a second request for a commit the lane already holds; a cut of a commit
--     health has not judged green; an unpinned request for an explicit commit; a request for a commit the sentinel
--     already holds or the last installer refused;
--   * a door that skips an owner: a lane request that names no session, a deploy request with no owner the node
--     proved, an approval nobody asked for;
--   * an answer that does not end in ONE "next:" line, or that tells its reader to end a turn or fetch an operator
--     (Victor 07/12: "all doors should not hurt but be nice to your reasoning");
--   * an argument a door does not declare being read as something else.
--
-- Hermetic: the factory runner, reader and lister are seams. The impact and moving-main fixtures use scratch Git repos
-- and real comparison / download-proof helpers; no live queue, lane, network, sentinel or installer is invoked.
local json = dofile("lua/vendor/json.lua")
local door = dofile("lua/core/factory_door.lua")

local checks, failed = 0, 0
local function check(ok, label)
  checks = checks + 1
  if not ok then failed = failed + 1; print("FAIL " .. tostring(label)) end
end
local function has(text, needle) return tostring(text):find(needle, 1, true) ~= nil end

local SHA, MAIN = ("a"):rep(40), ("b"):rep(40)

-- What the world answers unless a case says otherwise: a branch with one commit main lacks, in its own worktree,
-- nothing in the lane, no proof, nothing running, no release, a node that is up, a session the lane knows.
local BASE = {
  { "proofs-XXXXXXXXXX", 0, "/data/factory/proofs-1000.json" },
  { "landings-XXXXXXXXXX", 0, "/data/factory/landings-1000.json" },
  { "test -f", 1 },
  { "refs/heads/change/x^{commit}", 0, SHA },
  { "refs/heads/change/none^{commit}", 1 },
  { "rev-parse origin/main", 0, MAIN },
  { "merge-base --is-ancestor", 1 },
  { "merge-tree --write-tree", 0, MAIN },
  { "worktree list --porcelain", 0, "/wt" },
  { "status --porcelain | wc", 0, "0" },
  { "queue.mjs' status --json", 0, "[]" },
  { "lane-owner.mjs' whoami", 0, json.encode({ session = "sess-1", who = "top-level session" }) },
  { "kill -0", 1 },
  { "list-units 'wa-release-cut-", 0, "" },
  { "list-units 'wa-deploy-", 0, "" },
  { "wa_deploy_proven", 1 },
  -- Installed and the tip differ in something a node loads, unless a case says otherwise.
  { "wa_compiled_input", 1 },
  { "wa-sentinel' status", 0, "  node:      up    port 8799  pid 1 (wa serve)" },
  { "protocol retirement-status", 0, json.encode({ released = true, id = "previous", phase = "verified" }) },
  { "/session/owner", 0, json.encode({ session = { id = "sess-1", user_id = "master" } }) },
  { "wa-sentinel' request deploy", 0, "  requested deploy: /data/sentinel/requests/1-2-3.json" },
  { "verify-deployed.sh", 0, "verify-deployed: PASS (17 checks)" },
}

local function world(rules, files)
  files = files or {}
  files["/data/factory/proofs-1000.json"] = files["/data/factory/proofs-1000.json"] or "[]"
  local ran = {}
  local F = {
    now = function() return 1000 end,
    utc_epoch = dofile("lua/core/factory.lua").utc_epoch,
    repo = function() return "/repo" end,
    data_dir = function() return "/data" end,
    read = function(path) return files[path] end,
    list = function(dir) return files["ls:" .. dir] or {} end,
    -- THE VERDICT IS THE RECORD'S (lua/core/health_record.lua): the factory's seam, replaced here by the fixture's
    -- /health.json, so the door never reads a file of its own.
    health_record = function()
      local text = files["/health.json"]
      if not text then return nil end
      local ok, value = pcall(json.decode, text)
      return ok and value or nil
    end,
  }
  F.run = function(command)
    ran[#ran + 1] = command
    for _, set in ipairs({ rules or {}, BASE }) do
      for _, rule in ipairs(set) do
        if command:find(rule[1], 1, true) then return { code = rule[2] or 0, stdout = rule[3] or "", stderr = rule[4] or "" } end
      end
    end
    return { code = 0, stdout = "", stderr = "" }
  end
  return F, ran
end
local function did(ran, needle)
  for _, command in ipairs(ran) do if has(command, needle) then return command end end
  return nil
end

-- No session is exported unless a case says so: the rows never read the environment they run in (item 10).
door.exported_session = function() return nil end

-- What is installed, as the deploy door reads it (lua/core/update.lua's record): a seam here.
local INSTALLED = ("c"):rep(40)
door.installed = function()
  return INSTALLED, "/install", {
    same_commit = function(a, b) a, b = tostring(a), tostring(b); return #a >= 7 and #b >= 7 and (a:sub(1, #b) == b or b:sub(1, #a) == a) end,
    sentinel_name = function() return "wa-sentinel" end,
  }
end

-- EVERY ANSWER HAS ONE SHAPE: the door, a state, facts, and a last line that is the one next command - with no
-- order about turns and no errand for an operator in any line.
local function shaped(a, label)
  local lines = door.lines(a)
  check(lines[1] == "wa factory " .. a.door, label .. ": the first line names the door")
  check(tostring(lines[2]):find("^state: %S") ~= nil, label .. ": the second line is the state")
  check(tostring(lines[#lines]):find("^next: %S") ~= nil, label .. ": the last line is next: - " .. tostring(lines[#lines]))
  local nexts = 0
  for _, line in ipairs(lines) do
    if line:find("^next: ") then nexts = nexts + 1 end
    local low = line:lower()
    check(not has(low, "end the turn") and not has(low, "next turn") and not has(low, "operator") and not has(low, "ask victor"),
      label .. ": no line gives an order about turns or sends the reader to an operator - " .. line)
  end
  check(nexts == 1, label .. ": exactly one next: line")
  -- A HINT QUOTES THE LEDGER (factory-boring item 8): never a range from a day, like "450-700 s (07/12)".
  check(not tostring(a.note or ""):find("%d+%-%d+ m?i?n?s?") and not tostring(a.note or ""):find("%(%d%d/%d%d%)"),
    label .. ": the note quotes no dated literal duration - " .. tostring(a.note))
  check(type(a.code) == "number", label .. ": it carries an exit code")
end

-- ------------------------------------------------------------------------------------------------------- land
-- A proof launcher covers preflight, queue AND run. Its age is not time spent testing.
do
  local dir = "/repo/.git/wa-factory/prove-slots"
  local log = "/data/factory/prove-aaaaaaaaaaaa.log"
  local files = { ["/data/factory/prove-branch-change-x.pid"] = "4242 900 aaaaaaaaaaaa " .. log,
    ["ls:" .. dir] = { "slot-1.json", "slot-2.json" }, [dir .. "/slot-1.json"] = "{",
    [dir .. "/slot-2.json"] = json.encode({branch="change/x",pid=41,since=910}) }
  local function poll(last)
    local F, ran = world({{"kill -0 4242",0,last}}, files)
    local a = door.land(F, {branch="change/x"})
    check(a.state == "proving" and #ran <= 3 and not did(ran,"setsid"), "live proof stays a cheap read")
    return table.concat(a.facts,"\n")
  end
  local waiting = "landing-queue: prove change/x: waiting for a prove slot (3 at a time)"
  local said = poll("log-mtime 915\n" .. waiting)
  check(has(said,"queued 85 s") and has(said,"waiting for a prove slot") and has(said,"running 0 s") and has(said,log),
    "waiting, not 100 s of testing: " .. said)
  said = poll("landing-queue: prove change/x: structural preflight")
  check(not has(said,"waiting for") and not has(said,"running 90 s"), "no proof inferred from a different pid")
  files[dir .. "/slot-2.json"] = json.encode({branch="change/x",pid=4242,since=940})
  said = poll(waiting)
  check(has(said,"slot 2") and has(said,"running 60 s") and not has(said,"waiting for"), "a live slot supersedes the old wait line: " .. said)
  files["/repo/.git/wa-landing-queue/prove-phases-change-x.json"] = '{"select":7}'
  said = poll("phase-mtime 910\nfast: module-map ok (0ms)")
  check(not has(said,"fast.sh"), "ignore phases left by a prior attempt")
  said = poll("phase-mtime 960\nfast: module-map ok (0ms)")
  check(has(said,"before slot 40 s") and has(said,"running 60 s") and has(said,"ship-check.sh") and has(said,log),
    "show the running check, not just the last completed row: " .. said)
end

-- #421 spent 318 s 'merging', including 296 s in a new proof of the merge tree.
do
  local dir = "/repo/.git/wa-factory/door-slots"
  local files = { ["ls:" .. dir] = {"slot-1.json"}, [dir .. "/slot-1.json"] = json.encode({branch="change/x",pid=42,since=950}),
    ["/repo/.git/wa-landing-queue/door-proof-phases-aaaaaaaaaaaa.json"] = '{"select":8}' }
  local events = {{state="queued",at="1970-01-01T00:15:00Z"}}
  local function poll(mtime, code)
    local F, ran = world({{"queue.mjs' status --json",0,json.encode({{id=7,sha=SHA,branch="change/x"}})},
      {"queue.mjs' show 7",0,json.encode({transitions=events})}, {"kill -0 42",code or 0,mtime}}, files)
    local a = door.land(F,{branch="change/x"})
    check(a.state == "in the lane" and not did(ran,"setsid"), "progress is not another request")
    return table.concat(a.facts,"\n")
  end
  local said = poll("960")
  check(has(said,"queued 100 s") and not has(said,"ship-check"), "queue age, no active proof: " .. said)
  events[2] = {state="merging",at="1970-01-01T00:15:26Z"}
  said = poll("960")
  check(has(said,"queued 26 s") and has(said,"running 74 s") and has(said,"fast.sh") and has(said,"door-proof-aaaaaaaaaaaa.log"),
    "the merge recheck has its own check and a log destination: " .. said)
  said = poll("905")
  check(not has(said,"fast.sh") and not has(said,"door-proof-"), "an older run cannot speak for this one")
  check(not has(poll("960",1),"fast.sh"), "a dead holder cannot be running checks")
  events[3] = {state="queued",at="1970-01-01T00:16:20Z",cause="re-queued: transient"}
  said = poll("960")
  check(has(said,"queued 20 s") and has(said,"re-queued: transient") and not has(said,"fast.sh"), "re-queue resets the clock")
end
do
  for _, rule in ipairs({ {"fetch -q origin", 124}, {"rev-parse origin/main", 128}, {"merge-base", 128} }) do
    local F, ran = world({rule})
    local a = door.land(F, {branch="change/x"})
    check(a.code == 1 and not did(ran, "setsid"), "no launch on failed " .. rule[1])
  end
  local opts = door.parse("land", {"factory", "land", "change/x", "--check"})
  check(opts and opts.check and not door.parse("land", {"factory", "land", "change/x", "--check", "--approve"}), "preview cannot approve")
  for _, case in ipairs({
    { {}, "merges locally" },
    { { "rev-parse --verify", 1, "", "no answer" }, "branch lookup failed" },
    { { "merge-tree", 1, MAIN .. "\na.lua\n\nAuto-merging a.lua" }, "merge conflict" },
    { { "merge-tree", 128 }, "merge check failed" },
    { { "status --porcelain", 0, " M file" }, "check worktree" },
    { { "merge-base", 0 }, "already on local origin/main" },
    { { "rev-parse origin/main", 1 }, "missing origin/main" },
  }) do
    local F, ran = world(case[1][1] and {case[1]} or {})
    local a = door.land(F, opts)
    check(a.state == case[2] and not did(ran, "fetch") and not did(ran, "landing-queue.mjs") and not did(ran, "setsid"), "offline preview: " .. case[2])
    if case[2] == "merges locally" then
      local cmd = did(ran, "merge-tree --write-tree")
      check(has(cmd, "merge.wa-module-map.driver=node ") and has(cmd, "/repo/scripts/lib/module-map-merge.mjs") and has(cmd, "%O %A %B"), "preview uses the landing module-map driver")
    end
  end
  for _, rule in ipairs({ { "mktemp", 1 }, { "history --proves", 1 } }) do
    local F, ran = world({ rule })
    local a = door.land(F, { branch = "change/x" })
    check(a.state == "proof history unavailable" and not did(ran, "setsid"), "unknown history never starts a duplicate proof")
  end
  local F, ran = world({ { "kill -0 4242", 0 } }, { ["/data/factory/prove-aaaaaaaaaaaa.pid"] = "4242 900" })
  local a = door.land(F, { branch = "change/x", again = true })
  check(a.state == "proving" and not did(ran, "setsid"), "retry joins a running proof")
end

do
  local F, ran = world({ { "merge-base --is-ancestor", 0 } })
  local a = door.land(F, { branch = "change/x" })
  shaped(a, "land/landed")
  check(a.state == "landed" and a.code == 0 and a.next == "wa factory release", "a branch on main is landed, and the next door is release")
  check(not did(ran, "prove") and not did(ran, "request"), "and nothing is proved or asked for it")
end
do
  local F, ran = world({
    { "queue.mjs' status --json", 0, json.encode({ { id = 7, sha = SHA, branch = "change/x" } }) },
    { "queue.mjs' show 7", 0, json.encode({ transitions = { { state = "queued", at = "t0" }, { state = "merging", at = "t1" } } }) } })
  local a = door.land(F, { branch = "change/x" })
  shaped(a, "land/in the lane")
  check(a.state == "in the lane" and a.code == 0, "a commit the lane holds is in the lane: " .. a.state)
  check(has(table.concat(a.facts, "\n"), "#7") and has(table.concat(a.facts, "\n"), "merging"), "with its number and its state")
  check(not did(ran, "prove") and not did(ran, "lane-owner.mjs' request"), "and it is neither proved nor asked for a second time")
  check(a.next == "wa factory land change/x", "the next command reads it again")
end
do
  local review = {
    { "queue.mjs' status --json", 0, json.encode({ { id = 8, sha = SHA } }) },
    { "queue.mjs' show 8", 0, json.encode({ transitions = { { state = "needs_review", at = "t1", evidence = "scripts/upgrade.sh (the installer)" } } }) },
    { "queue.mjs' approve", 0, "approved #8" } }
  local F, ran = world(review)
  local a = door.land(F, { branch = "change/x" })
  shaped(a, "land/waits for review")
  check(a.state == "waits for review" and a.next == "wa factory land change/x --approve", "a reviewed path waits, and the next command is the approval")
  check(has(table.concat(a.facts, "\n"), "scripts/upgrade.sh"), "with why it waits")
  check(not did(ran, "approve"), "and nothing is approved that was not asked for")
  check(not has(table.concat(a.facts, "\n"), "tip = "), "a tip that is not a clean merge of main says nothing about one")
  do
    local size = { review[1], { "queue.mjs' show 8", 0, json.encode({ transitions = {
      { state = "needs_review", evidence = "507 changed lines > 400: an independent reviewer reads a diff this size" } } }) } }
    local fake, calls = world(size)
    local held = door.land(fake, { branch = "change/x" })
    check(has(table.concat(held.facts, "\n"), "top-level session can self-review: wa factory land change/x --approve")
      and not did(calls, "approve"), "size gate explains self-review without approving")
  end
  -- THE TIP IS THE REVIEWED COMMIT + A MERGE OF MAIN (factory-boring item 9, 14/12): the prompt says so.
  local P1, P2 = ("1"):rep(40), ("2"):rep(40)
  F = world({ { "merge-tree --write-tree", 0, P1 .. " " .. P2 }, review[1], review[2], review[3] })
  a = door.land(F, { branch = "change/x" })
  shaped(a, "land/waits for review, merge of main")
  check(has(table.concat(a.facts, "\n"), "tip = 111111111111 + merge of main 222222222222, no other change"), "the approval prompt names the reviewed commit and the merge: " .. table.concat(a.facts, " | "))
  F = world({ { "merge-tree --write-tree", 1, "" }, review[1], review[2], review[3] })
  a = door.land(F, { branch = "change/x" })
  check(not has(table.concat(a.facts, "\n"), "tip = "), "a merge that changed something of its own is not called 'no other change'")
  F, ran = world(review)
  a = door.land(F, { branch = "change/x", approve = true })
  shaped(a, "land/approved")
  check(a.state == "approved" and did(ran, "queue.mjs' approve 'change/x' " .. SHA), "--approve approves exactly this branch and commit")
  check(a.next == "wa factory land change/x", "a running lane: the next command reads it again")
  -- THE LANE IS STOPPED (factory-boring item 6, 14/12): "the lane lands it next" was said for 12 min of a STOPPED lane.
  local stopped = { "lane-owner.mjs' status --json", 0, json.encode({ stopped = { at = "2026-12-14T12:30:00Z", why = "red landing #177", request = 177 } }) }
  F, ran = world({ stopped, review[1], review[2], review[3] })
  a = door.land(F, { branch = "change/x", approve = true })
  shaped(a, "land/approved, lane stopped")
  local said = table.concat(a.facts, "\n")
  check(a.state == "approved, lane STOPPED" and has(said, "lane STOPPED since 2026-12-14T12:30:00Z (#177)") and has(said, "clear: node /repo/scripts/lane-owner.mjs clear"),
    "an approval on a STOPPED lane names the stop, its landing and its clear: " .. said)
  check(a.next == "node /repo/scripts/lane-owner.mjs clear" and not has(tostring(a.note), "lands it next"), "and the next command is the clear, never 'the lane lands it next'")
  F = world({ stopped, { "queue.mjs' status --json", 0, json.encode({ { id = 7, sha = SHA } }) }, { "queue.mjs' show 7", 0, json.encode({ transitions = { { state = "queued", at = "t0" } } }) } })
  a = door.land(F, { branch = "change/x" })
  shaped(a, "land/in the lane, lane stopped")
  check(a.state == "in the lane, lane STOPPED", "a commit in a STOPPED lane says so: " .. a.state)
  F = world({ stopped, { "lane-owner.mjs' request", 0, "queued #9: change/x@aaaaaaaaaaaa" } },
    { ["/data/factory/proofs-1000.json"] = json.encode({ { sha = SHA, verdict = "green", seconds = 456 } }) })
  a = door.land(F, { branch = "change/x" })
  shaped(a, "land/requested, lane stopped")
  check(a.state == "requested, lane STOPPED", "a request queued on a STOPPED lane says so: " .. a.state)
end
-- WHO PROVED, WHO APPROVED, WHO ACTED (session-control C, Victor 16/12: "just informative"): the queue's one line per
-- branch is the first fact of the door's answer; an approval and a request are recorded as the asking session's acts
-- (landing-queue.mjs act owns the record and the note to the proof's starter), and an act that cannot be recorded
-- changes nothing the door answers.
do
  local WHO = "proof started by 7b270076 \u{b7} approved by - \u{b7} last 7b270076 proved (green) 4 min ago"
  local AFTER = "proof started by 7b270076 \u{b7} approved by sess-1 \u{b7} last sess-1 approved 0 s ago"
  local whoRule = { "landing-queue.mjs' who --branch 'change/x' --json", 0, json.encode({ branch = "change/x", line = WHO }) }
  local review = { whoRule,
    { "queue.mjs' status --json", 0, json.encode({ { id = 8, sha = SHA } }) },
    { "queue.mjs' show 8", 0, json.encode({ transitions = { { state = "needs_review", at = "t1", evidence = "scripts/upgrade.sh (the installer)" } } }) },
    { "queue.mjs' approve", 0, "approved #8" } }
  local F, ran = world(review)
  local a = door.land(F, { branch = "change/x" })
  shaped(a, "land/waits for review, who")
  check(a.facts[1] == WHO, "the land answer carries the queue's who line first: " .. tostring(a.facts[1]))
  check(not did(ran, "' act "), "and reading records no act")
  local acted = { "landing-queue.mjs' act", 0, json.encode({ who = { line = AFTER }, note_line = "note to 7b270076: sess-1 approved change/x (#8)" }) }
  F, ran = world({ acted, table.unpack(review) })
  a = door.land(F, { branch = "change/x", approve = true })
  shaped(a, "land/approved, who")
  local said = table.concat(a.facts, "\n")
  check(a.state == "approved" and did(ran, "act --branch 'change/x' --action approved --by 'sess-1' --id '8' --sha " .. SHA),
    "an approval is recorded as the asking session's act, with its request: " .. tostring(did(ran, "' act ")))
  check(a.facts[1] == AFTER and has(said, "note to 7b270076: sess-1 approved change/x (#8)"), "the who line is the one after the act, and the note is named: " .. said)
  F = world({ { "landing-queue.mjs' act", 1, "", "boom" }, table.unpack(review) })
  a = door.land(F, { branch = "change/x", approve = true })
  check(a.state == "approved" and a.code == 0 and has(table.concat(a.facts, "\n"), "not recorded who approved it"),
    "an act that cannot be recorded never changes the approval: " .. a.state)
  local proven = { ["/data/factory/proofs-1000.json"] = json.encode({ { sha = SHA, verdict = "green", seconds = 456 } }) }
  F, ran = world({ whoRule, { "lane-owner.mjs' request", 0, "queued #9: change/x@aaaaaaaaaaaa for owner sess-1 (green proof 456s, 12 lines)" } }, proven)
  a = door.land(F, { branch = "change/x" })
  check(a.state == "requested" and did(ran, "act --branch 'change/x' --action queued --by 'sess-1' --id '9' --sha " .. SHA),
    "a request is recorded as the asking session's act, with its number: " .. tostring(did(ran, "' act ")))
end
do
  local green = { ["/data/factory/proofs-1000.json"] = json.encode({ { sha = MAIN, verdict = "red" }, { sha = SHA, verdict = "green", seconds = 456 } }) }
  local F, ran = world({ { "lane-owner.mjs' request", 0, "queued #9: change/x@aaaaaaaaaaaa for owner sess-1 (green proof 456s, 12 lines)" } }, green)
  local a = door.land(F, { branch = "change/x" })
  shaped(a, "land/requested")
  check(a.state == "requested" and a.code == 0, "a green proof of this commit is asked of the lane: " .. a.state)
  check(did(ran, "request --branch 'change/x' --session 'sess-1'"), "with the session the lane read, never one typed")
  check(not did(ran, "prove --branch"), "and a proved commit is not proved again")
  F, ran = world({ { "lane-owner.mjs' request", 0, "queued #9: change/x - WAITS FOR REVIEW: 900 lines" } }, green)
  a = door.land(F, { branch = "change/x" })
  check(a.state == "waits for review" and has(a.next, "--approve"), "a request the lane holds for review says so at once")
  F, ran = world({ { "lane-owner.mjs' request", 3, "", "lane-owner: refused: the request names owner sess-1, the lane is leased to sess-9. Nothing was queued." } }, green)
  a = door.land(F, { branch = "change/x" })
  shaped(a, "land/refused")
  check(a.state == "refused by the lane" and a.code == 1, "a refusal of the lane is the door's answer, exit 1")
  check(has(table.concat(a.facts, "\n"), "leased to sess-9"), "with the lane's own words")
  F, ran = world({ { "lane-owner.mjs' whoami", 0, json.encode({ session_why = "no operations supervisor is above this process" }) } }, green)
  a = door.land(F, { branch = "change/x" })
  shaped(a, "land/session unknown")
  check(a.state == "session unknown" and a.code == 1 and not did(ran, "lane-owner.mjs' request"), "with no session nothing is asked of the lane")
  check(has(a.next, "--session"), "and the next command names the flag")
end
do
  local red = { ["/data/factory/proofs-1000.json"] = json.encode({ { sha = SHA, verdict = "red", seconds = 300, red = { { name = "scripts/test-x.lua" } } } }) }
  local F, ran = world({}, red)
  local a = door.land(F, { branch = "change/x" })
  shaped(a, "land/red")
  check(a.state == "proof red" and a.code == 1, "a red proof is the answer, exit 1")
  check(has(table.concat(a.facts, "\n"), "scripts/test-x.lua"), "with the rows that are red")
  check(not did(ran, "setsid") and not did(ran, "lane-owner.mjs' request"), "and a red commit is neither proved again by itself nor asked of the lane")
  F, ran = world({}, red)
  a = door.land(F, { branch = "change/x", again = true })
  check(a.state == "proving" and did(ran, "setsid"), "--again proves it once more")
end
do
  local running = { ["/data/factory/prove-branch-change-x.pid"] = "4242 900 aaaaaaaaaaaa /data/factory/prove-aaaaaaaaaaaa.log\n" }
  local F,ran = world({{"kill -0 4242",0,"row 12 of 84"}},running)
  local a=door.land(F,{branch="change/x"})
  check(a.state=="proving" and has(table.concat(a.facts," "),"row 12"),"live proof shows progress")
  check(not did(ran,"fetch") and not did(ran,"node ") and not did(ran,"worktree list") and #ran<=3,
    "live poll has no remote, Node, history or worktree cost")
  for _,bad in ipairs({{1,"","git EPERM"},{0,"invalid"},{0,"{}"},{0,"[1]"}}) do
    F,ran=world({{"queue.mjs' status --json",bad[1],bad[2],bad[3]}})
    a=door.land(F,{branch="change/x"})
    check(a.state=="queue unavailable" and not did(ran,"setsid"),"unknown queue cannot authorize new work")
  end
end
do
  local running = { ["/data/factory/prove-aaaaaaaaaaaa.pid"] = "4242 900\n" }
  local F, ran = world({ { "kill -0 4242", 0 }, { "tail -n 1", 0, "row 12 of 84" } }, running)
  local a = door.land(F, { branch = "change/x" })
  shaped(a, "land/proving")
  check(a.state == "proving" and a.code == 0, "a proof that runs is proving")
  check(has(table.concat(a.facts, "\n"), "for 100 s") and has(table.concat(a.facts, "\n"), "row 12 of 84"), "with how long and its last line")
  check(not did(ran, "setsid"), "and a second proof is not started beside it")
  F, ran = world({}, running)
  a = door.land(F, { branch = "change/x" })
  shaped(a, "land/no verdict")
  check(a.state == "proof ended without a verdict" and a.code == 1 and not did(ran, "setsid"), "a proof that died is said, and not silently restarted")
  check(a.next == "wa factory land change/x --again", "the next command restarts it on purpose")
end
do
  -- THE TIP MOVED UNDER A RUNNING PROOF (07/12): the prover merged origin/main into the branch, so the commit the door
  -- reads now (aaaa...) has no pid file of its own - the proof began at bbbb... The branch's record says it is running.
  local moved = { ["/data/factory/prove-branch-change-x.pid"] = "4343 940 bbbbbbbbbbbb /data/factory/prove-bbbbbbbbbbbb.log\n" }
  local F, ran = world({ { "kill -0 4343", 0, "row 3 of 84" } }, moved)
  local a = door.land(F, { branch = "change/x" })
  shaped(a, "land/proving, tip moved")
  check(a.state == "proving" and a.code == 0, "a proof running for the BRANCH is proving, whatever the tip is now: " .. a.state)
  check(not did(ran, "setsid"), "and a second proof of the same branch is NOT started beside it")
  local said = table.concat(a.facts, "\n")
  check(has(said, "for 60 s") and has(said, "bbbbbbbbbbbb") and has(said, "aaaaaaaaaaaa") and has(said, "row 3 of 84"),
    "with how long, the tip it began at, the tip now and its last line")
  check(did(ran, "tail -n 1 '/data/factory/prove-bbbbbbbbbbbb.log'"), "read from the log of the proof that IS running")
  -- A branch record whose prover is gone decides nothing: the commit is unproved and is proved.
  F, ran = world({}, moved)
  a = door.land(F, { branch = "change/x" })
  check(a.state == "proving" and did(ran, "setsid"), "a dead prover's branch record does not hold a new proof back: " .. a.state)
  -- --again cannot replace the PID of a live proof after a merge.
  F, ran = world({ { "kill -0 4343", 0 } }, moved)
  a = door.land(F, { branch = "change/x", again = true })
  check(a.state == "proving" and not did(ran, "setsid"), "retry joins the branch even when the prover moved its tip")
end
do
  local F, ran = world({ { "list-units 'wa-release-cut-", 0, "wa-release-cut-1796652347.service" } })
  local a = door.land(F, { branch = "change/x" })
  shaped(a, "land/cut running")
  check(a.state == "waiting for the release cut" and not did(ran, "setsid"), "no proof is started while a release cut builds")
end
do
  local F, ran = world({})
  local a = door.land(F, { branch = "change/x" })
  shaped(a, "land/start")
  check(a.state == "proving" and a.code == 0, "an unproved commit is proved: " .. a.state)
  local started = did(ran, "setsid -f")
  check(started and has(started, "landing-queue.mjs") and has(started, "prove --branch") and has(started, "/wt") and has(started, "sess-1"),
    "detached, in the branch's own worktree, owned by the asking session")
  check(has(started, "/data/factory/prove-aaaaaaaaaaaa.log"), "with its own log")
  local busy = door.land((world({ { "flock -n -E 73 -F", 73 } })), { branch = "change/x" })
  check(busy.state == "proving" and has(busy.facts[#busy.facts], "another caller"), "concurrent requests join the winner")
  check(has(started, "/data/factory/prove-branch-change-x.pid") and has(started, " aaaaaaaaaaaa /data/factory/prove-aaaaaaaaaaaa.log"),
    "and it leaves the BRANCH's own record: pid, start, the tip it began at and that log")
  F, ran = world({ { "lane-owner.mjs' whoami", 0, json.encode({ session_why = "operation op-1 names no session" }) } })
  a = door.land(F, { branch = "change/x" })
  shaped(a, "land/start, session unknown")
  check(a.state == "session unknown" and a.code == 1 and not did(ran, "setsid"), "a proof nobody owns is not started (prove refuses it: owner_required)")
  F, ran = world({ { "worktree list --porcelain", 0, "" } })
  a = door.land(F, { branch = "change/x" })
  check(a.state == "no worktree" and a.code == 1 and not did(ran, "setsid"), "a branch no worktree holds is not proved")
  F, ran = world({ { "status --porcelain", 0, "3" } })
  a = door.land(F, { branch = "change/x" })
  check(has(table.concat(a.facts, "\n"), "3 uncommitted file(s)"), "uncommitted work is named: it is not part of what lands")
end
do
  local F = world({})
  local a = door.land(F, { branch = "change/none" })
  shaped(a, "land/no branch")
  check(a.state == "no such branch" and a.code == 1, "a branch that does not exist is refused by name")
  a = door.land(F, {})
  check(a.code == 2 and a.state == "usage", "no branch is a usage answer, exit 2")
end

-- ---------------------------------------------------------------------------------------------------- release
local CUT = { ["ls:/data/land"] = { "release-2", "other" } }
local function with(journal, extra)
  local files = { ["ls:/data/land"] = CUT["ls:/data/land"], ["/data/land/release-2/journal.json"] = json.encode(journal) }
  for key, value in pairs(extra or {}) do files[key] = value end
  return files
end
do
  -- The door asks the factory's seam (F.health_record), so `wa factory release` and `wa release cut` cannot disagree
  -- about one commit's verdict (07/12: they did, and a cut was refused for a commit the record judged green).
  local asked = 0
  local F = world({}, { ["/health.json"] = json.encode({ sha = MAIN, verdict = "red", at = "t", failed = { { name = "scripts/test-x.lua" } }, log = "/l" }) })
  local real = F.health_record
  F.health_record = function() asked = asked + 1; return real() end
  local a = door.release(F, {})
  shaped(a, "release/red through the seam")
  check(a.state == "main is red", "a red record is the door's answer: " .. a.state)
  check(asked > 0, "and the door read it through the factory's health_record seam")
end
do
  local F, ran = world({ { "wa_deploy_proven", 0 } }, with({ base = MAIN, run = "release-2", publish = { state = "published", tag = "node-bbbbbbbbbbbb" } }))
  local a = door.release(F, {})
  shaped(a, "release/released")
  check(a.state == "released" and a.next == "wa factory deploy", "a commit a release installs is released, and the next door is deploy")
  check(has(table.concat(a.facts, "\n"), "node-bbbbbbbbbbbb"), "with its tag")
  check(not did(ran, "wa factory release") and not did(ran, "factory-health.sh"), "and nothing is cut or judged again")
end
do
  local F, ran = world({ { "list-units 'wa-release-cut-", 0, "wa-release-cut-9.service" }, { "grep '^land:'", 0, "land: artifacts: building" } })
  local a = door.release(F, {})
  shaped(a, "release/cutting")
  check(a.state == "cutting" and has(table.concat(a.facts, "\n"), "land: artifacts: building"), "a cut that runs is cutting, with its last step")
  check(not did(ran, "wa factory release"), "and a second cut is not started beside it")
end
do
  local F, ran = world({}, with({ base = MAIN, run = "release-2", publish = { state = "published", tag = "node-b" } }))
  local a = door.release(F, {})
  shaped(a, "release/published")
  check(a.state == "published, not yet installable" and not did(ran, "wa factory release"), "a published cut whose assets do not answer yet is not cut again")
end
do
  -- ASKING AGAIN CONTINUES A STOPPED CUT, AND ONLY THAT CUT (EVOLUTION-PLAN.md section 5, 12/12: --resume is
  -- retired; the verb asked again is how its work is followed, and asking again starts nothing twice).
  local stopped = with({ schema = 1, release = true, base = MAIN, tree_commit = MAIN, run = "release-2",
    start = { release = true, release_commit = MAIN, no_deploy = true }, result = "stopped",
    stopped_at = "artifacts", stop_detail = "couldn't create a temp dir", steps = {
      collect = { state = "done" }, plan = { state = "done" }, review = { state = "skipped" },
      merge = { state = "skipped" }, gate = { state = "done" }, push = { state = "skipped" },
      main = { state = "skipped" }, artifacts = { state = "failed" } } })
  local F, ran = world({ { "wa factory release --run ", 1, "release: refused(release_gate_red): the gate is red\nrelease: next: fix what it names" } }, stopped)
  local a = door.release(F, {})
  shaped(a, "release/stopped")
  check(a.state == "resume refused" and a.code == 1 and a.next == "wa land status --run release-2", "a refusal names the same run for inspection, not another attempt: " .. a.state)
  check(has(table.concat(a.facts, "\n"), "couldn't create a temp dir"), "with the step it stopped at and the detail")
  check(did(ran, "wa factory release --run 'release-2'") ~= nil, "by naming the SAME run: " .. tostring(did(ran, "wa factory release --run")))
  check(not did(ran, "--no-deploy"), "and no new cut is started beside it")
  local lost = world({ { "wa factory release --run ", 125, "release: unknown(release_lane_admission_unknown): attempt x" } }, stopped)
  local reply = door.release(lost, {})
  check(reply.state == "resume unknown" and reply.next == "wa land status --run release-2", "lost reply: inspect the original journal")
  local R, rran = world({ { "wa factory release --run 'release-2'", 0, "release: resuming run release-2" } }, stopped)
  local r = door.release(R, {})
  shaped(r, "release/stopped then resumed")
  check(r.state == "cut resumed" and r.code == 0 and has(table.concat(r.facts, "\n"), "resuming run release-2"), "and a cut that continues says so, in its own words")
  check(did(rran, "wa factory release --run 'release-2'") ~= nil and not did(rran, "--no-deploy"), "one resumption, no second cut")
end
do
  local green = { ["/health.json"] = json.encode({ sha = MAIN, verdict = "green", at = "2026-12-07T14:02:25Z" }) }
  local F, ran = world({ { "wa factory release --commit", 0, "release: queued in wa-release-cut-5: it builds\nrelease: follow it with x" } }, green)
  local a = door.release(F, {})
  shaped(a, "release/cut started")
  check(a.state == "cut started" and did(ran, "wa factory release --commit " .. MAIN), "a commit health judged green is cut, by the one release path")
  check(did(ran, "wa factory release --commit " .. MAIN .. " --no-deploy") ~= nil, "and the cut deploys no peer: a peer failure is never this release's (08/12: three cuts exited 1 on openclaw)")
  F, ran = world({ { "wa factory release --commit", 1, "release: refused(release_commit_not_judged): no verdict\nrelease: next: wa factory health" } }, green)
  a = door.release(F, {})
  shaped(a, "release/cut refused")
  check(a.state == "cut refused" and a.code == 1 and has(table.concat(a.facts, "\n"), "release_commit_not_judged"), "a refusal of the cut is carried in its own words")
  F = world({ { "wa factory release --commit", 1, "release: unknown(release_lane_admission_unknown): attempt x" } }, green)
  local uncertain = door.release(F, {})
  check(uncertain.state == "cut unknown" and uncertain.next == "wa factory status" and has(table.concat(uncertain.facts, "\n"), "attempt x"),
    "unknown admission stays unknown across a wrapper that normalized exit status")
  -- AN INNER REFUSAL IS PRINTED (factory-boring item 3, 14/12): the inner command refused in words that are not a
  -- `release:` line, and the door said "cut refused" with no reason at all.
  F = world({ { "wa factory release --commit", 1, "land: gate: building", "cut: refused(build_lock_held): the node build lock is held by pid 42" } }, green)
  a = door.release(F, {})
  shaped(a, "release/inner refusal")
  check(a.state == "cut refused" and has(table.concat(a.facts, "\n"), "refused by: cut: refused(build_lock_held): the node build lock is held by pid 42"),
    "the inner command's last refusal line is one of the door's facts: " .. table.concat(a.facts, " | "))
  F = world({ { "wa factory release --commit", 2, "", "Segmentation fault" } }, green)
  a = door.release(F, {})
  check(a.state == "cut refused" and has(table.concat(a.facts, "\n"), "refused by: Segmentation fault"), "a failure that never says 'refused' is still named by its last line")
end
do
  -- A LUA-ONLY RELEASE (factory-steps-1-3 item A): the cut chose its lua-scripts-only set, signed the Lua-tree record and
  -- published no node release. The door reads that cut as released - it never starts a second cut for it.
  local done = with({ base = MAIN, run = "release-2", result = "done",
    plan = { category = "lua-scripts-only", lua_only = "lua_only: node-e77432a309bc holds the host program of bbbbbbbbbbbb (compiled_inputs=6522d9b11362) and components.lock is unchanged: 0 component bytes, no node release (3 s)" } })
  done["/health.json"] = json.encode({ sha = MAIN, verdict = "green", at = "t" })
  local F, ran = world({}, done)
  local a = door.release(F, {})
  shaped(a, "release/lua only")
  check(a.state == "released (Lua only)" and a.code == 0 and a.next == "wa factory deploy", "a finished Lua-only cut is released, and the next door is deploy")
  check(not did(ran, "wa factory release"), "and no second cut is started for it")
  check(has(table.concat(a.facts, "\n"), "node-e77432a309bc") and has(table.concat(a.facts, "\n"), "0 component bytes"), "the answer names the cover and the bytes it moved")
end
do
  local F, ran = world({}, { ["/health.json"] = json.encode({ sha = MAIN, verdict = "red", at = "t", failed = { { name = "scripts/test-y.lua" } }, log = "/l" }) })
  local a = door.release(F, {})
  shaped(a, "release/red")
  check(a.state == "main is red" and a.code == 1 and not did(ran, "wa factory release"), "a red main is not cut")
  check(has(table.concat(a.facts, "\n"), "scripts/test-y.lua"), "and the red rows are named")
end
do
  local old = { ["/health.json"] = json.encode({ sha = SHA, verdict = "green", at = "t" }), ["/repo/.git/wa-factory/health.pid"] = "77\n" }
  local F, ran = world({ { "kill -0 -- -77", 0 } }, old)
  local a = door.release(F, {})
  shaped(a, "release/judging")
  check(a.state == "health is judging" and not did(ran, "factory-health.sh") and not did(ran, "wa factory release"), "a commit health is judging is neither cut nor judged twice")
  F, ran = world({}, old)
  a = door.release(F, {})
  shaped(a, "release/health started")
  check(a.state == "health started" and did(ran, "factory-health.sh") and not did(ran, "wa factory release"), "a commit nobody judges gets a health run, never a cut")
end
do
  -- AN INDEX-ONLY TIP IS REFUSED, NAMING THE LAST RELEASE (factory-boring item 11, 14/12: a needless cut of the tip a
  -- release cut had just written). The index at the tip names v0.1.19 of cccc...; nothing outside releases/ differs.
  local REL = ("c"):rep(40)
  local index = { "show '" .. MAIN .. ":releases/index-linux.json'", 0, json.encode({ tag = "v0.1.19", commit = REL }) }
  local green = { ["/health.json"] = json.encode({ sha = MAIN, verdict = "green", at = "t" }) }
  local ancestor = { "merge-base --is-ancestor", 0 }
  local version_diff = { "--no-color -U0", 0, [[diff --git a/lua/core/build_identity.lua b/lua/core/build_identity.lua
index 1234567..abcdef0 100644
--- a/lua/core/build_identity.lua
+++ b/lua/core/build_identity.lua
@@ -50 +50 @@ previous function
-M.PRODUCT_VERSION = "0.1.19"
+M.PRODUCT_VERSION = "0.1.20"]] }
  local F, ran = world({ index, ancestor, version_diff }, green)
  local a = door.release(F, {})
  shaped(a, "release/index only")
  check(a.state == "nothing to release" and a.code == 1 and has(table.concat(a.facts, "\n"), "v0.1.19 (cccccccccccc)"), "an index-only tip is refused, naming the last release: " .. a.state)
  check(not did(ran, "wa factory release --commit") and not did(ran, "factory-health.sh"), "and no cut and no health run is started for it")
  check(a.next == "wa factory deploy --commit cccccccccccc", "the next command installs the last release: " .. a.next)
  local download = { "wa_deploy_proven", 0 }
  F, ran = world({ index, ancestor, version_diff, download })
  a = door.next(F)
  shaped(a, "next/installed last release")
  check(a.state == "up to date" and has(a.next, "none -") and not did(ran, "wa_deploy_proven"),
    "installed indexed release wins even when download proof would accept the metadata tip")
  local reason = "GitHub Latest v0.1.19 lacks Windows client assets: install-windows.ps1 wa-windows-x64.zip wa-windows-x64.zip.sha256"
  local gap = { "wa_release_latest_client_gap", 0, reason }
  F, ran = world({ index, ancestor, version_diff, download, gap, { "wa factory release --commit", 0, "release: queued" } }, green)
  a = door.next(F)
  check(a.state == "a public client cut is due" and a.next == "wa factory release" and has(table.concat(a.facts, "\n"), reason),
    "installed node and index coverage do not hide missing Latest assets")
  check(not did(ran, "wa factory release --commit"), "next does not start the cut")
  local probe = did(ran, "wa_release_latest_client_gap")
  check(has(probe, 'wa_release_latest_client_gap "$2" "$3"') and has(probe, "'/repo' '" .. MAIN .. "'"),
    "Latest is checked against the requested repository and full main SHA, not the running tools")
  a = door.release(F, {})
  check(a.state == "cut started" and did(ran, "wa factory release --commit " .. MAIN .. " --no-deploy"),
    "green metadata tip uses the canonical cut with the next version, not a retry of the indexed commit")
  F, ran = world({ index, ancestor, version_diff, gap }, {
    ["/health.json"] = json.encode({ sha = MAIN, verdict = "red", at = "t", failed = { "test-red" } }),
  })
  check(door.next(F).state == "main is red" and door.release(F, {}).state == "main is red" and not did(ran, "wa factory release --commit"),
    "a missing Latest client does not bypass red health")
  F, ran = world({ index, ancestor, version_diff, gap })
  check(door.release(F, {}).state == "health started" and not did(ran, "wa factory release --commit"),
    "a missing Latest client does not bypass absent health")
  F, ran = world({ index, ancestor, version_diff, { "wa_release_latest_client_gap", 2, reason } }, green)
  check(door.next(F).state == "up to date" and door.release(F, {}).state == "nothing to release" and not did(ran, "wa factory release --commit"),
    "unknown Latest does not respin the indexed release")
  local saved = INSTALLED
  INSTALLED = REL:sub(1, 12)
  local resolve = "rev-parse --disambiguate="
  a = door.next((world({ index, ancestor, version_diff, download, { resolve, 0, REL } })))
  check(a.state == "up to date", "a unique abbreviation resolves to the exact release commit")
  a = door.next((world({ index, ancestor, version_diff, download, { resolve, 0, REL .. "\n" .. SHA } })))
  check(a.next == "wa factory deploy", "an ambiguous abbreviation does not prove the release is installed")
  INSTALLED = SHA
  a = door.next((world({ index, ancestor, version_diff })))
  check(a.next == "wa factory deploy --commit cccccccccccc", "a different installed commit still needs the indexed release")
  INSTALLED = saved
  local changed = { "--quiet", 1 }
  a = door.next((world({ index, ancestor, changed })))
  check(a.next == "wa factory release", "a real pending change outside the metadata still needs release")
  a = door.next((world({ index, ancestor, changed, download })))
  check(a.next == "wa factory deploy", "a real pending change with download proof still needs deploy")
  local extra_edit = { version_diff[1], 0, version_diff[3] .. "\n+M.other = true" }
  a = door.next((world({ index, ancestor, extra_edit })))
  check(a.next == "wa factory release", "extra edits in build_identity.lua are not release metadata")
  F, ran = world({ index, ancestor, changed, { "wa factory release --commit", 0, "release: queued" } }, green)
  a = door.release(F, {})
  check(a.state == "cut started", "a tip whose code differs from the last release is cut: " .. a.state)
end
do
  local F, ran = world({ { "rev-parse --verify -q --end-of-options 'deadbeef^{commit}'", 0, SHA } })
  local a = door.release(F, { commit = "deadbeef" })
  shaped(a, "release/not on main")
  check(a.state == "not on main" and a.code == 1 and not did(ran, "wa factory release"), "a commit that is not on main is not released")
end

-- v0.1.35, in the machine's order. No notice seam: a new reader must recover the
-- answer from the same run and the unit, including when Linux advanced origin/main.
do
  local land = dofile("lua/core/land.lua")
  local green = { ["/health.json"] = json.encode({ sha = MAIN, verdict = "green" }) }
  local path = "/data/land/release-2/journal.json"
  -- A process can die after linking the reservation but before saving its first journal.
  -- No service or journal is visible, so a reader that only looks at those would dispatch again.
  do
    local claim = "/data/release-lane/claims/" .. MAIN .. ".json"
    local owner = json.encode({ schema = 1, commit = MAIN, run = "release-2", no_deploy = true, attempt = "old" })
    for _, bytes in ipairs({ owner, "{", json.encode({ schema = 1, commit = SHA, run = "release-1" }) }) do
      local F, calls = world({ { "wa factory release --commit", 0, "release: queued" } },
        { [claim] = bytes, ["/health.json"] = green["/health.json"] })
      for _, a in ipairs({ door.next(F), door.release(F, {}) }) do
        check(a.state == "release unknown" and a.next == "wa factory status" and a.code ~= 0,
          "claim without a verified journal: " .. a.door .. " must not offer another cut")
        if bytes == owner then check(has(table.concat(a.facts, "\n"), "release-2"), "name the owner even before the journal") end
      end
      check(not did(calls, "wa factory release"), "orphan or unreadable claim is not an invitation to dispatch")
    end
    local F, calls = world({}, green)
    local read, seen = F.read, 0
    F.read = function(file)
      if file == claim then seen = seen + 1; if seen > 1 then return owner end end
      return read(file)
    end
    local answer = door.release(F, {})
    check(answer.next == "wa factory status" and not did(calls, "wa factory release"), "new reservation during the probes cancels dispatch")
    local denied, tried = world({ { "for dir in release-lane claims", 1 } }, green)
    for _, reply in ipairs({ door.next(denied), door.release(denied, {}) }) do
      check(reply.state == "release unknown" and reply.next == "wa factory status",
        "an inaccessible reservation directory is not evidence of absence")
    end
    check(not did(tried, "wa factory release"), "unreadable inventory never dispatches")
    -- Run only the inventory probe against real files. Other commands,
    -- especially dispatch, are still handled by the fixture.
    local run = dofile("lua/core/factory.lua").run
    local tmp = run("mktemp -d")
    local root = tmp.stdout:gsub("%s+$", "")
    assert(tmp.code == 0 and root ~= "" and not root:find("'", 1, true))
    local function setup(cmd) assert(run(cmd, root).code == 0, cmd) end
    local function probe(absent, label)
      local localF, log = world({ { "wa factory release --commit", 0, "release: queued fixture" } }, green)
      local stub = localF.run
      localF.data_dir = function() return root end
      localF.run = function(cmd, cwd)
        if has(cmd, "for dir in release-lane claims") and has(cmd, root) and not has(cmd, "wa factory") then return run(cmd, cwd) end
        return stub(cmd, cwd)
      end
      local next_step, cut = door.next(localF), door.release(localF, {})
      check(next_step.next == (absent and "wa factory release" or "wa factory status")
        and cut.state == (absent and "cut started" or "release unknown")
        and (did(log, "wa factory release") ~= nil) == absent, label)
    end
    local file = "release-lane/claims/" .. MAIN .. ".json"
    probe(true, "first use without a lane")
    setup("mkdir -p release-lane/claims && touch " .. file)
    probe(false, "nil read of existing claim")
    for _, dir in ipairs({ "release-lane/claims", "release-lane" }) do
      setup("chmod 000 " .. dir)
      local ran, err = pcall(probe, false, "unsearchable " .. dir)
      setup("chmod 700 " .. dir)
      assert(ran, err)
    end
    setup("rm " .. file .. " && ln -s missing " .. file)
    probe(false, "dangling claim")
    setup("rm " .. file)
    probe(true, "searchable empty inventory")
    assert(run("rmdir '" .. root .. "/release-lane/claims' '" .. root .. "/release-lane' '" .. root .. "'").code == 0)
  end
  local unit = { "list-units 'wa-release-cut-", 0, "wa-release-cut-35.service loaded active running" }
  local download = { "wa_deploy_proven", 0 }
  local pin = { "--end-of-options 'bbbbbbbb^{commit}'", 0, MAIN }
  local ancestor = { "merge-base --is-ancestor", 0 }
  local gap = { "wa_release_latest_client_gap", 0, "Latest lacks Windows" }
  local status = "wa land status --run release-2"
  local function journal(result, step)
    local j = { schema = 1, release = true, run = "release-2", tree_commit = MAIN, base = MAIN, main_sha = MAIN,
      start = { release = true, release_commit = MAIN, no_deploy = true }, result = result,
      publish = { state = "published", tag = "node-bbbbbbbbbbbb", signed = true }, steps = {} }
    for _, name in ipairs(land.STEPS) do
      if name == step then
        if result == "stopped" then
          j.stopped_at, j.stop_detail = step, "channel refused"
          j.steps[name] = { state = "failed", error = "linux_channel_not_signed" }
          j.steps.report = { state = "done" } -- a stop renders a report too
        else j.steps[name] = { state = "running" } end
        break
      end
      j.steps[name] = { state = land.NO_DEPLOY_SKIPS[name] and "skipped" or "done" }
    end
    if j.steps.linux and j.steps.linux.state == "done" then j.linux = { state = "published", tag = "v0.1.35", index_commit = SHA } end
    if j.steps.fresh and j.steps.fresh.state == "done" then j.fresh = { state = "proved", commit = MAIN, channel = "v0.1.35" } end
    if j.steps.windows and j.steps.windows.state == "done" then j.windows = { state = "published", commit = MAIN } end
    return j
  end
  local function quiet(ran, label)
    check(not did(ran, "wa factory release") and not did(ran, "factory-health.sh") and not did(ran, "request deploy"), label .. ": no dispatch")
  end
  local function held(F, ran, label, state)
    for _, a in ipairs({ door.next(F), door.release(F, {}), door.next(F) }) do
      shaped(a, label)
      check(a.state == state and (a.next == status or a.next == "wa factory status" or a.next:match("^journalctl %-%-user %-u wa%-release%-cut%-%d+%.service %-n 30 %-%-no%-pager$")),
        label .. ": safe read only: " .. a.state .. " / " .. a.next)
    end
    quiet(ran, label)
  end
  do
    local claim = "/data/release-lane/claims/" .. MAIN .. ".json"
    local j = journal("stopped", "linux")
    j.operation = j.run
    local scoped = with(j, green)
    scoped[claim] = json.encode({ schema = 1, run = j.run, commit = MAIN, no_deploy = true, attempt = "first" })
    local F, calls = world({}, scoped)
    check(door.next(F).state == "cut stopped", "a matching reservation still permits a verified stop")
    quiet(calls, "matched reservation")
    -- A continuation can die after winning this exact stop and before updating its journal.
    local stop_path = claim .. ".stop-" .. host.sha256(scoped[path])
    scoped[stop_path] = json.encode({ schema = 1, run = j.run, commit = MAIN, no_deploy = true,
      revision = host.sha256(scoped[path]), attempt = "retry" })
    held(F, calls, "unchanged stop already reserved", "release unknown")
    scoped[stop_path] = nil
    local race, attempts = world({}, scoped)
    local read, seen = race.read, 0
    race.read = function(file)
      if file == stop_path then seen = seen + 1; if seen > 1 then return "{" end end
      return read(file)
    end
    check(door.release(race, {}).state == "release unknown", "reservation of the stop during probes cancels continuation")
    quiet(attempts, "changed stop reservation")
    scoped[claim .. ".stop-" .. host.sha256("previous")] = "old"
    check(door.next(F).state == "cut stopped", "previous stop reservations do not block a new revision")
    scoped[claim] = json.encode({ schema = 1, run = j.run, commit = MAIN, no_deploy = false, attempt = "first" })
    held(F, calls, "changed release scope", "release unknown")
  end
  local saved = INSTALLED
  INSTALLED = MAIN
  local files = with(journal("in_progress", "linux"), green)
  local rules = { unit, download, gap }
  local F, ran = world(rules, files)
  held(F, ran, "node published, linux running, installed and gap", "cutting")
  check(not did(ran, "wa_deploy_proven") and not did(ran, "wa_release_latest_client_gap"), "the unit precedes both network probes")
  unit[3] = "wa-release-cut-active.service loaded active running"
  for _, reply in ipairs({ door.next(F), door.release(F, {}) }) do
    check(reply.state == "cutting" and reply.next == "systemctl --user status wa-release-cut-active.service --no-pager",
      "the singleton writer is busy; inspect its current invocation")
  end
  quiet(ran, "singleton writer before admission")
  unit[3] = "wa-release-cut-35.service loaded active running"
  local stop = journal("stopped", "linux")
  stop.steps.linux.error = "linux_channel_component_release_incomplete" -- v0.1.35, before upload
  files[path] = json.encode(stop)
  held(F, ran, "stop written before unit exits", "cutting")
  unit[3] = ""
  local a = door.next(F)
  check(a.state == "cut stopped" and a.next == "wa factory release --commit " .. MAIN and has(table.concat(a.facts), "linux"), "only the stopped commit is due")
  quiet(ran, "notice lost, next")
  rules[#rules + 1] = { "wa factory release --run", 0, "release: queued in wa-release-cut-36" }
  a = door.release(F, {})
  check(a.state == "cut resumed" and a.next == status and did(ran, "wa factory release") == "wa factory release --run 'release-2' --commit " .. MAIN
    .. " --expected-stop " .. host.sha256(files[path]),
    "continues the admitted journal once; no fresh cut, --resume or overrides of --no-deploy")
  unit[3] = "wa-release-cut-36.service"
  local moved = { "rev-parse origin/main", 0, SHA }
  local index = { "show '" .. SHA .. ":releases/index-linux.json'", 0, json.encode({ tag = "v0.1.35", commit = MAIN }) }
  rules = { unit, moved, index, ancestor, download, pin }
  for _, step in ipairs({ "fresh", "windows" }) do
    local j = journal("in_progress", step)
    j.linux = { state = "published", index_commit = SHA }
    j.prior_stops = { { step = "linux", result = "stopped" } }
    files[path] = json.encode(j)
    F, ran = world(rules, files)
    held(F, ran, step .. " on original commit after main moved", "cutting")
    check(has(table.concat(door.next(F).facts), MAIN), "distinguish the cut from the metadata commit")
    unit[3] = ""
    held(F, ran, "unit lost during " .. step, "cut incomplete")
    unit[3] = "wa-release-cut-36.service"
  end
  unit[3] = ""
  local incomplete = journal("done")
  incomplete.steps.windows = nil
  files[path] = json.encode(incomplete)
  held(F, ran, "index commit cannot hide missing Windows proof", "cut incomplete")
  local done = journal("done")
  done.prior_stops = { { step = "linux" } }
  done.publish.state = "already_present"
  files[path] = json.encode(done)
  check(door.next(F).state == "up to date", "finished Windows: indexed release is current")
  a = door.release(F, { commit = "bbbbbbbb" })
  check(a.state == "released" and a.next == "wa factory deploy --commit " .. MAIN, "explicit completed cut after main moves keeps full SHA")
  quiet(ran, "completion")
  INSTALLED = saved

  F, ran = world({ download }, with(stop, { ["/health.json"] = json.encode({ sha = MAIN, verdict = "red" }) }))
  held(F, ran, "red verdict cannot be bypassed by resume", "main is red")
  for _, step in ipairs({ "publish", "deploy", "windows" }) do
    local j = journal("stopped", step)
    j.steps[step].error = "unknown_effect"
    F, ran = world({ download }, with(j, green))
    held(F, ran, "no replay of " .. step, "cut incomplete")
  end
  for _, change in ipairs({
    function(j) j.steps.windows = nil end,
    function(j) j.steps.gate = nil end,
    function(j) j.publish.signed = nil end,
    function(j) j.publish.tag = "node-aaaaaaaaaaaa" end,
    function(j) j.windows.commit = nil end,
    function(j) j.fresh.commit = nil end,
    function(j) j.fresh.channel = "v0.1.34" end,
    function(j) j.linux.tag = nil end,
    function(j) j.windows = nil end,
    function(j) j.steps.windows.state = "skipped" end,
    function(j) j.windows = { commit = MAIN, state = "failed" } end,
    function(j) j.fresh = { commit = MAIN, state = "failed" } end,
    function(j) j.steps = nil end,
  }) do
    local j = journal("done")
    change(j)
    F, ran = world({ download }, with(j, green))
    held(F, ran, "incomplete compiled acceptance", "cut incomplete")
  end
  F, ran = world({ { "wa factory release --run", 0, "no receipt" } }, with(stop, green))
  a = door.release(F, {})
  check(a.state == "resume unknown" and a.next == status, "exit zero without admission is not a resume receipt")
  for _, rc in ipairs({ 0, 124, 125 }) do
    F, ran = world({ pin, ancestor, { "wa factory release --commit", rc, "", "lost receipt" } }, green)
    a = door.release(F, { commit = "bbbbbbbb" })
    check(a.state == "cut unknown" and a.next == "wa factory status" and did(ran, "wa factory release --commit " .. MAIN .. " --no-deploy"),
      "a missing dispatch receipt never invites a second cut")
  end
  F, ran = world({ { "fetch -q origin", 1 }, download }, green)
  held(F, ran, "stale main", "main unknown")
  F, ran = world({ pin, ancestor, { "wa factory release --commit", 0, "release: queued" } }, green)
  a = door.release(F, { commit = "bbbbbbbb" })
  check(a.state == "cut started" and a.next == "wa factory status" and has(table.concat(a.facts), MAIN), "explicit fresh dispatch keeps the resolved SHA and read-only follow")
  for _, change in ipairs({
    function(j) j.result = "stopped_at_until" end,
    function(j) j.start.until_step = "linux" end,
    function(j) j.result = "in_progress" end,
    function(j) j.steps.report.state = "running" end,
    function(j) j.steps.publish.state = "running" end,
    function(j) j.steps.linux.error = "step_crashed" end,
    function(j) j.steps.linux.error = "linux_channel_failed" end,
    function(j) j.steps.linux.error = "unknown_effect" end,
    function(j) j.steps.linux.error = "remote_closed_after_write" end,
    function(j) j.publish.signed = nil end,
    function(j) j.publish.tag = "node-aaaaaaaaaaaa" end,
    function(j) j.steps.collect.state = "skipped" end,
    function(j) j.steps.linux.error = "linux_index_not_readback" end,
    function(j) j.publish.state = "unknown" end,
    function(j) j.publish.signed = false end,
    function(j) j.linux = { state = "published" } end,
    function(j) j.result = "done"; j.stopped_at = nil end,
  }) do
    local j = journal("stopped", "linux")
    change(j)
    F, ran = world({ download, gap }, with(j, green))
    held(F, ran, "conflicting or ambiguous stop", "cut incomplete")
  end
  for _, step in ipairs({ "linux", "fresh", "windows" }) do
    local j = journal("in_progress", step)
    j.publish.state = "already_present"
    F, ran = world({ download }, with(j, green))
    held(F, ran, "already present is not done during " .. step, "cut incomplete")
    j.result = "done"
    F, ran = world({ download }, with(j, green))
    held(F, ran, "contradictory done during " .. step, "cut incomplete")
  end
  for _, change in ipairs({
    function(j) j.run = "release-1" end,
    function(j) j.tree_commit = SHA end,
    function(j) j.main_sha = SHA end,
    function(j) j.start.release_commit = SHA end,
    function(j) j.windows = { state = "published", commit = SHA } end,
    function(j) j.landing = true end,
  }) do
    local j = journal("stopped", "linux")
    change(j)
    F, ran = world({ download }, with(j, green))
    held(F, ran, "wrong journal identity", "release unknown")
  end
  F, ran = world({ moved, download, ancestor, pin }, with(stop, green))
  held(F, ran, "stopped on another commit", "cut incomplete")
  stop.publish.state = "already_present"
  F, ran = world({ moved, ancestor, pin, { "wa factory release --run", 125, "", "notice lost" } }, with(stop, green))
  a = door.release(F, { commit = "bbbbbbbb" })
  check(a.code ~= 0 and a.next == status and has(table.concat(a.facts), "notice lost") and did(ran, "wa factory release --run 'release-2' --commit " .. MAIN),
    "unknown admission of an already-published resume: inspect, never retry as a new cut")
  F, ran = world({ pin, ancestor }, with({ run = "release-2", base = MAIN, result = "done", plan = { lua_only = "signed tree" } }))
  a = door.release(F, { commit = "bbbbbbbb" })
  check(a.state == "released (Lua only)" and a.next == "wa factory status", "an explicit tree release never offers unpinned deploy")
  F, ran = world({ { "show '" .. MAIN, 0, json.encode({ commit = SHA }) }, pin, ancestor })
  a = door.release(F, { commit = "bbbbbbbb" })
  check(a.state == "nothing to release" and a.next == "wa factory status", "no substitution of another indexed SHA for an explicit target")

  for _, rule in ipairs({ { unit[1], 1, "", "bus unavailable" }, { unit[1], 125 }, { unit[1], 0, "garbage" },
    { unit[1], 0, "wa-release-cut-1.service\nwa-release-cut-2.service" }, { "find land", 1 }, { ":releases/index-linux.json", 128 }, { ":releases/index-linux.json", 0, "not JSON" },
    { "wa_deploy_proven", 124 }, { "wa_deploy_proven", 2 }, { "wa_deploy_proven", 125 }, { gap[1], 2 } }) do
    F, ran = world({ rule }, green)
    held(F, ran, "unknown " .. rule[1] .. " " .. rule[2], "release unknown")
    check(not has(did(ran, unit[1]), "| awk"), "unit status cannot be masked by a pipeline")
  end
  F, ran = world({ download }, with(stop, green))
  F.list = function() error("inventory unreadable") end
  held(F, ran, "list failure", "release unknown")
  F, ran = world({ download }, with(stop, green))
  F.read = function() return "{" end
  held(F, ran, "torn journal", "release unknown")
  local earlier = journal("stopped", "linux")
  earlier.run = "release-1"
  F, ran = world({ download }, with(stop, { ["ls:/data/land"] = { "release-1", "release-2" },
    ["/data/land/release-1/journal.json"] = json.encode(earlier) }))
  held(F, ran, "competing unresolved runs", "release unknown")
  F, ran = world({ download }, with(stop, green))
  local read, reads = F.read, 0
  F.read = function(file)
    if file == path then
      reads = reads + 1
      if reads > 1 then return json.encode(journal("in_progress", "fresh")) end
    end
    return read(file)
  end
  check(door.release(F, {}).next == "wa factory status", "changed bytes in the same journal cancel admission")
  quiet(ran, "changed journal")
  for _, resume in ipairs({ true, false }) do
    for _, race in ipairs({ "owner", "bus", "journal", "main" }) do
      for _, verb in ipairs({ "next", "release" }) do
        F, ran = world({}, resume and with(stop, green) or green)
        local run, list, probes, lists = F.run, F.list, 0, 0
        F.run = function(cmd)
          local r = run(cmd)
          if has(cmd, race == "main" and "rev-parse origin/main" or unit[1]) then
            probes = probes + 1
            if probes > 1 then
              if race == "bus" then r.code = 1 end
              if race == "owner" then r.stdout = "wa-release-cut-37.service" end
              if race == "main" then r.stdout = SHA end
            end
          end
          return r
        end
        F.list = function(dir)
          lists = lists + 1
          if race == "journal" and lists > 1 then return { "release-3" } end
          return list(dir)
        end
        a = door[verb](F, {})
        check(a.next == "wa factory status", verb .. " rechecks " .. race .. " before dispatch or advice")
        quiet(ran, race)
      end
    end
  end
end

-- ----------------------------------------------------------------------------------------------------- deploy
-- --status NEVER ASKS (08/12: the "this only reads" follow-up of `wa factory deploy` wrote a second request and restarted
-- the node). Not installed: it says so and asks nothing; every follow-up this door prints is the --status read.
do
  local saved = INSTALLED
  INSTALLED = ("c"):rep(40)
  local F, ran = world({})
  local a = door.deploy(F, { status = true })
  shaped(a, "deploy/status not installed")
  check(a.state == "not installed" and a.code == 0, "--status on a node that lacks the target says not installed")
  check(not did(ran, "request deploy"), "and asks the sentinel nothing")
  check(a.next == "wa factory deploy", "its next is the command that acts")
  F, ran = world({})
  a = door.deploy(F, {})
  check(a.state == "requested" and a.next == "wa factory deploy --status", "a request's follow-up is the --status read, never the asking command")
  check(has(tostring(did(ran, "request deploy")), "Run: wa factory deploy --status"), "and so is the sentinel's settle prompt")
  INSTALLED = saved
end

-- THE CHECKOUT IS BEHIND ORIGIN/MAIN (08/12: a release cut pushed its index commit; scripts/deploy.sh installs the
-- checkout's HEAD). The door targets what the tree path installs: installed when HEAD is installed, and it says why.
do
  local saved = INSTALLED
  local HEAD = ("d"):rep(40)
  INSTALLED = HEAD
  local F, ran = world({ { "rev-parse HEAD", 0, HEAD }, { "merge-base --is-ancestor " .. HEAD, 0 } })
  local a = door.deploy(F, {})
  shaped(a, "deploy/checkout behind")
  check(a.state == "installed" and not did(ran, "request deploy"), "the checkout's HEAD is installed: nothing is asked again")
  check(has(table.concat(a.facts, "\n"), "ahead of the checkout"), "and the answer says origin/main is ahead of the checkout")
  INSTALLED = saved
end

local same_inputs = { "wa_compiled_input", 0, json.encode({
  schema = 1, files = { "scripts/deploy-shipped.json" }, directories = { "ui/", "lua/" }, globs = { "scripts/lib/*" },
  wave_closure_files = { "scripts/gate-check.mjs" },
}) .. "\0docs/readme\0" }

-- THE TIP CHANGES NOTHING THIS NODE LOADS (08/12: a release cut writes its index commit onto main, and the door asked the
-- sentinel again for byte-identical bytes). Same binary inputs, Lua tree and scripts read as installed - and nothing is asked.
do
  local saved = INSTALLED
  INSTALLED = ("e"):rep(40)
  local F, ran = world({ same_inputs })
  local a = door.deploy(F, {})
  shaped(a, "deploy/same bytes")
  check(a.state == "installed" and a.code == 0, "a tip that changes nothing this node loads is installed")
  check(not did(ran, "request deploy"), "and the sentinel is asked nothing")
  check(did(ran, "verify-deployed.sh' --commit '" .. INSTALLED .. "'") ~= nil, "the install verified is the installed commit")
  check(has(table.concat(a.facts, "\n"), "changes nothing this node loads"), "and the answer says why")
  F, ran = world({ same_inputs })
  a = door.next(F, {})
  check(a.state == "up to date", "next agrees: up to date")
  F, ran = world({})
  a = door.deploy(F, {})
  check(a.state == "requested", "bytes that differ are still asked")
  INSTALLED = saved
end

-- Exercise the actual verifier pipeline against a temporary script. All git,
-- network and Sentinel calls stay in world(), including any unexpected requests.
do
  local saved, run = INSTALLED, dofile("lua/core/factory.lua").run
  INSTALLED = ("e"):rep(40)
  local tmp = run("mktemp -d")
  local root = tmp.stdout:gsub("%s+$", "")
  assert(tmp.code == 0 and root ~= "" and not root:find("'", 1, true))
  local repo = root .. "/test checkout"
  local verifier = "'" .. repo .. "/scripts/verify-deployed.sh'"
  assert(run("mkdir -p 'test checkout/scripts'", root).code == 0)
  local function verify(line, code)
    assert(run("printf '%s\\n' 'echo \"" .. line .. "\"' 'exit " .. code .. "' > " .. verifier, root).code == 0)
    local F, ran = world({ same_inputs })
    local stub = F.run
    F.repo = function() return repo end
    F.run = function(cmd, cwd)
      if has(cmd, verifier) then return run(cmd, cwd) end
      return stub(cmd, cwd)
    end
    local a = door.deploy(F, { status = true })
    check(not did(ran, "request deploy"), "verification cannot trigger installation")
    return a
  end
  local pass = "verify-deployed: PASS (17 checks)"
  local a = verify(pass, 0)
  check(a.state == "installed" and a.code == 0, "the real success line verifies")
  check(has(a.next, INSTALLED:sub(1, 12)), "a byte-identical tip is not the installed commit")
  for _, case in ipairs({ { pass, 1 }, { pass, 124 }, { "diagnostic: PASS", 0 },
      { "verify-deployed: PASS (0 checks)", 0 }, { "verify-deployed: FAILED (1 of 17)", 1 } }) do
    a = verify(case[1], case[2])
    check(a.state == "installed, not verified" and a.code == 1,
      "no false success: " .. case[1] .. " exit " .. case[2])
    check(not has(table.concat(a.facts, "\n"), "PASS"), "failed verification prints no success verdict")
    check(a.next == "bash " .. verifier .. " --commit '" .. INSTALLED .. "'",
      "a diagnostic retry quotes the script and checks the same installed commit")
  end
  assert(run("rm -rf -- '" .. root .. "'").code == 0)
  INSTALLED = saved
end

-- --commit is not permission to install whatever is main later, even when the target IS main now.
do
  local resolve = { "'bbbbbbb^{commit}'", 0, MAIN }
  local proven = { "wa_deploy_proven", 0 }
  local prior = "1796653290903573511-1124956-00000000000000000000"
  local blocked = { "protocol retirement-status", 0, json.encode({ released = false, id = prior, phase = "admitted" }) }
  local function exact(rules, opts)
    rules[#rules + 1] = resolve
    local F, ran = world(rules)
    local a = door.deploy(F, opts or { commit = "bbbbbbb" })
    return a, ran, table.concat(a.facts, "\n")
  end
  for _, case in ipairs({
    { "tip, missing release", {}, "target_not_proven", "wa factory release --commit " .. MAIN },
    { "non-tip", { { "rev-parse origin/main", 0, SHA } }, "target_not_proven", "wa factory release --commit " .. MAIN },
    { "main unknown", { { "rev-parse origin/main", 1 } }, "target_not_proven", "wa factory release --commit " .. MAIN },
    { "proof timeout", { { "wa_deploy_proven", 124 } }, "timed out", "check-release-complete.sh" },
    { "proof unknown", { { "wa_deploy_proven", 2 } }, "proof unknown", "check-release-complete.sh" },
    { "byte-equivalent but different commit", { same_inputs }, "target_not_proven", "wa factory release" },
    { "unsettled", { proven, blocked }, prior, "protocol retirement-status" },
    { "guard failed", { proven, { "protocol retirement-status", 1 } }, "reservation unknown", "protocol retirement-status" },
    { "missing receipt", { proven, { "protocol retirement-status", 1, "", "Error: No such file or directory (os error 2)" },
      { "echo absent", 1 } }, "reservation unknown", "protocol retirement-status" },
    { "guard malformed", { proven, { "protocol retirement-status", 0, "corrupt" } }, "reservation unknown", "protocol retirement-status" },
    { "guard incomplete", { proven, { "protocol retirement-status", 0, '{}' } }, "reservation unknown", "protocol retirement-status" },
  }) do
    local a, ran, facts = exact(case[2], { commit = "bbbbbbb", again = true })
    check(a.state == "request refused" and a.code == 1 and has(facts, case[3]) and has(a.next, case[4]),
      case[1] .. ": names the blocker and its remedy: " .. facts .. " -> " .. a.next)
    check(not did(ran, "request deploy") and has(facts, "no tree request") and not did(ran, "verify-deployed.sh"),
      case[1] .. ": no request or verification of another commit, even with --again")
  end
  -- A refusal after admission was attempted must not issue a second request (of either kind).
  for _, why in ipairs({ 'prior_protocol_effect_unsettled:"' .. prior .. '"; reconcile, never replay', "owner_mismatch" }) do
    local a, ran, facts = exact({ proven, { "request deploy", 1, "", why } })
    local count = 0
    for _, cmd in ipairs(ran) do if has(cmd, "request deploy") then count = count + 1 end end
    check(a.code == 1 and has(facts, why:match("^[%w_]+")) and count == 1 and did(ran, "--expected-sha " .. MAIN),
      "one pinned attempt and no replay on " .. why)
    if has(why, prior) then
      check(has(facts, prior) and not has(facts, "no release") and has(a.next, "retirement-status"), "late refusal keeps the prior id")
    end
  end
  local a, ran = exact({ proven, { "protocol retirement-status", 1, "", "Error: No such file or directory (os error 2)" },
    { "echo absent", 0, "absent" } })
  check(a.state == "requested" and did(ran, "--expected-sha " .. MAIN), "no prior effect on a fresh node permits a pinned request")
  for _, rule in ipairs({ { "wa-sentinel' status", 0, "waiting  deploy  target commit " .. MAIN },
      { "list-units 'wa-deploy-", 0, "wa-deploy-1.service" }, { "/session/owner", 0, '"invalid"' },
      { "'bbbbbbb^{commit}'", 0, "" } }) do
    a, ran = exact({ proven, rule })
    check(a.code ~= 0 and not did(ran, "request deploy") and a.next ~= "wa factory deploy", "no assumed pin on " .. rule[1])
  end
  local saved = INSTALLED
  INSTALLED = MAIN
  a, ran = exact({ { "rev-parse origin/main", 0, SHA } })
  check(a.state == "installed" and did(ran, "verify-deployed.sh' --commit '" .. MAIN .. "'") and not did(ran, "request deploy"),
    "the exact commit is already installed: verify it, not the tip, and ask nothing")
  INSTALLED = saved
end

-- A changed path must be judged at BOTH commits, not by walking the files left on disk.
-- Keep one change per pair: e.g. a script in the UI commit would mask a missed UI update.
do
  local F = dofile("lua/core/factory.lua")
  local function must(cmd, cwd)
    local r = F.run(cmd, cwd)
    assert(r.code == 0, cmd .. ": " .. tostring(r.stderr))
    return (r.stdout:gsub("%s+$", ""))
  end
  local root = host.getenv("WASM_AGENT_LUA_ROOT") or "."
  local repo = must("mktemp -d")
  assert(repo ~= "" and not repo:find("'", 1, true))
  local manifest = root .. "/scripts/deploy-shipped.json"
  must("git init -q -b fixture && mkdir -p scripts docs releases ui skills jobs lua/core && cp '"
    .. manifest:gsub("'", "'\\''") .. "' scripts/ && echo before > lua/core/gone.lua", repo)
  local function commit(change)
    return must(change .. " && git add -A && git -c user.name=test -c user.email=t@example.invalid "
      .. "-c commit.gpgsign=false commit -qm fixture && git rev-parse HEAD", repo)
  end
  local prev = commit("echo first > docs/readme")
  local function pair(change, same)
    local tip = commit(change)
    check(door.loads_same(F, repo, root, prev, tip) == same, "deploy impact: " .. change)
    prev = tip
  end
  pair("echo next > docs/readme", true)
  local docs = prev
  pair("echo index > releases/index-linux.json", true)
  check(door.loads_same(F, repo, root, docs:sub(1, 12), prev), "an unambiguous installed abbreviation works")
  check(door.loads_same(F, repo, root, prev, prev), "no changed paths is a measured result")
  for _, response in ipairs({
    { code = 0, stdout = same_inputs[3], stdout_truncated = true },
    { code = 0, stdout = same_inputs[3]:sub(1, -2) },
    { code = 1, stdout = same_inputs[3] },
  }) do
    check(not door.loads_same({ run = function() return response end }, repo, root, docs, prev),
      "an incomplete comparison cannot prove an empty change")
  end
  pair("echo ui > 'ui/app with spaces.js'", false)
  -- A hex-looking ref must not stand in for a missing object, or override a real abbreviated ID.
  must("git branch 000000000000 HEAD && git branch " .. docs:sub(1, 12) .. " HEAD", repo)
  check(not door.loads_same(F, repo, root, "000000000000", prev), "a ref is not an installed object ID")
  check(not door.loads_same(F, repo, root, docs:sub(1, 12), prev), "a ref cannot mask the installed commit")
  pair("git mv 'ui/app with spaces.js' docs/moved", false)
  pair("echo skill > skills/SKILL.md", false)
  pair("echo job > jobs/disk-reclaim.json", false)
  pair("git rm -q lua/core/gone.lua", false)
  pair("echo agent > AGENTS.orchestrator.md", false)
  pair("echo compiled > build.rs", false)
  pair("echo shipped > scripts/verify-install.sh", false)
  check(not door.loads_same(F, repo, root, prev, ("0"):rep(40)), "an unknown target never matches")
  pair([[echo '{"schema":1,"directories":[],"files":["scripts/deploy-shipped.json"],"globs":[]}' > scripts/deploy-shipped.json]], false)
  pair("echo missed > ui/app.js", false)
  pair("echo '{}' > scripts/deploy-shipped.json", false)
  pair("echo unknown > docs/readme", false)
  must("rm -rf -- '" .. repo .. "'")
end

-- Resolve an abbreviation in Git, prove A with the factory's artifacts.tsv, then advance the checkout AND
-- origin/main before consuming the recorded request. Only --expected-sha survives this race.
do
  local run = dofile("lua/core/factory.lua").run
  local function q(s) return "'" .. s:gsub("'", "'\\''") .. "'" end
  local function must(cmd, cwd)
    local r = run(cmd, cwd)
    assert(r.code == 0, cmd .. ": " .. tostring(r.stderr))
    return (r.stdout:gsub("%s+$", ""))
  end
  local repo = must("mktemp -d")
  local commit = "git -c user.name=test -c user.email=t@example.invalid -c commit.gpgsign=false commit -qm "
  local main = "git update-ref refs/remotes/origin/main HEAD && git rev-parse origin/main"
  local root = host.getenv("WASM_AGENT_LUA_ROOT") or "."
  must("mkdir -p " .. q(repo .. "/scripts/lib") .. " && cp " .. q(root .. "/scripts/lib/deploy-target.sh") .. " " .. q(repo .. "/scripts/lib/"))
  local first = must("git init -q -b fixture && mkdir -p .git/wa-factory && echo A > version && git add version && " .. commit .. "A && " .. main, repo)
  must("printf '1\\tbuilt\\t%s\\tinstallable by download: yes\\n' " .. first .. " > .git/wa-factory/artifacts.tsv", repo)
  local guard = { "protocol retirement-status", 0, '{"id":"old","phase":"admitted","released":false}' }
  local F, ran = world({ guard })
  local stub = F.run
  F.repo = function() return repo end
  F.run = function(cmd)
    if cmd:match("^git %-C .+ rev%-parse ") then return run(cmd, repo) end
    if has(cmd, "wa_deploy_proven") then return run("WA_DEPLOY_PROVEN_CHECK=false " .. cmd, repo) end
    if has(cmd, "request deploy") then
      -- Record the shell-expanded argv as data. Never run a sentinel, even if the door regresses.
      must("printf '%s\\n' " .. cmd .. " >> request.argv", repo)
    end
    return stub(cmd)
  end
  local opts = door.parse("deploy", { "factory", "deploy", "--commit", first:sub(1, 12) })
  local a = door.deploy(F, opts)
  shaped(a, "deploy/exact blocked")
  local facts = table.concat(a.facts, "\n")
  check(a.code == 1 and has(facts, "prior_protocol_effect_unsettled") and not has(facts, "no release"),
    "a proven release with an open reservation is not a missing artifact")
  check(not did(ran, "request deploy") and not did(ran, "reconcile") and not did(ran, "retire-preinstall")
    and must("test ! -e request.argv && echo empty", repo) == "empty", "no pending effect, replay or retirement on the unsafe path")
  -- Control: the public no-commit door can still ask the tree under that very same guard.
  local default = door.deploy(F, door.parse("deploy", { "factory", "deploy" }))
  local tree = must("cat request.argv && mv request.argv tree.argv", repo)
  check(default.state == "requested" and not has(tree, "--expected-sha") and not has(table.concat(default.facts, "\n"), "no release"),
    "only the default may fall back, without mislabelling the downloadable artifact as absent")
  guard[3] = '{"id":"old","phase":"verified","released":true}'
  a = door.deploy(F, opts)
  local follow = "wa factory deploy --commit " .. first .. " --status"
  check(a.state == "requested" and a.next == follow and has(must("cat request.argv", repo), "Run: " .. follow),
    "both the follow-up and return prompt name the resolved commit")
  local second = must("echo B > version && git add version && " .. commit .. "B && " .. main, repo)
  local function execute(argv)
    local target = argv:match("%-%-expected%-sha\n(%x+)\n") or must("git rev-parse origin/main", repo)
    return must("git show " .. target .. ":version", repo)
  end
  local argv = must("cat request.argv", repo)
  check(first ~= second and execute(tree) == "B" and execute(argv) == "A" and has(argv, "--expected-sha\n" .. first .. "\n"),
    "execution after main moved selects A by its pin, B only for the intentional tree request")
  check(has(argv, "--owner\nmaster\n--session\nsess-1") and has(argv, "--if-no-pending"), "the pinned request keeps owner and session")
  a = door.deploy(F, { commit = first, status = true })
  check(a.state == "not installed" and a.next == "wa factory deploy --commit " .. first and must("cat request.argv", repo) == argv,
    "following A after main moved neither requests B nor replays A")
  must("rm -rf -- " .. q(repo))
end

-- A SESSION OLDER THAN ITS NODE (factory-steps-1-3 item A, 08/12): the install verifies, but the process asking runs
-- the tree it started with - the door says so instead of "installed".
do
  local saved_installed, saved_stale = INSTALLED, door.session_stale
  INSTALLED = MAIN:sub(1, 9)
  door.session_stale = function() return { stale = true, why = "this process runs an older tree than the one installed (bbbbbbbbb): 1 of 14 loaded module(s) differ (lua/core/codemode.lua); restart this session to run it" } end
  local F = world({})
  local a = door.deploy(F, {})
  shaped(a, "deploy/installed, stale session")
  check(a.state == "installed, this session is stale" and a.code == 0, "a session older than the install is named stale, not installed")
  check(has(table.concat(a.facts, "\n"), "lua/core/codemode.lua"), "with the module that differs")
  door.session_stale = function() return { stale = false, why = "x" } end
  a = door.deploy(world({}), {})
  check(a.state == "installed", "a fresh session still reads installed")
  INSTALLED, door.session_stale = saved_installed, saved_stale
end

do
  INSTALLED = MAIN:sub(1, 9)
  local F, ran = world({})
  local a = door.deploy(F, {})
  shaped(a, "deploy/installed")
  check(a.state == "installed" and a.code == 0 and a.next:find("^none %- ") ~= nil, "a node that runs the target and verifies is done: " .. a.next)
  check(not did(ran, "request deploy"), "and nothing is requested")
  F, ran = world({ { "verify-deployed.sh", 1, "verify-deployed: FAIL (1 of 17)" } })
  a = door.deploy(F, {})
  check(a.state == "installed, not verified" and a.code == 1, "an install that does not verify is not called installed")
  INSTALLED = ("c"):rep(40)
end
do
  local held = "  node:      up    port 8799  pid 1 (wa serve)\n    waiting  deploy  target commit " .. MAIN
    .. "  queued 2026-12-07T14:14:26Z (2m ago)  held: node busy; next: end the turn (no further tool calls) so the node goes idle\n"
    .. "  busy:      1 holder(s) of the node\n    busy     session 2e30f771  child completion 3m  working\n"
  local F, ran = world({ { "wa-sentinel' status", 0, held } })
  local a = door.deploy(F, {})
  shaped(a, "deploy/queued")
  check(a.state == "queued" and a.code == 0 and not did(ran, "request deploy"), "a request the sentinel holds is not asked a second time")
  local facts = table.concat(a.facts, "\n")
  check(has(facts, "held: node busy") and has(facts, "session 2e30f771"), "it says what holds it and who")
end
do
  local F, ran = world({ { "list-units 'wa-deploy-", 0, "wa-deploy-1796653292-2701010.service" } })
  local a = door.deploy(F, {})
  shaped(a, "deploy/installing")
  check(a.state == "installing" and not did(ran, "request deploy"), "an install that runs is not asked again")
end
do
  local last = "--- deploy unit wa-deploy-1 at 1 script /repo/.git/wa-factory/proven-pins/bbbbbbbbbbbb/scripts/deploy.sh reason x ---\n"
    .. "deploy: refused(parts_other_commit: binary 45738c11c60d, parts bbbbbbbbbbbb): that commit's tree"
  local F, ran = world({ { "--- deploy unit wa-deploy-", 0, last }, { "wa_deploy_proven", 0 } })
  local a = door.deploy(F, {})
  shaped(a, "deploy/refused")
  check(a.state == "refused" and a.code == 1 and not did(ran, "request deploy"), "a commit the last installer refused is not asked again as it stands")
  check(has(table.concat(a.facts, "\n"), "parts_other_commit"), "and the refusal is in the answer, not in a log nobody reads")
  F, ran = world({ { "--- deploy unit wa-deploy-", 0, last }, { "wa_deploy_proven", 0 } })
  a = door.deploy(F, { again = true })
  check(a.state == "requested" and did(ran, "request deploy"), "--again asks once more, on purpose")
end
do
  local F, ran = world({ { "wa_deploy_proven", 0 } })
  local a = door.deploy(F, {})
  shaped(a, "deploy/requested")
  check(a.state == "requested" and a.code == 0, "a released commit this node does not run is asked of the sentinel: " .. a.state)
  local asked = did(ran, "request deploy") or ""
  check(has(asked, "--if-no-pending") and has(asked, "--expected-sha " .. MAIN), "once, for the exact commit")
  check(has(asked, "--owner 'master'") and has(asked, "--session 'sess-1'"), "with the owner the node proved for the session that asks")
  check(a.next == "wa factory deploy --status", "and the next command reads the outcome, without asking again")
  -- THE GUARD IS READ BEFORE THE REQUEST, NOT AFTER: a reservation from an earlier install shuts the protocol path,
  -- and the refusal of a request is written a second later, where a door that only asks cannot see it.
  F, ran = world({ { "wa_deploy_proven", 0 },
    { "protocol retirement-status", 0, json.encode({ released = false, id = "1796653290903573511", phase = "admitted" }) },
    { "request deploy --if-no-pending --session", 0, "  requested deploy: /data/sentinel/requests/7-7-7.json" } })
  local a3 = door.deploy(F, {})
  shaped(a3, "deploy/guard read first")
  check(a3.state == "requested" and a3.code == 0, "an open reservation does not stop the door: " .. a3.state)
  check(has(table.concat(a3.facts, "\n"), "1796653290903573511"), "it names the reservation that shut the protocol path")
  check(not did(ran, "--expected-sha"), "and it never writes a protocol request that can only fail")
  check(did(ran, "request deploy --if-no-pending --session"), "it asks the tree path instead")
  -- And a settled reservation leaves the protocol path open.
  F, ran = world({ { "wa_deploy_proven", 0 },
    { "protocol retirement-status", 0, json.encode({ released = true, id = "x", phase = "verified" }) } })
  a3 = door.deploy(F, {})
  check(did(ran, "--expected-sha"), "a released reservation: the protocol path is asked, by its exact source")
  a3 = nil
  -- THE PROTOCOL PATH SHUT BY AN EARLIER RESERVATION: the door takes the tree path and says whose refusal sent it.
  F, ran = world({ { "wa_deploy_proven", 0 },
    { "request deploy --if-no-pending --expected-sha", 1, "", "  the sentinel refused it: prior_protocol_effect_unsettled:\"1796653290903573511-1124956-00000000000000000000\"; reconcile, never replay" },
    { "request deploy --if-no-pending --session", 0, "  requested deploy: /data/sentinel/requests/9-9-9.json" } })
  a = door.deploy(F, {})
  shaped(a, "deploy/tree path after the guard")
  check(a.state == "requested" and a.code == 0, "a reservation from an earlier install does not stop the door: " .. a.state)
  local facts2 = table.concat(a.facts, "\n")
  check(has(facts2, "prior_protocol_effect_unsettled") or has(facts2, "1796653290903573511"), "it names the reservation that shut it")
  check(has(facts2, "tree path"), "and says which path it took instead")
  check(did(ran, "request deploy --if-no-pending --session"), "the tree request carries no expected sha")
  -- AND A COMMIT NO RELEASE INSTALLS IS NOT A DEAD END EITHER: the tree path builds it.
  local F2, ran2 = world({})
  local a2 = door.deploy(F2, {})
  shaped(a2, "deploy/not released, tree path")
  check(a2.state == "requested" and did(ran2, "request deploy --if-no-pending --session"), "no release: the tree path is asked, which builds it")
  check(has(table.concat(a2.facts, "\n"), "no release installs"), "and it says the protocol path would have refused it")
  F, ran = world({ { "wa_deploy_proven", 0 }, { "/session/owner", 0, "" } })
  a = door.deploy(F, {})
  shaped(a, "deploy/owner unknown")
  check(a.state == "owner unknown" and a.code == 1 and not did(ran, "request deploy"), "an owner the node did not prove is never guessed")
  F, ran = world({ { "wa_deploy_proven", 0 }, { "lane-owner.mjs' whoami", 0, json.encode({ session_why = "unknown" }) } })
  a = door.deploy(F, {})
  check(a.state == "session unknown" and a.code == 1 and not did(ran, "request deploy"), "and neither is the session")
  F, ran = world({ { "wa_deploy_proven", 0 }, { "wa-sentinel' request deploy", 1, "", "owner_mismatch: no request was written" } })
  a = door.deploy(F, {})
  shaped(a, "deploy/request refused")
  check(a.state == "request refused" and a.code == 1 and has(table.concat(a.facts, "\n"), "owner_mismatch"), "a refusal at the sentinel's door is carried in its words")
end

-- ------------------------------------------------------------------------------------------------------- next
do
  INSTALLED = MAIN
  local a = door.next((world({})))
  shaped(a, "next/up to date")
  check(a.state == "up to date" and a.next:find("^none %- ") ~= nil, "a node on main has nothing due")
  INSTALLED = ("c"):rep(40)
  a = door.next((world({ { "wa_deploy_proven", 0 } })))
  shaped(a, "next/deploy")
  check(a.next == "wa factory deploy", "a release of main that is not installed: deploy is due")
  a = door.next((world({})))
  shaped(a, "next/release")
  check(a.next == "wa factory release", "a main no release installs: release is due")
  -- A LUA-ONLY RELEASE IS A RELEASE TO NEXT TOO (factory-boring item 7, 14/12: next still said `wa factory release`).
  a = door.next((world({}, with({ base = MAIN, run = "release-2", result = "done",
    plan = { category = "lua-scripts-only", lua_only = "lua_only: 0 component bytes, no node release" } }))))
  shaped(a, "next/lua only")
  check(a.state == "a Lua-only release waits to be installed" and a.next == "wa factory deploy", "a finished Lua-only cut of main: deploy is due, not release: " .. a.state)
  -- and one that did not finish is no release
  a = door.next((world({}, with({ base = MAIN, run = "release-2", result = "stopped", plan = { lua_only = "x" } }))))
  check(a.next == "wa land status --run release-2", "a Lua-only stop missing its step needs inspection: " .. a.next)
end

-- The proof lock can be lost after subscribing. The losing call must cancel
-- only its own provisional listener, and never reuse the winner's attempt.
do
  local saved, watches, cancels = door.watch_proof, 0, 0
  door.watch_proof = function()
    watches = watches + 1
    return {attempt='attempt-'..watches, wake='sub-'..watches, cancel=function() cancels=cancels+1; return {ok=true} end}
  end
  for _, code in ipairs({0,73,1}) do
    local F, ran = world({{'setsid -f',code}})
    local result = door.land(F, {branch='change/x'})
    check(has(did(ran,'setsid -f'),'WA_FACTORY_PROOF_ATTEMPT') and has(did(ran,'setsid -f'),'attempt-'..watches), 'new proof receives attempt id')
    check(cancels == watches-1, 'only a failed launch cancels the subscription')
    if code == 0 then check(has(table.concat(result.facts,' '),'owner wake sub-1'), 'door confirms owner wake') end
  end
  local F = world({{'kill -0 4242',0}}, {['/data/factory/prove-aaaaaaaaaaaa.pid']='4242 900'})
  door.land(F,{branch='change/x'})
  check(watches==3,'joining an existing proof does not register another wake')
  door.watch_proof = saved
end

-- ------------------------------------------------------------------------------ the session an operation exported
do
  -- factory-boring item 10 (14/12): from a managed operation, land answered "session unknown". The id the operations
  -- supervisor exported (WA_OPERATION_SESSION) is named to whoami; --session still wins.
  local saved = door.exported_session
  door.exported_session = function() return "sess-op" end
  local green = { ["/data/factory/proofs-1000.json"] = json.encode({ { sha = SHA, verdict = "green", seconds = 456 } }) }
  local F, ran = world({ { "lane-owner.mjs' request", 0, "queued #9" } }, green)
  local a = door.land(F, { branch = "change/x" })
  check(did(ran, "whoami --json --session 'sess-op'") ~= nil, "the exported session is named to whoami: " .. tostring(did(ran, "whoami")))
  check(a.state == "requested", "and the land goes on: " .. a.state)
  F, ran = world({ { "lane-owner.mjs' request", 0, "queued #9" } }, green)
  door.land(F, { branch = "change/x", session = "sess-typed" })
  check(did(ran, "whoami --json --session 'sess-typed'") ~= nil, "a typed --session still wins")
  door.exported_session = function() return nil end
  F, ran = world({ { "lane-owner.mjs' request", 0, "queued #9" } }, green)
  door.land(F, { branch = "change/x" })
  check(did(ran, "whoami --json") ~= nil and not did(ran, "whoami --json --session"), "nothing exported: whoami reads the lineage, as before")
  door.exported_session = saved
end

-- ------------------------------------------------------------------------------------------- the ledger's hints
do
  -- factory-boring item 8 (14/12): the hint text comes from the ledger, and no sample is said as such.
  check(door.median_hint({ 600, 1500, 900 }, "a proof", "src") == "a proof took a median 15 min over the last 3 (src)", "a median of the samples, in minutes past 2 min")
  check(door.median_hint({ 30, 50 }, "x", "src") == "x took a median 40 s over the last 2 (src)", "an even count averages the middle two")
  check(door.median_hint({}, "a cut", "src") == "a cut: no measurement in src yet", "no sample: no number")
  local many = {}
  for index = 1, 30 do many[index] = index <= 10 and 9999 or 60 end
  check(door.median_hint(many, "x", "s") == "x took a median 60 s over the last 20 (s)", "only the newest 20 samples count")
  -- A proof running: the note is the median of the proof ledger the door already read.
  local proofs = { ["/data/factory/proofs-1000.json"] = json.encode({ { sha = MAIN, verdict = "green", seconds = 1500 }, { sha = MAIN, verdict = "red", seconds = 600 }, { sha = MAIN, seconds = 900 } }),
    ["/data/factory/prove-aaaaaaaaaaaa.pid"] = "4242 900\n" }
  local a = door.land((world({ { "kill -0 4242", 0 } }, proofs)), { branch = "change/x" })
  check(a.state == "proving" and a.note == "a proof took a median 15 min over the last 3 (landing-queue history --proves); this only reads", "the proving note is the proof ledger's median: " .. tostring(a.note))
  -- Health judging: the note is health.log's phases, summed per verdict.
  local log = table.concat({
    "2026-12-13T23:56:33Z factory-health: 597d418c917c phases: waited 0s, suite 755s, confirm 0s (0 alone run(s)), bisect 0s",
    "2026-12-14T12:26:23Z factory-health: 0557bf1491f0 phases: waited 0s, suite 2171s, confirm 59s (1 alone run(s)), bisect 0s",
    "2026-12-14T13:41:33Z factory-health: 551eebdb0267 phases: waited 0s, suite 1939s, confirm 0s (0 alone run(s)), bisect 0s" }, "\n")
  local files = { ["/repo/.git/wa-factory/health.log"] = log, ["/repo/.git/wa-factory/health.pid"] = "77\n" }
  a = door.release((world({ { "kill -0 -- -77", 0 } }, files)), {})
  check(a.state == "health is judging" and a.note == "a health verdict took a median 32 min over the last 3 (health.log phases); this only reads", "the health note is health.log's median: " .. tostring(a.note))
end

-- ------------------------------------------------------------------------------------------------- arguments
do
  local opts, why = door.parse("land", { "factory", "land", "change/x", "--approve", "--session", "s-1" })
  check(opts and opts.branch == "change/x" and opts.approve == true and opts.session == "s-1", "land reads its branch and its flags")
  opts, why = door.parse("land", { "factory", "land", "change/x", "--nope" })
  check(opts == nil and has(why, "--nope"), "an argument a door does not declare is refused by name")
  opts, why = door.parse("land", { "factory", "land", "a", "b" })
  check(opts == nil and has(why, "b"), "and so is a second branch")
  opts, why = door.parse("deploy", { "factory", "deploy", "--commit" })
  check(opts == nil and has(why, "needs a value"), "a flag with no value is said")
  opts, why = door.parse("release", { "factory", "release", "change/x" })
  check(opts == nil, "release takes no branch")
  opts = door.parse("next", { "factory", "next" })
  check(type(opts) == "table", "next takes nothing")
end

if failed > 0 then
  print("factory door: " .. failed .. " of " .. checks .. " checks FAILED")
  os.exit(1)
end
print("factory door ok (" .. checks .. " checks)")
