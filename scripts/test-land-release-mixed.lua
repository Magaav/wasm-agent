-- Independent signed round: keep its fixture, journal and signing vault private to this row.
local why_home = dofile("scripts/lib/scratch-home.lua").guard("test-land-release-mixed.lua")
if why_home then print("REFUSED " .. why_home); os.exit(2) end

local R = dofile("scripts/lib/land-row.lua")
local land, setup_fixture, behaviour, standard_checks = R.land, R.setup_fixture, R.behaviour, R.standard_checks
local ok, eq, contains, journal_of = R.ok, R.eq, R.contains, R.journal_of

R.start_vault()

-- ------------------------------------------- case 32: a release-mode ring node, signed through a coordinator
-- (review r1 must 3). test-land-release-e2e.lua uses SOLO_RING and signer=local, so no case had ever driven a ring
-- entry whose mode is release - the one mode that exists for a node with no checkout - nor a signer that
-- is a NAMED NODE rather than this machine. Both are asserted from the journal and from what the stub node
-- was actually asked: a plan that claims the mode and a deploy that sends tree would read the same in the
-- journal otherwise.
setup_fixture()
land.candidates = function() return {} end
behaviour.gh_authed, behaviour.gh_present, behaviour.release_present = true, true, false
R.state.routed_calls, R.state.deploy_requests = {}, {}
local mixed_ring = { { node = "work", mode = "tree" }, { node = "nextcloud", mode = "release" } }
local release_code = land.run({ run = "case32", signer = "laptop", account = "laptop", ring = mixed_ring,
  branches = { "change/one" }, checks = standard_checks() })
eq(release_code, 0, "a round with a release-mode ring node and a node signer lands")
local release_journal = journal_of("case32")
eq(release_journal.result, "done", "the journal says done")
-- The deploy asked the release node for release, not for the default mode: the mode travels to the node.
local asked_modes = {}
for _, row in ipairs(release_journal.deploy or {}) do asked_modes[tostring(row.node)] = tostring(row.mode) end
eq(asked_modes["nextcloud"], "release", "the release-mode node was asked for a release install")
eq(asked_modes["work"], "tree", "and the tree node was asked for a tree deploy")
ok(R.state.sign_calls > 0, "the sign step ran on the coordinator node, where the vault is", tostring(R.state.sign_calls))
local main_there = false
for _, call in ipairs(R.state.routed_calls) do
  if call.node == "laptop" and call.kind == "main" then main_there = true end
end
ok(main_there, "and main was fast-forwarded there too")
contains(tostring(((release_journal.steps or {}).sign or {}).detail or ""), "signed on laptop",
  "the journal says the release was signed on the coordinator node")
ok(release_journal.artifacts and release_journal.artifacts.key_id ~= nil,
  "and the release carries the key it was signed with", tostring(release_journal.artifacts and release_journal.artifacts.key_id))

R.stop_vault()
print(string.format("land ok (%d checks)", R.count()))
