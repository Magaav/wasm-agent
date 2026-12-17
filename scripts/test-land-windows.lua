-- Hermetic Windows release plan and receipt tests: never invoke the publisher.
local why_home = dofile("scripts/lib/scratch-home.lua").guard("test-land-windows.lua")
if why_home then print("REFUSED " .. why_home); os.exit(2) end
local land = dofile("lua/core/land.lua")

local failures, passes = 0, 0
local function eq(got, want, what)
  if got == want then passes = passes + 1 else
    failures = failures + 1
    print("FAIL " .. what .. ": got " .. tostring(got) .. ", want " .. tostring(want))
  end
end

-- -------- the step's place: after the Linux install proof, before the report
local position = {}
for index, name in ipairs(land.STEPS or {}) do position[name] = index end
eq(position.windows, (position.fresh or 0) + 1, "the Windows package is published right after the Linux install proof")
eq(position.report, #land.STEPS, "and the report is still the last step")
eq(land.EVENT_STEP and land.EVENT_STEP.windows, "windows-channel", "its ledger row has a name of its own")
eq(land.WINDOWS_SCRIPT, "scripts/publish-windows.sh", "the step runs the publisher by its one path")
eq(type(land.impl and land.impl.windows), "function", "the step has an implementation")

-- -------- the number: the release's own plus the commit, in the installer's pattern (a pre-release suffix)
local sha = "cc3680fa182d0000000000000000000000000000"
eq(land.windows_version("0.1.21", sha), "0.1.21-cc3680fa182d", "a plain release number gains the commit as its suffix")
eq(land.windows_version("v0.1.21", sha), "0.1.21-cc3680fa182d", "a tag's v is not part of the number")
eq(land.windows_version("0.1.21-rc.1", sha), "0.1.21-rc.1.cc3680fa182d", "a pre-release keeps its suffix and adds the commit")
eq(land.windows_version("0.1.21", "abc"), nil, "no commit, no number")
local pattern = "^%d+%.%d+%.%d+%-[a-z0-9][a-z0-9.%-]*$"
eq(land.windows_version("0.1.21", sha):match(pattern) ~= nil, true, "the number passes the Windows package's own pattern")

-- -------- the plan: a round that compiles nothing publishes no Windows package, by name
for _, category in ipairs({ "docs-only", "lua-scripts-only", "components" }) do
  local steps = land.plan_steps(category)
  eq(steps.windows and steps.windows.action, "skip", category .. " skips the Windows package")
end

eq(land.release_steps({category="docs-only"}).steps.windows.action, "run", "a compiled release publishes Windows")
eq(land.release_steps({category="lua-scripts-only"}, "reuse").steps.windows.action, "skip", "a proven Lua-only cut skips Windows")

-- Stub both Git and publication. Never invoke the real publisher from this row.
local original = land.exec
local version = land.windows_version("0.1.21", sha)
local digest = string.rep("a", 64)
for i, case in ipairs({
  {version, digest, 0, true},
  {version, "abc", 0, false},
  {"0.1.20-other", digest, 0, false},
  {version, digest, 1, false},
  {version, digest, 0, false, "http://fixture.invalid/package.zip"},
  {version, string.rep("g", 64), 0, false},
  {version, digest, 0, false, nil, "stderr"},
  {version, digest, 0, false, nil, "duplicate"},
}) do
  local run = {id="windows-receipt-" .. i, tree="/fixture", journal={tree_commit=sha, linux={version="0.1.21"}}}
  land.exec = function(command)
    if command:find("rev-parse", 1, true) then return {code=0, stdout=sha} end
    assert(command:find(land.WINDOWS_SCRIPT, 1, true))
    local line = table.concat({"windows-channel", "published", case[1], case[2], case[5] or "https://fixture.invalid/package.zip"}, "\t")
    if case[6] == "stderr" then return {code=case[3], stderr=line} end
    if case[6] == "duplicate" then line = line .. "\n" .. line end
    return {code=case[3], stdout=line}
  end
  local accepted = land.impl.windows(run, {})
  eq(accepted, case[4], "publisher receipt " .. i)
  eq(run.journal.windows ~= nil, case[4], "journal receipt " .. i)
  if accepted then
    eq(run.journal.windows.commit, sha, "receipt records released commit")
    eq(run.journal.windows.sha256, digest, "receipt records package digest")
  end
end
land.exec = original

print(string.format("test-land-windows: %d passed, %d failed", passes, failures))
if failures > 0 then os.exit(1) end
