-- Independent signed round: keep its fixture, journal and signing vault private to this row.
local why_home = dofile("scripts/lib/scratch-home.lua").guard("test-land-release-unknown.lua")
if why_home then print("REFUSED " .. why_home); os.exit(2) end

local R = dofile("scripts/lib/land-row.lua")
local land, setup_fixture, behaviour, standard_checks = R.land, R.setup_fixture, R.behaviour, R.standard_checks
local eq, contains, step_of = R.eq, R.contains, R.step_of

R.start_vault()

-- A release-mode node is NEVER silently deployed as a tree: an unknown mode is refused by name.
setup_fixture()
land.candidates = function() return {} end
behaviour.gh_authed, behaviour.gh_present, behaviour.release_present = true, true, false
R.state.deploy_requests = {}
local bad_ring = { { node = "nextcloud", mode = "relase" } }
local bad_code = land.run({ run = "case32b", signer = "local", ring = bad_ring, branches = { "change/one" },
  checks = standard_checks() })
eq(bad_code, 1, "a ring naming an unknown mode stops the round")
eq(step_of("case32b", "deploy").state, "failed", "at the deploy")
contains(tostring(step_of("case32b", "deploy").detail or ""), "mode_unknown",
  "and the node refuses it by name rather than deploying the default")

R.stop_vault()
print(string.format("land ok (%d checks)", R.count()))
