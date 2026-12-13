-- The verbs lua/core/cli_help.lua says ACT, with the lines that answer for each of them, printed for
-- scripts/test-cli-help.sh: the row drives `wa <verb> --help` for the local ones and holds each answer to the
-- text this tree declares, so the guard and its list cannot drift apart or quietly shrink.
--
-- It also checks the module's own properties in-process, which is how the verbs whose ACTING form would reach a
-- fleet are covered without asking a live rendezvous anything (rule 13): `wa network --help` and family are
-- guarded by the same `asked`, and that is what is proved here.
--
--   WA_SCRIPT=scripts/lib/cli-help-verbs.lua wa --db <scratch db>
-- prints, per verb, a "### verb <name>" line, its usage lines, and "### end"; then the verdict line.
local why_home = dofile("scripts/lib/scratch-home.lua").guard("cli-help-verbs.lua")
if why_home then print("REFUSED " .. why_home); os.exit(2) end

local help = dofile("lua/core/cli_help.lua")
local checks = 0
local function ok(condition, message)
  checks = checks + 1
  if not condition then error("check failed: " .. message, 0) end
end

local verbs = help.verbs()
ok(#verbs >= 15, "the list of acting verbs is not a token gesture (" .. #verbs .. " verbs)")

for _, verb in ipairs(verbs) do
  -- A verb whose OWN layer answers every form (the binary's release CLI; and, since EVOLUTION-PLAN.md section 5,
  -- the retired `wa release cut`, refused by lua/core/init.lua) is not guarded by this module: there is no
  -- `asked` of it to assert, and pretending otherwise is the drift this file exists to catch. It keeps its words
  -- for `wa help`, and the shell half of scripts/test-cli-help.sh drives the real binary for it - including the
  -- refusal of the retired spelling.
  if help.OWNS_HELP[verb] then
    ok(help.asked({ verb, "--help" }) == false, "wa " .. verb .. " --help is answered by that verb's own layer")
    ok(type(help.text({ verb })) == "string" and help.text({ verb }):find("^usage: wa " .. verb) == 1,
      "wa " .. verb .. " answers with a usage line")
    print("### delegate " .. verb)
    print("### verb " .. verb)
    print(help.text({ verb }))
    print("### end")
  else
    local probe = { verb }
    local said = table.concat(probe, " ")
    local function with_flag(flag)
      local args = { table.unpack(probe) }
      args[#args + 1] = flag
      return args
    end
    ok(help.asked(with_flag("--help")) == true, "--help is a question for wa " .. said)
    ok(help.asked(with_flag("-h")) == true, "-h is the same question for wa " .. said)
    ok(help.asked(probe) == false, "without the flag wa " .. said .. " is a command, not a question")
    ok(type(help.text({ verb })) == "string" and help.text({ verb }):find("^usage: wa " .. verb) == 1,
      "wa " .. verb .. " answers with a usage line")
    print("### verb " .. verb)
    print(help.text({ verb }))
    print("### end")
  end
end

-- A READ-ONLY verb is not listed, and the guard leaves it alone: asking it for help already runs nothing, so a
-- second place to keep in step is a place to fall out of step.
for _, verb in ipairs({ "status", "nodes", "capabilities", "sessions", "paths", "watch" }) do
  ok(help.asked({ verb, "--help" }) == false, "wa " .. verb .. " is read-only and keeps its own help")
end
-- THE MEASURED CASE (23/11 09:30Z): `wa update --help` reached the LOCAL updater, because remote_update.lua
-- treats a second word starting with -- as "no node named" and falls through. The guarded form is that one; the
-- form that HAS its own detailed help keeps it.
ok(help.asked({ "update", "--help" }) == true, "wa update --help is caught above the dispatch")
ok(help.asked({ "update", "work", "--help" }) == false,
  "wa update <node> --help keeps remote_update.lua's own help, which runs nothing either")
print(string.format("cli-help-verbs ok (%d checks)", checks))
