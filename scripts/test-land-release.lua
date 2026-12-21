-- Release planning, live origin, row inventory and CLI. The three signed rounds run in
-- test-land-release-{mixed,unknown,e2e}.lua; these checks need no signing vault.
local why_home = dofile("scripts/lib/scratch-home.lua").guard("test-land-release.lua")
if why_home then print("REFUSED " .. why_home); os.exit(2) end

local R = dofile("scripts/lib/land-row.lua")
local land, tree_root, repo, journal_root = R.land, R.tree_root, R.repo, R.journal_root
local must, read_file, setup_fixture, observed = R.must, R.read_file, R.setup_fixture, R.observed
local eq, contains = R.eq, R.contains

-- ---------------------------------------------------------------- case 17: the CLI

eq(land.cli({ "chat" }), nil, "not a land request: the dispatcher keeps its own path")
eq(land.cli({ "land", "--help" }), 0, "the help is free")
eq(land.cli({ "land" }), 2, "no arguments is a usage answer")
eq(land.cli({ "land", "--branches" }), 2, "a flag without a value is refused")
eq(land.cli({ "land", "--signer" }), 2, "a signer without a value is refused")
-- The dry run changes nothing and names the signer it would use.
local function journal_count()
  local out = must("ls -1 " .. journal_root .. " 2>/dev/null | wc -l")
  return tonumber((out:gsub("%s+", ""))) or 0
end
local before_journals = journal_count()
local before_pushes = observed.pushes
eq(land.cli({ "land", "--branches", "change/one", "--signer", "laptop", "--dry-run" }), 0, "the dry run answers zero")
eq(observed.pushes, before_pushes, "the dry run pushed nothing")
eq(journal_count(), before_journals, "the dry run wrote no journal")

-- ---------------------------------------------------------------- case 43: F2 - who made it is recorded
-- Measured 05/12: the release run recorded hashes and nothing about the hands, so "which node cut this,
-- which node signed it" was answered by reading four logs. The fact rows are written once per commit and
-- REPLACED on a resume: a resumed cut must not grow a second row for the release it already built.
local facts_run = { id = "case43", journal = {} }
local facts_dir = land.run_dir(facts_run.id)
must("mkdir -p " .. facts_dir, "the run own directory", tree_root)
local first = land.record_fact(facts_run, "built", { commit = "abc123", manifest = "node-abc123.manifest", manifest_sha256 = "f00d", node = "avell", user = "victor", at = "2026-12-05T15:00:00Z" })
eq(first and first.path, facts_dir .. "/built.tsv", "a cut records the build in its own run directory")
contains(read_file(facts_dir .. "/built.tsv"), "manifest_sha256", "with a named header", "")
contains(read_file(facts_dir .. "/built.tsv"), "abc123", "and the commit it built", "")
eq(tostring(facts_run.journal.built and facts_run.journal.built.manifest_sha256), "f00d", "and the journal carries it")
land.record_fact(facts_run, "built", { commit = "abc123", manifest = "node-abc123.manifest", manifest_sha256 = "beef", node = "avell", user = "victor", at = "2026-12-05T15:01:00Z" })
local facts_text = read_file(facts_dir .. "/built.tsv")
local rows_for_commit = 0
for line in facts_text:gmatch("[^\r\n]+") do if line:match("^abc123\t") then rows_for_commit = rows_for_commit + 1 end end
eq(rows_for_commit, 1, "a resume REPLACES its own row instead of adding a second")
contains(facts_text, "beef", "leaving the newer hash in its place", "")
land.record_fact(facts_run, "signed", { commit = "abc123", signer = "laptop", key_id = "k1", node = "avell", user = "victor", at = "2026-12-05T15:02:00Z" })
contains(read_file(facts_dir .. "/signed.tsv"), "laptop", "and the sign step records who signed", "")
eq(land.record_fact(facts_run, "built", {}), nil, "a row without a commit is refused")

-- ---------------------------------------------------------------- case 40: a release reads main LIVE
setup_fixture()
-- Measured 05/12: a cut planned 3beda0e1 (yesterday's tip) while main was fb99e2d2, because collect read the
-- cached refs/remotes/origin/main and nothing had fetched. The door has a name now (release_origin_stale), and
-- these cases ask it: the live read, the stale ref it fetches past, and the refusal when the remote is silent.
local true_main = must("git -C " .. repo .. " rev-parse origin/main", "main's tip", tree_root)
eq(tostring(land.live_main(repo)):sub(1, 12), true_main:sub(1, 12),
  "a release asks the remote for main's tip and gets it")
local stale_tip = (must("git -C " .. repo .. " commit-tree " .. true_main .. "^{tree} -p " .. true_main .. " -m stale-ref-for-case-40", "a commit the remote does not have", tree_root):gsub("%s+", ""))
must("git -C " .. repo .. " update-ref refs/remotes/origin/main " .. stale_tip, "a stale ref", tree_root)
eq(must("git -C " .. repo .. " rev-parse origin/main", "the stale ref", tree_root) == true_main, false,
  "the checkout's own ref now lags the remote - the 05/12 state, reproduced")
eq(tostring(land.live_main(repo)):sub(1, 12), true_main:sub(1, 12),
  "and the live read still answers the remote, not the stale ref")
local run_live = { id = "case40", journal = { repo = repo } }
local sha_live, source_live = land.release_origin(run_live, repo)
eq(tostring(sha_live):sub(1, 12), true_main:sub(1, 12), "a release run names the LIVE tip")
contains(tostring(source_live), "ls-remote", "and the source it names is the command that answered", tostring(source_live))
eq(tostring(run_live.journal.release_origin and run_live.journal.release_origin.sha):sub(1, 12), true_main:sub(1, 12),
  "the journal records which tip the run read")
eq(must("git -C " .. repo .. " rev-parse origin/main", "the ref after the fetch", tree_root):sub(1, 12), true_main:sub(1, 12),
  "a stale ref is FETCHED to the live tip, so the later steps read the same commit")
local url = must("git -C " .. repo .. " remote get-url origin", "origin's url", tree_root)
must("git -C " .. repo .. " remote set-url origin /nonexistent/wa-no-such-remote", "break origin", tree_root)
local sha_refused, _, refusal = land.release_origin({ id = "case40b", journal = { repo = repo } }, repo)
must("git -C " .. repo .. " remote set-url origin " .. url, "restore origin", tree_root)
eq(sha_refused, nil, "a release whose remote cannot be asked releases nothing")
eq(refusal and refusal.error, "release_origin_stale", "and it refuses with a name a reader can find")
contains(tostring(refusal and refusal.observed), "ls-remote", "naming the command that failed", tostring(refusal and refusal.observed))
contains(tostring(refusal and refusal.next), "fetch origin main", "and the one command that fixes it", tostring(refusal and refusal.next))
-- ---------------------------------------------------------------- case 41: the release gate reads the diff
-- D3 on the release gate (05/12): a release changes nothing of its own, so it ran the whole suite. Its change
-- set is everything since the last release, and that is exactly what it ships.
local base_main = (must("git -C " .. repo .. " rev-parse origin/main", "main", tree_root):gsub("%s+", ""))
must("git -C " .. repo .. " tag -f v0.0.1 " .. base_main, "a released tag", tree_root)
local c41 = repo .. "-case41"
must("git -C " .. repo .. " worktree add -q --detach " .. c41 .. " " .. base_main, "a tree after the tag", tree_root)
must("bash -c " .. string.format("%q", "cd " .. c41 .. " && echo \"-- case41\" >> lua/core/build_identity.lua && git -c user.name=t -c user.email=t@t commit -qam case41"), "a commit after the tag", tree_root)
local after41 = (must("git -C " .. c41 .. " rev-parse HEAD", "the tip", tree_root):gsub("%s+", ""))
local derived, derived_why = land.release_paths({ id = "case41", journal = { repo = repo, base = after41 } }, repo)
eq(derived and derived.tag, "v0.0.1", "a release names the tag its change set is derived from", tostring(derived_why))
contains(table.concat(derived and derived.paths or {}, " "), "lua/core/build_identity.lua", "and the path that changed since it", tostring(derived_why))
local rplan = land.build_plan({ id = "case41b", journal = { repo = repo, base = after41 } }, derived and derived.paths or {})
eq(rplan.full, true, "a plan built with no tree cannot narrow - and it runs the whole suite rather than pretending")
must("git -C " .. repo .. " tag -d v0.0.1", "clean the tag", tree_root)
must("git -C " .. repo .. " worktree remove --force " .. c41, "clean the tree", tree_root)
local no_tag, no_tag_why = land.release_paths({ id = "case41c", journal = { repo = repo, base = base_main } }, repo)
eq(no_tag, nil, "with no released tag reachable there is no derived change set")
contains(tostring(no_tag_why), "no released tag", "and the fallback says why", tostring(no_tag_why))
-- ---------------------------------------------------------------- case 41d: a Lua-only release (factory-steps-1-3 item A)
-- A release whose change set is Lua-only AND whose host program a release already holds takes the cut's own
-- lua-scripts-only step set (signed Lua-tree record, no node release); without that answer it stays compiled.
local cover = "lua_only: node-e77432a309bc holds the host program of bbbbbbbbbbbb (compiled_inputs=6522d9b11362) and components.lock is unchanged: 0 component bytes, no node release (3 s)"
local lplan = land.release_steps(land.build_plan({ id = "case41d", journal = { repo = tree_root } }, { "lua/core/factory_door.lua" }), cover)
eq(lplan.lua_only, cover, "a Lua-only release names the cover it stands on")
eq(lplan.steps.artifacts.kind, "lua-tree", "and its artifacts are the Lua-tree record")
eq(lplan.steps.ship.action, "skip", "it ships no node release")
eq(lplan.steps.publish.action, "skip", "and publishes none")
local cplan = land.release_steps(land.build_plan({ id = "case41e", journal = { repo = tree_root } }, { "lua/core/factory_door.lua" }), nil)
eq(cplan.steps.ship.action, "run", "with no cover the same Lua change is released compiled (a node release)")
eq(cplan.lua_only, nil, "and names no cover")
local rplan2 = land.release_steps(land.build_plan({ id = "case41f", journal = { repo = tree_root } }, { "rust/Cargo.toml" }), cover)
eq(rplan2.steps.ship.action, "run", "a compiled change set is compiled whatever the decision said")
-- ---------------------------------------------------------------- case 42: the drop box is optional for a release
-- Measured 05/12: a cut spent eight minutes in collect on `git fetch oc-in` and the plan then needed nothing
-- from it. A release lands nothing, so an unreachable drop box is a warning on its path, not a refusal.
eq(land.incoming_optional({ release = true }), true,
  "a release goes on when the incoming remote cannot be fetched - it lands nothing")
eq(land.incoming_optional({ until_step = "gate" }), true,
  "and so does a round that stops at the gate")
eq(land.incoming_optional({ branches = { "change/x" } }), false,
  "a landing that must merge does not: its base comes from the drop box")

-- ---------------------------------------------------------------- case 18: one row inventory
-- The planner and scripts/fast.sh ask the SAME function for the rows a narrowed run may execute; a planner
-- with its own idea of runnable asks for a row the runner refuses, which is a round gated on zero tests.
local inventory = land.row_inventory(tree_root)
local fast_rows = must("bash -c '. ./scripts/lib/fast-rows.sh && wa_fast_row_candidates'", "the runner's rows", tree_root)
local fast_set, planner_set = {}, {}
for row in tostring(fast_rows):gmatch("[^\r\n]+") do fast_set[row] = true end
for _, row in ipairs(inventory.list or {}) do planner_set[row] = true end
local only_planner, only_fast = 0, 0
for row in pairs(planner_set) do if not fast_set[row] then only_planner = only_planner + 1 end end
for row in pairs(fast_set) do if not planner_set[row] then only_fast = only_fast + 1 end end
eq(only_planner, 0, "every row the planner would request is a row the runner executes")
eq(only_fast, 0, "and every row the runner executes is one the planner knows")
-- ---------------------------------------------------------------- case 30: the pins move in a compiled round
-- A compiled round that ALSO moves components.lock builds the components bundle inside the `artifacts` step,
-- before any node takes the lock (item 28): building it afterwards describes a lock the fleet already reads,
-- and a node that takes both would take the new pins with the old bundle. On the base commit
-- `also_components` does not exist at all, so nothing marks such a round. The classifier and the row
-- inventory are the REAL ones - this asks the tree the row runs from, not a fixture.
local pinned_plan = land.build_plan({ id = "case30", journal = { repo = tree_root } },
  { "components.lock", "rust/Cargo.toml" })
eq(pinned_plan.category, "compiled", "a compiled change that also moves the pins is a compiled round")
contains(tostring(pinned_plan.steps.artifacts.also_components or ""), "components.lock",
  "and its artifacts step says the components bundle is built with the node release")
local plain_plan = land.build_plan({ id = "case30b", journal = { repo = tree_root } }, { "rust/Cargo.toml" })
eq(plain_plan.category, "compiled", "a compiled change that moves no pin is still compiled")
eq(plain_plan.steps.artifacts.also_components, nil, "and it builds no components bundle")
-- ------------------------------------------------ case 31: a Lua-only round still ships a release for a
-- release-installed node (review r1 #61). A node installed FROM a release has no checkout, so a round that
-- skipped artifacts/ship/publish left it on its old binary with nothing to install - while the plan said
-- "done". The plan reads the RING, not a constant: the same paths plan differently when a node in the ring
-- installs a tree instead.
local lua_paths = { "lua/core/land.lua" }
local release_ring = { { node = "nextcloud", mode = "release" } }
local release_plan = land.build_plan({ id = "case31", journal = { repo = tree_root } }, lua_paths, nil, release_ring)
eq(release_plan.category, "lua-scripts-only", "a Lua-only change is still a Lua-only round")
eq(release_plan.steps.artifacts.kind, "node-release",
  "and its artifacts step builds a NODE RELEASE: the ring has a node that cannot deploy a tree")
eq(release_plan.steps.artifacts.action, "run", "the artifacts step runs")
eq(release_plan.steps.ship.action, "run", "the release is shipped")
eq(release_plan.steps.publish.action, "run", "and published")
contains(tostring(release_plan.steps.artifacts.why or ""), "nextcloud",
  "the plan names the node that forced it")
contains(tostring(release_plan.steps.deploy.why or ""), "nextcloud:release",
  "and the deploy says which node takes the release")
-- A factory cut applies the host-cover decision AFTER building the ring-aware plan.
-- Cover lets tree nodes keep a binary; it cannot deliver the new Lua files to a release node.
local cut = land.release_steps(release_plan, cover)
eq(cut.steps.artifacts.kind, "node-release", "host cover does not remove a release node's package")
eq(cut.lua_only, nil, "the cut does not claim a tree-only release")
for _, step in ipairs({ "sign", "ship", "publish", "linux", "fresh" }) do
  eq(cut.steps[step].action, "run", "a release node still requires the " .. step .. " step")
end
contains(cut.steps.artifacts.why, "nextcloud", "the cut retains the reason for packaging")
contains(cut.steps.deploy.why, "nextcloud:release", "the cut retains the release mode")
eq(cut.steps.windows.action, "skip", "the ring does not force a Windows build")
land.no_deploy_plan(cut, { no_deploy = true })
eq(cut.steps.deploy.action, "skip", "--no-deploy does not install the package")
eq(cut.steps.canaries.action, "skip", "--no-deploy does not run live canaries")
eq(cut.steps.publish.action, "run", "--no-deploy still publishes the package")
local tree_ring = { { node = "work", mode = "tree" } }
local tree_plan = land.build_plan({ id = "case31b", journal = { repo = tree_root } }, lua_paths, nil, tree_ring)
eq(tree_plan.steps.artifacts.kind, "lua-tree", "a ring of tree nodes keeps the Lua-tree record")
eq(tree_plan.steps.ship.action, "skip", "and ships no node release")
eq(tree_plan.steps.publish.action, "skip", "and publishes none")
local tree_cut = land.release_steps(tree_plan, cover)
eq(tree_cut.steps.artifacts.kind, "lua-tree", "host cover still saves a tree-only ring the build")
eq(tree_cut.lua_only, cover, "a tree-only cut retains its host cover evidence")
eq(land.build_plan({ id = "case31c", journal = { repo = tree_root } }, lua_paths, nil, nil).steps.artifacts.kind and
  land.build_plan({ id = "case31c", journal = { repo = tree_root } }, lua_paths, nil, nil).steps.ship.action,
  "skip", "no ring named: the configured ring decides, and it is all tree nodes")

-- A node tag (even one left by an interrupted publication) cannot stand in for its lock.
-- The fake runner refuses every unknown effect, including a real shell or a network call.
do
  local original, attempts, views, ready = land.exec, 0, 0, false
  local verify_only = 0
  local sha = string.rep("a", 40)
  local run = { id = "release-dependency", tree = repo, journal = { release = true, tree_commit = sha,
    artifacts = { ref = "fake", signed = true, dir = journal_root .. "/release-dependency/release" } } }
  land.exec = function(command, cwd)
    if command:find("--verify-components-only", 1, true) then
      verify_only = verify_only + 1
      contains(command, sha, "routed publication checks the same pin")
      return { code = 1, stdout = "", stderr = "component_release_incomplete" }
    end
    if command:find("--ensure-components-only", 1, true) then
      attempts = attempts + 1
      contains(command, sha, "component check pinned to release commit")
      return { code = ready and 0 or 1, stdout = "", stderr = ready and "" or "component_release_incomplete" }
    end
    if command:match("^gh release view") then
      views = views + 1
      return { code = 0, stdout = "present\n", stderr = "" }
    end
    return { code = 1, stdout = "", stderr = "unexpected command" }
  end
  local passed, result = land.impl.publish(run, { release = true })
  eq(passed, false, "missing lock bundle must stop even a resumed release")
  eq(result.error, "publish_components_unverified", "named component refusal")
  eq(views, 0, "no node publication before component verification")
  eq(run.journal.publish, nil, "no published receipt on refusal")
  passed = land.impl.publish(run, { release = true, account = "other" })
  eq(passed, false, "routed publication refuses missing dependencies")
  eq(verify_only, 1, "routed publication uses read-only verification")
  eq(attempts, 1, "routed publication does not ask this account to repair")
  ready = true
  passed = land.impl.publish(run, { release = true })
  land.exec = original
  eq(passed, true, "retry accepts verified components")
  eq(attempts, 2, "each attempt rechecks the pinned bundle")
  eq(views, 1, "retry recognizes existing node tag without publishing twice")
end

print(string.format("land ok (%d checks)", R.count()))
