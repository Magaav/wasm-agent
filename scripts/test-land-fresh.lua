-- `wa land` -- THE INSTALL PROOF: the `fresh` step of a release (`wa factory release`).
--
-- WHY THIS ROW EXISTS (Fable 22/11, Victor 23/11): a release published its public bundle and called itself done
-- without anyone installing it. A channel entry can exist and be fresh and still name bytes a machine refuses -
-- on 22/11 the published bundle was refused by a fresh HOME (the installer fetched the verifier and not the keys
-- it verifies against), and the arm64 bundle had never been executed anywhere but the machine that built it. So
-- the release now installs its own bundle, four ways, and prints one line per proof.
--
-- WHAT THIS ROW PROVES: the step's place and ledger name, the plan's skips, and the step itself through the REAL
-- `impl.fresh` against the fixture's prover stand-in (`scripts/lib/land-row.lua` `FRESH_SCRIPT`) - a proved run
-- with five proof lines and the report that prints them, the ref it reads the channel at, and every refusal by
-- name: no channel, no tree, no commit, and the prover's own words carried up (`fresh_install_failed`,
-- `fresh_health_failed`, `fresh_not_published`, `fresh_nothing_proved`, `fresh_no_verdict`). The installs
-- themselves and the prover's own refusals are `scripts/test-fresh-install.sh`, and the next real cut.
--
--   WA_SCRIPT=scripts/test-land-fresh.lua wa --db /tmp/wa-land.db

-- The scratch-home guard every row agrees on: this row writes a repository, a journal and a vault into the home
-- it is given, so it refuses to run on the operator's.
local why_home = dofile("scripts/lib/scratch-home.lua").guard("test-land-fresh.lua")
if why_home then print("REFUSED " .. why_home); os.exit(2) end

local R = dofile("scripts/lib/land-row.lua")
local land, repo, ok, eq, contains, must, setup_fixture = R.land, R.repo, R.ok, R.eq, R.contains, R.must, R.setup_fixture
local observed, behaviour, read_file = R.observed, R.behaviour, R.read_file

R.start_vault()

local function head() return must("git -C " .. repo .. " rev-parse HEAD") end
-- The fixture, with the prover's knobs cleared: a case that leaves one set would make the next case prove
-- something nobody asked it to.
local function fresh_fixture()
  setup_fixture()
  behaviour.fresh_fails = ""
  behaviour.fresh_nothing = false
  behaviour.fresh_silent = false
  observed.fresh = 0
  must("rm -f " .. repo .. "-fresh-args.txt", "clear the prover's argument record")
end
-- What the step handed the prover, read back from the stand-in's own record.
local function args()
  local fields = {}
  for line in (read_file(repo .. "-fresh-args.txt") or ""):gmatch("[^\r\n]+") do
    local key, value = line:match("^([%w_]+)=(.*)$")
    if key then fields[key] = value end
  end
  return fields
end
local function fresh_run(id, channel)
  local dir = land.run_dir(id)
  must("mkdir -p " .. dir .. "/evidence", "the run's evidence directory")
  return { id = id, tree = repo, journal = { run = id, release = true, tree = repo, tree_commit = head(),
    release_dir = dir .. "/release", linux = channel } }
end
local function published_channel(extra)
  local channel = { tag = "v0.1.0", version = "0.1.0", state = "published",
    targets = { "x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl" } }
  for key, value in pairs(extra or {}) do channel[key] = value end
  return channel
end

-- -------- the step's place, and its name
local position = {}
for index, name in ipairs(land.STEPS or {}) do position[name] = index end
eq(position.fresh, (position.linux or 0) + 1, "the install proof comes right after the channel it installs")
eq((land.STEPS or {})[#(land.STEPS or {})], "report", "and the report is still the last step")
eq(land.EVENT_STEP and land.EVENT_STEP.fresh, "fresh-install", "its ledger row has a name of its own")
eq(land.FRESH_SCRIPT, "scripts/verify-fresh-install.sh", "the step runs the prover by its one path")

-- -------- the plan: a path that publishes no bundle skips the proof BY NAME
for _, category in ipairs({ "docs-only", "lua-scripts-only", "components" }) do
  local planned = land.plan_steps(category).fresh
  eq(planned and planned.action, "skip", category .. ": no bundle is published, so there is nothing to install")
  contains(tostring(planned and planned.why), "bundle", category .. ": and the skip says why")
end
eq(land.plan_steps("compiled").fresh.action, "run", "a compiled round runs the proof")

-- -------- a published channel: five proof lines, one line each, and the summary prints them
fresh_fixture()
local run = fresh_run("freshA", published_channel())
local passed, result = land.impl.fresh(run, {})
eq(passed, true, "the step proves the install (" ..
  tostring((not passed) and (result and (result.observed or result)) or "") .. ")")
eq(observed.fresh, 1, "the prover ran once")
local recorded = args()
eq(recorded.commit, head(), "and it was told to prove THIS release's commit")
eq(recorded.ref, "main", "the step passes no ref, so the prover reads the channel at main when the run knows no index commit")
contains(tostring((result or {}).detail), "proved 2", "the answer counts what was proved")
contains(tostring((result or {}).detail), "not proved 3", "and names how many it could not")
local proofs = (run.journal.fresh or {}).proofs or {}
eq(#proofs, 5, "five proofs are recorded, one line each")
eq((proofs[1] or {}).kind, "fresh", "the fresh install comes first")
eq((proofs[1] or {}).state, "proved", "and it is proved")
eq((proofs[1] or {}).target, "x86_64-unknown-linux-musl", "for this machine's own target")
eq((proofs[2] or {}).kind, "aarch64", "then the arm64 bundle")
eq((proofs[2] or {}).state, "not_proved", "which this machine cannot prove, and says so")
contains(tostring((proofs[2] or {}).detail), "qemu-user", "naming exactly what is missing")
eq((proofs[3] or {}).kind, "upgrade", "then the upgrade from the previous bundle")
eq((proofs[3] or {}).state, "proved", "proved")
contains(tostring((proofs[4] or {}).detail), "macOS", "macOS is one line, with its reason")
contains(tostring((proofs[5] or {}).detail), "Windows", "and Windows is the other")
eq((run.journal.fresh or {}).proved, 2, "the journal counts the proofs that were proved")
eq((run.journal.fresh or {}).not_proved, 3, "and the ones that were not")
eq((run.journal.fresh or {}).commit, head(), "against this release's commit")
eq((run.journal.fresh or {}).state, "proved", "and says the install was proved")

local report = land.report_text(run.journal)
contains(report, "## install proofs", "the release summary carries the proofs")
contains(report, "| fresh | x86_64-unknown-linux-musl | proved |", "one row per proof, with its target and state")
contains(report, "| macos | - | not_proved |", "the platforms with no channel are not_proved, never missing")
contains(report, "| aarch64 | aarch64-unknown-linux-musl | not_proved |", "and a proof that could not be made says so")
contains(report, "2 proved, 3 not proved", "with the count")
contains(report, "evidence/fresh.log", "and where the transcript is")

-- -------- a channel the linux step found already published: read at the commit that carries it
fresh_fixture()
local index_commit = head()
local resumed = fresh_run("freshB", published_channel({ state = "already_present", index_commit = index_commit }))
local resumed_passed, resumed_result = land.impl.fresh(resumed, {})
eq(resumed_passed, true, "a channel that was already published is proved too (" ..
  tostring((not resumed_passed) and (resumed_result and (resumed_result.observed or resumed_result)) or "") .. ")")
eq(args().ref, index_commit, "and it is read at the commit that carries the entry, not at main")

-- -------- the step's own refusals, before the prover is asked anything
fresh_fixture()
local no_channel = fresh_run("freshC", nil)
local passed_c, result_c = land.impl.fresh(no_channel, {})
eq(passed_c, false, "a run that published no bundle is refused")
eq((result_c or {}).error, "fresh_no_channel", "by name")
eq(observed.fresh, 0, "and the prover was never asked to install anything")
contains(tostring((result_c or {}).next), "skip it by name", "with the way out named")

fresh_fixture()
local no_commit = fresh_run("freshD", published_channel())
no_commit.journal.tree_commit = nil
local passed_d, result_d = land.impl.fresh(no_commit, {})
eq(passed_d, false, "a run with no landed commit is refused")
eq((result_d or {}).error, "fresh_without_commit", "by name")
eq(observed.fresh, 0, "and nothing was installed")

fresh_fixture()
local no_tree = fresh_run("freshE", published_channel())
no_tree.tree = repo .. "/not-a-checkout"
local passed_e, result_e = land.impl.fresh(no_tree, {})
eq(passed_e, false, "a run with no checkout is refused")
eq((result_e or {}).error, "fresh_without_tree", "by name")
eq(observed.fresh, 0, "and nothing was installed")

-- -------- the prover's refusals travel up as `fresh_<name>`, and the run does not call the install proved
local function refused_proof(id, knobs, expected, meaning)
  fresh_fixture()
  for key, value in pairs(knobs or {}) do behaviour[key] = value end
  local candidate = fresh_run(id, published_channel())
  local step_passed, step_result = land.impl.fresh(candidate, {})
  eq(step_passed, false, expected .. ": the step fails")
  eq((step_result or {}).error, expected, "and the failure is named " .. expected)
  contains(tostring((step_result or {}).evidence), "evidence/fresh.log", expected .. ": the transcript is named")
  contains(tostring((step_result or {}).detail), meaning or "does not install itself", expected .. ": and says what it means")
  eq((candidate.journal.fresh or {}).proofs, nil, expected .. ": no proof is recorded for a failed step")
  contains(land.report_text(candidate.journal), "not proved: the install proofs did not run",
    expected .. ": and the summary says the proofs did not run")
  return step_result
end
contains(tostring((refused_proof("freshF", { fresh_fails = "install_failed" }, "fresh_install_failed") or {}).observed),
  "the fixture refused the install", "the prover's own words are quoted in the refusal")
refused_proof("freshG", { fresh_fails = "health_failed" }, "fresh_health_failed")
refused_proof("freshH", { fresh_fails = "not_published" }, "fresh_not_published")
refused_proof("freshI", { fresh_fails = "index_invalid" }, "fresh_index_invalid")
local nothing = refused_proof("freshJ", { fresh_nothing = true }, "fresh_nothing_proved", "proved nothing on this machine")
contains(tostring((nothing or {}).observed), "riscv64", "a run that proves nothing quotes why")
refused_proof("freshK", { fresh_silent = true }, "fresh_no_verdict", "answered no verdict")

-- GO -> PROVED (Fable 01/12, item 4): the proof records how long this release took to be provable, from the SAME
-- go as the publish step - so the status line can say when a clean scratch home installed and updated to the
-- version this cut published, and the operator no longer checks it by hand (hand step 9 of the v0.1.3 cut).
fresh_fixture()
local timed = fresh_run("freshT", published_channel())
timed.journal.created_at = host.now() - 300
local timed_passed = land.impl.fresh(timed, {})
eq(timed_passed, true, "a timed run proves its install (" .. tostring((timed.journal.fresh or {}).state) .. ")")
local proved_seconds = (timed.journal.fresh or {}).seconds_from_go
eq(type(proved_seconds), "number", "the proof records go -> proved seconds")
eq(proved_seconds ~= nil and proved_seconds >= 298 and proved_seconds <= 305, true,
  "and measures them from the run's own opening, not from a clock read later", proved_seconds)
eq((timed.journal.fresh or {}).at ~= nil, true, "with the moment it was proved")

R.stop_vault()
print(string.format("land-fresh ok (%d checks)", R.count()))
