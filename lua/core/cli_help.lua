-- `wa <verb> --help` IS A QUESTION, AND A QUESTION RUNS NOTHING.
--
-- MEASURED 23/11 09:30Z (Fable), and again by this mission in a scratch home: `wa update --help` ran a LOCAL
-- UPDATE. It answered with the update's own report ("no sentinel watcher ownership was verified, so nothing can
-- safely accept this deploy: the request was not queued") and exit 1 - a refusal that reads like a bug in the
-- guard rather than the answer to a question - and it only failed to install anything because the runtime check
-- refused first on that machine. `wa land --help`, `wa release --help`, `wa session park --help` and every
-- other acting verb had the same shape: the flag travelled into the verb as an argument, and the verb acted.
--
-- WHY IT MATTERS MORE THAN IT LOOKS. A model or a person asking "what does this do" is exactly the caller who
-- must be able to ask before acting; here the safest-looking question was the one that deployed.
--
-- WHAT THIS FILE IS, and is not:
--   * it is the ONE list of the verbs that CHANGE something a person would have to undo by hand (a node's
--     install, the public channel, the fleet's membership, a session's schedule, a queued turn, the disk), with
--     the usage lines that answer for each of them;
--   * it is checked ABOVE the dispatch (lua/core/init.lua), so a verb's own body never sees the flag;
--   * it is NOT a second help text for a verb that already answers `--help` itself: those are listed in
--     M.DELEGATES and keep their own, more detailed words. `wa update <node> --help` is the measured case
--     (lua/core/remote_update.lua prints ten lines and runs nothing); `wa update --help` has no such branch and
--     is what this file exists for;
--   * a read-only verb (status, nodes, watch, capabilities, sessions, paths, ...) is deliberately NOT listed:
--     asking it for help already runs nothing, so a guard there would only be a second place to keep in step.
--
-- A verb added to the CLI that acts belongs here, and scripts/test-cli-help.sh enumerates M.ACTING so the list
-- is a thing a gate reads, not a habit.
local M = {}

-- The verbs that act, in the order `wa help` reads, each with the lines that answer for it. "usage:" first, so a
-- reader (and the row) can tell an answer from an execution.
M.ACTING = {
  { verb = "update", lines = {
    "usage: wa update [--check] [--detach|--follow]   update THIS node (tree: the Sentinel deploy; release: the verified bundle)",
    "       wa update <node> [--commit <sha>] [--binary|--tree|--release] [--reason <text>] [--json] [--detach|--follow]",
    "       wa update <node> --status | --rollback | --to <sha> | --pin | --unpin",
    "  --check is read-only: it says whether this node is behind what an update would install",
    "  --follow follows the install to its end, and is the default; --detach asks and returns at once" } },
  { verb = "land", lines = {
    "usage: wa land --ready | --branches a,b [--dry-run] [--no-deploy]   the landing pipeline, as one machine",
    "       wa land --resume | status [--run <id>] | ready <branch> <sha>   continue, read, or record a READY line",
    "  it merges, gates, pushes, moves main, publishes, deploys and publishes the public channel" } },
  -- THE FACTORY'S VERBS, ONCE (Victor 07/12: "make --help work. wa factory should work flawlessly"). MEASURED:
  -- `wa factory land --help` answered the usage of status/health/measure with exit 0 - a question about a verb
  -- that does not exist, answered as if it did - and `wa factory status --help` answered for all three. Each
  -- sub-verb carries its own lines here, the whole-verb answer is DERIVED from them below (so the two cannot
  -- drift), and lua/core/factory.lua refuses an unknown verb with the words this file builds (M.no_such_sub).
  { verb = "factory", subs = {
    -- THE THREE DOORS AND THE QUESTION (lua/core/factory_door.lua, 07/12). Each reads where its stage stands, does
    -- the one step that is due, and ends with "next: <command>"; none of them waits.
    { name = "land", lines = {
      "usage: wa factory land <branch> [--approve] [--again] [--session <id>]   a committed branch onto main:",
      "  proves it, asks the lane, reads the landing; --approve is your self-review of a reviewed path" } },
    -- THE CUT IS THIS VERB AND THERE IS NO SECOND SPELLING (EVOLUTION-PLAN.md section 5, 12/12): `wa factory
    -- release` absorbs the cut, so the cut's own flags travel through it and no other verb cuts a release.
    { name = "release", lines = {
      "usage: wa factory release [--commit <sha>]   a release of main's tip: health, then the cut;",
      "  the cut's own flags travel through the same verb: --dry-run, --no-deploy, --until <step>, --signer <node|local>;",
      "  asking it again continues a stopped cut (there is no --resume/--again here)" } },
    { name = "deploy", lines = {
      "usage: wa factory deploy [--commit <sha>] [--again] [--session <id>]   install the release on this node" } },
    { name = "next", lines = {
      "usage: wa factory next   the one command that is due on this node, and why; it changes nothing" } },
    { name = "status", lines = {
      "usage: wa factory status [--json] [--repo <checkout>]   the five lanes on one screen",
      "  ship | deploy | release | update | install: each number against its target, what runs, what is stuck" } },
    { name = "health", lines = {
      "usage: wa factory health [--repo <checkout>]   the full suite on the newest main, beside the train;",
      "  a row a landing turned red is confirmed alone, bisected, and that landing reverted through the queue" } },
    { name = "measure", lines = {
      "usage: wa factory measure [--repo <checkout>]   time a fresh install and an update from the public channel" } },
  }, valued = { ["--repo"] = true, ["--session"] = true, ["--commit"] = true } },
  { verb = "release", lines = {
    "usage: wa release trust-key ... --node <peer>   another node's trust set",
    "       wa release rehearse   the gates a cut depends on, asked of the real fleet; it changes nothing",
    "  the CUT itself is wa factory release (one spelling per verb: this verb no longer cuts a release)" } },
  { verb = "clean", lines = {
    "usage: wa clean [--dry-run] [--days N] [--pin <path>] [--cap <percent>] [--status]",
    "  reclaims this node's one build root: landed worktrees, old operations/logs/temp, and the cap" } },
  { verb = "session", lines = {
    "usage: wa session park <id> [--reason <text>] [--mission <name>]   hold a session's schedule",
    "       wa session release <id> | status [<id>]",
    "       wa session note <id> \"<text>\" [--by <entity>] [--label <word>]   leave a note for its next turn; starts none",
    "       wa session handover <from> [<to>] [--reason <text>] [--force]   take over its notes, wakes and ops",
    "       wa session start <node> --prompt <text> [--cwd <dir>]   start a session on another node" } },
  { verb = "steer", lines = {
    "usage: wa steer <session> \"<note>\" [--status]   queue a note for a session whose run is in flight" } },
  { verb = "subagent", lines = {
    "usage: wa subagent adopt <id> [--reason <text>] [--session <adopter>] [--key <k>] [--json]",
    "  another session's child becomes the adopter's: its reports and subtree move, the old parent gets a note" } },
  { verb = "bind", lines = {
    "usage: wa bind [service|status|renew|run] | unbind | nodes pending | accept <pairing-code>",
    "  a binding is a pairing this node accepts and acts on; it is written where the runtime reads it" } },
  { verb = "unbind", lines = { "usage: wa unbind [service|status]   stop acting on a binding this node holds" } },
  { verb = "accept", lines = { "usage: wa accept <pairing-code>   accept a pending pairing request" } },
  { verb = "promote", lines = { "usage: wa promote <node>   confirm a node of this network (administrator)" } },
  { verb = "demote", lines = { "usage: wa demote <node>   withdraw a node's confirmed place (administrator)" } },
  { verb = "revoke", lines = { "usage: wa revoke <node>   remove a node's access (administrator)" } },
  { verb = "network", lines = {
    "usage: wa network role <node-id> master|guest | forget <node-id> | remove <node-id> | approve <node-id>",
    "  administrator-controlled changes to who this network is" } },
  { verb = "fleet", lines = {
    "usage: wa fleet push-roster <node> [--replace-key <hex>]   install this fleet's roster on a node, then verify it" } },
  { verb = "approve", lines = {
    "usage: wa approve [on|off|status|list|only|except|send|edit|reject|cancel]   the gate on outgoing drafts",
    "  send/reject/edit decide a real outgoing message" } },
  { verb = "call", lines = { "usage: wa call <node> <capability> [args-json]   run work on another node" } },
  { verb = "whatsapp", lines = {
    "usage: wa whatsapp archive list|cut|restore|unload|push|expire [YYYY-MM]   the index's monthly archives" } },
  { verb = "mcp", lines = {
    "usage: wa mcp list [--all] [--refresh] [--width <columns>]   the MCP connectors this node can use",
    "       wa mcp add <name> <url | program [args...]> [--tools a,b] [--read a,b]   add one, probe it and turn it on" } },
  { verb = "services", lines = {
    "usage: wa services list|status|start|stop|enable|disable <name>   service components, no turn required" } },
  { verb = "eval", lines = {
    "usage: wa eval capture|list|run|report|verdict|reviewer   freeze real tasks, replay, review, read metrics" } },
  { verb = "mission", lines = {
    "usage: wa mission launch <name> <base> | start <name> | resume <name> [--msg <text>] | status [name]",
    "       wa mission stop <name> | amend <name> <file> | preflight <name>",
    "  the mission loop: a worker, its branch, its gate" } },
  { verb = "backup", lines = { "usage: wa backup [--to <dir>] | list   snapshot every store with its manifest" } },
  { verb = "restore", lines = { "usage: wa restore --from <dir>   put a snapshot back after re-checking every byte" } },
  { verb = "setup", lines = { "usage: wa setup fonts [--undo]   install wa's two faces for this user" } },
  { verb = "init", lines = { "usage: wa init [--db <path>]   initialise this node's database" } },
  { verb = "remember", lines = { "usage: wa remember <text>   store a fact in this node's memory" } },
  { verb = "forget", lines = { "usage: wa forget <id>   remove a memory by id" } },
}

-- A verb whose OWN dispatch already answers --help without acting. The shape of the arguments decides, because
-- the two forms are different commands: `wa update <node> --help` is lua/core/remote_update.lua's detailed help
-- (six usage lines and its flag list), `wa update --help` reaches the local updater, which is why this file
-- catches it. A verb that grows a help of its own adds a predicate here and keeps its words.
M.DELEGATES = {
  update = function(args)
    local second = tostring((args or {})[2] or "")
    return second ~= "" and second:sub(1, 1) ~= "-"
  end,
  -- EVERY `wa release` form is answered by the binary's own release CLI (rust/wa-host/src/release.rs, `wa
  -- release verify` / `wa release trust-key`), which prints its usage and runs nothing before the interpreter
  -- boots - or, for the retired `cut`, by the refusal in lua/core/init.lua. So this file answers for no form of
  -- it: a verb that is a question either way has nothing to guard here.
  release = function(args) local _ = args; return true end,
}

-- The verbs whose bare `--help` is answered by another layer that already had the words (the binary's release
-- CLI): the row drives them and holds them to the SHAPE (exit 0, a usage line, nothing else), not to this file's
-- text, which is the background for their acting form.
M.OWNS_HELP = { release = true }

-- A verb with sub-verbs answers for all of them with the sub-verbs' own lines, in order: the first keeps its
-- "usage:", the others stand under it (the same six columns, as spaces), then the verb's tail. Derived, so the
-- whole-verb answer and a sub-verb's answer are one text.
for _, entry in ipairs(M.ACTING) do
  if entry.subs then
    entry.lines = {}
    for index, sub in ipairs(entry.subs) do
      for row, line in ipairs(sub.lines) do
        if row == 1 and index > 1 then line = (line:gsub("^usage:", "      ")) end
        entry.lines[#entry.lines + 1] = line
      end
    end
    for _, line in ipairs(entry.tail or {}) do entry.lines[#entry.lines + 1] = line end
  end
end

local by_verb = {}
for _, entry in ipairs(M.ACTING) do by_verb[entry.verb] = entry end

-- The sub-verbs of a verb, by name, in the order they are listed: {} for a verb that has none.
function M.subs(verb)
  local names = {}
  local entry = by_verb[tostring(verb or "")]
  for _, sub in ipairs(entry and entry.subs or {}) do names[#names + 1] = sub.name end
  return names
end

-- The refusal for a sub-verb that does not exist: it is named, and the ones that do exist are listed. One
-- sentence, built here, so the help path and the verb's own dispatch say the same thing.
function M.no_such_sub(verb, sub)
  return "wa " .. tostring(verb) .. ": no such verb '" .. tostring(sub) .. "' - the verbs are: "
    .. table.concat(M.subs(verb), " | ") .. " (wa " .. tostring(verb) .. " --help)"
end

-- Is this a question? <args> -> true when args[1] is a verb that ACTS and a --help/-h is asked of it, unless the
-- verb answers that flag itself for this shape of arguments.
function M.asked(args)
  if type(args) ~= "table" then return false end
  local verb = tostring(args[1] or "")
  if by_verb[verb] == nil then return false end
  local asked = false
  for index = 2, #args do
    local arg = tostring(args[index] or "")
    if arg == "--help" or arg == "-h" then asked = true break end
  end
  if not asked then return false end
  local delegate = M.DELEGATES[verb]
  if delegate and delegate(args) then return false end
  return true
end

-- The lines that answer for args[1], joined the way print() prints them, and the exit status of the answer.
-- A verb with sub-verbs answers for the ONE that was asked about (the first argument that is not a flag); with
-- none named it answers for all of them; a sub-verb it does not have is refused by name, status 2.
function M.answer(args)
  local entry = by_verb[tostring((args or {})[1] or "")]
  if entry == nil then return nil end
  if entry.subs then
    local asked
    -- A flag's VALUE is not a verb: `wa factory --repo <dir> --help` asks about the factory, not about <dir>.
    local index = 2
    while index <= #args do
      local arg = tostring(args[index] or "")
      if entry.valued and entry.valued[arg] then index = index + 1
      elseif arg:sub(1, 1) ~= "-" then asked = arg break end
      index = index + 1
    end
    if asked then
      for _, sub in ipairs(entry.subs) do
        if sub.name == asked then return table.concat(sub.lines, "\n"), 0 end
      end
      return M.no_such_sub(entry.verb, asked), 2
    end
  end
  return table.concat(entry.lines, "\n"), 0
end

-- The answer's TEXT alone - one value, as it always was, so `print(help.text(args))` prints the lines and
-- nothing after them (scripts/lib/cli-help-verbs.lua does exactly that; a second return value put a tab and the
-- status on the last line of every verb's help, which the cli-help row caught, 07/12).
function M.text(args)
  local text = M.answer(args)
  return text
end

function M.verbs()
  local names = {}
  for _, entry in ipairs(M.ACTING) do names[#names + 1] = entry.verb end
  return names
end

return M
