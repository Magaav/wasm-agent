-- `wa factory release` -- THE GATE ACCEPTS FACTORY HEALTH'S VERDICT FOR THE SAME TREE (Fable 01/12, item 3).
--
-- WHY. A cut of a commit health had just judged green paid for the whole suite again: the gate could keep a green
-- check across runs of its OWN kind (M.gate_history, from `wa land` journals) and from nowhere else, and the last
-- five cuts' gates took 1073-1434 s on trees health had already proved. Measured 01/12: health judged 644df553
-- green while main had already moved to e36aa170 - a merge commit - so the cut could not even NAME the judged
-- commit, and the verdict it could read was never about the bytes it shipped.
--
-- WHAT THIS ROW PROVES: M.health_log reads the log factory-health.sh writes; M.health_verdict takes the LAST
-- judgement per commit; M.health_gate_keep keeps the gate only when the judged commit's TREE is the tree the run
-- ships (a different commit with the same tree is the same bytes - the merge-commit case), and refuses by name
-- when the tree was never judged green; and impl.gate RECORDS the keep - one row per check, kept_from=health,
-- the verdict line itself in the row and in journal.gate_health - without running a single check.
--
--   WA_SCRIPT=scripts/test-release-gate-keeps-health.lua wa --db /tmp/wa-rgkh.db

local why_home = dofile("scripts/lib/scratch-home.lua").guard("test-release-gate-keeps-health.lua")
if why_home then print("REFUSED " .. why_home); os.exit(2) end

local land = dofile("lua/core/land.lua")
local failed, n = 0, 0
local function ok(cond, what, detail)
  n = n + 1
  if cond then print("ok - " .. what)
  else failed = failed + 1; print("FAIL " .. what .. (detail and (": " .. tostring(detail)) or "")) end
end
local function sh(cmd)
  local r = land.exec(cmd, "", 120)
  return (r.stdout or ""):gsub("%s+$", ""), r.code
end
local function q(text) return "'" .. tostring(text):gsub("'", "'\\''") .. "'" end
local function contains(text, want) return tostring(text or ""):find(want, 1, true) ~= nil end

ok(type(land.health_gate_keep) == "function", "land.lua answers health_gate_keep")
if type(land.health_gate_keep) ~= "function" then print("release-gate-keeps-health: " .. n .. " checks, " .. failed .. " failed"); os.exit(1) end

-- ---------------------------------------------------------------- a fixture repository
-- Two EMPTY commits (which git gives the SAME tree object: the merge-commit case, measured 01/12) and one commit
-- that adds a file (a tree health will not have judged).
local repo = sh("mktemp -d")
local function commit(message, path)
  local touched = ""
  if path then touched = "printf 'x\\n' > " .. q(path) .. " && git add " .. q(path) .. " && " end
  sh("cd " .. q(repo) .. " && " .. touched .. "git -c user.name=t -c user.email=t@t commit -q --allow-empty -m " .. q(message))
  return sh("git -C " .. q(repo) .. " rev-parse HEAD")
end
sh("git -C " .. q(repo) .. " init -q")
local a = commit("a")
local b = commit("b")
local c = commit("c", "only-here.txt")
local ta, tb, tc = land.commit_tree(repo, a), land.commit_tree(repo, b), land.commit_tree(repo, c)
ok(ta and tb and tc and ta == tb and ta ~= tc,
  "the fixture has two commits on one tree object and a third on another", (ta or "?") .. " " .. (tb or "?") .. " " .. (tc or "?"))

local A, C = a:sub(1, 12), c:sub(1, 12)
local green = "2026-12-01T15:13:14Z factory-health: " .. A .. " judged: 0 reverted, 0 not reverted, 2 flaky, 0 blocking green"
local red = "2026-12-01T14:35:09Z factory-health: " .. C .. " judged: 1 reverted, 0 not reverted, 0 flaky, 1 blocking green"
local earlier_red = "2026-12-01T10:00:00Z factory-health: " .. A .. " judged: 0 reverted, 0 not reverted, 0 flaky, 2 blocking green"
local log = earlier_red .. "\n" .. red .. "\n" .. green .. "\n"

-- ---------------------------------------------------------------- the readers
ok(land.health_verdict(log, A) == green, "the LAST judgement for a commit is its verdict", land.health_verdict(log, A))
ok(land.health_verdict(log, "ffffffffffff") == nil, "a commit the log never names has no verdict")
ok(land.health_is_green(green) == true and land.health_is_green(red) == false, "green is '0 blocking green' and nothing else")
ok(land.health_is_green(nil) == false, "a missing verdict is not a green one")
ok(land.commit_tree(repo, C) == tc, "commit_tree answers the tree a commit carries")

-- The log factory-health.sh writes, in the git dir of the checkout the run names.
sh("mkdir -p " .. q(repo .. "/.git/wa-factory") .. " && printf '%s\\n' " .. q(green) .. " > " .. q(repo .. "/.git/wa-factory/health.log"))
ok(contains(land.health_log(repo), A), "<git common dir>/wa-factory/health.log is what health_log reads")
ok(not contains(land.health_log(sh("mktemp -d")), A), "a checkout health never wrote a log for answers an empty log")

-- ---------------------------------------------------------------- the decision
local function run_of(id, commit_sha, tree_sha)
  return { id = id, tree = repo, journal = { run = id, release = true, repo = repo, tree = repo,
    tree_commit = commit_sha, tree_sha = tree_sha } }
end
local kept, why = land.health_gate_keep(run_of("k1", a, ta), log)
ok(kept and kept.commit == a and kept.tree_sha == ta and kept.verdict == green,
  "a cut of the judged commit keeps the gate, with the verdict line", why)
kept, why = land.health_gate_keep(run_of("k2", b, tb), log)
ok(kept and kept.commit == a,
  "a cut of ANOTHER commit on the same tree object keeps it too (the merge case of 01/12), naming the judged commit", why)
kept, why = land.health_gate_keep(run_of("k3", c, tc), log)
ok(kept == nil and contains(why, tc:sub(1, 12)), "a tree health judged red does not keep the gate, and the why names the tree", why)
kept, why = land.health_gate_keep(run_of("k4", c, "0123456789abcdef0123456789abcdef01234567"), log)
ok(kept == nil and contains(why, "0123456789ab"), "a tree nothing green judged does not keep the gate, and the why names it", why)
kept, why = land.health_gate_keep({ id = "k5", journal = { run = "k5", release = true, repo = repo } }, log)
ok(kept == nil and contains(why, "no tree"), "a run that records no tree keeps nothing", why)
kept, why = land.health_gate_keep(run_of("k6", a, ta), "")
ok(kept == nil, "an empty health log keeps nothing (a cut on a node health never ran still gates)", why)

-- A FULLY CLEAN TIP (Fable 01/12 22:35Z): health's only line for it was "green on the full suite" (no "judged:"
-- line on that path until then) - measured: 6cb0f44c6c2e, the cut refused release_commit_not_judged. It is a green
-- verdict with no red behind it: the gate keeps, with empty reds and no allow file.
local clean = "2026-12-01T22:29:34Z factory-health: " .. C .. " green on the full suite: artifact requested for the release lane"
local clean_log = red .. "\n2026-12-01T22:04:26Z factory-health: measuring " .. C .. " (previous " .. A .. ")\n" .. clean .. "\n" ..
  "2026-12-01T22:29:34Z factory-health: " .. C .. ": no row turned red since " .. A .. "\n"
ok(land.health_verdict(clean_log, C) == clean and land.health_is_green(clean), "a fully clean tip's full-green line is its verdict, and green")
kept, why = land.health_gate_keep(run_of("k7", c, tc), clean_log)
ok(kept and kept.commit == c and kept.verdict == clean and #(kept.reds or {}) == 0 and not kept.hole,
  "a fully clean tip keeps the gate: empty reds and no hole, so no allow-list entry is needed",
  why or (kept and ("commit " .. tostring(kept.commit) .. " verdict " .. tostring(kept.verdict) .. " reds " .. #(kept.reds or {}) ..
    " hole " .. tostring(kept.hole) .. " allow " .. tostring(kept.allow_file))))
kept, why = land.health_gate_keep(run_of("k8", c, tc), clean_log .. "2026-12-01T22:40:00Z factory-health: " .. C ..
  " judged: 1 reverted, 0 not reverted, 0 flaky, 1 blocking green\n")
ok(kept == nil, "a LATER red verdict for the same sha still wins over its full-green line", why)
kept, why = land.health_gate_keep(run_of("k9", c, tc), clean_log .. "2026-12-01T22:50:00Z factory-health: " .. A ..
  " judged: 0 reverted, 0 not reverted, 3 flaky, 2 blocking green\n")
ok(kept and kept.commit == c, "another tip's later verdict does not hide this sha's own (the last line FOR THAT SHA decides)", why)
-- THE FALLBACK SCAN TAKES EACH SHA'S LAST VERDICT, not any green line it ever had: with judged lines only, a green
-- verdict for C followed by a red one for C must not keep the gate through the "another commit, same tree" scan.
kept, why = land.health_gate_keep(run_of("k10", b, tc), "2026-12-01T20:00:00Z factory-health: " .. C ..
  " judged: 0 reverted, 0 not reverted, 0 flaky, 0 blocking green\n2026-12-01T21:00:00Z factory-health: " .. C ..
  " judged: 1 reverted, 0 not reverted, 0 flaky, 1 blocking green\n")
ok(kept == nil, "a sha whose LAST verdict is red keeps nothing through the same-tree scan, whatever green it had before", kept and kept.verdict)
ok(land.health_verdict_sha("factory-health: " .. C .. " green on the full suite: x") == nil,
  "the full-green form counts only with health's timestamped prefix")

-- ---------------------------------------------------------------- the gate RECORDS the keep and runs no check health ran
-- discrimination is not run by health's full run (M.HEALTH_RUNS), so the gate runs it: the fixture gives it a
-- script that passes, so a row below can tell "ran here" from "kept from health".
sh("mkdir -p " .. q(repo .. "/scripts") .. " && printf '#!/bin/bash\\necho discriminates-fixture\\nexit 0\\n' > " .. q(repo .. "/scripts/test-discriminates.sh"))
local function gate_run(id, extra)
  land.exec("mkdir -p " .. q(land.run_dir(id) .. "/evidence"), "", 60)
  local journal = { run = id, release = true, repo = repo, tree = repo, tree_commit = b, tree_sha = tb,
    plan = { checks = { "prompt-docs" } } }
  for key, value in pairs(extra or {}) do journal[key] = value end
  return { id = id, tree = repo, journal = journal }
end
local run = gate_run("keepA")
local passed, result = land.impl.gate(run, {})
ok(passed == true, "the gate passes on a health-green tree without running the suite (" ..
  tostring(result and (result.error or result.detail)) .. ")")
ok(contains(result and result.detail, "kept from factory health"), "and says it kept health's verdict", result and result.detail)
ok(contains(result and result.detail, A), "naming the commit health judged", result and result.detail)
local rows = run.journal.gate or {}
local asked = land.gate_checks(run, {})
ok(#rows == #asked and #rows >= 1, "one row per check the plan asked for", #rows .. " of " .. #asked)
local right = #rows > 0
for _, row in ipairs(rows) do
  local from_health = row.kept == true and row.kept_from == "health"
  if from_health ~= (land.HEALTH_RUNS[row.name] == true) then right = false end
end
ok(right, "a check health ran is kept from health; every other check ran here (none is kept from health)")
do
  local ev = land.exec("cat " .. q(land.run_dir("keepA") .. "/evidence/gate.log") .. " 2>/dev/null", "", 30).stdout or ""
  ok(contains(ev, "gate: KEPT") and not contains(ev, "did not keep"), "a partly-kept gate's evidence says KEPT and never 'did not keep'", ev:sub(1, 300))
end
ok(rows[1] and rows[1].kept == true and rows[1].kept_from == "health", "the row is marked kept, from health")
ok(rows[1] and rows[1].health == green, "and carries the verdict line itself", rows[1] and rows[1].health)
ok(rows[1] and tostring(rows[1].key) == "", "a health row has no suite identity, so no later run can inherit it as one")
ok(run.journal.gate_health and run.journal.gate_health.verdict == green and run.journal.gate_health.commit == a
  and run.journal.gate_health.tree_sha == tb,
  "the journal keeps the verdict, the judged commit (a, not the merge b) and this run's tree",
  run.journal.gate_health and (tostring(run.journal.gate_health.commit) .. " / " .. tostring(run.journal.gate_health.tree_sha)))
local evidence_file = io.open(land.evidence_path("keepA", "gate"), "r")
local evidence_text = evidence_file and evidence_file:read("a") or ""
if evidence_file then evidence_file:close() end
ok(contains(evidence_text, "gate: KEPT"), "and the gate's own evidence says which verdict it kept", land.evidence_path("keepA", "gate"))

-- A CHECK LIST NAMED BY HAND IS A HUMAN ASKING FOR THE ROWS: the keep must not swallow it.
local named = gate_run("keepB")
local named_passed, named_result = land.impl.gate(named, { checks = { { name = "prompt-docs", command = "exit 1", timeout = 30 } } })
ok(named_passed == false and tostring(named_result and named_result.error):find("gate_failed") ~= nil,
  "a --checks round runs its checks on the same tree instead of keeping health's verdict", named_result and (named_result.error or named_result.detail))
ok(named.journal.gate_health == nil, "and records no health keep")

-- ---------------------------------------------------------------- THE REDS BEHIND THE VERDICT (amendment 17:04Z)
-- "0 blocking green" is about the reds health CONFIRMED alone. A red whose confirm ran 0 rows ("flaky (alone
-- 0/0)") was proved nothing about, and 01/12's verdict was exactly that shape: factory-locks and fast-skip-count
-- waved through 0/0, and the cut's own gate then stopped on fast-skip-count. Such a verdict is kept only when
-- EVERY full-run red behind it is named in the repository's allow-list, and the reds and the reason are carried.
local OLD = "aaaabbbbcccc"
local run_log = table.concat({
  "2026-12-01T10:00:00Z factory-health: measuring " .. OLD .. " (previous ddddeeeeffff)",
  "2026-12-01T10:05:00Z factory-health: scripts/test-an-earlier-run.lua: flaky (alone 0/0), not acted on and not blocking green",
  "2026-12-01T10:06:00Z factory-health: " .. OLD .. " judged: 0 reverted, 0 not reverted, 1 flaky, 0 blocking green",
  "2026-12-01T15:13:00Z factory-health: measuring " .. b:sub(1, 12) .. " (previous " .. A .. ")",
  "2026-12-01T15:08:30Z factory-health: factory-locks: flaky (alone 0/0), not acted on and not blocking green",
  "2026-12-01T15:13:13Z factory-health: fast-skip-count: flaky (alone 0/0), not acted on and not blocking green",
  "2026-12-01T15:13:14Z factory-health: " .. A .. " judged: 0 reverted, 0 not reverted, 2 flaky, 0 blocking green",
}, "\n")
local verdict = "2026-12-01T15:13:14Z factory-health: " .. A .. " judged: 0 reverted, 0 not reverted, 2 flaky, 0 blocking green"

local reds, why_reds = land.health_run_reds(run_log, verdict)
ok(reds and #reds.rows == 2, "the full-run reds of THIS verdict are read, and only its own run's", why_reds)
ok(reds and reds.rows[1].name == "factory-locks" and reds.rows[2].name == "fast-skip-count",
  "each red by name, in the order health reported them")
ok(reds and reds.rows[1].alone == 0 and reds.rows[1].total == 0 and reds.hole == true,
  "and a confirm that ran 0 rows is flagged as a hole")
local no_earlier = true
for _, red in ipairs((reds or {}).rows or {}) do
  if red.name == "scripts/test-an-earlier-run.lua" then no_earlier = false end
end
ok(no_earlier, "an earlier run's red does not leak into this verdict's section")

local function allow_file(names)
  land.exec("mkdir -p " .. q(repo .. "/scripts"), "", 60)
  local f = io.open(repo .. "/scripts/factory-health-allow.txt", "w")
  f:write("# rows a full run may report red, with the reason\n")
  for _, name in ipairs(names) do f:write(name .. "   # the reason this one is allowed\n") end
  f:close()
end

allow_file({ "factory-locks", "fast-skip-count" })
local allowed, allowed_why = land.health_gate_keep(run_of("k7", b, tb), run_log)
ok(allowed ~= nil, "a verdict with a 0-row confirm is kept when every red is allow-listed", allowed_why)
ok(allowed and #allowed.reds == 2 and allowed.hole == true, "and it carries the reds and the fact of the hole")
ok(allowed and allowed.allow_file and allowed.allow_file:find("scripts/factory-health-allow.txt", 1, true) ~= nil,
  "and names the allow-list it read", allowed and allowed.allow_file)
local keep_text = land.health_keep_text(allowed or {})
ok(contains(keep_text, "factory-locks (alone 0/0)") and contains(keep_text, "fast-skip-count"),
  "the sentence a reader gets prints the reds and how each was confirmed", keep_text)
ok(contains(keep_text, "0-row confirm"), "and says why they were allowed", keep_text)

allow_file({ "factory-locks" })
local refused, refused_why = land.health_gate_keep(run_of("k8", b, tb), run_log)
ok(refused == nil and contains(refused_why, "fast-skip-count") and contains(refused_why, "is not named in"),
  "a red the allow-list does not name REFUSES the keep, by name", refused_why)
land.exec("rm -f " .. q(repo .. "/scripts/factory-health-allow.txt"), "", 60)
-- NOTHING ALLOWED MEANS NOWHERE: the tree, the checkout AND the lane's own Lua root are all asked (the last one is
-- what makes a resume on a tree older than this file possible), so the refusal is proved with all three empty.
local bare_root = sh("mktemp -d")
local bare_getenv = host.getenv
host.getenv = function(name)
  if name == "WASM_AGENT_LUA_ROOT" then return "" end
  return bare_getenv(name)
end
refused, refused_why = land.health_gate_keep({ id = "k9", journal = { release = true, repo = repo,
  tree = bare_root, tree_commit = b, tree_sha = tb } }, run_log)
host.getenv = bare_getenv
ok(refused == nil and contains(refused_why, "named in no"),
  "and with no allow-list anywhere nothing is allowed", refused_why)
sh("rm -rf " .. q(bare_root))

-- A CONFIRM THAT REALLY RAN needs no allow-list: health proved that one flaky. Its line is a COUNT (mission
-- health-confirm-runs-rows, 14/12): "green alone g/r" - g green of r alone runs that ran the row. The older
-- "alone a/b" was two EXIT CODES (0 green), so it cannot prove a run: it is always a hole, 1/1 included.
local function one_red(shape)
  return table.concat({
    "2026-12-01T16:00:00Z factory-health: measuring " .. b:sub(1, 12) .. " (previous " .. A .. ")",
    "2026-12-01T16:05:00Z factory-health: fast: flaky (" .. shape .. "), not acted on and not blocking green",
    "2026-12-01T16:06:00Z factory-health: " .. A .. " judged: 0 reverted, 0 not reverted, 1 flaky, 0 blocking green",
  }, "\n")
end
for _, shape in ipairs({ "alone 1/1", "alone 0/0", "green alone 0/0", "green alone 0/2", "green alone 1/0" }) do
  local held, held_why = land.health_gate_keep(run_of("k10" .. shape:gsub("%W", ""), b, tb), one_red(shape))
  ok(held == nil and contains(held_why, "ran 0 rows"), "a confirm '" .. shape .. "' proves no run and keeps nothing without the allow-list", held_why)
end
local confirmed = table.concat({
  "2026-12-01T16:00:00Z factory-health: measuring " .. b:sub(1, 12) .. " (previous " .. A .. ")",
  "2026-12-01T16:05:00Z factory-health: fast: flaky (green alone 1/2), not acted on and not blocking green",
  "2026-12-01T16:06:00Z factory-health: " .. A .. " judged: 0 reverted, 0 not reverted, 1 flaky, 0 blocking green",
}, "\n")
local really, really_why = land.health_gate_keep(run_of("k10", b, tb), confirmed)
ok(really ~= nil and really.hole == false and #really.reds == 1,
  "a red confirmed by a real run is flaky without any allow-list entry", really_why)
ok(contains(land.health_keep_text(really or {}), "green again alone"),
  "and the sentence says the confirm really ran it", land.health_keep_text(really or {}))

-- THE GATE carries them: the journal and the step's detail name the reds and the reason.
allow_file({ "factory-locks", "fast-skip-count" })
sh("printf '%s\n' " .. q(run_log) .. " > " .. q(repo .. "/.git/wa-factory/health.log"))
local reds_run = gate_run("keepC")
local reds_passed, reds_result = land.impl.gate(reds_run, {})
ok(reds_passed == true, "the gate keeps a verdict whose reds are allow-listed (" ..
  tostring(reds_result and (reds_result.error or reds_result.detail)) .. ")")
local recorded = reds_run.journal.gate_health or {}
ok(#(recorded.reds or {}) == 2 and recorded.hole == true, "the journal records the reds and the hole", #(recorded.reds or {}))
ok(contains(tostring(recorded.why), "factory-locks (alone 0/0)"), "and the reason, as a sentence", recorded.why)
ok(contains(tostring(recorded.allow_file), "factory-health-allow.txt"), "with the allow-list it read", recorded.allow_file)
ok(contains(tostring(reds_result and reds_result.detail), "factory-locks") and
  contains(tostring(reds_result and reds_result.detail), "fast-skip-count"),
  "and the gate step's own detail names them", reds_result and reds_result.detail)

-- THE LANE'S OWN CODE ANSWERS WHEN THE TREE PREDATES THE FILE: 01/12's 644df553 was judged before this list existed,
-- and a cut resumed on it must still be judgeable - the lane runs THIS Lua, so its own tree is the last place read.
land.exec("rm -f " .. q(repo .. "/scripts/factory-health-allow.txt"), "", 60)
local lane_root = sh("mktemp -d")
sh("mkdir -p " .. q(lane_root .. "/scripts") .. " && printf '%s\n' 'factory-locks  # lane allow-list' 'fast-skip-count  # lane allow-list' > " ..
  q(lane_root .. "/scripts/factory-health-allow.txt"))
local real_getenv = host.getenv
host.getenv = function(name)
  if name == "WASM_AGENT_LUA_ROOT" then return lane_root end
  return real_getenv(name)
end
local from_lane, from_lane_why = land.health_gate_keep(run_of("k11", b, tb), run_log)
host.getenv = real_getenv
ok(from_lane ~= nil, "a tree with no allow-list falls back to the lane's own code, not to a refusal", from_lane_why)
ok(from_lane and contains(tostring(from_lane.allow_file), lane_root), "and says which copy of the list it read",
  from_lane and from_lane.allow_file)
sh("rm -rf " .. q(lane_root))

-- --gate-full IS THE OLD BEHAVIOUR: the gate itself, never the kept verdict.
local forced = gate_run("keepD")
local forced_passed, forced_result = land.impl.gate(forced, { gate_full = true,
  checks = { { name = "prompt-docs", command = "exit 1", timeout = 30 } } })
ok(forced_passed == false and tostring(forced_result and forced_result.error):find("gate_failed") ~= nil,
  "--gate-full runs the gate instead of keeping the verdict", forced_result and (forced_result.error or forced_result.detail))
ok(forced.journal.gate_health == nil, "and records no health keep")
local forced_evidence = io.open(land.evidence_path("keepD", "gate"), "r")
local forced_text = forced_evidence and forced_evidence:read("a") or ""
if forced_evidence then forced_evidence:close() end
ok(contains(forced_text, "NOT kept: --gate-full"), "and the evidence says which flag asked for the long way", forced_text)

-- The flag exists in the CLI, travels with a resume, and the allow-list ship with the tree.
local source = io.open("lua/core/land.lua"):read("a") or ""
ok(contains(source, 'flag == "--gate-full" then'), "the CLI parses --gate-full")
ok((source:match("local START_KEYS = (%b{})") or ""):find('"gate_full"', 1, true) ~= nil,
  "and --gate-full is a start key, so a resumed cut keeps its intent")
ok(contains(source, 'M.HEALTH_ALLOW_FILE = "scripts/factory-health-allow.txt"'),
  "the allow-list is one named file in the repository")
local shipped = io.open("scripts/factory-health-allow.txt"):read("a") or ""
ok(contains(shipped, "factory-locks") and contains(shipped, "fast-skip-count"),
  "and this repository's own allow-list names the two rows measured on 01/12")

-- THE RACE OF 08/12: the record says green and the log does not have the line yet. The keep asks the record first,
-- exactly as the cut's admission does (M.health_verdict_text), so the gate is kept instead of re-run.
do
  local record_path = sh("mktemp")
  local file = io.open(record_path, "w")
  file:write('{"schema":1,"sha":"' .. a .. '","at":"2026-12-08T23:39:33Z","ok":true,"verdict":"green","counts":{"checks":746,"passed":744,"failed":0,"skipped":2},"failed":[]}')
  file:close()
  local saved_path, saved_log = land.health_record_path, land.health_log
  land.health_record_path = function() return record_path end
  land.health_log = function() return "" end  -- the log has no line for it yet
  local kept_now, why_now = land.health_gate_keep(run_of("k-race", a, ta))
  ok(kept_now ~= nil and kept_now.commit == a, "a commit the RECORD judged green is kept even before the log has its line (the 08/12 race)", why_now)
  -- ...and a red record is never kept, whatever the log says.
  file = io.open(record_path, "w")
  file:write('{"schema":1,"sha":"' .. a .. '","at":"t","ok":false,"verdict":"red","counts":{"failed":1},"failed":[{"name":"scripts/test-x.lua"}]}')
  file:close()
  land.health_log = function() return "2026-12-08T23:42:23Z factory-health: " .. a:sub(1, 12) .. " judged: 0 reverted, 0 not reverted, 0 flaky, 0 blocking green\n" end
  kept_now, why_now = land.health_gate_keep(run_of("k-red", a, ta))
  ok(kept_now == nil, "a red record about that commit is not overruled by an older green line in the log", why_now)
  land.health_record_path, land.health_log = saved_path, saved_log
  os.remove(record_path)
end
sh("rm -rf " .. q(repo))
-- ONLY WHAT HEALTH RAN IS KEPT (Fable's read 01/12): of the six gate checks health's full run executes fast and
-- prompt-docs; the other four run in the gate even when the verdict is green.
do
  local land_mod = dofile("lua/core/land.lua")
  local six = {}
  for _, n in ipairs({ "cargo-codemode", "cargo-wa-whatsapp", "codemode-component", "discrimination", "fast", "prompt-docs" }) do six[#six + 1] = { name = n } end
  local covered, rest = land_mod.health_split(six)
  local c, r = table.concat(land_mod.check_names(covered), ","), table.concat(land_mod.check_names(rest), ",")
  ok(c == "fast,prompt-docs", "a green verdict keeps only the checks health ran: fast and prompt-docs", c)
  ok(r == "cargo-codemode,cargo-wa-whatsapp,codemode-component,discrimination", "a check health does not run is run by the gate even when the verdict is green", r)
  local fastsh = io.open("scripts/fast.sh"):read("a")
  local pd
  for _, check in ipairs(land_mod.DEFAULT_CHECKS or {}) do if check.name == "prompt-docs" then pd = check.command end end
  ok(pd ~= nil and fastsh:find("check prompt-docs " .. pd, 1, true) ~= nil, "health's fast.sh runs the gate's prompt-docs command byte for byte, so keeping it is not a guess", pd)
  local src = io.open("lua/core/land.lua"):read("a")
  ok(src:find("if health_keep_rows and health_keep_rows[check.name] then", 1, true) ~= nil, "the gate loop takes a kept row from health and runs every other check")
end
print("release-gate-keeps-health: " .. n .. " checks, " .. failed .. " failed")
os.exit(failed == 0 and 0 or 1)
