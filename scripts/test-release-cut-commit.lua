-- `wa factory release --commit <sha>` (Fable 01/12): a release of the commit factory health judged green, never of main's
-- moving tip. M.release_commit_check is the one place that decides it; collect and the dry run both ask it.
-- Measured 01/12 15:15Z: health judged 644df553 green while main was at e36aa170, and the cut could only take the tip.
--
--   WA_SCRIPT=scripts/test-release-cut-commit.lua wa --db /tmp/wa-rcc.db

local why_home = dofile("scripts/lib/scratch-home.lua").guard("test-release-cut-commit.lua")
if why_home then print("REFUSED " .. why_home); os.exit(2) end

local land = dofile("lua/core/land.lua")
local failed, n = 0, 0
local function ok(cond, what, detail)
  n = n + 1
  if cond then print("ok - " .. what) else failed = failed + 1; print("FAIL " .. what .. (detail and (": " .. tostring(detail)) or "")) end
end
local function sh(cmd)
  local r = land.exec(cmd, "", 60)
  return (r.stdout or ""):gsub("%s+$", ""), r.code
end

ok(type(land.release_commit_check) == "function", "land.lua answers release_commit_check")
if type(land.release_commit_check) ~= "function" then print("release-cut-commit: " .. n .. " checks, " .. failed .. " failed"); os.exit(1) end

local repo = sh("mktemp -d")
sh("cd '" .. repo .. "' && git init -q && git -c user.name=t -c user.email=t@t commit -q --allow-empty -m a && git -c user.name=t -c user.email=t@t commit -q --allow-empty -m b")
local a = sh("git -C '" .. repo .. "' rev-parse HEAD~1")
local b = sh("git -C '" .. repo .. "' rev-parse HEAD")
sh("git -C '" .. repo .. "' update-ref refs/remotes/origin/main " .. b)
sh("cd '" .. repo .. "' && git checkout -q -b side " .. a .. " && git -c user.name=t -c user.email=t@t commit -q --allow-empty -m c")
local c = sh("git -C '" .. repo .. "' rev-parse HEAD")
local A = a:sub(1, 12)
local green = "2026-12-01T15:13:14Z factory-health: " .. A .. " judged: 0 reverted, 0 not reverted, 2 flaky, 0 blocking green"
local red = "2026-12-01T14:35:09Z factory-health: " .. A .. " judged: 0 reverted, 0 not reverted, 6 flaky, 1 blocking green"

local function err(sha, text) local good, answer = land.release_commit_check(repo, sha, text); return good, answer end
local g, x = err("zz", green); ok(not g and x.error == "release_commit_invalid", "a non-sha is refused by name", x and x.error)
g, x = err("abcdef1234567", green); ok(not g and x.error == "release_commit_unknown", "an unknown commit is refused by name", x and x.error)
g, x = err(c, green .. "\n" .. "factory-health: " .. c:sub(1, 12) .. " judged: 0 reverted, 0 not reverted, 0 flaky, 0 blocking green")
ok(not g and x.error == "release_commit_not_on_main", "a commit main does not have is refused, even when judged green", x and x.error)
g, x = err(a, "factory-health: " .. b:sub(1, 12) .. " judged: 0 reverted, 0 not reverted, 0 flaky, 0 blocking green")
ok(not g and x.error == "release_commit_not_judged", "a commit health never judged is refused (another sha's verdict does not count)", x and x.error)
g, x = err(a, green .. "\n" .. red)
ok(not g and x.error == "release_commit_not_green" and tostring(x.observed):find("1 blocking green", 1, true), "the LAST verdict decides: a later red refuses", x and x.observed)
g, x = err(a, red .. "\n" .. green)
ok(g and x.sha == a and x.verdict == green, "a commit on main whose last verdict is '0 blocking green' is cut, and the verdict line is returned", x and (x.error or x.verdict))
-- A FULLY CLEAN TIP (Fable 01/12 22:35Z; measured 6cb0f44c6c2e refused release_commit_not_judged): health's only
-- line for it was "green on the full suite" - a verdict, green. A later red for that sha still wins; another sha's
-- later verdict does not hide it.
local clean = "2026-12-01T22:29:34Z factory-health: " .. A .. " green on the full suite: artifact requested for the release lane"
g, x = err(a, red .. "\n" .. clean)
ok(g and x.verdict == clean, "a commit whose last verdict is health's full-green line is cut", x and (x.error or x.verdict))
g, x = err(a, clean .. "\n" .. red)
ok(not g and x.error == "release_commit_not_green", "a later red for the same sha wins over the full-green line", x and x.error)
g, x = err(a, clean .. "\nfactory-health: " .. b:sub(1, 12) .. " judged: 0 reverted, 0 not reverted, 0 flaky, 3 blocking green")
ok(g and x.verdict == clean, "another sha's later verdict does not hide this sha's own", x and (x.error or x.verdict))
-- The health log is read from <git dir>/wa-factory/health.log when no text is given.
sh("mkdir -p '" .. repo .. "/.git/wa-factory' && printf '%s\\n' '" .. green .. "' > '" .. repo .. "/.git/wa-factory/health.log'")
g, x = land.release_commit_check(repo, a)
ok(g and x.verdict == green, "the verdict is read from <git dir>/wa-factory/health.log", x and (x.error or x.observed))
-- The flag survives a resume (it is a start key) and the CLI knows it.
local src = io.open("lua/core/land.lua"):read("a")
-- THE KEYS ARE READ AS A LIST, not as a literal run of text: a flag added beside them (--gate-full, 01/12) is not
-- a regression of --commit, and a row that pinned the exact line said so.
local start_keys = src:match("local START_KEYS = {[^}]*}") or ""
ok(start_keys:find('"release_commit"', 1, true) ~= nil, "--commit is a start key, so a resumed cut keeps its commit")
ok(src:find('flag == "--commit" then', 1, true) ~= nil and src:find("options.release_commit = value", 1, true) ~= nil, "the CLI maps --commit to options.release_commit")
sh("rm -rf '" .. repo .. "'")
print("release-cut-commit: " .. n .. " checks, " .. failed .. " failed")
os.exit(failed == 0 and 0 or 1)
