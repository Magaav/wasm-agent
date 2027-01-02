-- wasm-agent CLI, in Lua. Capabilities come from the host (`host.*`).
local json = dofile("lua/vendor/json.lua")
local memory = dofile("lua/core/memory.lua")

-- Every command this process runs passes the path guard first (lua/core/path_guard.lua): a recursive
-- delete of a home, a root, `~/.wasm-agent` or the install tree is refused by name, whoever asked for
-- it. Installed here, once, so a call site added later cannot forget it. Measured 11/11: a test took
-- its scratch from WASM_AGENT_HOME and deleted the operator's whole home.
dofile("lua/core/path_guard.lua").install(host)

-- Where this Lua came from: the compiled-in copy, or - on an installed node - the pinned tree
-- deploy installs beside the binary (<install>/lua-core, verified against the binary's capability
-- digest; `wa --lua-tree` says which). That tree is the shipping copy, not dev mode: none of the
-- dev-mode rules below apply to it. A Lua-only change reaches a node through that tree with no
-- compile (scripts/deploy.sh "Lua fast path").
--
-- A dev-mode node must not write the operator's ledger.
--
-- `WASM_AGENT_LUA_ROOT` makes the installed binary read `lua/` from a checkout, which is what
-- makes self-evolution possible - and it is also how one ledger came to hold 39 binaries and
-- four `lua_root`s, both naming generations in the same tables, and 25 full-prompt cache misses
-- worth about half of everything this node had ever spent. `scripts/dev-agent.cmd` gives a dev
-- node its own home; this is the other half, for the run that does not go through the launcher.
--
-- The test is the *ledger about to be opened*, not the flags: the host always sets
-- `WASM_AGENT_DB` (to the resolved default when `--db` is absent), so "no override" cannot be
-- read from the environment. Refused when that path is the operator's own ledger and the Lua
-- came from a checkout; a scratch `--db`, or any `WASM_AGENT_HOME`, is a candidate node and is
-- left alone - the suites and a candidate node run that way. Before `memory.setup()`, so the
-- refusal costs no database work and writes nothing.
do
  local function norm(value)
    return (tostring(value or ""):gsub("\\", "/"):gsub("/+$", "")):lower()
  end
  local root = host.getenv("WASM_AGENT_LUA_ROOT")
  local operator_home = host.getenv("USERPROFILE") or host.getenv("HOME") or ""
  local production_db = norm(operator_home .. "/.wasm-agent/memory.db")
  if root and root ~= "" and norm(host.getenv("WASM_AGENT_DB")) == production_db
     and not host.getenv("WASM_AGENT_HOME")
     and host.getenv("WASM_AGENT_ALLOW_DEV_HOME") ~= "1" then
    print("wa: refusing on-disk Lua (" .. root .. ") against the operator's ledger.")
    print("    " .. tostring(host.getenv("WASM_AGENT_DB")))
    print("    A dev node is a candidate node: give it its own home, or a scratch ledger.")
    print("      scripts/dev-agent.cmd            its own home, gitignored (Windows)")
    print("      WASM_AGENT_HOME=<dir> wa ...     any candidate home")
    print("      wa --db <scratch.db> ...         a scratch ledger")
    print("    Deliberate override: WASM_AGENT_ALLOW_DEV_HOME=1")
    os.exit(2)
  end
end

-- A NODE THAT STARTS AFTER A CUT FINISHES THE MIGRATION ITSELF (slice (b), requirement 5). The shell half
-- renames a legacy path aside and then links it through the pointer, so a cut between the two leaves the path
-- absent on purpose (the binary falls back to its compiled-in Lua and says so once). Putting it back cannot be a
-- shell script - the script may be the thing that is missing - so it happens here, before the tree is needed and
-- before the ledger is opened. It is inert on a node with no version pointer (today's layout) and it never
-- replaces a real file or directory. Its own module, so the one rule has one place.
do
  local ok, repair = pcall(dofile, "lua/core/version_repair.lua")
  if ok and type(repair) == "table" and type(repair.repair) == "function" then
    local ok2, result = pcall(repair.repair, {})
    if ok2 and type(result) == "table" and (result.repaired or 0) > 0 then
      io.stderr:write("wa: finished a half-done version migration (" .. result.repaired .. " link(s) put back)\n")
    end
  end
end

memory.setup()

local function line(item)
  if item.content then
    local tags = ""
    if item.tags and #item.tags > 0 then tags = " [" .. table.concat(item.tags, ", ") .. "]" end
    return string.format("%s  %s%s  %s", item.id, item.scope or "", tags, item.content)
  end
  return json.encode(item)
end

local function each(rows)
  if #rows == 0 then print("(empty)") return end
  for _, row in ipairs(rows) do print(line(row)) end
end

local function limit_of(value, fallback)
  return tonumber(value) or fallback
end

-- Resolve read-only aliases here, so the original parsers keep their exit codes and output.
if args[1] == "analytics" then
  local route, code = dofile("lua/core/analytics.lua").run(args)
  if not route then os.exit(code or 0) end
  args = route
end
local command = args[1]
-- `wa --continue` / `wa -c` / `wa --session <id>`: the chat's own flags work without the word
-- `chat`, so the first thing typed after a reboot gets back the thread that was open.
if command == "--continue" or command == "-c" or command == "--session" or command == "--resume" then
  table.insert(args, 1, "chat")
  command = "chat"
end
if command == nil or command == "chat" then
  -- A new session is new work: past the disk cap the node runs its own `wa clean` first, and refuses
  -- by name when cleaning cannot help (docs/ONEROOT.md, rule 4). It costs one measurement otherwise.
  if not dofile("lua/core/clean.lua").guard("session") then os.exit(1) end
  -- Propagate the REPL's status: `wa chat --session <bogus>` exits non-zero so a
  -- script can tell a rejected session from a successful one.
  local code = dofile("lua/core/chat.lua").run(args)
  if code and code ~= 0 then os.exit(code) end
  return
end

-- `wa <verb> --help` IS A QUESTION, AND A QUESTION RUNS NOTHING (Fable, 23/11).
--
-- MEASURED 23/11 09:30Z, and again by this mission in a scratch home: `wa update --help` ran a LOCAL UPDATE and
-- answered with the update's own report - a deploy request refused for want of a sentinel watcher. The flag went
-- into the verb as an argument and the verb acted. The list of the verbs that ACT, and the lines that answer for
-- each of them, is lua/core/cli_help.lua; this is the ONE place the flag is taken, above every branch below, so
-- no verb's body ever sees it. A verb that already answers --help itself keeps its own words (cli_help.asked
-- says which, and why `wa update <node> --help` still reaches remote_update.lua).
do
  local cli_help = dofile("lua/core/cli_help.lua")
  if cli_help.asked(args) then
    -- The answer and its exit status: a question about a sub-verb that does not exist is refused by name
    -- (cli_help.text), never answered with the usage of the verbs that do.
    local text, code = cli_help.answer(args)
    if code and code ~= 0 then io.stderr:write(tostring(text) .. "\n"); os.exit(code) end
    print(text)
    return
  end
end

-- `wa update` / `wa --update`: the same request `/update` makes in the chat and the window, from a
-- shell - so one command updates any node: a tree install queues the Sentinel deploy, a release install
-- runs the verifying bootstrap. `--check` is read-only: is this node behind what an update would install?
--
-- `wa update <node> [...]` is the fabric form (lua/core/remote_update.lua, docs/REMOTE-UPDATE.md): a
-- master asks another node to update ITSELF, under that node's own Sentinel and rules. It is checked
-- first and falls through to this node's own update when the second word is not a node name.
-- `wa update --all` is the read-only table of every node this node can see (lua/core/update_all.lua).
if command == "update" or command == "--update" then
  -- `wa update requests [--sweep]` FIRST: the record listing and the named sweep (update-requests-settle). Parsed here
  -- because `requests` must never be mistaken for a node name by the fabric form below.
  if args[2] == "requests" then
    local rest = {}
    for i = 2, #args do rest[#rest + 1] = args[i] end
    os.exit(dofile("lua/core/update_requests_cli.lua").run(rest) or 0)
  end
  -- `wa update --all`: one read-only table over the fabric (lua/core/update_all.lua). Parsed BEFORE the
  -- fabric form below, because that one reads its first word as a node name and falls through on a flag -
  -- and `--all` must never be mistaken for a node called `--all` on the path that installs things.
  for i = 2, #args do
    if args[i] == "--all" then
      local table_report = dofile("lua/core/update_all.lua").run({})
      print(dofile("lua/core/redact.lua").text(table_report))
      return
    end
  end
  -- ONE COMMAND, AND IT TELLS YOU WHAT HAPPENED (Fable/Victor, 24/11, slice 1). Parsed before anything
  -- acts: `--follow` attaches to a deploy already in flight and asks for nothing; `--detach` writes the
  -- request and returns; with neither, `wa update` writes the request and follows it to its end.
  -- MEASURED on `work`, 24/11: `wa update` printed nothing for minutes while a build ran, and 361 s into
  -- a build that died it printed nothing at all. Nobody should have to know a file path, or a second
  -- command, to learn what the install they started is doing or how it ended.
  local remote = dofile("lua/core/remote_update.lua").cli(args)
  if remote ~= nil then os.exit(remote) end
  -- A FLAG THIS NODE'S OWN UPDATE DOES NOT KNOW IS A REFUSAL, NOT AN UPDATE (gap 11, Fable 03/12 13:28Z).
  --
  -- MEASURED 03/12 on avell: the loop that read the four flags this command has ended in a bare `end`, so
  -- every other word was dropped and the update ran anyway - `wa update --rollback` queued a deploy and
  -- followed it to the end. The parse lives in lua/core/update_args.lua (pure, and the row that tests it is
  -- scripts/test-update-args.lua), and it is asked here: before the screen, before any module is loaded and
  -- before anything is read, fetched, backed up or written. A refusal costs nothing and leaves nothing.
  local parsed = dofile("lua/core/update_args.lua").parse(args)
  if not parsed.ok then
    for _, line in ipairs(parsed.lines) do io.stderr:write(line .. "\n") end
    os.exit(2)
  end
  local check, follow_only, detach, verbose = parsed.check, parsed.follow, parsed.detach, parsed.verbose
  -- `wa update --accept <id>`: THE DETACHED SIDE of a request this node already accepted
  -- (lua/core/remote_update.lua, M.spawn_accepted). It is the child the accepting peer call starts, so
  -- the expensive tail of a remote request - the pre-update backup (101 s measured on `work` 24/11), then
  -- the request to this node's own Sentinel - runs after the caller's relay deadline has expired, and the
  -- accept record it settles is what that caller polls by id. Not a verb a human types: the id is on the
  -- record the accept wrote.
  local accept_index = nil
  for i = 2, #args do if args[i] == "--accept" then accept_index = i end end
  if accept_index then
    local accepted_id = args[accept_index + 1]
    if type(accepted_id) ~= "string" or accepted_id == "" then
      print("wa update --accept <id>: the id of the request this node accepted is required")
      os.exit(2)
    end
    local answered = dofile("lua/core/remote_update.lua").run_accepted(accepted_id)
    print(tostring(answered and (answered.detail or answered.error) or "the accepted request produced no answer"))
    os.exit((answered and answered.ok == true) and 0 or 1)
  end
  -- `wa update --rollback`: put back the pair the last install replaced (gap 11, Fable 03/12 13:28Z).
  --
  -- One line before, one line after, and the work is scripts/rollback-node.sh's: this branch decides nothing
  -- about how to restore a pair, it hands that script to the Sentinel (lua/core/update.lua M.rollback) and
  -- prints what was queued and where the record will land. No screen line here: a rollback is not a search for
  -- updates, and "checking for updates" would be a false start for an undo.
  if parsed.rollback then
    local answer = dofile("lua/core/update.lua").rollback({ reason = parsed.values["--reason"] })
    if answer.ok ~= true then
      print("not rolled back: " .. tostring(answer.message or answer.error or "the rollback did not run"))
      if answer.observed and tostring(answer.observed) ~= "" then print("  observed: " .. tostring(answer.observed)) end
      if answer.manual then print("  by hand, now: " .. tostring(answer.manual)) end
      if answer.next then print("  next: " .. tostring(answer.next)) end
      os.exit(1)
    end
    print(tostring(answer.message))
    if answer.next then print(tostring(answer.next)) end
    return
  end

  -- THE SCREEN FIRST, THE MODULES AFTER (bug 4, Victor 27/11: "wa update took a really long time to output the
  -- first line. We need instantaneous"). MEASURED before this reorder on this node: `wa update --follow` put its
  -- first byte on a pipe at 585 ms, while `wa --version` answered in 6 ms - so the cost was this branch loading
  -- update.lua, redact.lua and update_follow.lua (three dofiles) BEFORE the screen existed. The line is drawn
  -- now, then the modules are read, because nothing on the first line depends on them.
  -- the ONE line and the ONE last line (mission update-is-one-line); it decides nothing, it draws
  --
  -- AND THE FIRST LINE NAMES WHAT THIS NODE RUNS, WITHOUT WAITING FOR THE NETWORK (C2, Fable 03/12): "from v0.1.3
  -- (81611d2a) -> checking for updates". update.lua is loaded first for that (its from half reads installed.txt and
  -- objects on disk only: MEASURED 03/12, 6 ms to load, 68 ms for the first git show, first line ~160 ms after the
  -- process starts with origin unreachable - scripts/test-update-first-line.sh). redact and update_follow still
  -- load after the line is drawn.
  -- THE MOMENT THE PERSON ASKED (C3): taken before anything is read, backed up or requested, and written beside the
  -- request it leads to (lua/core/update_result.lua), so the one result line counts from here.
  local command_started = math.floor(tonumber(host.now and host.now() or os.time()) or 0)
  local screen = dofile("lua/core/update_screen.lua")
  local updater = dofile("lua/core/update.lua")
  local early_ui, from = nil, nil
  if not check then
    early_ui = screen.new({ verbose = verbose })
    from = updater.from_facts({})
    early_ui:phase(screen.from_to({ from_version = from.from_version, from_commit = from.from_commit, to_note = screen.START }))
  end
  local redact = dofile("lua/core/redact.lua")
  local follow = dofile("lua/core/update_follow.lua")
  if check then
    local report = updater.check({})
    print(redact.text(report.message or json.encode(report)))
    -- The published release, as a second, separate fact (the window's banner reads the same check).
    local feed = updater.run({ check = true })
    if feed.release and feed.release.state == "behind" then print(redact.text("release feed: " .. feed.release.message)) end
    -- (b)(i), Fable 24/11: "is there a published artifact for the commit I am on, and for the one I am
    -- behind by". Two things the first version got wrong, both fixed here:
    --   * IT REFRESHES FIRST. `--check` is the one place a person ASKS, and it answered from a list three
    --     days old. Bounded (`banner.REFRESH_SECONDS`), and a failed refresh is named with the old list's
    --     own date - never silently skipped, never read as "this is current".
    --   * IT NAMES THE RELEASE THE INSTALLER WOULD TAKE. "no published binary for <sha>" is true by name
    --     and false in effect: the installer also accepts a release built from the same compiled inputs.
    --     `listing` runs that lookup (`M.covering`) and prints the tag it finds; when the lookup cannot
    --     run, its own fallback sentence says what the installer will do at install time.
    local banner_ok, banner = pcall(dofile, "lua/core/update_banner.lua")
    if banner_ok and type(banner) == "table" and type(banner.listing) == "function" then
      local refreshed = { ok = false, reason = "refresh_unavailable" }
      if type(banner.refresh) == "function" then
        refreshed = banner.refresh({ tree = report.tree, seconds = banner.REFRESH_SECONDS })
      end
      local listing = banner.listing({
        installed = report.installed, target = report.target, tree = report.tree,
        read = refreshed.ok and "just now" or nil,
        refresh_failed = (not refreshed.ok) and tostring(refreshed.reason or "refresh_failed") or nil,
        cache_root = updater.install_dir() .. "/node-binaries",
        seconds = banner.REFRESH_SECONDS,
      })
      for _, line in ipairs(listing.lines or {}) do print(redact.text(line)) end
    end
    return
  end
  -- ONE MOVING LINE, AND ONE LAST LINE THAT SAYS WHAT HAPPENED (mission update-is-one-line, Fable and
  -- Victor 25/11). The screen is opened BEFORE anything is read, fetched or asked: the first line is on the
  -- terminal in the first milliseconds. MEASURED with the old path on a scratch node with no network: the
  -- first byte came at 1.2-1.6 s, because `updater.facts`, the git fetch, the sentinel round trip and the
  -- pre-update backup all ran before anything was printed - and on `work` those seconds are a network's.
  -- Nothing the installer says is printed: it goes to the log the last line names, and `--verbose` streams
  -- it for the person who asks for it.
  local ui = early_ui or screen.new({ verbose = verbose })
  local function now_s() return tonumber(host.now and host.now() or os.time()) or 0 end
  if not early_ui then ui:phase(screen.START) end
  local asking_since = now_s()
  local report, plan
  -- `--verbose` notes: the sentences the quiet screen does not print (the install's plan, the sentinel's
  -- queue line, the advice). Collected whatever the mode, printed only when somebody asked.
  local notes = {}
  if follow_only then
    -- No request is written: attach to the newest deploy this node still has in flight, and say so
    -- plainly when there is none.
    local request, why = follow.latest({})
    if not request then
      ui:finish(screen.not_updated("there is no deploy in flight to follow: " .. tostring(why)))
      os.exit(1)
    end
    report = { ok = true, request = request }
    notes[#notes + 1] = "following the newest deploy on this node: " .. tostring(request)
  else
    -- THE FAST PATH FIRST (budget: "already up to date" under 1 s and ONE request, no git fetch, no
    -- sentinel round trip). It is a local read plus ONE `git ls-remote`, and it answers only when the
    -- install record, the tree's HEAD and origin's main AGREE; any unknown falls through to the slow path.
    local quick = updater.up_to_date({})
    if quick.known == true and quick.current == true then
      ui:finish(screen.current(quick.commit))
      return
    end
    -- FROM -> TO, BEFORE ANYTHING IS DONE (C2 a, 03/12; the bar is `mise upgrade`, which names both versions
    -- before it works). STEP 0 measured the old screen: `checking for updates`, then nothing about a version
    -- until the last line, and the "from" printed nowhere at all. Reads only (installed.txt, objects on disk, and
    -- the ls-remote the fast path above already made); the words are update_screen's, the same /update says.
    ui:line(redact.text(screen.from_to(updater.from_to({ quick = quick, from = from }))))
    -- ONE LINE PER PHASE, AS IT STARTS (factory-boring item 18): the backup store by store, the ask, the request id.
    report = updater.run({ reason = "requested with `wa update`", quick = quick,
      progress = function(line) ui:line(redact.text(line)) end })
    if report.request then
      pcall(dofile("lua/core/update_result.lua").record, { request = report.request, started_at = command_started,
        session_id = "", from_commit = from and from.from_commit, from_version = from and from.from_version, surface = "wa update" })
    end
    -- THE PLAN SAID WHAT THIS INSTALL IS: a download or a build (follow.plan). It is a note now: on the
    -- screen the phase itself says `downloading` or `compiling`, from the installer's own words.
    if report.ok == true then
      plan = follow.plan({ target = report.commit or "", tree = report.tree, install = report.install })
      for _, line in ipairs(plan.lines or {}) do notes[#notes + 1] = redact.text(line) end
    end
    if report.message then notes[#notes + 1] = redact.text(report.message) end
    if report.release and report.release.state == "behind" then notes[#notes + 1] = redact.text("release: " .. tostring(report.release.message)) end
    if report.observed and not report.ok then notes[#notes + 1] = redact.text("observed: " .. tostring(report.observed)) end
    if report.next then notes[#notes + 1] = redact.text("next: " .. tostring(report.next)) end
  end
  if verbose then
    for _, line in ipairs(notes) do ui:line(line) end
    ui:line(redact.text(follow.HINT))
  end
  -- NOT UPDATED: one sentence, and the promise the person needs to walk away - the node still runs what it
  -- ran. The log line names where the installer's own words are, when there are any.
  if report.ok ~= true then
    ui:finish(screen.not_updated(redact.text(report.message or report.error or report.status or "the update did not run")))
    os.exit(1)
  end
  -- A QUESTION ALREADY ANSWERED: this node runs the commit an update would install. Nothing is written,
  -- nothing is fetched and nothing is asked of the sentinel (`update.up_to_date`, the fast path).
  if report.status == "current" then
    ui:finish(screen.current(report.installed_commit or report.commit))
    return
  end
  local p = follow.paths({})
  -- A RELEASE INSTALL QUEUES A UNIT AND IS NOT WATCHED FROM HERE: its log is the unit's own. MEASURED
  -- 25/11: the old path followed a sentinel request that a release update never writes, and ended 1800 s
  -- later on a failure it had invented.
  if report.queued == true and report.request == nil then
    ui:finish(screen.not_updated("the install is queued as " .. tostring(report.unit or "a unit") ..
      " and had not reported when this command ended"), report.log or p.deploy_out)
    return
  end
  if detach and not follow_only then
    -- NOTHING QUEUED IS NOT A SUCCESS (item 18): --detach exits 0 only when a request was written.
    if not report.request or tostring(report.request) == "" then
      ui:finish(screen.not_updated("nothing was queued: the sentinel named no request"))
      os.exit(1)
    end
    ui:finish(redact.text(follow.DETACHED), follow.request_log({ request = report.request }) or p.deploy_out)
    return
  end
  -- `triple` travels into the follow because the one line that may say "building from source" names the
  -- machine's channel: it is printed only when the installer itself declared a build.
  local result = follow.follow({ request = report.request, started_at = asking_since,
    target = report.commit or "", triple = plan and plan.triple or nil, install = report.install,
    screen = ui, verbose = verbose })
  -- ONE LOG FILE PER UPDATE, named in the last line (item 4): a deploy appends every install to one file,
  -- so this request's own section is copied to its own file. When the copy cannot be made the deploy's own
  -- log is named instead - the person is never left without the words.
  local log = follow.request_log({ request = report.request }) or p.deploy_out
  local taken = math.max(0, now_s() - asking_since)
  local commit = result.commit or report.commit or ""
  -- THE ONE RESULT LINE, SAID ONCE (C3, Fable 03/12): from the person's command to the node answering on the new
  -- build, with the share spent waiting for a running turn; a failure says what was put back. Said here OR in the
  -- restarted chat of the session that asked - and nothing the second time. When the deploy wrote no result this
  -- command can read, the follower's own verdict below answers, as it did before.
  local said_line, said_why, said = nil, nil, nil
  if not (result.unperformed or result.timed_out or result.unknown) then
    local result_ok, module = pcall(dofile, "lua/core/update_result.lua")
    if result_ok then said_line, said = module.once({ request = report.request, surface = "wa update" }) end
    if result_ok and not said_line then said_why = said end
  end
  if said_why == "said" then
    ui:finish("")
    if result.state ~= "installed" then os.exit(1) end
    return
  end
  if said_line then
    ui:finish(redact.text(said_line), log)
    if type(said) == "table" and said.verdict ~= "installed" then os.exit(1) end
    return
  end
  if result.state == "installed" then
    ui:finish(screen.updated(updater.version_at(report.tree, commit), commit, taken), log)
    return
  end
  if result.state == "installed_with_problems" then
    -- THE INSTALL HAPPENED and something else did not: the good news first, because it is the true one.
    ui:finish(screen.with_problems(commit, result.problems, result.detail), log)
    os.exit(1)
  end
  if result.unperformed or result.timed_out or result.unknown then
    ui:finish(screen.not_updated("this deploy is still queued: the sentinel has not started it (" ..
      tostring(result.body or "no phase reported") .. ")"), log)
    os.exit(1)
  end
  ui:finish(screen.not_updated(result.detail or result.body or "the deploy did not install this node"), log)
  os.exit(1)
  return
end

-- `wa land`: the whole landing pipeline as one command (lua/core/land.lua, docs/LAND.md). READY
-- branches -> a merged tree -> the weighted gate -> the incoming push -> main -> the verified artifacts ->
-- the release -> every node in ring order. A state machine with a journal: `--resume` continues at the step
-- that failed, and a push, a main fast-forward or a publish recorded done is never repeated.
-- `wa events`: the ledger, read or followed (lua/core/event_ledger.lua). A landing, a preflight and a
-- worker that finished each write ONE row with one schema, and this is the door an outside agent uses:
-- `wa events --follow --kind land` prints the steps as they happen, one JSON object per line with --json.
if command == "events" then
  local code = dofile("lua/core/event_ledger.lua").cli(args)
  if code and code ~= 0 then os.exit(code) end
  return
end

-- `wa factory status`: the five lanes (ship | deploy | release | update | install) on one screen
-- (lua/core/factory.lua, mission five-lanes step 0).
if command == "factory" then
  local code = dofile("lua/core/factory.lua").cli(args)
  if code and code ~= 0 then os.exit(code) end
  return
end

if command == "land" then
  local code = dofile("lua/core/land.lua").cli(args)
  if code and code ~= 0 then os.exit(code) end
  return
end

-- "wa release trust-key ... --node <peer>": the trust set of ANOTHER node (lua/core/release_trust.lua).
-- The binary answers the local form itself, before the interpreter boots (rust/wa-host/src/release.rs), and
-- it declines (exits nothing) only for the --node form, which is why this door exists. The gate is the word
-- itself: nothing else in the CLI may pay for reading this module.
if command == "release" then
  -- THE RELEASE LOOP (FACTORY.md rule 1) is `wa factory release` (EVOLUTION-PLAN.md section 5) - a signed release
  -- from main's tip, rolled to the fleet: lua/core/land.lua's state machine with nothing to land. What is left on
  -- this verb is the lane's own questions: `rehearse` and the trust set.
  -- `wa release rehearse` (lua/core/release_rehearse.lua): the gates a cut depends on, run against the real fleet,
  -- changing nothing. Not `wa update` and not a release: no build, tag, publish or deploy - it reads each ring
  -- node own record and asks every node for its canaries. The release verb is the binary own (rust/wa-host/src/ release.rs)
  -- plus this door, so the verb lives HERE and not in a second `command == release` branch.
  if args[2] == "rehearse" then
    local code = dofile("lua/core/release_rehearse.lua").run({ table.unpack(args, 3) })
    if code and code ~= 0 then os.exit(code) end
    return
  end
  -- THE CUT HAD A SECOND SPELLING AND IT IS RETIRED (EVOLUTION-PLAN.md section 5, 12/12): wa factory release is
  -- the ONE spelling of the cut, and it hands the same arguments to the same machine (lua/core/land.lua). The old
  -- spelling is refused BY NAME, from the list in lua/core/retired.lua, so a script written against it fails loudly
  -- with the command that works instead of silently doing nothing - or, worse, something.
  local retired_verb = dofile("lua/core/retired.lua").verb_text(args)
  if retired_verb then
    io.stderr:write(retired_verb .. "\n")
    os.exit(2)
  end
  local trust = dofile("lua/core/release_trust.lua")
  local code = trust.cli(args)
  if code ~= nil then os.exit(code) end
end

if command == "init" then
  print(json.encode({ schema = "ok" }))
elseif command == "remember" then
  print((memory.remember(args[2], "global", {})))
elseif command == "recall" then
  each(memory.recall(args[2], limit_of(args[3], 10)))
elseif command == "memories" then
  each(memory.memories(nil, limit_of(args[2], 50)))
elseif command == "forget" then
  print(json.encode({ forgotten = memory.forget(args[2]) }))
elseif command == "skills" then
  local skills = dofile("lua/core/skills.lua").list(true)
  if #skills == 0 then print("(no skills found)") end
  for _, skill in ipairs(skills) do
    print(string.format("%s  %s", skill.name, skill.path))
    print("    " .. skill.description)
  end
elseif command == "stats" then
  local stats = memory.stats()
  stats.tool_misses_command = "wa counters --tool-misses"
  print(json.encode(stats))
elseif command == "status" then
  -- One health line per fact, from this checkout (the Lua core, not the host).
  dofile("lua/core/status.lua").report()
elseif command == "clean" then
  -- One command over the node's one root (docs/ONEROOT.md): landed worktrees, operations/logs/temp
  -- past retention, pins, and the cap. The rules are Rust (`rust/wa-capabilities/src/disk.rs`); this
  -- is the command line and the table the operator reads.
  os.exit(dofile("lua/core/clean.lua").run(args) or 0)
elseif command == "toolchain" then
  -- What this node needs in order to build *itself*, and how to get it on this machine. Asking is
  -- read-only; only `ensure --yes` installs anything. The exit code is useful in scripts: non-zero
  -- when a toolchain is missing.
  os.exit(dofile("lua/core/toolchain.lua").cli(args) or 0)
elseif command == "resume" then
  -- Recovery, in two halves: see what was left unfinished, then continue it.
  --
  -- Reporting is read-only on purpose. "Visible" and "recovered" are different
  -- claims: a command that silently repairs what it prints cannot be used to
  -- check whether anything is wrong, and a repair nobody asked for destroys the
  -- evidence of the crash. `wa resume` prints; `wa resume <prompt>` continues the
  -- thread, with the model told what was lost.
  local target, prompt, list_only, index = nil, {}, false, 2
  while args[index] do
    local arg = args[index]
    if arg == "--session" then
      target = args[index + 1]
      index = index + 2
    elseif arg == "--list" then
      list_only = true
      index = index + 1
    else
      prompt[#prompt + 1] = arg
      index = index + 1
    end
  end

  local function report(state)
    local short = string.sub(state.session_id or "", 1, 8)
    print(string.format("  %s  messages=%d  %s", short, state.messages or 0, state.detail))
    if state.question ~= "" then
      print("            asked     " .. tostring(state.question):gsub("%s+", " "):sub(1, 120))
    end
    -- The recorded history is shown even when the thread is settled now: a reply
    -- written after a crash is not the same thing as a reply, and the record is
    -- the only place that difference survives.
    if state.interruptions > 0 then
      print(string.format("            history   left unfinished %d time(s); newest at turn %d: %s",
        state.interruptions, state.recorded_seq, state.recorded_reason))
    end
    if state.state == "unfinished" then
      print(string.format("            recover   wa resume --session %s \"continue where you stopped\"", short))
    end
  end

  local states, targeted = nil, false
  if target and target ~= "" then
    local state = memory.session_state(target)
    if not state then
      print("  no such session: " .. target)
      print("  list them with: wa sessions")
      os.exit(2)
    end
    state.messages = memory.message_count(target)
    states, targeted = { state }, true
    -- `wa resume --session <id>` is the operator's resume, so the session's held schedule re-arms with
    -- it (operator, 13/11: once interrupted it stops, once it resumes it resumes). The wakes were never
    -- touched by the pause, so what is due fires once rather than once per missed interval, and nothing
    -- fires before this line. Nothing held, nothing said.
    local resumed_ok, resumed = pcall(function() return dofile("lua/core/selfloop.lua").resume(target) end)
    if resumed_ok and type(resumed) == "table" and resumed.parked then
      -- A parked session is NOT re-armed by this command (22/11): the operator stopped it on purpose,
      -- and the one command that lifts a park is named rather than assumed.
      print("  wakes     held: this session is parked" .. (tostring(resumed.reason or "") ~= "" and (" (" .. tostring(resumed.reason) .. ")") or ""))
      print("            release it with: wa session release " .. target)
    elseif resumed_ok and type(resumed) == "table" and resumed.resumed then
      print(string.format("  wakes     %d re-armed (they were paused by an interrupt)%s",
        tonumber(resumed.pending) or 0,
        (tonumber(resumed.overdue) or 0) > 0 and ", the overdue one fires once" or ""))
    end
  else
    states = memory.unfinished(nil, 40)
  end

  if #states == 0 then
    local latest = memory.latest_session("master", "")
    local settled = latest and memory.session_state(latest.id)
    print("  none - nothing is waiting")
    print("  newest thread: " .. (settled and settled.detail or "no sessions yet"))
    if #prompt > 0 then
      -- Do not swallow the prompt: say what is happening and run it in the
      -- newest thread, which is what `--continue` would do anyway.
      print("  running the prompt in the newest thread instead")
      local code = dofile("lua/core/chat.lua").run({ "chat", "--continue", table.concat(prompt, " ") })
      if code and code ~= 0 then os.exit(code) end
    end
    return
  end

  if #prompt > 0 and not list_only then
    -- Continuing: the report's advice ("run wa resume --session ...") is about to
    -- be carried out, and the banner below repeats the detail. One line of
    -- orientation, then the handoff.
    local first = states[1]
    print(string.format("  resuming %s  messages=%d  %s",
      string.sub(first.session_id, 1, 8), first.messages or 0, first.detail))
  else
    if not targeted then print("  waiting: " .. (#states == 1 and "1 thread" or (#states .. " threads"))) end
    for _, state in ipairs(states) do report(state) end
  end
  if list_only or #prompt == 0 then return end

  local id = target or states[1].session_id
  local argv = { "chat", "--session", id }
  for _, word in ipairs(prompt) do argv[#argv + 1] = word end
  local code = dofile("lua/core/chat.lua").run(argv)
  if code and code ~= 0 then os.exit(code) end
elseif command == "sessions" then
  local rows = memory.list_sessions(nil, limit_of(args[2], 20), { states = true })
  if #rows == 0 then print("(no sessions)") end
  for _, row in ipairs(rows) do
    print(string.format("%s  %-10s messages=%-3d %-12s %s", row.id, row.user_id or "",
      tonumber(row.message_count) or 0, row.state or "-", row.title or ""))
    -- A thread that needs attention says why, on its own line: the state column
    -- is a label, and a label alone would make the reader open every session.
    if row.state == "unfinished" then print("      " .. row.state_detail) end
  end
elseif command == "nodes" then
  if args[2]=='pending' then
    local result=dofile('lua/core/binding_cli.lua').run('nodes','pending')
    if result.error or result.ok==false then os.exit(1) end
  elseif args[2]=='probe' then
    -- ONE peer's accepted capabilities, printed as one JSON line (item 10 of the node-ops round). This is
    -- the child half of the parallel list: M.list starts one per peer at once, because the only
    -- concurrency a node has is supervised processes (host.http blocks). It is not a model-facing verb.
    local nodes = dofile("lua/core/nodes.lua")
    print(json.encode(nodes.probe(args[3])))
  else
    local nodes = dofile("lua/core/nodes.lua")
    local list = nodes.list()
    -- relay: only when a peer is missing, the relay's last detach and why (nodes.relay_note).
    print(json.encode({ node_id = (nodes.identity() or {}).node_id, nodes = list, relay = nodes.relay_note(list) }))
  end
elseif command == "stt" then
  -- The speech queue's node role, changed while the node runs (docs/WHATSAPP-TRANSCRIPTION.md,
  -- "Changing the role live"). `wa stt status` answers with what this node is doing *now* and which
  -- layer said so; `wa stt role ...` persists the setting, and the serving node adopts it on its next
  -- tick (this process only stores it: starting speech threads in a one-shot command would let it
  -- take a job it dies holding). The words, the precedence and the write are the module's
  -- (`lua/core/stt.lua`); this is the dispatch only.
  local result = dofile("lua/core/stt.lua").cli({ table.unpack(args, 2) })
  print(json.encode(result))
  if result and result.ok == false then os.exit(1) end
elseif command == "build-env" then
  -- The node build record, readable and checkable without a build (item 3 of the node-ops round).
  -- ONE reader exists (scripts/lib/build-requirements.sh); this prints what it says, and a key no
  -- build reads is a refusal by name with the one line that fixes it - the same verdict
  -- scripts/fast.sh and scripts/deploy.sh take, so an operator sees the answer before a build does.
  --
  -- TWO MEASURED BUGS, both fixed here (item 10 of the node-ops round):
  --   * the root came from WA_INSTALL_DIR, which is where the BINARY is installed, not the user home the
  --     record hangs off (<home>/.wasm-agent/build.env). lua/core/paths.lua is the one place that answers
  --     the home; a second derivation here disagreed with every other reader.
  --   * the argument was quoted with Lua's %q, which is Lua syntax, not shell syntax: measured,
  --     ("%q"):format("/tmp/a$HOME `id` b") printed "/tmp/a$HOME `id` b" with double quotes, so
  --     the shell EXPANDED $HOME and RAN id. A path with a space, a $ or a backtick was not passed
  --     through, it was executed. shell_quote below is the POSIX single-quote form (the one
  --     lua/core/harness_evaluator.lua already uses for the same reason).
  local paths = dofile("lua/core/paths.lua")
  local root = paths.home() or host.getenv("WASM_AGENT_HOME") or host.getenv("HOME") or ""
  local function shell_quote(text) return "'" .. tostring(text or ""):gsub("'", "'\\''") .. "'" end
  local script = (host.getenv("WASM_AGENT_LUA_ROOT") or ".") .. "/scripts/lib/build-requirements.sh"
  local ran, raw = pcall(host.exec, "bash " .. shell_quote(script) .. " record " .. shell_quote(root), "", 60)
  local answer = type(raw) == "string" and (select(2, pcall(json.decode, raw))) or raw
  local code = type(answer) == "table" and (tonumber(answer.code) or 0) or 0
  print(type(answer) == "table" and (answer.stdout or "") or tostring(raw))
  if code ~= 0 then os.exit(code) end
elseif command == "backup" or command == "restore" then
  -- The snapshot an operator can take and put back with one command (item 1 of the node-ops round):
  -- 'wa backup' snapshots every store with its manifest, 'wa backup list' names them, and
  -- 'wa restore --from DIR' puts one back after re-checking every copy's bytes. The module owns both
  -- (lua/core/backup_cli.lua, lua/core/backup.lua); this is the dispatch only.
  local code = dofile("lua/core/backup_cli.lua").run(command, { table.unpack(args, 2) })
  if code and code ~= 0 then os.exit(code) end
elseif command == "setup" then
  -- 'wa setup fonts' (item 3 of the wa-fonts mission, Victor 19/11): install wa's two faces for this
  -- user and give a KNOWN terminal the fallback that can draw wa's icons. Run by the installer too, with
  -- no prompt - the line it prints afterwards is the notice, and --undo reverses it. An unknown
  -- subcommand is refused by name rather than falling through to nothing.
  local sub = tostring(args[2] or "")
  if sub == "fonts" then
    local code = dofile("lua/core/font_setup.lua").cli({ table.unpack(args, 3) })
    if code and code ~= 0 then os.exit(code) end
  else
    print("usage: wa setup fonts [--undo] [--dry-run] [--verbose]")
    print("  installs JetBrains Mono + wa Icons for this user and points a known terminal at them")
    os.exit(2)
  end
elseif command == "paths" then
  -- What an operator runs first when the agent says "no model configured": where
  -- this node keeps its files, and which file the host actually reads for the
  -- settings. A wrong path here is worse than no path - it sends the user off to
  -- edit a file that will never be loaded (which is what the Git Bash HOME bug
  -- did, silently).
  local paths = dofile("lua/core/paths.lua")
  local all = paths.all()
  local ok, live = pcall(function() return host.paths() end)
  if not ok or type(live) ~= "table" then
    print("note: this host has no host.paths(); the paths below are derived from the environment")
  end
  for _, field in ipairs({ "home", "config", "data", "cache", "temp" }) do
    print(string.format("%-12s %s", field, tostring(all[field])))
  end
  local present = paths.config_file_present()
  print(string.format("%-12s %s  (%s)", "config file", paths.config_file(),
    present and "present, read at startup" or "missing, nothing to read"))
elseif command == "call" then
  local nodes = dofile("lua/core/nodes.lua")
  local payload = {}
  if args[4] and args[4] ~= "" then
    local ok, decoded = pcall(json.decode, args[4])
    if ok and type(decoded) == "table" then payload = decoded end
  end
  local result = nodes.remote_call(args[2], args[3], payload)
  print(json.encode(result))
  if type(result) == "table" and result.error == "mesh_refused" then os.exit(1) end
elseif command == "watch" then
  -- Follow a session on another node, read-only (docs/SESSION-WATCH.md). The body is the module's: this
  -- is the dispatch only, and it is next to `call` because it is the same signed peer path.
  local code = dofile("lua/core/session_watch.lua").cli(args)
  if code then os.exit(code) end
elseif command == "session" and (args[2] == "park" or args[2] == "release" or args[2] == "status" or args[2] == "end"
    or args[2] == "note" or args[2] == "handover") then
  -- Park a session's schedule, release it, or read which sessions are parked (22/11: a session whose
  -- mission was stopped kept working, because nothing in this program knew the session was parked).
  -- The body is the module's; this is the dispatch only, beside `session start` because it is the same
  -- noun - and the exit code is the verb's, because a release of something that is not parked is a
  -- refusal a shell caller must be able to read.
  local rest = {}
  for i = 3, #args do rest[#rest + 1] = args[i] end
  local code = dofile("lua/core/session_park.lua").cli(args[2], rest, { user_id = "master" })
  if code and code ~= 0 then os.exit(code) end
elseif command == "session" and args[2] == "start" then
  -- The operator's half of `session_start`: start a session on another node, print its id at once.
  local code = dofile("lua/core/session_watch.lua").start_cli(args)
  if code then os.exit(code) end
elseif command == "steer" then
  -- `wa steer <session> "<note>"`: a note for a session whose run is in flight, into its durable inbox
  -- (lua/core/steer_cli.lua). The answer to "how do I steer a running session without killing it".
  local code = dofile("lua/core/steer_cli.lua").run((function()
    local rest = {}
    for i = 2, #args do rest[#rest + 1] = args[i] end
    return rest
  end)())
  if code and code ~= 0 then os.exit(code) end
elseif command == 'bind' or command == 'unbind' or command == 'accept' or command == 'promote' or command == 'demote' or command == 'revoke' then
  -- The whole remainder, not args[2]: `wa bind permanent renew <service>` is one intent, and keeping
  -- only the second word made the one-shot CLI unable to express it (it fell back to the service
  -- prompt and to the ordinary consent word).
  local result=dofile('lua/core/binding_cli.lua').run(command,table.concat(args,' ',2))
  if result.error or result.ok==false then os.exit(1) end
elseif command == "network" then
  local verb, target = args[2], args[3]
  if not (target and (verb == "role" or verb == "forget" or verb == "remove" or verb == "approve")) then
    print(json.encode({ error = "usage: wa network role <node-id> master|guest | wa network forget <node-id>"
      .. " | wa network remove <node-id> [--nonce <n>] [--approval <json>]"
      .. " | wa network approve <node-id> --for <node-id> --nonce <n>" }))
    os.exit(2)
  end
  -- --flag value pairs after the node id. "wa network remove" needs them: a retirement is two
  -- administrators' decision, and the second signature is what --approval carries.
  local flags, index = {}, 4
  while index <= #args do
    local word = tostring(args[index])
    if word:sub(1, 2) == "--" then flags[word:sub(3)] = args[index + 1]; index = index + 2
    else index = index + 1 end
  end
  local nodes = dofile("lua/core/nodes.lua")
  local result = (verb == "forget" and nodes.network_forget(target))
    or (verb == "remove" and nodes.network_remove(target, { nonce = flags.nonce, approval = flags.approval }))
    or (verb == "approve" and nodes.network_approve_retire(target, flags["for"], flags.nonce))
    or nodes.network_role(target, flags.role or args[4])
  print(json.encode(result))
  if result.error then os.exit(1) end
elseif command == "fleet" then
  -- The fleet bootstrap (docs/MESH.md section 7): install this fleet's roster on a node that already
  -- accepts this one as an operator, then verify it with a mesh call. The body lives in its own module
  -- so the CLI stays a dispatch table; the fleet key never travels.
  local result = dofile("lua/core/fleet.lua").run(args[2], table.concat(args, ' ', 3))
  if result.error or result.ok == false then os.exit(1) end
elseif command == "access" then
  local access = dofile("lua/core/enrollment.lua")
  print(json.encode(args[2] == "log" and access.events() or access.status()))
elseif command == "capabilities" then
  -- The node's own capability inventory, as data. The list comes from the host registry that
  -- *registers* the capabilities (`rust/wa-capabilities/src/capabilities.rs`), so this verb cannot disagree
  -- with what the node can actually do; `docs/HOST.md` is checked against that registry by a test.
  -- `--json` is the machine form (what the sandbox's capabilities() answers with), the default is
  -- one line per capability for a reader.
  local inventory = dofile("lua/core/capability_inventory.lua")
  local text = inventory.json()
  if not text then
    print(json.encode({ error = "capability_inventory_unavailable" }))
    os.exit(1)
  end
  if args[2] == "--json" then print(text) else print(inventory.text()) end
elseif command == "services" then
  -- The operator's door to the service components (lua/core/services_cli.lua): list, status, start,
  -- stop, enable, disable - no turn and no model required, which is the whole point on a model-less
  -- node. Every verb goes through the registry's own master gate (lua/core/services.lua).
  local code = dofile("lua/core/services_cli.lua").run({ table.unpack(args, 2) })
  if code and code ~= 0 then os.exit(code) end
elseif command == "mcp" then
  -- `wa mcp list`: the same two groups and columns `/mcp` draws, as plain text, with no turn and no model
  -- (lua/core/mcp_cli.lua, `run_cli`). It prints the balloon's own first page rather than a table of its
  -- own, so the window and a pipe cannot disagree about a row.
  local answer = dofile("lua/core/mcp_cli.lua").run_cli({ table.unpack(args, 2) })
  if type(answer) == "table" and answer.exit then os.exit(answer.exit) end
elseif command == "approve" then
  -- The operator's gate on outgoing WhatsApp drafts (lua/core/approve.lua, docs/APPROVE.md): the
  -- switch, the queue of drafts, and the decision. Every answer comes from the node that HOLDS THE
  -- ACCOUNT - the one whose `whatsapp_send` reads the policy - so this command asks and prints; the
  -- balloon the `/approve` of `wa chat` opens is the same code with a screen.
  local rest = table.concat(args, " ", 2)
  local code = dofile("lua/core/approve.lua").run("approve " .. rest, { say = function(text) print(text) end }, nil)
  if type(code) == "table" and code.ok == false then os.exit(1) end

elseif command == "whatsapp" then
  -- Two doors behind one word. `wa whatsapp posting ...` is the operator's switch for the
  -- component's transcript posting gate (lua/core/whatsapp_posting_cli.lua; the gate itself is
  -- lua/core/whatsapp_posting.lua); every other verb is the index archives
  -- (lua/core/whatsapp_archive_cli.lua, docs/WHATSAPP-ARCHIVE.md): list, cut, restore, unload, push,
  -- expire. Both need no turn, so a node whose model is unreachable can still answer what was
  -- archived and still turn the copilot reply on or off. The dispatch is here, so the verb exists in
  -- the binary an operator runs, not only in a module.
  local posting_cli = tostring(args[2] or "") == "posting"
  local cli_path = posting_cli and "lua/core/whatsapp_posting_cli.lua" or "lua/core/whatsapp_archive_cli.lua"
  local cli_args = posting_cli and { table.unpack(args, 3) } or { table.unpack(args, 2) }
  local code = dofile(cli_path).run(cli_args)
  if code and code ~= 0 then os.exit(code) end
elseif command == "test" then
  -- `wa test --at <sha> <row>`: one fast row at a base commit and at this tree (item 5/8, #46).
  --
  -- The worker is scripts/lib/row-at-sha.sh, and the script form is scripts/row-at-sha.sh: one
  -- implementation with three faces. The whole comparison runs as ONE supervised operation, so a row that
  -- hangs has its process group killed and named instead of holding the node; the worker clears the
  -- WASM_AGENT_*/WA_MESH* allow-list for each side, exactly as scripts/fast.sh does.
  --
  --   wa test --at <sha> <row> [--repo DIR] [--json]
  --
  -- Exit: 0 a verdict was produced, 1 the row passed at the base and fails here, 2 refused/no comparison.
  local at, row, repo, as_json = nil, nil, nil, false
  local i = 2
  while i <= #args do
    local arg = tostring(args[i] or "")
    if arg == "--at" then at = args[i + 1]; i = i + 2
    elseif arg == "--repo" then repo = args[i + 1]; i = i + 2
    elseif arg == "--json" then as_json = true; i = i + 1
    elseif arg:sub(1, 1) == "-" then
      print("wa test: refused(row_at_sha_unknown_option): " .. arg .. " (usage: wa test --at <sha> <row> [--repo DIR] [--json])")
      os.exit(2)
    else row = arg; i = i + 1
    end
  end
  if not at then
    print("wa test: refused(row_at_sha_commit_required): name the base commit -- wa test --at <sha> <row>")
    os.exit(2)
  end
  if not row then
    print("wa test: refused(row_at_sha_row_required): name the row -- wa test --at <sha> <row>")
    os.exit(2)
  end
  -- THE COMMIT IS VALIDATED BEFORE ANY SHELL EXISTS (item 5 of the node-ops round). The comparison is a
  -- bash command this verb builds, and the commit arrives from a caller's hand. A value that is not a
  -- commit cannot be compared, so it is refused here by name: nothing is quoted, nothing is executed, and
  -- a caller who meant `--at latest` learns that from the refusal instead of from bash's own complaint.
  -- The rule is an ALLOW-LIST (hex only), not a block-list of characters somebody remembered.
  local at_text = tostring(at or "")
  if not at_text:match("^%x+$") then
    local shown = at_text:gsub("[^%w%._/-]", "?")
    print("wa test: refused(row_at_sha_bad_commit): --at " .. shown .. " is not a commit sha (hex digits only); nothing was run")
    os.exit(2)
  end
  local root = host.getenv("WASM_AGENT_LUA_ROOT") or "."
  repo = repo or root
  local lib = root .. "/scripts/lib/row-at-sha.sh"
  if host.path_kind and host.path_kind(lib) ~= "file" then
    print("wa test: refused(row_at_sha_lib_missing): " .. lib .. " is not there, so there is no comparison to run")
    os.exit(2)
  end
  -- The worker's own fields are read back rather than re-derived: it prints class=, base_code=,
  -- change_code= and binary=, and this verb prints the same facts (as JSON with --json, which is the
  -- shape a harness reads).
  -- SINGLE QUOTES, NOT %q (item 5). `string.format("%q", x)` is Lua's own escaping: it writes `\"`
  -- quoting, `\n` and `\ddd` escapes, and a shell does not read any of them the way Lua wrote them - a
  -- repository path with a backslash or a quote arrived at bash as another string. A value wrapped in
  -- single quotes and with every internal ' closed-escaped-reopened is what `sh` parses back to exactly
  -- these bytes, on every shell this node runs.
  local function shq(value)
    return "'" .. tostring(value):gsub("'", "'\\''") .. "'"
  end
  local command = "bash " .. shq(root .. "/scripts/row-at-sha.sh") .. " " .. shq(at_text)
    .. " " .. shq(tostring(row)) .. " " .. shq(tostring(repo))
  local ran, raw = pcall(host.exec, command, repo, 3600)
  local answer = type(raw) == "string" and (select(2, pcall(json.decode, raw))) or raw
  if not ran or type(answer) ~= "table" then
    print("wa test: refused(row_at_sha_run_failed): the comparison could not run: " .. tostring(raw):sub(1, 200))
    os.exit(2)
  end
  local stdout = tostring(answer.stdout or "")
  local stderr = tostring(answer.stderr or "")
  local fields = {}
  for line in stdout:gmatch("[^\r\n]+") do
    local key, value = line:match("^([a-z_]+)=(.*)$")
    if key then fields[key] = value end
  end
  -- The worker's REFUSAL is the answer when it produced no verdict: it names what was wrong (a sha that is
  -- not a sha, a row that does not exist, a row absent at the base) and its own exit code is passed through
  -- rather than being reported as a missing class= line - a refusal is not a comparison that failed.
  if fields.class == nil and (tonumber(answer.code) or 0) ~= 0 then
    if as_json then
      print(json.encode({ ok = false, error = "row_at_sha_refused", exit = tonumber(answer.code),
        detail = (stderr ~= "" and stderr or stdout):gsub("%s+$", ""), at = tostring(at), row = tostring(row) }))
    else
      io.stderr:write(stderr ~= "" and stderr or stdout)
    end
    os.exit(tonumber(answer.code) or 2)
  end
  if stderr ~= "" and not as_json then io.stderr:write(stderr) end
  if as_json then
    print(json.encode({ ok = (tonumber(answer.code) or 1) == 0, class = fields.class,
      base_code = tonumber(fields.base_code), change_code = tonumber(fields.change_code),
      binary = fields.binary, at = tostring(at), row = tostring(row), exit = tonumber(answer.code) }))
  else
    io.write(stdout)
    if fields.class == nil then
      print("wa test: refused(row_at_sha_no_verdict): the worker produced no class= line, so nothing was compared")
    end
  end
  os.exit(tonumber(answer.code) or 2)
elseif command == "eval" then
  -- The harness evaluator (lua/core/harness_evaluator_cli.lua, docs/HARNESS-EVALUATOR.md): freeze a real
  -- task, replay it against a candidate binary in an isolated home, and print metrics. It gathers
  -- evidence about the harness; it does not gate a release and it does not decide anything. Dispatched
  -- like every other verb, so the engine exists in the binary an operator runs.
  local code = dofile("lua/core/harness_evaluator_cli.lua").run(args)
  if code and code ~= 0 then os.exit(code) end

elseif command == "conform" then
  -- The conformance suite (lua/core/conform.lua, docs/AGENT-SEAT.md principle 7): ~10 recorded-shape
  -- tasks run LIVE against one model, and the rates it measured are stored as that model's profile.
  -- Needs a scratch home of its own (WASM_AGENT_HOME), so a measurement never writes into the node
  -- it is measuring; the refusal below says so rather than measuring the wrong thing.
  local model = args[2]
  if model == nil or model == "" then
    print("wa conform <model>   run the conformance suite against a model and store its profile")
    os.exit(1)
  end
  local home = host.getenv("WASM_AGENT_HOME") or ""
  if home == "" then
    print("conform needs its own scratch home: set WASM_AGENT_HOME to a scratch directory (never the node's own)")
    os.exit(1)
  end
  local provider = dofile("lua/core/provider.lua")
  local conform = dofile("lua/core/conform.lua")
  local memory = dofile('lua/core/memory.lua'); memory.setup()
  local sid = memory.start_session('', 'conform ' .. model, { user_id = 'master' })
  local ctx = { session_id = sid, user_id = 'master', role = 'master' }
  dofile('lua/core/codemode_policy.lua').pin(memory, 'master', ctx)
  local profile = conform.run(model, function(m, messages, tools, stream, opts)
    return provider.complete_with(m, messages, tools, stream, opts)
  end, function(line) print(line) end, function() return conform.harness(memory, 'master', ctx) end)
  local stored, why = conform.store(model, profile)
  print(string.format("conform %s: %d/%d (%s) transport=%s", model, profile.passed, profile.total,
    string.format("%.0f%%", profile.rate * 100), tostring(profile.transport)))
  if not stored then
    print("conform: the profile was measured but not stored: " .. tostring(why))
    os.exit(1)
  end
  local path = dofile("lua/core/model_profile.lua").path(model)
  print("conform: profile stored at " .. tostring(path))
  -- The measurement runs in a SCRATCH home (above), so the node does not read that file: printing where
  -- it landed without saying how it gets installed is how a `wa conform` repair that never worked looked
  -- correct (review r1, item 5).
  print("conform: this home is a scratch one - install the profile on the node, in a normal shell:")
  print("  mkdir -p ~/.wasm-agent/models && cp '" .. tostring(path) .. "' ~/.wasm-agent/models/"
    .. tostring(dofile("lua/core/model_profile.lua").file_name(model) or model) .. ".json")

elseif command == "features" then
  -- The ONE list of user-facing features, and what each last DID (lua/core/feature_health.lua), with its
  -- canary (lua/core/feature_canary.lua). The behaviour is the modules'; this is the dispatch only, and
  -- the exit code is the verb's - a node where a feature has stopped answers non-zero.
  os.exit(dofile("lua/core/features_cli.lua").run(args) or 0)

elseif command == "stalls" then
  -- The one number this node exists to keep an eye on (change/start-instant, item 5): how long a turn
  -- takes to REACH the model. Read-only, and it names the phase each slow run's own preflight row blamed.
  os.exit(dofile("lua/core/stalls.lua").cli(args) or 0)

elseif command == "idle-reads" then
  -- The fresh reads a chat's prompt makes (provider limits, the roster), in a child process: the chat
  -- starts this as a supervised operation so an Enter pressed at the same time does not wait for the
  -- network (lua/core/idle_reads.lua, change/chat-start-guard). READ-ONLY: one JSON line on stdout.
  os.exit(dofile("lua/core/idle_reads.lua").cli(args) or 0)
elseif command == "counters" then
  -- The three numbers the next mission is planned from (docs/CODEMODE.md, "The three counters"), on the
  -- command line: until 22/11 they were printable only from inside the interactive chat (/stats), so an
  -- operator deciding whether durable scripts are worth building had no one command to run. Read-only,
  -- and it prints a per-day window because "high" is a rate (lua/core/counters.lua).
  os.exit(dofile("lua/core/counters.lua").cli(args) or 0)
elseif command == "spend" then
  -- `wa spend [--day YYYY-MM-DD] [--json]`: what the paid routes' replies cost, by provider and model, against the
  -- daily ceiling (lua/core/spend.lua). READ-ONLY; the one reader of the day book on the command line.
  os.exit(dofile("lua/core/spend.lua").cli(args) or 0)

elseif command == "turns" then
  -- The turn feed (lua/core/turnfeed_cli.lua, docs/TURNS.md): the model's own `<turn>` notes, read out
  -- of this node's ledger and every peer that answers, grouped into a ranked queue with a brief per
  -- group. It reads; it changes nothing but its own report files, and it decides nothing - the fix
  -- marker is an operator's statement, not this command's.
  local code = dofile("lua/core/turnfeed_cli.lua").run(args)
  if code and code ~= 0 then os.exit(code) end

elseif command == "mission" then
  -- The mission loop as one verb: launch, start, resume, status, stop, on
  -- the agent-control API. The behaviour is scripts/mission.sh's - liveness is the NODE's run, one answer
  -- permits a start, one fresh session per launch, a done file with the rc - and the missions root is
  -- configurable (MISSION_ROOT, then MISSIONS_DIR, then ~/Work/missions), so a test never touches the
  -- operator's own root.
  local mission = dofile("lua/core/mission.lua")
  local verb = tostring(args[2] or "")
  local flags = {}
  local positional = {}
  -- A flag takes the value after it when that word is not itself a flag, so --wa <path> and --wa=<path>
  -- are the same request; a bare flag stays true.
  local index = 3
  while index <= #args do
    local word = tostring(args[index])
    local key, value = word:match("^%-(%-[%w%-]+)=(.*)$")
    if word:match("^%-%-[%w%-]+$") and args[index + 1] and not tostring(args[index + 1]):match("^%-%-") then
      flags[word:sub(3)] = tostring(args[index + 1]); index = index + 2
    elseif word:match("^%-%-") then flags[word:sub(3)] = true; index = index + 1
    else positional[#positional + 1] = word; index = index + 1 end
  end
  local ctx = { user_id = "master", role = "master", session_id = host.getenv("WA_SESSION") or "" }
  local request = { name = positional[1], base = positional[2], root = flags.root,
    message = flags.msg or flags.message, force = flags.force == true,
    repository = flags.repo or flags.repository, wa = flags.wa,
    -- `amend` takes the text from a FILE (the script's own form) or from --text, which the verb writes to a
    -- temporary file in the mission dir and removes again; the script is found, never guessed (mission.lua
    -- M.amend_script), and --script names it explicitly.
    file = flags.file or flags.f or positional[2], text = flags.text, script = flags.script,
    wait_seconds = tonumber(flags["wait-seconds"]) }
  local result
  if verb == "launch" then
    if not request.name or not request.base then
      print("usage: wa mission launch <name> <base> [--root <dir>] [--repo <path>]")
      os.exit(2)
    end
    result = mission.launch(request, ctx)
  elseif verb == "start" then result = mission.start(request, ctx)
  elseif verb == "resume" then result = mission.resume(request, ctx)
  elseif verb == "amend" then
    -- `wa mission amend <name> <file>`: the door to scripts/mission.sh amend, the one implementation of a
    -- change that reaches a worker which is already running (docs/MISSIONS.md 4b).
    result = mission.amend(request, ctx)
  elseif verb == "status" then result = mission.status(request, ctx)
  elseif verb == "stop" then result = mission.stop(request, ctx)
  elseif verb == "preflight" then result = mission.preflight(request, ctx)
  else
    print("usage: wa mission launch <name> <base> | start <name> | resume <name> [--msg <text>] | status [name] | stop <name>")
    print("       wa mission amend <name> <file> | --text <words>   a change into a worker that is already running")
    print("       wa mission preflight <name>   the gate this branch will meet, run before anybody lands it")
    os.exit(2)
  end
  print(json.encode(result))
  -- A verb that answers with an EXIT CODE of its own uses it (mission preflight: 0 green, 1 red, 2
  -- refused - a red gate is an answer, not a broken verb, and a shell caller reads the same number the
  -- script printed). Everything else keeps the old rule: an error is an exit 1.
  if type(result) == "table" and tonumber(result.exit) then os.exit(tonumber(result.exit)) end
  if type(result) == "table" and result.error then os.exit(1) end
elseif command == "help" or command == "--help" or command == "-h" then
  -- `wa --help` and `wa -h` are the same question as `wa help` (23/11): before this they were an unknown
  -- command with exit 2, which is a worse answer to a person who typed the shortest form of the question.
  print("wa [chat] [--continue|-c|--resume <id>] [prompt]  |  remember <text> | recall <query>")
  print("    memories | forget <id>")
  print("    sessions | skills | stats | status | nodes | call <node> <capability> [args-json]")
  print("    watch <node> <session> [--from <cursor>]  follow a session on another node, read-only")
  print("    session start <node> --prompt <text> [--cwd <dir>]  start a session on another node, print its id")
  print("    session park <id> [--reason <text>] [--mission <name>] | release <id> | status [<id>]")
  print("        hold a session's schedule and refuse to resume it; only release lifts the hold")
  print("    stt status | stt role <producer|worker|both|off> [--producer <node>]  this node's speech role, changed live")
  print("    capabilities [--json]  what this node can do: every registered host capability")
  print("    services list|status|start|stop|enable|disable <name>  service components, no turn required")
  print("    mcp list [--all] [--width <columns>]  the MCP connectors this node can use, in two groups")
  print("    eval capture|list|run|report|verdict|reviewer  freeze real tasks, replay isolated, review a branch, read metrics")
  print("    whatsapp archive list|cut|restore|unload|push|expire [YYYY-MM]  the index's monthly archives")
  print("    whatsapp posting status|on|off|allow <chats>|alerts on|off|language <code>  the component's transcript posting switch")
  print("    analytics [report] [--days N] [--json]  tools, tasks, model quality, impact and fleet history; analytics --help lists all reports")
  print("    turns [--since 24h] [--top N] [--json] [--cursor TOKEN]  optional feedback, grouped and ranked")
  print("    stalls [--since <hours>] [--json]  Enter -> first model call: median, p90, the slow ones and what they waited for")
  print("    counters [--days N] [--json]  the three counters (wake_only_round, script_cut_at_cap, handle_mishandled), cumulative and per calendar day")
  print("    counters --tool-misses [--days N] [--top N] [--json]  missing tool names ranked by local searches")
  print("    conform <model>  run the conformance suite against a model and store its profile")
  print("    turns fixed <issue> --sha <commit> [--mission NAME]  track recurrence after a fix")
  print("    resume [--list] [--session <id>] [prompt]   see and continue an unfinished thread")
  print("    chat [--continue|-c|--resume <id>] [--once|-p] [prompt]  one thread; --once exits after its turn(s)")
  print("    steer <session> \"<note>\" [--status]  queue a note for a session whose run is in flight")
  print("    mission amend <name> <file> | --text <words>   a change into a running worker (scripts/mission.sh amend)")
  print("    paths  where this node keeps its files, and the config file it would read")
  print("    clean [--dry-run] [--days N] [--pin <path>] [--cap <percent>] [--status]  reclaim the node's one root")
  print("    approve [on|off|status|list|only|except|send|edit|reject|cancel]  approve outgoing WhatsApp drafts")
  print('    bind [service|status|check <peer>|renew|run] | unbind | nodes pending | accept <pairing-code>')
  print('    promote <node> | demote <node> | revoke <node>  confirmed network controls')
  print("    network role <node-id> master|guest  administrator-controlled network role")
  print("    network forget <node-id>  administrator: remove a stale registration from the rendezvous")
  print("    fleet push-roster <node> [--replace-key <hex>]  install this fleet's roster on a node that already accepts this one, then verify it with a mesh call")
  print("    access [log]  managed-access status or recent local audit events (no model)")
  print("    update [--check] | --update  update this node (tree: Sentinel deploy; release: verified bundle)")
  print("    update --all                 read-only table: what an update would install, per node this node can see")
  print("    update <node> [--status]      ask another node to update itself, then read what it installed")
  print("    update <node> [--binary|--tree] [--commit <sha>]  one deploy verb: a tree deploy, a binary-only")
  print("                                 install, or --rollback to put back the pair the last install replaced")
  print("    land --ready | --branches a,b [--dry-run] [--no-deploy]  the whole landing pipeline as one")
  print("                                 resumable machine: merge, gate, push, main, artifacts, publish, deploy")
  print("    land --resume | status [--run <id>] | ready <branch> <sha>  continue, read, or record a READY line")
  print("    events [--kind land,mission] [--follow] [--since <id>] [--json] | events record ...  the ledger, read or followed")
  print("    mission launch <name> <base> | start | resume [--msg] | status | stop  the mission loop, on the agent-control API")
else
  print("unknown command: " .. tostring(command))
  os.exit(2)
end
