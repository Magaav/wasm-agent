-- ONE SPELLING PER VERB (docs/EVOLUTION-PLAN.md section 5, 12/12: "one path, no zombies").
--
-- WHAT THIS CAN FAIL ON, and why each one is here:
--   * a retired spelling that still DOES something: `wa release cut` is refused BY NAME, and the refusal names
--     `wa factory release` - asked of the real dispatch (the binary this process runs), not of a copy of the
--     sentence, and asked of the machine too (lua/core/land.lua returns nil for the old argv, so even a caller
--     that reached it another way starts no cut);
--   * a help text that lists a verb that is gone, or hides one that exists: `wa factory --help` names exactly the
--     seven verbs of section 5, once each, and no retired spelling;
--   * a flag that only means "run the same verb again" on a verb where it is not declared: `--again` is accepted
--     on land and deploy and refused BY NAME everywhere else, `--resume` nowhere;
--   * a lane that cannot fail: a lane with no measurement is NAMED in `wa factory status`, on the screen and in
--     the JSON, so a green factory cannot read as a judged one.
--
-- Hermetic: the help module, the door's parser and the factory's render are read in-process; the one thing that
-- needs a real program is the refusal of the retired spelling, and that is this process's own binary running a
-- command that writes nothing (its `--dry-run`), with no checkout and no node touched.
local cli_help = dofile("lua/core/cli_help.lua")
local retired = dofile("lua/core/retired.lua")
local door = dofile("lua/core/factory_door.lua")
local factory = dofile("lua/core/factory.lua")
local land = dofile("lua/core/land.lua")

local checks, failed = 0, 0
local function check(ok, label)
  checks = checks + 1
  if not ok then failed = failed + 1; print("FAIL " .. label) end
end
local function has(text, needle) return tostring(text):find(needle, 1, true) ~= nil end

-- ------------------------------------------------------------------- A. the retired spelling, refused by name
local sentence = retired.verb_text({ "release", "cut", "--dry-run" })
check(sentence ~= nil, "the retired spelling has a refusal")
check(has(sentence, "wa release cut"), "it NAMES the spelling it refused: " .. tostring(sentence))
check(has(sentence, "retired"), "and says it is retired")
check(has(sentence, "wa factory release"), "and names the replacement: " .. tostring(sentence))
check(retired.verb_text({ "release", "trust-key" }) == nil, "a live release verb is not refused")
check(retired.verb_text({ "factory", "release" }) == nil, "and neither is the one spelling of the cut")
-- THE MACHINE IS A SECOND WALL: even a caller that reached lua/core/land.lua with the old argv gets nothing.
check(land.release_cli({ "release", "cut", "--dry-run" }) == nil, "the cut machine starts nothing for the old argv")

-- THE REAL DISPATCH, not a copy of it: this process's own binary, asked for the retired verb. It answers on stderr,
-- exits 2, and writes nothing - the cut is a state machine with a journal, and neither one is touched by a refusal.
do
  local json = dofile("lua/vendor/json.lua")
  local provided, raw = pcall(host.runtime_info)
  local runtime = {}
  if provided and type(raw) == "string" then pcall(function() runtime = json.decode(raw) or {} end) end
  local program = tostring(runtime.binary_path or ""):gsub(" %(deleted%)$", "")
  check(program ~= "", "this process can name the binary it runs (host.runtime_info)")
  if program ~= "" then
    -- host.exec answers with the operation wrapper as JSON (lua/core/land.lua's M.exec normalises the same way).
    local answer = {}
    local ok, raw_answer = pcall(host.exec, "'" .. program:gsub("'", "'\\''") .. "' release cut --dry-run", "", 120)
    if ok and type(raw_answer) == "string" then pcall(function() answer = json.decode(raw_answer) or {} end)
    elseif ok and type(raw_answer) == "table" then answer = raw_answer end
    check(tonumber(answer.code) == 2, "wa release cut exits 2 (got " .. tostring(answer.code) .. "): " .. tostring(answer.stderr))
    check(has(answer.stderr, "wa release cut") and has(answer.stderr, "wa factory release"),
      "and its stderr names the verb and the replacement: " .. tostring(answer.stderr))
    check(not has(answer.stdout, "usage:") and not has(answer.stdout, "release:"),
      "and it is a refusal, not an answer or a cut: " .. tostring(answer.stdout))
  end
end

-- THE CUT IS ABSORBED, NOT JUST RENAMED: the verb the cut moved to hands the cut's OWN flags to the one machine
-- that cuts, so nothing loses an argument on the way (the door's own flags stay the door's). Read from the source
-- the dispatcher actually runs, and from the door's parser, which must NOT know these flags - if it did, the cut
-- would have two owners again.
do
  local source = tostring(io.open("lua/core/factory.lua"):read("a"))
  check(has(source, "release_cli(args)"), "wa factory release hands the cut's flags to the cut machine")
  check(has(source, "dofile(\"lua/core/land.lua\")"), "and that machine is lua/core/land.lua, the one that cut before")
  for _, flag in ipairs({ "--dry-run", "--in-lane", "--until", "--no-deploy", "--signer", "--gate-full", "--waive", "--run" }) do
    local _, problem = door.parse("release", { "factory", "release", flag })
    check(has(problem, "unknown argument") and not has(problem, "retired"),
      "the door does not own the cut's flag " .. flag .. " (it is the machine's): " .. tostring(problem))
  end
  check(not has(source, 'release_cli({ "release"'), "and the retired argv is nowhere in the dispatcher")
end

-- ------------------------------------------------------------- B. the seven verbs, exactly what --help lists
local text, code = cli_help.answer({ "factory", "--help" })
check(code == 0, "wa factory --help exits 0")
local listed, seen = {}, {}
for word in tostring(text):gmatch("wa factory (%a+)") do
  if not seen[word] then seen[word] = true; listed[#listed + 1] = word end
end
check(table.concat(listed, " ") == "land release deploy next status health measure",
  "--help lists the seven verbs once each, in order: " .. table.concat(listed, " "))
check(#listed == 7, "exactly seven, not six and not eight: " .. #listed)
check(not has(text, "wa release cut"), "and no retired spelling among them")
check(table.concat(cli_help.subs("factory"), " ") == table.concat(listed, " "),
  "the sub-verb table and the printed answer cannot drift")
-- The verbs that are NOT verbs: they are the lanes `status` shows.
for _, lane in ipairs({ "ship", "update", "install" }) do
  check(not seen[lane], "wa factory " .. lane .. " is a lane, not a verb")
end

-- --------------------------------------------- C. --again on land and deploy only; --resume nowhere
local function parse(verb, extra)
  local argv = { "factory", verb }
  for _, word in ipairs(extra) do argv[#argv + 1] = word end
  return door.parse(verb, argv)
end
local land_opts = parse("land", { "change/x", "--again" })
check(type(land_opts) == "table" and land_opts.again == true and land_opts.branch == "change/x",
  "--again is accepted on land, beside the branch")
local deploy_opts = parse("deploy", { "--again" })
check(type(deploy_opts) == "table" and deploy_opts.again == true, "--again is accepted on deploy")
for _, verb in ipairs({ "release", "next" }) do
  local opts, problem = parse(verb, { "--again" })
  check(opts == nil, "--again is refused on " .. verb)
  check(has(problem, "--again") and has(problem, "land") and has(problem, "deploy"),
    "and the refusal says where it survives: " .. tostring(problem))
end
for _, verb in ipairs({ "land", "release", "deploy", "next" }) do
  local opts, problem = parse(verb, { "--resume" })
  check(opts == nil, "--resume is refused on " .. verb)
  check(has(problem, "--resume") and has(problem, "retired"),
    "and says it is retired: " .. tostring(problem))
end
-- THE READ-ONLY AND ACTING VERBS THAT ARE NOT DOORS refuse it through the factory's own dispatch, with the same
-- words: no verb reads --again as something else.
for _, verb in ipairs({ "status", "health", "measure" }) do
  local said = {}
  local real_stderr, real_run = io.stderr, factory.run
  io.stderr = { write = function(_, s) said[#said + 1] = tostring(s) end }
  factory.run = function() return { code = 0, stdout = "", stderr = "" } end
  local ok, status = pcall(factory.cli, { "factory", verb, "--again" })
  io.stderr = real_stderr
  factory.run = real_run
  local message = table.concat(said)
  check(ok and status == 2, "wa factory " .. verb .. " --again exits 2 (got " .. tostring(status) .. ")")
  check(has(message, "--again") and has(message, "land") and has(message, "deploy"),
    "and names where it survives: " .. message)
end

-- -------------------------------------------------- D. a lane without a measurement is named in status
local measured_ship = { attempts = 1, landed = 1, refused = 0, abandoned = 0, reasons = {}, waiting = 0 }
local measured_deploy = { measured = true, seconds = 41, node = "work", state = "installed", at = 1796039000 }
local measured_release = { measured = true, run = "release-1", at = 1796038000, gate_s = 600, commit = "abcdef123456", published_s = 311 }
local measured_update = { measured = true, seconds = 3.1, code = 0, at = 1796038000 }
local measured_install = { measured = true, seconds = 12.5, code = 0, at = 1796038000 }
local function report(lanes)
  return { at = 1796040000, repo = "/repo", lanes = lanes }
end
local screen = factory.render(report({
  ship = measured_ship, deploy = { measured = false }, release = { measured = false },
  update = { measured = false }, install = { measured = false },
}))
check(has(screen, "UNJUDGED deploy, release, update, install"),
  "a lane with no measurement is NAMED, by name: " .. tostring(screen))
check(has(screen, "no measurement"), "and the line says what that costs: a red in them is never seen")
check(screen:find("^wa factory status  [^\n]*UNJUDGED") ~= nil, "on the FIRST line, where a reader cannot miss it")
-- Half measured: only the unmeasured ones are named.
local half = factory.render(report({
  ship = measured_ship, deploy = measured_deploy, release = { measured = false },
  update = measured_update, install = measured_install,
}))
check(has(half, "UNJUDGED release ") and not has(half, "UNJUDGED release,"),
  "only the lane without a measurement is named: " .. tostring(half))
local full = factory.render(report({
  ship = measured_ship, deploy = measured_deploy, release = measured_release,
  update = measured_update, install = measured_install,
}))
check(not has(full, "UNJUDGED"), "a factory whose lanes are all measured says nothing about it")
-- AND IT IS COMPUTED, not typed twice: collect() names the lanes that answered `measured = false` - here, a node
-- with no checkout at all, so every lane is unmeasured and every one of them is named.
do
  local real = { repo = factory.repo, data_dir = factory.data_dir, list = factory.list, read = factory.read }
  factory.repo = function() return nil end
  factory.data_dir = function() return "/data" end
  factory.list = function() return {} end
  factory.read = function() return nil end
  local collected = factory.collect({})
  factory.repo, factory.data_dir, factory.list, factory.read = real.repo, real.data_dir, real.list, real.read
  check(#(collected.unmeasured or {}) == 5, "collect() names every lane with no measurement: "
    .. table.concat(collected.unmeasured or {}, ", "))
  check(has(factory.render(collected), "UNJUDGED ship, deploy, release, update, install"),
    "and the screen carries them: " .. tostring(factory.render(collected)))
  check(select(2, factory.render(collected):gsub("\n", "")) <= 12, "and it is still one screen (at most 12 lines)")
end

if failed == 0 then print("factory one spelling ok (" .. checks .. " checks)")
else print("factory one spelling: " .. failed .. " FAILED of " .. checks); os.exit(1) end

