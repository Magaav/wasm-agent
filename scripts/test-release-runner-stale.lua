-- factory-boring item 22 (13/12): the cut warns when the installed binary is older than the release code it runs.
--
-- `wa factory release` runs the Lua of the INSTALLED wa, not the tree it cuts, so a fix to the cut landed on main does
-- nothing until a release carrying it is installed. The `runner` preflight row compares the running binary's commit
-- with origin/main's lua/core in the release tree and, when main changed it since, prints a warning that names the
-- commits and the order (release, deploy, cut again). Never a refusal.
--
--   WA_SCRIPT=scripts/test-release-runner-stale.lua wa --db /tmp/x.db   (scratch HOME/WASM_AGENT_HOME)
local why_home = dofile("scripts/lib/scratch-home.lua").guard("test-release-runner-stale.lua")
if why_home then print("REFUSED " .. why_home); os.exit(2) end

local failures, checks = 0, 0
local function ok(cond, what, detail)
  checks = checks + 1
  if cond then print("  ok   " .. what) else failures = failures + 1; print("  FAIL " .. what .. " " .. tostring(detail or "")) end
end
local json = dofile("lua/vendor/json.lua")
local function sh(cmd)
  local raw = host.exec(cmd, "")
  local decoded_ok, decoded = pcall(json.decode, raw)
  if not decoded_ok or type(decoded) ~= "table" then return { code = 1, stderr = tostring(raw) } end
  return decoded
end
local function must(cmd)
  local out = sh(cmd)
  if (out.code or 1) ~= 0 then error("fixture: " .. cmd .. " -> " .. tostring(out.stderr)) end
  return (tostring(out.stdout or ""):gsub("%s+$", ""))
end

local home = host.getenv("WASM_AGENT_HOME")
local repo = home .. "/runner-repo"
must("rm -rf '" .. repo .. "' && mkdir -p '" .. repo .. "/lua/core' && cd '" .. repo .. "' && git init -q -b main . && " ..
  "git config user.email t@t && git config user.name t && echo a > lua/core/land.lua && git add -A && git commit -qm one")
local old = must("git -C '" .. repo .. "' rev-parse HEAD")
must("cd '" .. repo .. "' && echo b > README && git add -A && git commit -qm docs-only && git update-ref refs/remotes/origin/main HEAD")

local land = dofile("lua/core/land.lua")
land.repo = function() return repo end
local runner = old
land.release_runner_commit = function() return runner end

-- 1. main changed nothing under lua/core since the runner: no warning.
local row = land.release_checks.runner({})
ok(row.ready == true and row.warning == nil, "a runner that carries main's lua/core is not warned about", row.why)

-- 2. main changed lua/core since the runner was built: a warning naming the commit and the order; still ready.
must("cd '" .. repo .. "' && echo fix > lua/core/land.lua && git add -A && git commit -qm cut-fix && git update-ref refs/remotes/origin/main HEAD")
local fix = must("git -C '" .. repo .. "' rev-parse --short HEAD")
row = land.release_checks.runner({})
ok(row.ready == true, "the stale runner is a warning, never a refusal")
ok(row.warning and row.warning:find(old:sub(1, 12), 1, true), "the warning names the installed commit", row.warning)
ok(row.warning and row.warning:find(fix, 1, true), "and main's newest lua/core commit", row.warning)
ok(row.warning and row.warning:find("wa factory release, then wa factory deploy, then cut again", 1, true), "and the order", row.warning)
local lines = table.concat(land.release_preflight_lines({ { name = "runner", ready = true, why = row.why, warning = row.warning } }), "\n")
ok(lines:find("release: warning: this cut runs the INSTALLED wa", 1, true), "the preflight prints it as a warning line", lines)

-- 3. the runner is the tip: nothing to warn about.
runner = must("git -C '" .. repo .. "' rev-parse HEAD")
ok(land.release_checks.runner({}).warning == nil, "a runner built from main's tip is not warned about")

-- 4. an unknown runner commit is said, not guessed.
runner = nil
row = land.release_checks.runner({})
ok(row.ready == true and row.warning and row.warning:find("unknown", 1, true), "a runner with no commit is unknown, said", row.warning)
runner = "0123456789ab0123456789ab0123456789ab0123"
row = land.release_checks.runner({})
ok(row.ready == true and row.warning and row.warning:find("does not have", 1, true), "a runner commit the tree lacks is unknown, said", row.warning)

ok(land.RELEASE_CHECK_ORDER[#land.RELEASE_CHECK_ORDER] == "runner", "the release preflight runs the runner row")

sh("rm -rf '" .. repo .. "'")
print(string.format("test-release-runner-stale: %d checks, %d failed", checks, failures))
if failures > 0 then os.exit(1) end
