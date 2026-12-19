-- `wa factory <verb> --help` ANSWERS FOR THAT VERB, AND A VERB THAT DOES NOT EXIST IS REFUSED BY NAME
-- (Victor 07/12: "make --help work. wa factory should work flawlessly").
--
-- MEASURED 07/12 on the installed binary: `wa factory land --help` printed the usage of status/health/measure and
-- exited 0, so a session asking "is there a land verb" was told yes by the shape of the answer; `wa factory
-- status --help` answered for all three verbs; and `wa factory land` (no flag) exited 2 with a usage line that
-- did not name the verb it refused. One table of the factory's verbs (lua/core/cli_help.lua) now answers all of
-- it, and lua/core/factory.lua refuses with that table's sentence.
local cli_help = dofile("lua/core/cli_help.lua")
local factory = dofile("lua/core/factory.lua")

local checks, failed = 0, 0
local function check(ok, label)
  checks = checks + 1
  if not ok then failed = failed + 1; print("FAIL " .. label) end
end
local function has(text, needle) return tostring(text):find(needle, 1, true) ~= nil end

-- THE WHOLE-VERB ANSWER, byte for byte: the three doors and the question first (07/12, lua/core/factory_door.lua),
-- then the six lines `wa factory --help` printed before them, unchanged but for "usage:" moving to the first line.
-- It is derived from the sub-verbs, which is the point.
local WHOLE = table.concat({
  "usage: wa factory land <branch> [--check] [--approve] [--again] [--session <id>]   a committed branch onto main:",
  "  --check previews the local merge offline. Omit it to prove and queue. --approve records self-review",
  "       wa factory release [--commit <sha>]   a release of main's tip: health, then the cut;",
  "  the cut's own flags travel through the same verb: --dry-run, --no-deploy, --until <step>, --signer <node|local>;",
  "  asking it again continues a stopped cut (there is no --resume/--again here)",
  "       wa factory deploy [--commit <sha>] [--again] [--session <id>]   install the release on this node",
  "       wa factory next   the one command that is due on this node, and why; it changes nothing",
  "       wa factory status [--json] [--repo <checkout>]   the five lanes on one screen",
  "  ship | deploy | release | update | install: each number against its target, what runs, what is stuck",
  "       wa factory health [--repo <checkout>]   the full suite on the newest main, beside the train;",
  "  a row a landing turned red is confirmed alone, bisected, and that landing reverted through the queue",
  "       wa factory measure [--repo <checkout>]   time a fresh install and an update from the public channel",
}, "\n")
for _, args in ipairs({ { "factory", "--help" }, { "factory", "-h" } }) do
  check(cli_help.asked(args), "wa " .. table.concat(args, " ") .. " is a question")
  local text, code = cli_help.answer(args)
  check(text == WHOLE, "wa " .. table.concat(args, " ") .. " answers for every verb, byte for byte as before")
  check(code == 0, "and exits 0")
end

-- A FLAG'S VALUE IS NOT A VERB: a checkout named before the flag is not asked about.
do
  local text, code = cli_help.answer({ "factory", "--repo", "/some/checkout", "--help" })
  check(text == WHOLE and code == 0, "wa factory --repo <dir> --help answers for the factory: " .. tostring(text):sub(1, 60))
  local one = cli_help.answer({ "factory", "--repo", "/some/checkout", "health", "--help" })
  check(tostring(one):find("^usage: wa factory health") ~= nil, "and a verb named after it is still the one asked about")
end

-- EACH VERB ANSWERS FOR ITSELF: its own usage line first, and no other verb's line.
local others = { status = { "factory health", "factory measure" }, health = { "factory status", "factory measure" },
  measure = { "factory status", "factory health" } }
for _, name in ipairs({ "status", "health", "measure" }) do
  for _, args in ipairs({ { "factory", name, "--help" }, { "factory", "--help", name }, { "factory", name, "--repo", "-h" } }) do
    local text, code = cli_help.answer(args)
    local label = "wa " .. table.concat(args, " ")
    check(cli_help.asked(args), label .. " is a question")
    check(tostring(text):find("^usage: wa factory " .. name) ~= nil, label .. " starts with that verb's usage: " .. tostring(text):sub(1, 60))
    check(code == 0, label .. " exits 0")
    for _, other in ipairs(others[name]) do
      check(not has(text, other), label .. " does not answer for " .. other)
    end
  end
end
check(table.concat(cli_help.subs("factory"), " ") == "land release deploy next status health measure", "the factory's verbs are listed once, in order")
-- ONE SPELLING PER VERB (EVOLUTION-PLAN.md section 5): the help advertises no second entry to any of them.
check(not has((cli_help.answer({ "factory", "--help" })), "wa release cut"), "--help names no retired spelling")
for _, name in ipairs({ "status", "health", "measure" }) do
  check(tostring((cli_help.answer({ "factory", name, "--help" }))):find("^usage: wa factory " .. name) ~= nil, "wa factory " .. name .. " --help is that verb")
end
-- THE DOORS ANSWER FOR THEMSELVES TOO, and a flag's value (a session id, a sha) is never read as the verb asked about.
for _, name in ipairs({ "land", "release", "deploy", "next" }) do
  local text, code = cli_help.answer({ "factory", name, "--help" })
  check(tostring(text):find("^usage: wa factory " .. name) ~= nil and code == 0, "wa factory " .. name .. " --help answers for that door: " .. tostring(text):sub(1, 60))
  check(not has(text, "factory status"), "and for no other verb")
end
do
  local text = cli_help.answer({ "factory", "--session", "status", "deploy", "--help" })
  check(tostring(text):find("^usage: wa factory deploy") ~= nil, "a --session value is not the verb: " .. tostring(text):sub(1, 60))
end

-- A VERB THAT DOES NOT EXIST IS REFUSED BY NAME, with the flag and without it, by the same sentence.
for _, verb in ipairs({ "commit", "ship", "bogus" }) do
  local text, code = cli_help.answer({ "factory", verb, "--help" })
  check(code == 2, "wa factory " .. verb .. " --help exits 2, not 0: " .. tostring(code))
  check(has(text, "no such verb '" .. verb .. "'"), "and names the verb it refused: " .. tostring(text))
  check(has(text, "land | release | deploy | next | status | health | measure"), "and lists the verbs that exist")
  check(not has(text, "usage:"), "and is not shaped like an answer")
  -- The verb's own dispatch, no flag: the same words on stderr, the same status, and nothing run.
  local said = {}
  local stderr_write = io.stderr.write
  local ran = false
  local saved_run = factory.run
  factory.run = function() ran = true; return { code = 0, stdout = "", stderr = "" } end
  local real_stderr = io.stderr
  io.stderr = { write = function(_, s) said[#said + 1] = tostring(s) end }
  local ok, exit = pcall(factory.cli, { "factory", verb })
  io.stderr = real_stderr
  factory.run = saved_run
  _ = stderr_write
  check(ok and exit == 2, "wa factory " .. verb .. " exits 2: " .. tostring(exit))
  check((table.concat(said):gsub("\n$", "")) == text, "with the sentence the help path gives: " .. table.concat(said))
  check(not ran, "and runs nothing")
end

-- A VERB WITHOUT SUB-VERBS IS UNCHANGED: its lines, status 0.
do
  local text, code = cli_help.answer({ "clean", "--help" })
  check(tostring(text):find("^usage: wa clean") ~= nil and code == 0, "a verb with no sub-verbs answers as it did")
end

if failed == 0 then print(string.format("factory help ok (%d checks)", checks))
else print(string.format("factory help: %d failed of %d checks", failed, checks)); os.exit(1) end
