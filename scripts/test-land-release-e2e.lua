-- Independent signed round: keep its fixture, journal and signing vault private to this row.
local why_home = dofile("scripts/lib/scratch-home.lua").guard("test-land-release-e2e.lua")
if why_home then print("REFUSED " .. why_home); os.exit(2) end

local R = dofile("scripts/lib/land-row.lua")
local land, setup_fixture, behaviour, standard_checks = R.land, R.setup_fixture, R.behaviour, R.standard_checks
local ok, eq, contains, journal_of, SOLO_RING, read_file = R.ok, R.eq, R.contains, R.journal_of, R.SOLO_RING, R.read_file

R.start_vault()

-- ---------------------------------------------------------------- case 29 (end to end): one command, no hand
-- steps. A fixture land - scratch incoming repository, fake gh, scratch vault - runs from collect to report
-- with nothing done by hand: every effect is either done by the machine or skipped WITH A REASON, no step
-- carries `marked` (nothing needed an out-of-band verb), and the report it wrote says done (the mission's
-- done-when).
setup_fixture()
land.candidates = function() return {} end
behaviour.gh_authed, behaviour.gh_present, behaviour.release_present = true, true, false
R.state.routed_calls = {}
local e2e_code = land.run({ run = "case29", signer = "local", account = "laptop", ring = SOLO_RING,
  branches = { "change/one", "change/two" }, checks = standard_checks() })
eq(e2e_code, 0, "a fixture land runs collect -> report and answers zero")
local e2e = journal_of("case29")
eq(e2e.result, "done", "the journal says done")
for _, name in ipairs(land.STEPS) do
  local state = (e2e.steps or {})[name] and e2e.steps[name].state or "pending"
  ok(state == "done" or state == "skipped",
    "step " .. name .. " is done or skipped with a reason (it is " .. tostring(state) .. ")")
  if state == "skipped" then
    contains(tostring(e2e.steps[name].detail or ""), "skipped", "the skip of " .. name .. " says why")
  end
  ok(not (e2e.steps or {})[name] or e2e.steps[name].marked ~= true,
    "no step of an unattended round was marked out of band (" .. name .. ")")
end
local e2e_report = read_file(land.report_path("case29")) or ""
contains(e2e_report, "result: **done**", "the report says the round is done")
contains(e2e_report, "## steps", "and carries the step table")
ok(e2e.main_account == "laptop", "main was fast-forwarded by the account node, not by hand")
eq(e2e.publish and e2e.publish.account, "laptop", "and the release was created by that node")

R.stop_vault()
print(string.format("land ok (%d checks)", R.count()))
