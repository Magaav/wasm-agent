-- Interactive `wa` chat: model + memory, with local slash commands.
local json = dofile("lua/vendor/json.lua")
local memory = dofile("lua/core/memory.lua")
local provider = dofile("lua/core/provider.lua")
local agentlib = dofile("lua/core/agent.lua")
-- Where this chat is running, for the banner and the footer: `platform.cwd()` is the
-- host's own working directory and `paths.home()` the home to abbreviate it against
-- (never `$HOME` or a drive letter, per AGENTS.md and docs/HOST.md).
local platform = dofile("lua/core/platform.lua")
local paths = dofile("lua/core/paths.lua")
-- Everything this REPL prints is captured by whatever launched it (a terminal,
-- an orchestrator, a test), so it all goes out through the redactor.
local redact = dofile("lua/core/redact.lua")
local run_failure = dofile("lua/core/run_failure.lua")
local updater = dofile("lua/core/update.lua")
-- What a run looks like while it is running. The view owns the status line, the tool
-- lines and the footer; this file owns the session, the commands and the prompt.
--
-- Live reload (docs/HOTRELOAD.md). Every module of the UI and command layer is reached through
-- `reload.require`, which answers a stable proxy: an edit to one of them reaches this session at its next
-- frame or command, and nothing below has to know that happened. The modules this file keeps as plain
-- `dofile`s are the core - the agent, memory, the provider, the ledger, the (guarded) hooks engine and the
-- input reader - which own the session and the in-flight run and are deliberately not reloadable.
local reload = dofile("lua/core/reload.lua")
local cli_view = reload.require("lua/core/cli_view.lua")
-- The reader's input. It is the host that reads it, on a thread of its own, because this
-- interpreter spends the run blocked inside the model call - see that module for why
-- `io.read("*l")` here was the reason nothing could be typed while a run was in flight.
local cli_input = dofile("lua/core/cli_input.lua")
-- `/merge`: the git orchestrator brief. The node does not perform the merge (the worktrees live
-- outside it); the command hands the agent the intent with the hand-off rule suspended.
local merger = dofile("lua/core/merge.lua")
-- `/efficiency_report`: a deterministic read of the harness ledger and the transcript - what the
-- last call sent, what it cost, and which part did not come from the provider's prefix cache. No
-- model call, so it can be run mid-session without spending anything or changing the thread.
local efficiency = dofile("lua/core/efficiency.lua")
-- `/vault`: keys the agent uses by reference and never sees (see that module).
local keys = dofile("lua/core/keys.lua")
-- `!command`: Claude Code's bash mode (see that module).
local bash_mode = dofile("lua/core/bash_mode.lua")
-- Restarting into the same session when a new build is installed or a restart is asked for.
local cli_restart = dofile("lua/core/cli_restart.lua")
-- `/status`: the session, its usage and every provider's limits, as bars.
local status = reload.require("lua/core/status.lua")
-- `/hooks` and the operator's own `/` commands and footer segments (docs/HOOKS.md, docs/MODS.md).
local hooks = dofile("lua/core/hooks.lua")

local M = {}

-- The CLI runs as one user on one node; sessions are keyed by both, so the same
-- machine can keep separate threads per user.
local USER, NODE = "master", ""

-- The commands, their help and the flags that select a session are one registry
-- (`lua/core/commands.lua`), so the list a reader is shown and the arms below cannot drift apart, and
-- `scripts/test-command-parity.cjs` can fail when this REPL is missing a command the window offers.
local commands = reload.require("lua/core/commands.lua")

-- The help is asked for when it is drawn, not once at start: `/help` is part of the reloadable command
-- layer, so a row added to `commands.lua` while a chat is running is in the next `/help` printed.
local function help() return commands.help() end

local function each(rows, render, output)
  output = output or print
  if #rows == 0 then output("(empty)") return end
  for _, row in ipairs(rows) do output(render(row)) end
end

local function memory_line(row)
  local tags = (#row.tags > 0) and (" [" .. table.concat(row.tags, ", ") .. "]") or ""
  return string.format("%s  %s%s  %s", row.id, row.scope, tags, row.content)
end

-- Streaming printer. `wa chat` is launched as a TUI agent (Orca, or a
-- terminal), so output must appear as it is produced: a silent terminal looks
-- hung, and an orchestrator waiting for the terminal to go idle cannot tell the
-- difference between working and stuck.
--
-- The events are handed to the view rather than formatted here, because the shape of a
-- run's output is one decision, not two: `lua/core/cli_view.lua` renders the same
-- events live in a terminal and plainly when this output is captured. The redactor
-- still wraps everything that carries tool or provider text.
local function printer(view)
  return function(event)
    local ready = event
    if event.type == "tool_result" then
      -- Tool results are usually tables (bash returns {code, stdout, stderr}); the view
      -- reads the fields it knows and redacts whatever text it prints.
      local value = event.result
      if type(value) == "table" then
        local clean = {}
        for key, field in pairs(value) do
          clean[key] = (type(field) == "string") and redact.text(field) or field
        end
        value = clean
      elseif type(value) == "string" then
        value = redact.text(value)
      end
      ready = { type = event.type, name = event.name, result = value }
    elseif event.type == "bash_changes" then
      -- The files a command changed: the view renders them, and the model never sees this event.
      ready = { type = "bash_changes", command = event.command, files = event.files,
        refused = event.refused }
    elseif event.type == "change" then
      -- A recorded file change, for the view's diff block (lua/core/diff_view.lua). Only the two
      -- content addresses and the path cross: the texts stay in the store.
      -- `deleted` is the same kind of fact as `created`, and the card names the change with it
      -- (Create/Update/Delete). An allow-list: nothing else of the event crosses.
      ready = { type = "change", name = event.name, path = event.path, before = event.before,
        after = event.after, recorded = event.recorded, added = event.added,
        removed = event.removed, created = event.created, deleted = event.deleted,
        quiet = event.quiet }
    elseif event.type == "remote_change" then
      -- A change made on another node, as the one row the view can honestly draw.
      -- The two texts travel only when the peer sent them; the view draws the card from them and falls
      -- back to its one row when they are absent.
      ready = { type = "remote_change", capability = event.capability, node = event.node,
        path = event.path, ok = event.ok, error = event.error,
        before_text = event.before_text, after_text = event.after_text }
    elseif event.type == "reasoning" then
      -- Reasoning is model output and goes through the redactor for the same reason a tool's
      -- output does: it is text this process did not write and is about to print.
      -- The view uses chars to distinguish a streamed piece from its settled copy.
      ready = { type = "reasoning", text = redact.text(tostring(event.text or "")),
        chars = event.chars, complete = event.complete, subscription_summary = event.subscription_summary }
    end
    -- THE TURN DRAWS ONLY WHILE ITS SESSION IS ON SCREEN (P0 turn-owns-its-session, 30/11). A session picked
    -- mid-turn moves the VIEW, never the turn: everything the turn writes still goes to its own session (the agent's
    -- session_id is not touched until the turn ends), and its rows are drawn again from the ledger when the reader
    -- comes back. Drawing them over another session's thread is the bug this gate is.
    if view.on_turn_event then pcall(view.on_turn_event, event) end
    if view.turn_hidden then
      pcall(view.count_event, view, ready)
      return
    end
    -- A rendering bug must not kill the run it is describing, and must not be silent
    -- either: the view says so once and the run keeps going.
    local handled, problem = pcall(view.event, view, ready)
    if not handled then view:warn(redact.text(tostring(problem))) end
  end
end
-- For scripts/test-chat-printer.lua: the one place a run's events become what the view is handed.
M._printer = printer

-- The update notice at start, and where it lands: the session-status-content line, ONE row above the
-- session status bar, and NOWHERE else (#106).
--
-- Reported twice by the operator (09/11, and again 11/11: "at CLI start ... 'Update available (...)'
-- also lands in the transcript under the welcome block"). The earlier fix moved the notice into that
-- row and then still printed it, so the reader got the same sentence twice: once in the footer, where
-- it belongs, and once in the transcript above the first prompt, where it became part of the chat and
-- scrolled away with it. A transcript line also looks like something the *agent* said, which is the
-- real cost: the notice is the node's, not the conversation's.
--
-- So this returns the line it put in the footer and prints nothing. It is one function instead of an
-- inline block for one reason: `wa chat` cannot be driven to its start in a test (it opens memory, a
-- provider, a binding and a terminal first), and the operator's finding has to be pinned by a test that
-- goes red when a `print` comes back. `scripts/test-cli-notice.lua` is that test - it calls this with a
-- live view and a stubbed host and asserts the transcript receives nothing, and it also starts a real
-- `wa chat` behind it to check the same thing from outside the process.
--
-- `options.banner`, `options.seen` and `options.released` are the seams the test uses; on a real start
-- the banner is read once here, from the same module the footer's session line delegates to.
local function start_notice(view, options)
  local o = options or {}
  if not o.forced and host.getenv("WA_SKIP_UPDATE_CHECK") then return nil end
  local banner = o.banner or dofile("lua/core/update_banner.lua")
  local seen = o.seen or banner.check({ refresh = true })
  local line = seen and seen.line or nil
  if not line and seen and seen.state == "unknown" and seen.reason ~= "checks_disabled" then
    -- The second check, unchanged in what it decides: an install that records a version tag rather
    -- than a published binary release (`release.lua`) still gets told. It used to print; it is the same
    -- one line in the same one row now, because a notice that is worth showing is worth showing once.
    local release_module = dofile("lua/core/release.lua")
    local released = o.released or release_module.check({
      installed = release_module.installed(updater.installed_record()),
    })
    if released and released.state == "behind" then
      line = "update available: " .. (released.message or "a newer release is published") .. " - /update installs it"
    end
  end
  if type(line) ~= "string" or line == "" then return nil end
  -- The row's own text, and the draw that puts it there. `session_notice` is what
  -- `METHODS:session_content` falls back to when no rebuild is claiming the row.
  view.session_notice = redact.text(line)
  if view.session_draw then view:session_draw() end
  return view.session_notice
end

-- Where this chat is running, and on which branch: pi shows both in front of the
-- reader, and a chat in the wrong worktree is otherwise a mistake that costs an hour to
-- notice. Both live in `cli_view` because both are what the banner prints.
function M.run(argv)
  local binding=dofile('lua/core/binding.lua')
  if binding.present() then
    local transport=host.binding_transport and json.decode(host.binding_transport('start'))
    if not transport or not transport.ok then print('binding_transport_unavailable: '..tostring(transport and transport.error));return 2 end
  end
  argv = argv or {}
  -- Session selection. A new thread is the default; `--continue` resumes the
  -- most recent one; `--session <id>` picks exactly that one. A bare word is the
  -- first prompt, so a launcher can start the agent with work already queued.
  local session_id, resume_last, prompt, once = nil, false, {}, false
  local dev = nil
  local index = 2
  while argv[index] do
    local arg = argv[index]
    if arg == "--session" or arg == "--resume" then
      session_id = argv[index + 1] or ""
      index = index + 2
    elseif arg == "--continue" or arg == "-c" then
      resume_last = true
      index = index + 1
    elseif arg == "--dev" then
      -- `wa chat --dev <dir>`: reload the UI and command layer from that working tree (docs/HOTRELOAD.md).
      -- `<dir>` is the directory that CONTAINS `lua/` - a checkout's root - and the status bar says
      -- `dev reload` for as long as it is in use, because a CLI running code that is not what it was
      -- installed with has to say so.
      dev = argv[index + 1] or ""
      index = index + 2
    elseif arg == "--once" or arg == "-p" or arg == "--print" then
      -- The explicit form of what a non-terminal stdin already means: run the turn(s), let go of the
      -- session and exit with the run's status. `-p` is the same letter `pi -p` uses.
      once = true
      index = index + 1
    elseif arg == "--help" or arg == "-h" then
      print(help())
      return 0
    else
      prompt[#prompt + 1] = arg
      index = index + 1
    end
  end
  prompt = table.concat(prompt, " ")

  -- The reload source, named BEFORE the first module of the UI layer is read: `--dev` first (a person at a
  -- keyboard means it), then `WASM_AGENT_HOTRELOAD_DEV`, then - with no flag at all - the payload this node
  -- was deployed with, which is what makes a deploy of UI-only changes reach a session that is already
  -- running (docs/HOTRELOAD.md).
  local requested_dev = (type(dev) == "string" and dev ~= "") and dev or nil
  if not requested_dev then
    local from_env = host.getenv("WASM_AGENT_HOTRELOAD_DEV")
    if type(from_env) == "string" and from_env ~= "" then requested_dev = from_env end
  end
  if requested_dev then
    local kind_ok, kind = pcall(host.path_kind, requested_dev)
    if not kind_ok or kind ~= "dir" then
      print("--dev needs a directory (the one that contains lua/): " .. tostring(requested_dev))
      return 2
    end
    reload.configure({ dev = requested_dev })
  end

  -- SCRIPTED, OR INTERACTIVE. `wa chat "<prompt>"` launched from a script, a scheduled task or an
  -- orchestrator has no terminal on its stdin, and until now it ran its turn and then sat at the
  -- prompt for ever, holding the session: measured 2026-11-11, orchestrators killed `wa` five or more
  -- times in one night and the sessions stayed on `resource_busy` after each kill because nothing
  -- released them in an orderly way. So the mode is decided from the one fact that describes it -
  -- `host.isatty("stdin")` - and an explicit `--once`/`-p` says the same thing for a caller piping a
  -- prompt into a terminal.
  --
  -- A reader at a terminal gets exactly what they had. A scripted caller gets: the turn(s) run, the
  -- session's claim released (each run releases its own, `lua/core/agent.lua`), the process exits with
  -- the run's status, and stdin is never waited on when a prompt came from the command line. A binary
  -- that cannot answer `host.isatty` (an older one) is treated as interactive: this must not change
  -- what an unknown binary does.
  local function stdin_is_a_terminal()
    if type(host) ~= "table" or type(host.isatty) ~= "function" then return nil end
    local ok, value = pcall(host.isatty, "stdin")
    if not ok then return nil end
    return value and true or false
  end
  local scripted = once or stdin_is_a_terminal() == false

  -- NO NEW TURN WHILE A DEPLOY WAITS OR INSTALLS (22/11).
  --
  -- The same rule as the park above, for a different reason: a deploy request that is waiting for this node
  -- to go idle cannot get there while loops keep starting turns, and that is measured - 34 and 30 minutes on
  -- 22/11 with three workers running. A scripted caller (`--once`, or a stdin that is not a terminal) is
  -- refused by name, before the thread is drawn and before any model call; a reader at a terminal is not,
  -- because somebody is there and a pause they did not ask for is worse than one more turn (the run-time gate
  -- in lua/core/agent.lua carries `operator_present` for that).
  --
  -- Exit 2, like the park: this is "refused, nothing ran", not "the turn failed" (docs/SCRIPTED-RUNS.md).
  --
  -- BEFORE THE THREAD, not after it (measured by scripts/test-deploy-wait.sh): the first version of this
  -- check sat after the session was resolved, so a refused `--once` still created an empty thread - one per
  -- attempt, and the workers of the incident attempt again every second. A turn that does not start writes
  -- nothing, including its session.
  if scripted then
    local deploy_pause_ok, deploy_pause = pcall(dofile, "lua/core/deploy_pause.lua")
    if deploy_pause_ok and type(deploy_pause) == "table" and type(deploy_pause.refuse) == "function" then
      local refused = deploy_pause.refuse(host.now())
      if refused then
        print(refused)
        return 2
      end
    end
  end
  -- Which thread this process runs in. Conversational history is the transcript
  -- of that thread; remembered facts live in memory and are deliberately
  -- independent of it, so `--continue` never changes what `recall` finds.
  local session
  if session_id then
    if session_id == "" then
      print("--resume needs an id; list them with: wa sessions")
      return 2
    end
    session = memory.session(session_id)
    if not session then
      print("no such session: " .. session_id)
      print("list them with: wa sessions")
      return 2
    end
  elseif resume_last then
    session = memory.latest_thread(USER, NODE)
    if not session then
      print("nothing to continue; starting a new session")
      resume_last = false
    end
  end
  if not session then
    local id = memory.start_session(NODE, "chat", { user_id = USER, node_id = NODE, title = "chat" })
    -- The node's own orchestration default (the /orchestration screen) is written into a NEW top-level
    -- session here, at its front door; a resumed thread keeps what it had.
    pcall(function() dofile("lua/core/orchestration_mode.lua").apply_default(id, { role = "master", user_id = USER }) end)
    session = memory.session(id) or { id = id }
  end

  -- DEV MODE (docs/EVOLUTION-PLAN.md sections 2 and 3). `--dev <dir>` is a dev session by name - the one
  -- shot, which never writes this node's default - and every session this process opens then takes its own
  -- record and, when dev is on, ONE appended block saying what dev means. Nothing is rebuilt: the block is a
  -- durable row at the end of the transcript, so the frozen prompt prefix survives and no restart is needed.
  if type(dev) == "string" and dev ~= "" then
    pcall(function()
      dofile("lua/core/dev_mode.lua").set(session.id, "on", { role = "master", user_id = USER, node = false })
    end)
  end
  pcall(function() dofile("lua/core/dev_mode.lua").enter(session.id, { role = "master", user_id = USER }) end)

  -- A parked session runs no turn (22/11, docs/SELF-LOOP.md "Park") - unless the reader names it. `--resume <id>`
  -- and `--session <id>` are an explicit resume and LIFT the park, saying whose park it was (session-control A2,
  -- Victor 16/12); `--continue` picks the newest thread without naming it, so a parked one is still refused by
  -- name, before the thread is drawn and before any model call: one line, no message, no token, no new turn.
  local parked_hold = dofile("lua/core/selfloop.lua").hold(session.id)
  if parked_hold and parked_hold.kind == "park" and session_id then
    local lifted = dofile("lua/core/selfloop.lua").resume(session.id, USER, { lift_park = "cli:" .. tostring(USER) })
    if type(lifted) == "table" and lifted.released_park then
      print("released park by " .. (tostring(lifted.by or "") ~= "" and tostring(lifted.by) or "?")
        .. " (" .. (tostring(lifted.reason or "") ~= "" and tostring(lifted.reason) or "no reason given") .. ")")
      parked_hold = nil
    end
  end
  if parked_hold and parked_hold.kind == "park" then
    print("session " .. tostring(session.id) .. " is parked"
      .. (tostring(parked_hold.reason or "") ~= "" and (" (" .. tostring(parked_hold.reason) .. ")") or "")
      .. ": it runs no turn until it is released.")
    print("release it with: wa session release " .. tostring(session.id))
    return 2
  end


  -- This process is ONE session: what the footer shows and what /model, /provider and /login change
  -- are this session's (and the default a new session starts from), never another open session's.
  provider.scope_session(session.id)
  local settings = provider.settings()
  -- Explain local provider state without assuming a managed node exists.
  local why = (not provider.configured()) and provider.why_unconfigured() or ""
  local mode = provider.configured() and (settings.model .. " @ " .. settings.base_url)
    or ("none - " .. why)
  -- Where this chat is, for the banner and the footer. `host.paths()` is the only
  -- supported way to ask for the home directory (AGENTS.md): the environment lies on
  -- Windows, and it does not answer for the working directory at all - that is
  -- `host.runtime_info().cwd`, wrapped by `platform.lua`.
  local cwd = platform.cwd()
  local workspace = cli_view.workspace(cwd, paths.home())
  local reasoning = (function()
    local ok, value = pcall(provider.reasoning, settings.model)
    if not ok or type(value) ~= "table" or not value.supported then return "" end
    -- "provider" is what the node says when it has no level of its own to report: it
    -- means "the endpoint decides", which is not a level a reader can act on.
    local selected = value.selected or ""
    return selected == "provider" and "" or selected
  end)()
  -- A scripted run has no reader: the plain view (no frame, no status line, no escape sequences), so its
  -- stdout is the transcript and not a screen. `nil` means "decide from the terminal", which is what an
  -- interactive run keeps.
  local view_live = nil
  if scripted then view_live = false end
  local build_identity = reload.require("lua/core/build_identity.lua")
  local view = cli_view.new({
    -- A scripted run has no reader: the plain view, whatever the terminal looks like.
    live = view_live,
    -- The terminal title names the worktree, the way pi names the workspace it is
    -- running in; while a run is in flight it carries the phase instead.
    title = "wa - " .. (workspace:match("([^/]+)$") or "chat"),
    workspace = workspace,
    branch = cli_view.branch(cwd),
    -- The model's own window, the same one compaction uses; the env global is only a
    -- fallback inside `cli_view.window`. Reading the global here reported a 1,000,000-token
    -- model as 128.0k and made the footer's percentage eight times too high.
    budget = cli_view.window(settings.model, function(model) return provider.budget(model) end),
    -- The terminal width when it says so, and otherwise the width every terminal has: a
    -- status line that wraps is erased only on its last row, which leaves the row above it
    -- behind as litter.
    -- The terminal's real width, asked of the console rather than assumed: `COLUMNS` is a shell
    -- variable that is normally not exported, and a CLI that fell back to 80 wrapped its answers
    -- into a third of a wide window. See `platform.columns`.
    limit = platform.columns(host.getenv("COLUMNS")),
    -- The session whose wakes the footer counts (docs/SELF-LOOP.md).
    session_id = session.id,
  })
  -- Commands must use the view's scroll region, not Lua's global print at the
  -- hardware cursor (which now belongs to the native editor). The view writer is
  -- serialized with the input thread and the ticker by host.terminal_write.
  local function print(text) view:line(text or "") end
  -- Live reload between two commands (docs/HOTRELOAD.md). The view ticks the watcher at every frame it
  -- begins, which is what covers a streaming run - the interpreter runs event by event while a stream is
  -- arriving - and this is the other boundary: before a command reads `commands`, a balloon builder or any
  -- other member of the UI layer, so the command a reader types is the tree's newest one.
  local function hot()
    local notices = reload.tick(host.now())
    for _, notice in ipairs(notices) do
      view:line(cli_view.paint("  " .. tostring(notice.text), notice.ok and "dim" or "warning", view.live))
    end
  end
  -- The model in use, shown at the right of the footer under the input; read again after /login
  -- and /provider, which can change it.
  local local_views = reload.require("lua/core/local_views.lua")
  local function refresh_model()
    local current = provider.settings()
    local level = (function()
      local ok, value = pcall(provider.reasoning, current.model)
      if not ok or type(value) ~= "table" or not value.supported then return "" end
      return (value.selected == "provider" or not value.selected) and "" or value.selected
    end)()
    view.model = provider.configured() and (tostring(current.model) .. (level ~= "" and ("\194\183" .. level) or ""))
      or "no model"
    if view.editor then pcall(local_views.publish_reasoning) end
  end
  local agent = agentlib.new(session.id, printer(view), "master", USER, NODE)
  -- Somebody is at the keyboard unless this is a scripted run: a deploy that is waiting for this node does
  -- not refuse THIS operator's turn, and does not pause it before its first step either (lua/core/agent.lua).
  agent.operator_present = not scripted
  -- What is on disk now is the build this process runs: a later change is a new install.
  if host.binary_changed then pcall(host.binary_changed) end
  -- The host reads complete lines while the interpreter is in a provider/tool call.
  -- Give the next model round any waiting messages; a slash command still belongs to the REPL and
  -- waits for the run to end - except the menus and the picks the registry says apply at the next
  -- request, which `take_switches` below takes at a round boundary (mission menus-open-mid-run).
  local height = view.rows()
  local input = cli_input.new({
    -- A scripted run reads no stdin of its own. The host's reader thread would sit on a stream nobody
    -- is going to close - which is precisely the leak this mode removes - and the REPL never polls it.
    read = not scripted,
    editor = view.live and view.stdout and height and height >= 7
      and host.getenv("WASM_AGENT_CLI_FRAME") ~= "off" })
  view.editor = input.editor
  -- Only the native editor has the transcript and clipboard controls described in the prompt.
  local function attach_context()
    local_views.forget('/context')
    agent.tui = input.editor
    -- One in-memory slot per editor, never the node-wide cli-restart.request file.
    agent.tui_refresh = input.editor and {} or nil
    agent.show_context = input.editor and function(event)
      if not view.turn_hidden then view:context_event(event) end
    end or nil
  end
  local function replay_context(target)
    view:context_reset()
    local_views.forget('/context')
    if not input.editor then return end
    local frozen = dofile('lua/core/prompt_cache.lua').read({session_id=target,user_id=USER,role='master'})
    if frozen then view:context_event(dofile('lua/core/context_topics.lua').start(frozen.system, frozen.tools)) end
  end
  attach_context()
  refresh_model()
  -- On Windows the native editor enables VT output. Without it, keep cooked
  -- line input and use the plain view rather than drawing ANSI controls.
  if platform.os() == "windows" and not input.editor then view.live = false end
  -- THE OPENING (Victor, 22/11): green rain, a supernova (flash, debris sphere, one ring), and the
  -- header's star turning matrix green.
  -- It is the host's (`rust/wa-term/src/opening.rs`), on the alternate screen: started here and never
  -- waited for - nothing below this line waits on it, the reader's keys are live from the first frame,
  -- a key ends it and lands in the draft, and every write this start makes is held by the host and
  -- written, in order, when it ends. The screen left behind is therefore exactly the one a start
  -- without an opening writes. `cli_view.opening` is the policy (a resumed session, a message, a pipe,
  -- NO_COLOR, a small window, the setting); the host refuses again whatever it cannot draw.
  local opening = cli_view.opening({ os = platform.os(), live = view.live, editor = input.editor,
    resumed = (resume_last or session_id ~= nil), message = prompt,
    columns = view.limit, rows = view.rows() })
  if opening and host.opening_start then
    local ok, raw = pcall(host.opening_start)
    local answer
    if ok and type(raw) == "string" then
      local decoded, value = pcall(json.decode, raw)
      if decoded then answer = value end
    end
    opening = type(answer) == "table" and answer.started == true
  else
    opening = false
  end
  -- The reader's input is session state: the store holds the object, so a reload of the module that made
  -- it cannot lose a line typed while the run was working (docs/HOTRELOAD.md).
  reload.store.input = input
  -- The slash menu: typing `/` lists these under the box, the way Claude Code does.
  local function display_session(id)
    view.session_id = id
    if input.editor and host.input_commands then pcall(host.input_commands, json.encode(commands.menu()), id) end
  end
  display_session(agent.session_id)
  -- Set once the view is up (below): the `/status` snapshot refreshed at every round of a run.
  local refresh_status
  -- Publish the views that are missing or older than `opts.max_age`. Never blocks on the network
  -- itself (`local_views.refresh`) and never waits for anything.
  --
  -- Nothing it can answer is printed: a view the client could not be handed is a COSMETIC failure - a
  -- panel the reader had not asked for - and it is recorded once, per view, in the node's log
  -- (`local_views.report`), not as a red `! the run view failed: ...` line in the middle of the
  -- conversation, which is what every run printed until this (Victor, 21/11). The run continues with
  -- whatever snapshot the client already has.
  local function publish_views(opts)
    return local_views.publish_all(view, opts)
  end
  -- THE MID-TURN SWITCH (P0 turn-owns-its-session, 30/11). Defined below, with switch_to.
  local mid_turn_switch
  local mid_turn = { viewing = nil }
  -- The lines the round boundary hands the turn, and the session picks among what arrived. A `/session <id>` from the
  -- mid-run /sessions page moves the view now (mid_turn_switch); an ordinary line typed while another session is on
  -- screen belongs to THAT session, so it is tagged and waits for the turn's end instead of steering this turn.
  -- The session picks among the lines that arrived (and tags the ones typed in another session). Asked at every
  -- round boundary AND on the turn's own events, at most every 100 ms (view.on_turn_event): between two rounds
  -- the interpreter is inside the model call and runs only when the stream hands it an event, so the event is
  -- the only moment a pick can be seen while an answer streams.
  -- THE MID-RUN PICK THAT APPLIES AT THE NEXT REQUEST (mission menus-open-mid-run, Victor 30/11:
  -- "/reasoning gets queued after triggered, it should get queued after we open the menu, pick a
  -- different reasoning then select it"). `/reasoning` and `/model` are `effect = "next_request"` in
  -- the command registry (`lua/core/commands.lua`): their MENU opens at once - the client draws the
  -- published page, `lua/core/local_views.lua` - and a pick comes back as the line that page queued
  -- (`/reasoning high`). It is applied here, in `take_switches`, because that is the door already
  -- open mid-turn: the value is written to the settings the NEXT request is pinned from, while this
  -- turn keeps the model and the level it was pinned to at its start (`provider.pin`). Nothing already
  -- sent changes and no prompt prefix moves. Esc, or the level already in force, queues nothing.
  local function apply_next_request(line)
    local picker = reload.require('lua/core/model_cli.lua')
    local ok, problem = pcall(picker.run, line, {
      print = print,
      paint = function(text, role) return cli_view.paint(text, role, view.live) end,
    })
    if not ok then view:line(cli_view.paint(redact.text("  ! " .. tostring(problem)), "error", view.live)) end
    -- The footer carries the level, so it is redrawn now rather than at the next prompt: the sentence
    -- above says "from the next request" and the row under the box is where the reader checks it.
    refresh_model()
    pcall(view.session_draw, view)
    return ok
  end
  local function take_switches()
    pcall(input.interrupt, input)
    local pending = input.pending or {}
    local index = 1
    while index <= #pending do
      local entry = pending[index]
      local text = tostring(entry.text or "")
      local target = text:match("^%s*/session%s+(%S+)%s*$")
      local command, argument = text:match("^%s*(/%S+)%s+(.-)%s*$")
      if target then
        table.remove(pending, index)
        if mid_turn_switch then mid_turn_switch(target) end
      elseif command and argument ~= "" and commands.effect(command) == "next_request" then
        -- A choice the reader already made, and no effect on the turn it was made in.
        table.remove(pending, index)
        apply_next_request(text)
      else
        if view.turn_hidden and entry.for_session == nil then
          entry.for_session = mid_turn.viewing
          view:accepted(tostring(entry.text or ""))
        end
        index = index + 1
      end
    end
    pcall(input.held, input)
  end
  local last_switch_check = 0
  view.on_turn_event = function()
    local now = host.now()
    if now - last_switch_check < 0.1 then return end
    last_switch_check = now
    take_switches()
  end
  -- Unlike ordinary stream events, an unfinished decision can keep arriving without
  -- drawing anything. Poll the same input path, including session and command fences.
  local function steering_pending()
    take_switches()
    return not view.turn_hidden and input:has_steering()
  end
  agent.steering_pending = steering_pending
  local function steer_lines()
    local lines = {}
    if not view.turn_hidden then
      lines = input:take_steering()
      for _, text in ipairs(lines) do view:accepted(text) end
    end
    take_switches()
    return lines
  end
  local function views_session() return mid_turn.viewing or agent.session_id end
  agent.steer = function()
    if refresh_status then refresh_status() end
    -- The round boundary: the model's call has returned, so this is a frame in the middle of a run - the
    -- second place a reload takes effect without interrupting the turn (docs/HOTRELOAD.md).
    hot()
    -- The round boundary: the only other moment at which this side runs during a run. `cached` keeps
    -- the rendezvous out of the turn's critical path - a snapshot is allowed to be a minute old and to
    -- say so, and is not allowed to make the model wait.
    publish_views({ max_age = local_views.MAX_AGE, cached = true, session_id = views_session(), ctx = { user_id = USER, role = "master", session_id = agent.session_id } })
    return steer_lines()
  end

  -- The screen first, so the welcome block is output like any other and sits right above the input.
  -- A scripted run has neither: its stdout is a transcript a program reads, and a banner (version,
  -- workspace, branch, database path, the session id and the model) in the middle of it is noise that
  -- would also make `$(wa chat --once ...)` unusable. The session id is said on stderr instead, below.
  if not scripted then
    view:screen_on()
    -- THE VIEW OWNS THE BANNER (item 1 of tui-fit, Victor 21/11). Measured on the base: `print` here is
    -- this file's alias for `view:line`, so the banner went out as ONE finished block whose rule was
    -- already expanded to the width of that moment (`M.banner` called `M.expand_rules`) - a row of 80
    -- rule characters that no renderer could ever draw at another width. Narrowing the window then
    -- re-wrapped it into 60 columns plus an orphan row of 20: the stray "─" under the rule. Handing the
    -- banner's own inputs to the view keeps the rule as a MARKER, so it is expanded where the row is
    -- drawn (the host's transcript, per frame) and this view can draw the block again when the width
    -- moves (METHODS:resized).
    -- THE LINES UNDER THE BANNER ARE COMPUTED BEFORE IT (Fable, 24/11: the one-row flick). Written by
    -- `view:note` AFTER `view:welcome` they were a second write and so a second frame, and because the
    -- transcript is bottom-anchored the block drew one row short in the first one: the welcome star landed
    -- a row lower for one paint and jumped up in the next. They now travel with the block (`notes =`), so
    -- the chat FIRST paint is the block the opening LAST frame paints.
    -- (Declared HERE, above the call that reads it, 29/11: written below `view:welcome` the table was a
    -- global nil when `notes = under_banner` was read, so the icons notice and the reload line never reached
    -- the banner since 486df971c - wa-term/tests/icons.rs, which runs only when wa-term changes, caught it.)
    local under_banner = {}
    local compact = cli_view.phone_welcome(platform.os(), view.live, input.editor, view.limit)
    local icons_notice = cli_view.icons_notice()
    if compact and icons_notice ~= "" then
      icons_notice = "icons: " .. cli_view.icon_set() .. " · /icons"
    end
    if icons_notice and icons_notice ~= "" then
      -- Once at start, and only while the font cannot be measured here (item 6, Victor 23/11): a container
      -- or an ssh session has no terminal in its ancestry, so wa says which glyphs it is drawing and the
      -- one command that makes them ours. A config line silences it (`/icons wa` writes one).
      under_banner[#under_banner + 1] = cli_view.paint("  " .. icons_notice, "dim", view.live)
    end
    -- The reload source, said on the line under the banner as well as on the status bar: a reader who is
    -- about to edit a command file needs to know that this session will pick the edit up, and from where.
    if reload.status() then
      under_banner[#under_banner + 1] = cli_view.paint("  \194\183 " .. reload.status()
        .. ": the UI and commands come from " .. tostring(reload.root()), "warning", view.live)
    end
    view:welcome({
      live = view.live, compact = compact,
      -- The width the terminal has NOW, read through the view, whose own frames refresh it. The
      -- one-time cli_view.terminal_columns() that stood here was measured before the box existed and
      -- never again, which is the resize bug (Victor, 18/11).
      limit = view.live and view:refresh_limit() or view.limit,
      -- The build's OWN name, from the one function that composes it (lua/core/build_identity.lua):
      -- a release's tag, the commit (with +dirty), a pinned node's pin, or "unknown build". It was the
      -- literal 0.1.0 here, so every node claimed the crate's version whatever it was running.
      -- The bytes' own name (a release tag, the commit, a pin: `lua/core/build_identity.lua`) and, beside it,
      -- the PRODUCT version the tree's VERSION file owns. Two facts, one line: the version alone was every
      -- node claiming the crate's 0.1.0 whatever it ran (Victor, 18/11), and the sha alone does not name the
      -- release a person is running (Victor, 22/11).
      version = build_identity.label(),
      -- ONE composer for this line (cli_view.model_line): a dot with one space on each side.
      model = cli_view.model_line(mode, reasoning),
      -- The product version, from the one owner (`VERSION`, embedded in the binary; the reader falls back to the
      -- tree's value for a binary older than the field), beside the build's own label:
      -- `\u273b Welcome to wasm-agent! v0.1.0 \u00b7 v<sha>` (Victor, 22/11).
      product = build_identity.product_version(),
      database = host.getenv("WASM_AGENT_DB") or "~/.wasm-agent/memory.db",
      session = agent.session_id,
      continued = resume_last or session_id ~= nil,
      workspace = view.workspace,
      branch = view.branch,
      -- The lines under the banner, written in the SAME frame as it (see above).
      notes = under_banner,
      -- The banner is the last place a user can be told before they type: a thread
      -- that was cut off mid-answer looks like one that is simply quiet, and the
      -- recovery below (the model is told in its context) is invisible from here.
      unfinished = (function()
        local session_state = memory.session_state(agent.session_id)
        if session_state and session_state.state == "unfinished" then return session_state.detail end
        return nil
      end)(),
    })
    -- The welcome block is written into the host's transcript here (or straight out, in the plain
    -- layout); the opening needs the very same bytes for its last beat, and it needs them now, long
    -- before its 2 s are up - it holds on the turning cloud until they arrive, and skips the
    -- translation if they never do, which is a slower start's honest ending.
    if opening and host.opening_header then
      local painted = view:welcome_painted()
      if painted then
        local lines = {}
        for line in (painted .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = line end
        local ok, handed = pcall(host.opening_header, json.encode({ lines = lines }))
        if not ok or handed == false then opening = false end
      end
    end
  end

  -- Continuing a thread is the resume (operator, 13/11: "interrupting a session should be in sync with
  -- the schedule, once interrupted, it stops, once it resumes, it resumes"). `--continue`, `--resume
  -- <id>` and `--session <id>` all open a thread the reader is coming back to, so a schedule an
  -- interrupt held runs again from here; the wakes themselves were never touched, so an overdue one
  -- fires once at its next claim. A reader who closes this without continuing leaves them held, and the
  -- footer says `2 wakes paused`.
  if resume_last or session_id then
    -- THE ABANDONED RESUME SAYS SO, ONCE (r7-add): the re-arm chain is spent, so this session will never
    -- continue by itself. One line, before any prompt, plain view and TUI alike, never a model turn.
    do
      local notice_ok, pause = pcall(dofile, "lua/core/deploy_pause.lua")
      if notice_ok and type(pause) == "table" and type(pause.abandoned_notice) == "function" then
        local notice = pause.abandoned_notice(agent.session_id)
        if notice and notice.text then
          print(cli_view.paint("  " .. notice.text, "dim", view.live))
        end
      end
    end
    local resumed_ok, resumed = pcall(function()
      return dofile("lua/core/selfloop.lua").resume(agent.session_id)
    end)
    if resumed_ok and type(resumed) == "table" and resumed.resumed then
      if not scripted then
        print(cli_view.paint("  \226\143\176 wakes resumed: " .. tostring(resumed.pending or 0)
          .. ((tonumber(resumed.overdue) or 0) > 0 and " (the overdue one fires once)" or ""), "dim", view.live))
      end
    end
  end

  -- A continued thread (`--continue`, `--resume <id>`) is drawn again under the banner, so the reader
  -- picks up where the window was closed instead of in front of an empty screen. The newest messages
  -- only: a day-long thread is hundreds of rows, and the window or `wa conversation` has the rest.
  -- A scripted run draws nothing: replaying 400 rows into a log is not the answer the caller asked for.
  if not scripted and (resume_last or session_id) then
    local REPLAY = tonumber(host.getenv("WASM_AGENT_CLI_REPLAY")) or 400
    if REPLAY > 0 then
      -- THE WINDOW, NOT THE THREAD (21/11). This asked for every message with `all = true` and then
      -- kept the newest REPLAY rows in Lua - so a 2000-row thread paid to load, decode and hold 2000
      -- rows on every resume to draw 400, and the cost grew with the history the reader was not
      -- looking at. `limit` is the window the store has an index for (messages_session_idx on
      -- session_id, seq), so the work is now O(REPLAY) whatever the thread's length. `skipped` is
      -- the difference between the thread and the window, answered by a COUNT on the same index -
      -- the number the footer needs, without the rows it does not.
      local total = memory.message_count(agent.session_id)
      local rows = memory.session_messages(agent.session_id, { limit = REPLAY }) or {}
      local skipped = math.max(0, total - #rows)
      -- Drawn once, at the end: a frame per row is what made a long thread take a minute to appear.
      local hold = host.transcript_hold
      if hold then pcall(hold, true) end
      pcall(replay_context, agent.session_id)
      local replayed, problem = pcall(view.replay, view, rows, { skipped = skipped })
      if hold then pcall(hold, false) end
      if not replayed then view:warn(redact.text("could not draw the earlier transcript: " .. tostring(problem))) end
    else
      view.context_through = tonumber((memory.session_message_bounds(agent.session_id) or {}).last_seq)
    end
  end
  -- Started by a restart (lua/core/cli_restart.lua): say why, under the transcript it drew again.
  local restarted = host.getenv("WA_CLI_RESTARTED")
  if restarted and restarted ~= "" then
    print(cli_view.paint("  \226\134\187 restarted: " .. redact.text(restarted), "dim", view.live))
  end
  -- THE UPDATE THIS SESSION ASKED FOR ENDS ON ONE LINE, SAID ONCE (C3, Fable 03/12): /update's install restarts
  -- this chat, and the restarted chat says "updated from .. to .. in m:ss" (or "not updated: ..") - unless
  -- `wa update --follow` said it first (lua/core/update_result.lua keeps the said-marker). While a line is owed and
  -- the deploy has not written its result yet, the idle prompt asks again every few seconds (update_owed.due).
  -- Drawn through the transcript writer, like every chat line: view:line (the same writer `print` is in this
  -- function, :387) until the command overlay exists, then ui.say (balloon.for_view(view), set below with `ui`) - so
  -- the line is inside the frame, redrawn on resize and kept in the scrollback, never a bare write to stdout.
  local update_owed = { at = nil, module = dofile("lua/core/update_result.lua"),
    write = function(text) view:line(redact.text(text)) end }
  function update_owed.say()
    local ok, lines = pcall(update_owed.module.say_owed, agent.session_id)
    lines = ok and type(lines) == "table" and lines or {}
    for _, line in ipairs(lines) do update_owed.write("  " .. line) end
    local owed_ok, owed = pcall(update_owed.module.owed, agent.session_id)
    update_owed.at = (owed_ok and type(owed) == "table" and #owed > 0) and (host.now() + 5) or nil
    return #lines
  end
  function update_owed.due()
    if update_owed.at and host.now() >= update_owed.at and update_owed.say() > 0 then view:prompt() end
  end
  update_owed.say()

  -- `/status` as a panel spec. One module instance for the chat, so the limits it read are reused.
  local function status_panel(opts)
    local rows = {}
    for _, row in ipairs(status.session_lines(agent.session_id, opts)) do rows[#rows + 1] = redact.text(row) end
    return { title = "Status", lines = rows }
  end
  -- What the host shows if `/status` is submitted while a run is in flight (Lua is blocked in the model
  -- call then): refreshed at the start of a run and at every round, from limits ALREADY READ - nothing
  -- here asks the network. The provider is asked where it is asked for: `/status` between runs, which is
  -- the reader's own request and the reader's own wait. A snapshot built before any such read says which
  -- (lua/core/status.lua, limits_of) instead of making an Enter wait for a number nobody has asked for
  -- yet - and it cannot be prefetched by a child either: the kernel withholds every provider credential
  -- from tool children (rust/wa-operation/src/lib.rs, DENY_ENV). See lua/core/idle_reads.lua.
  local function snapshot_status(opts)
    if not (host.status_snapshot and view.editor and view.stdout) then return end
    -- The console fills the limits rows itself from the door (it is the only side running mid-run),
    -- so EVERY snapshot names them instead of drawing them: one marker line, expanded on each draw.
    opts = opts or {}
    opts.limits_marker = true
    local built, spec = pcall(status_panel, opts)
    if built then pcall(host.status_snapshot, json.encode(spec)) end
  end

  -- limits_marker: the CONSOLE fills those rows itself, from the door, on every draw - mid-run the
  -- interpreter is inside the turn and cannot repaint when a read lands (status-limits-load-on-open).
  refresh_status = function() snapshot_status({ color = view.live, cached = true, limits_marker = true }) end

  -- The model's own wakes (docs/SELF-LOOP.md). A node fires them from its placement tick; an
  -- interactive CLI has no served scheduler, so it claims a due wake between waits and runs the turn
  -- in this same session and view. The claim is a compare-and-set, so a CLI beside a node never runs
  -- the same wake twice. Assigned after `mark_seen` exists; `turn` only calls it when it is set.
  local wake_if_due

  -- THE KEY THAT STOPPED A RUN, AS ITS OWN ROW (change/esc-stops-now, item 3). This interpreter is
  -- blocked inside the run when the reader presses Esc, so the HOST stamps the moment it saw the key;
  -- this writes that stamp, not the moment it is written, which is what makes "how long did the stop
  -- take" a number the ledger can answer afterwards. Written where a cancelled run ends (below) and
  -- again at the prompt (read_line), deduped by the stamp so one key is one row.
  local interrupt_recorded = nil
  local function record_interrupt()
    if not (input and input.interrupt) then return end
    local key, at = input:interrupt()
    if not at or at == interrupt_recorded then return end
    interrupt_recorded = at
    pcall(function()
      return dofile('lua/core/telemetry.lua').event(agent.session_id, '', '', 'input', 'interrupt',
        { source = 'cli', key = key or '' }, at)
    end)
  end

  local function turn(line, at)
    -- THE KEYPRESS, AS THE HOST SAW IT (change/chat-start-guard, item 3). at is the moment the reader
    -- pressed Enter - NOT the moment this interpreter was handed the line, which is later whenever the CLI
    -- was busy (a network read, a tool, a long build). It is recorded here, for the lines that become
    -- turns, so wa stalls can measure a turn from the keypress: a wait BEFORE the run's first record is
    -- invisible to a measurement that starts at that record, and those waits are the twenty seconds the
    -- operator kept meeting (measured on d7597689: 20.6 s of silence after Enter). A host that cannot say
    -- when it saw the line answers nothing and no row is written - unknown is not zero.
    if tonumber(at) then
      pcall(function()
        return dofile('lua/core/telemetry.lua').event(agent.session_id, '', '', 'input', 'submit',
          { source = 'cli' }, tonumber(at))
      end)
    end
    -- The turn boundary: the one moment a `pure` core helper (raw_code, the codemode harness, tool_output)
    -- is swapped from the reload source - never in the middle of a run (lua/core/reload.lua).
    for _, notice in ipairs(reload.turn_boundary(host.now())) do
      view:line(cli_view.paint("  " .. tostring(notice.text), notice.ok and "dim" or "warning", view.live))
    end
    -- THE READER IS WAITING ON THIS TURN: NOTHING HERE MAY ASK THE NETWORK (Victor 22/11: "it keeps on
    -- hanging a lot before it starts working ... it should start instantaneously"). Two lines used to run
    -- before run_started drew anything, and both waited on other machines: the status snapshot asked each
    -- provider for its limits (once in five minutes; measured 4-7 s), and the /nodes snapshot took a LIVE
    -- roster - one `wa nodes probe` child per peer, each awaited up to its 20 s deadline (measured in a
    -- pty: 20.6 s of silence after Enter with one peer, `work`, offline). Both now take what this process
    -- already has (`cached`), and the fresh reads happen at the idle prompt (`idle_refresh`, below), when
    -- nobody is waiting for an answer.
    -- THE NODE IS RUNNING THIS SESSION'S TURN: THE LINE IS A NOTE FOR THAT TURN, NOT A SECOND RUN (Victor 04/12:
    -- "TUI broke suddenly"). A wake's turn runs on the node and holds the session's one run claim, so a line typed
    -- at this prompt used to start a local run that could only be refused (`run_resource_refused ... resource_busy`,
    -- twice in one minute on session ebc21add) - the reader was locked out of a session that was plainly working.
    -- The durable inbox the run reads at its next round already existed (`wa steer`); this is the prompt using it.
    -- Only for a reader: a scripted caller keeps its exit-code contract (docs/SCRIPTED-RUNS.md).
    if not scripted then
      local steered = M.steer_live_run(agent.session_id, USER, line, M.pasted_images(line))
      if steered then
        view:line(cli_view.paint("  \226\134\170 sent to the turn the node is running (run "
          .. tostring(steered.run_id or "?"):sub(1, 8) .. "): it reads this at its next round", "dim", view.live))
        return true
      end
    end
    snapshot_status({ color = view.live, cached = true })
    publish_views({ max_age = local_views.MAX_AGE, cached = true, session_id = agent.session_id, ctx = { user_id = USER, role = "master", session_id = agent.session_id } })
    view:run_started()
    -- Images pasted with Ctrl+V (`[Image #n]` in the line, the host keeps the bytes): stored as attachments
    -- and sent with the message, the same path the UI's pictures take (operator 17/11).
    local images = {}
    if host.input_image then
      for n in tostring(line):gmatch("%[Image #(%d+)%]") do
        local raw = host.input_image(tonumber(n))
        local decoded_ok, entry = pcall(json.decode, raw or "")
        if decoded_ok and type(entry) == "table" then
          local reference, problem = memory.store_image(entry)
          if reference then images[#images + 1] = reference
          else view:line(cli_view.paint("  [Image #" .. n .. "] not sent: " .. tostring(problem), "warning", view.live)) end
        end
      end
    end
    local ok, reply = pcall(agent.run, agent, line, #images > 0 and images or nil)
    -- THE TURN ENDED WHILE ANOTHER SESSION WAS ON SCREEN (turn-owns-its-session): its answer is in its own session
    -- (nothing of it is drawn here), and the REPL moves to the session on screen, already drawn.
    if view.turn_hidden and mid_turn.finish then
      mid_turn.finish(ok, reply)
      if wake_if_due then wake_if_due() end
      return M.turn_ok(ok, agent)
    end
    if not ok then
      -- A STOP IS A STOP: if this run came back cancelled, its key is recorded here, at the end of the
      -- run it ended, before anything else can go wrong (change/esc-stops-now, item 3).
      if tostring(reply):find('run_cancelled', 1, true) then record_interrupt() end
      -- The failure, not the three paths Lua prefixed it with (item 2): `human_line` is the same
      -- classification the row carries, with its leading locations stripped.
      view:failed(redact.text(run_failure.human_line(tostring(reply))))
      -- THE CLAIM WAS TAKEN BETWEEN THE CHECK ABOVE AND THE START (a wake that fired in that instant): the words
      -- are not dropped. They become the session's next turn, the rule a scripted caller already had (r8a/12).
      if not scripted and M.claim_refused(reply) then
        local kept = M.keep_refused_message(agent.session_id, line, agent.user, tostring(reply))
        if kept then
          view:line(cli_view.paint("  kept: another run holds this session, so this message is its next turn (wake "
            .. kept .. ")", "dim", view.live))
        end
      end
    else
      -- The view prints the reply when nothing streamed (an error before the first
      -- token, or a provider without streaming), so the turn is never silent.
      view:answered(reply)
    end
    if wake_if_due then wake_if_due() end
    -- The turn's status, for the caller that exits with it (`wa chat --once`, or any scripted run).
    return M.turn_ok(ok, agent)
  end

  local ran_ok = true
  if prompt ~= "" then
    -- A scripted run has no reader, so there is nothing to prompt: the prompt is a row of a screen the
    -- caller does not have (in plain output it would prefix the transcript with `> `).
    if not scripted then view:prompt() end
    ran_ok = turn(prompt)
  end

  -- 29/10: a continued thread whose last run stopped without an answer (the CLI was killed mid-run, or
  -- the provider cut the stream past its retries) is re-driven now, from the recorded state, instead
  -- of waiting for the reader to notice and type. One attempt per interruption; the host's session
  -- claim refuses it while another live process still owns the thread (lua/core/run_recovery.lua).
  if prompt == "" and (resume_last or session_id) then
    local found, recovery = pcall(function() return dofile("lua/core/run_recovery.lua").due(agent.session_id) end)
    if found and recovery then
      print(cli_view.paint("  \226\134\187 resuming the interrupted run: " .. redact.text(recovery.reason), "dim", view.live))
      if not scripted then view:prompt() end
      ran_ok = turn(recovery.prompt)
    end
  end

  -- SCRIPTED: run the turn(s), let go of the session, exit with the run's status.
  --
  -- Measured 2026-11-11: an orchestrator ran `wa chat "<prompt>" > log` five times in one night and had
  -- to kill the process five times, because after the turn the REPL sat at its prompt on a stdin that
  -- was not a terminal; the sessions were left claimed until each kill. The exit below is the orderly
  -- version of that kill: `agent:close()` releases the session presence and ends the thread exactly as
  -- `/exit` does, and the process returns the last turn's status (0 answered, 1 failed) so a script can
  -- act on it.
  --
  -- Lines still waiting on stdin become turns, but only when nothing was given on the command line: a
  -- caller that passed its prompt as an argument is never made to wait on a stream it may not close.
  if scripted then
    if prompt == "" then
      while true do
        local line = io.read("*l")
        if line == nil then break end
        line = line:gsub("^%s+", ""):gsub("%s+$", "")
        if line ~= "" then
          -- What was asked, in the transcript: a scripted run's log is read by a person later, and a
          -- reply with no question in front of it is a log nobody can check.
          print(cli_view.paint("> " .. line, "dim", view.live))
          ran_ok = turn(line)
        end
      end
    end
    -- The session id goes to stderr, so stdout stays the run's own output for a caller capturing it,
    -- and the id is still there to resume the thread or steer a later run of it.
    -- The message survives a refusal (r8a/12): the turn did not start, so the words go to the session's next turn.
    if not ran_ok and prompt ~= "" then
      local kept = M.keep_refused_message(agent.session_id, prompt, agent.user, agent.turn_refused)
      if kept then
        print("  kept: the start was refused, so this message is session " .. agent.session_id
          .. "'s next turn (wake " .. kept .. ")")
      end
    end
    -- A RUN REFUSED BY A WAITING BUILD IS NOT A FAILED ONE (23/11): `not started` is the third word the runners
    -- already act on (exit 2 with `deploy_waiting`, docs/SCRIPTED-RUNS.md) - a turn that wrote nothing and ran
    -- nothing was never "failed".
    io.stderr:write(string.format("wa: session %s %s\n", tostring(agent.session_id),
      M.exit_code(ran_ok, agent) == 2 and "not started" or (ran_ok and "ok" or "failed")))
    -- A thread that was busy, and the one this run started instead, said out loud (finding 6).
    if agent.session_note then io.stderr:write("wa: " .. tostring(agent.session_note) .. "\n") end
    agent:close()
    input:stop()
    view:screen_off()
    -- A REFUSAL IS NOT A FAILED TURN (23/11). Exit 2 is this tree's own word for "the turn was refused before
    -- it started and nothing ran" (docs/SCRIPTED-RUNS.md), and the pre-run gate already answers it. A run the
    -- AGENT refused because its session's claim was held by a turn the deploy paused must answer the same: the
    -- mission runners wait on `2` with `deploy_waiting` and do not spend a round, while `1` ended the worker
    -- (measured 23/11: components-calls-cheap d2d69ff3 and release-linux-reads-the-receipt 0b8c9d78, both rc=1
    -- with `run_resource_refused ... resource_busy`, while a deploy was waiting for or installing on the node).
    return M.exit_code(ran_ok, agent)
  end

  -- The input, and where the prompt is drawn. Both matter to the same thing: a reader who can see
  -- where they are typing, and who is not locked out while the agent works. The prompt is drawn
  -- once per wait rather than in a loop, because the prompt and the reader's typing share a row -
  -- a redraw on a timeout would erase what they have typed so far.
  -- Restart between runs, never over anything the reader is doing; a refusal is said once.
  local restart_checked, restart_refused = 0, nil
  -- The reason a restart is due but has not happened yet: while it is set, the session-status-content
  -- line says `updating…` (lua/core/cli_restart.lua), because a reader whose build was replaced should
  -- see that the CLI is on its way into the new one instead of wondering why the old one keeps answering.
  local restart_pending = nil
  local function restart(reason)
    local message, torn = cli_restart.restart(agent.session_id, reason, function()
      print("  restarting: " .. reason .. " - session " .. agent.session_id .. " continues")
      input:stop()
      view:screen_off()
    end)
    if torn then io.write(redact.text(message) .. "\n"); os.exit(1) end
    -- The restart did not happen (refused or failed): the line goes back to what it was, because
    -- "updating…" would then be a claim about a restart that is not coming.
    restart_pending = nil
    view:session_draw()
    print(redact.text(message))
    -- Remembered with its time: the loop guard refuses for its window only, and a refusal kept forever
    -- left a CLI on a replaced binary for hours after the churn that tripped it (28/10).
    restart_refused = { reason = reason, at = host.now() }
  end
  -- The fresh reads a turn's start no longer makes (22/11): provider limits at most every five minutes and
  -- the roster every MAX_AGE, WITHOUT a probe child per peer (a probe waits up to 20 s on a peer that does
  -- not answer, and an Enter pressed meanwhile would wait with it). Run at the idle prompt only.
  -- THE FRESH READS, IN A CHILD PROCESS (change/chat-start-guard, 22/11). They used to run here, in this
  -- interpreter: the provider's rolling limits (measured 4-7 s) and then the roster. Lua is gone while
  -- those run, so an Enter pressed in that moment waited for the network - measured in a pty on a9d4617d:
  -- 4.8 s of silence after Enter, with the limits stub answering after 5 s. Both reads are a PREFETCH, for
  -- a /status or /nodes typed while a run is in flight, so they are now made by a child process
  -- (lua/core/idle_reads.lua, under host.operation - the mechanism lua/core/nodes.lua uses for probe
  -- children) and its answer is applied on a later idle tick, when nobody is waiting. A tick is a start, or
  -- a status read of an operation that is already over; it never waits, so this line cannot hold an Enter.
  local idle = reload.require("lua/core/idle_reads.lua")
  local function idle_refresh()
    local settled, why = pcall(idle.tick, {
      session_id = agent.session_id,
      color = view.live,
      max_age = idle.MAX_AGE,
      apply = function(payload)
        -- The child converted each stack already (balloon.spec, in idle_reads): hand the spec to the
        -- client, never a second conversion of it.
        for _, entry in ipairs(payload.views or {}) do
          if type(entry) == "table" and entry.name and type(entry.spec) == "table" then
            pcall(local_views.publish_spec, entry.name, entry.spec)
          end
        end
      end,
    })
    if not settled and host.log then pcall(host.log, "idle refresh: " .. tostring(why)) end
  end
  local function restart_if_due()
    local now = host.now()
    if now - restart_checked < cli_restart.CHECK_SECONDS then return end
    restart_checked = now
    local reason = cli_restart.reason(agent.tui_refresh, agent.session_id)
    local refused = restart_refused
    local settled = not refused or refused.reason ~= reason or now - refused.at > cli_restart.WINDOW
    if reason and settled and cli_restart.idle() then
      if agent.tui_refresh then agent.tui_refresh.session_id = nil end
      restart_pending = reason
      view:session_draw()
      restart(reason)
    end
  end

  -- Turns another process adds to this session - a sentinel wake runs on the node, the window may
  -- continue the same thread - are drawn here as they land, so what the sentinel reports back reaches
  -- the reader in this terminal too. Only at the idle prompt (the same 2 s wake as the restart check)
  -- and only beyond what this CLI has already shown; its own turns are marked seen as they end.
  -- ONE CURSOR (U1, 05/12): the view owns it (cliv_view.last_seq, advanced by mark_drawn) - this file used to
  -- keep its own seen_seq beside it, so a row could be drawn by one and skipped by the other.
  local last_caught = nil
  local function mark_seen()
    local ok, bounds = pcall(memory.session_message_bounds, agent.session_id)
    if ok and bounds and bounds.last_seq then pcall(view.mark_drawn, view, bounds.last_seq) end
  end
  mark_seen()
  -- The facts of a turn this process is NOT running (a node wake): the CLI attaches by cursor and draws
  -- them as they happen (mission turn-survives-a-provider-stall, item 3 / C2), instead of waiting for the
  -- turn to end and replaying it as history. The cursor starts at the NEWEST fact so a fresh CLI does not
  -- redraw a session's past; `catch_up` below keeps drawing the rows this does not cover (the answer).
  local turn_tail = dofile("lua/core/turn_tail.lua")
  local tail_state = nil
  local function attach()
    if not (view.editor and view.stdout) then return end
    if not tail_state then
      local telemetry = dofile("lua/core/telemetry.lua")
      local newest = telemetry.events(agent.session_id, 0, 1)
      local cursor = 0
      if newest and newest.available then
        local batch = telemetry.events(agent.session_id, 0, 1000)
        for _, row in ipairs((batch and batch.events) or {}) do cursor = math.max(cursor, tonumber(row.seq) or 0) end
      end
      tail_state = { cursor = cursor }
    end
    local hold = host.transcript_hold
    if hold then pcall(hold, true) end
    pcall(turn_tail.poll, view, agent.session_id, tail_state)
    -- Esc while attached (mission turn-survives-a-provider-stall, item 3 / C2b): the turn is not ours,
    -- so the flag this process reads cannot stop it - the node's own POST /runs can. One key, one line,
    -- and a local turn's Esc is untouched because this needs a run id the tail drew.
    -- The node this run is on: WASM_AGENT_PORT, the sentinel's own rule (8799 when unset).
    pcall(turn_tail.cancel_on_interrupt, view, agent.session_id, tail_state, input,
      { port = tonumber(host.getenv("WASM_AGENT_PORT")) })
    if hold then pcall(hold, false) end
  end

  local function catch_up()
    if not (view.editor and view.stdout) then return end
    local ok, bounds = pcall(memory.session_message_bounds, agent.session_id)
    local last = ok and tonumber(bounds and bounds.last_seq) or 0
    if last <= (tonumber(view.last_seq) or 0) then return end
    -- One header per burst: a wake lands as its prompt, then its reply a few seconds later.
    if host.now() - (last_caught or 0) > 60 then
      view:line(cli_view.paint("  \226\134\187 added to this session elsewhere (the node, a sentinel wake):", "dim", view.live))
    end
    last_caught = host.now()
    local hold = host.transcript_hold
    if hold then pcall(hold, true) end
    -- The tail asks the ledger for what is after the view's own cursor and draws it through the one renderer;
    -- `answer = true` because this is a TURN, not history (mission turn-survives-a-provider-stall, item 3).
    pcall(view.tail, view, agent.session_id)
    if hold then pcall(hold, false) end
  end

  local selfloop = dofile("lua/core/selfloop.lua")
  local function wake_turn(row)
    local content, trace = selfloop.turn_content(row)
    snapshot_status({ color = view.live, cached = true })
    view:run_started()
    agent.self_wake = trace
    local ok, reply = pcall(agent.run, agent, content)
    agent.self_wake = nil
    -- Two things, and they are different halves of the same interrupt: what the READER sees (one line,
    -- naming the wake, `lua/core/cli_view.lua`'s `failed`) and what happens to the SCHEDULE (the wake
    -- settles `cancelled` and is never re-armed - settling it as a failure would re-arm a repeating wake
    -- for its cadence, under a cancel flag the CLI keeps set until the next submitted line: one failed
    -- turn and one error line per interval, 13/11). The line is a cancel, not a failure; the row is not.
    if view.turn_hidden and mid_turn.finish then mid_turn.finish(ok, reply)
    elseif not ok then view:failed(redact.text(tostring(reply)), { self_wake = true })
    else view:answered(reply) end
    if not ok and selfloop.cancelled_stop(reply) then selfloop.settle_interrupted(row)
    else selfloop.finish(row, ok, reply) end
    -- THE FOOTER IS REDRAWN ONCE THE ROW IS SETTLED (R4). The run's own end drew it while this wake was still
    -- 'dispatching', so it said "1 wake" beside a /wakes that, a moment later, read "no pending wakes" (Victor,
    -- v0.1.3, twice). Same reader, same instant: the row is drawn again from the settled ledger.
    pcall(view.wake_row, view)
    -- The wake's turn drew its own rows and checkpointed them; anything ANOTHER process wrote while it ran is
    -- read here rather than skipped (D2). `mark_seen()` was the same blind jump as at the prompt.
    catch_up()
  end
  -- A wake the NODE settles, a call that settles, a /wake cancel elsewhere: the count changes with no turn here, so
  -- an idle prompt re-reads the one fact on its slow tick and redraws the row only when the words changed (R4).
  local wake_text_seen = 0
  local function refresh_wake_row(force)
    local now = host.now()
    if not force and now - wake_text_seen < cli_restart.CHECK_SECONDS then return end
    wake_text_seen = now
    if cli_view.wake_text(agent.session_id) ~= (view.wakes or "") then pcall(view.wake_row, view) end
  end
  -- THIS CONSOLE RUNS ITS OWN SESSION'S DUE WAKES (mission console-stream, 13/12): the node's tick claimed the same
  -- rows every 2 s, and when it won this window only showed the turn afterwards. The hold is beaten here, on the
  -- same slow tick, as the user `wake_if_due` claims as; while it is fresh (selfloop.CONSOLE_HOLD_FRESH_SECONDS) the
  -- tick leaves the rows to this claim. A turn, a freeze or a death stops the beat and the tick takes them again.
  -- Another console on the same session overwrites the row: the last one to beat is the one the node defers to.
  local console_beaten = 0
  local function beat_console_hold()
    local now = host.now()
    if now - console_beaten < cli_restart.CHECK_SECONDS then return end
    console_beaten = now
    pcall(selfloop.console_beat, agent.session_id, agent.user or USER)
  end
  wake_if_due = function()
    local row = selfloop.claim_due(agent.session_id, agent.user or USER)
    if not row then return false end
    -- An inbox wake whose results a turn already carried spends no turn (lua/core/session_inbox.lua).
    if selfloop.close_spent(row) then return false end
    if not agent.show_context then
      print(cli_view.paint("  \226\143\176 self-wake: " .. redact.text(tostring(row.reason or "")), "dim", view.live))
    end
    wake_turn(row)
    return true
  end

  -- A settled pending handle wakes this session (21/11). The node's tick does the same thing on the
  -- same rows, and both are safe: the wake's id comes from the handle, so whichever gets there first
  -- schedules it and the other insert is a no-op (lua/core/handle_wake.lua). The sweep is a status read
  -- per open handle, so it runs on the same slow tick as the restart check, never per keystroke.
  -- THE CONNECTOR REGISTRY MOVED (mission connector-token-via-vault, 3c): a token stored, a connector added or turned
  -- on in another chat or by the node is re-read here on the same slow tick, so the /mcp page this chat publishes
  -- does not wait out its minute. lua/core/mcp_events.lua owns the read and the one event (names only).
  local mcp_watched = 0
  local function watch_mcp_if_due()
    local now = host.now()
    if now - mcp_watched < cli_restart.CHECK_SECONDS then return end
    mcp_watched = now
    local ok, why = pcall(function()
      return reload.require("lua/core/mcp_events.lua").tick(local_views, { max_age = local_views.MAX_AGE, cached = true,
        session_id = agent.session_id, ctx = { user_id = USER, role = "master", session_id = agent.session_id } })
    end)
    if not ok and host.log then pcall(host.log, "mcp watch failed: " .. tostring(why)) end
  end

  local handle_swept = 0
  local function sweep_handles_if_due()
    local now = host.now()
    if now - handle_swept < cli_restart.CHECK_SECONDS then return end
    handle_swept = now
    local ok, why = pcall(function() return dofile("lua/core/handle_wake.lua").sweep() end)
    if not ok and host.log then pcall(host.log, "handle wake sweep failed: " .. tostring(why)) end
  end

  -- A TURN THE NODE RUNS FOR THIS SESSION IS DRAWN WHILE IT RUNS (console-stream, end state 7): lua/core/run_follow.lua
  -- reads the node's run journal and hands each event to the view, framed the way a wake turn here is framed - the
  -- status line from its start, `run_finished` and the ledger tail at its end. While one is live the prompt polls at
  -- run_follow.RUNNING_MS and the slow maintenance below keeps its own pace.
  local run_follow = dofile("lua/core/run_follow.lua")
  local follower = run_follow.new(agent.session_id, { drawn = function() return view.last_seq end })
  -- A followed run's `reply` (its final answer, one per run), kept until its end: `follow_ended` closes the answer
  -- with it, the way `answered` closes a run of this console (mission console-follow-answer).
  local followed_reply = {}
  local follow_hooks = {
    wakes_changed = function() refresh_wake_row(true) end,
    stalled = function(id, elapsed)
      view:line(cli_view.paint(string.format(
        "  run %d: possible stalled decision (no journal progress for %ds); still following. Inspect before retrying.",
        id, math.floor(elapsed / 1000)), "warning", view.live))
    end,
    started = function(id)
      followed_reply[id] = nil
      snapshot_status({ color = view.live, cached = true })
      view:run_started()
    end,
    ended = function(id, state)
      local reply = followed_reply[id]
      followed_reply[id] = nil
      -- What the answer still holds is written, then the finished line. `unknown` (its node is gone, or the journal
      -- stopped listing it) is said as unknown, never as failed.
      pcall(view.follow_ended, view, state, reply)
      catch_up()
      pcall(view.wake_row, view)
      view:prompt()
    end,
  }
  local function follow_step()
    if not (view.editor and view.stdout) then return false end
    if follower.session_id ~= tostring(agent.session_id) then
      followed_reply = {}
      follower = run_follow.new(agent.session_id, { drawn = function() return view.last_seq end })
    end
    return follower:step(function(event, mine, id)
      if event.type == "checkpoint" then return view:follow_checkpoint(agent.session_id, event.seq, mine) end
      if event.type == "reply" and id then followed_reply[id] = event.text or "" end
      return view:event(event)
    end, follow_hooks)
  end

  local function read_line()
    view:prompt()
    -- THE PROMPT, BY THE NODE'S OWN CLOCK (red-r3, 24/11). What the reader gets back is a prompt they can
    -- type into, so the row budgets that - but a pty can only say when it NOTICED the redraw. This stamp
    -- says when this process put the prompt on the screen, so the split "Esc -> run stopped -> prompt" is
    -- the node's own arithmetic and the pty number is readable against it instead of instead of it.
    pcall(function()
      return dofile('lua/core/telemetry.lua').event(agent.session_id, '', '', 'input', 'prompt', {})
    end)
    local following, maintained = false, 0
    while true do
      -- While a followed node run is live this loop turns every RUNNING_MS: the slow maintenance keeps its
      -- CHECK_SECONDS pace, and the ledger tail waits for the run's end (the follower draws the run, and a tail
      -- in the middle of it could draw a row whose checkpoint the follower has not read yet - a second copy).
      local now = host.now()
      if not following or now - maintained >= cli_restart.CHECK_SECONDS then
        maintained = now
        record_interrupt()
        if not following then restart_if_due() end
        update_owed.due()
        attach()
        if not following then catch_up() end
        idle_refresh()
        sweep_handles_if_due()
        watch_mcp_if_due()
        refresh_wake_row()
        -- The console's hold on this session's wakes (lua/core/selfloop.lua console_beat), beaten only while no
        -- node run of this session is being followed: a run the journal still calls running (a node that died
        -- mid-run keeps that state until it restarts) must not keep the node off this session's wakes, and
        -- without the beat the node takes them back after CONSOLE_HOLD_FRESH_SECONDS, as before.
        if not following then beat_console_hold() end
        -- A due self-wake is a turn this session promised itself; run it now rather than at the next
        -- line the reader types. A wake that brings no line redraws the prompt after its own turn.
        if not following and wake_if_due() then view:prompt() end
      end
      following = follow_step()
      -- Woken every CHECK_SECONDS (not WAIT_MS, half an hour) so an install is noticed at an idle
      -- prompt; the prompt is drawn once, above, so a wake that brings no line redraws nothing.
      -- The third answer is WHEN THE HOST SAW THE LINE (cli_input:poll), nil on a host that cannot say:
      -- it travels with the line so the turn that runs it can record a keypress that may have happened
      -- long before this interpreter was free (change/chat-start-guard, item 3).
      local line, eof, keypress_at = input:poll(((follower.push and follower.retry) or (following and not follower.push)) and run_follow.RUNNING_MS
        or math.min(cli_input.WAIT_MS, cli_restart.CHECK_SECONDS * 1000))
      if line ~= nil then
        -- The reader's own line, into the transcript, before the input row is reused: the echo of
        -- it lives only on that row, and a message that vanishes when it is sent is one its author
        -- cannot check. See `cli_view.accepted`.
        -- A `/vault` line is echoed by name only: its value is never written to the transcript.
        view:accepted(line:match("^%s*/vault%s") and keys.masked(line:gsub("^%s+", "")) or line)
        -- The terminal echoes a submitted line on the input row. Reclaim it before
        -- the synchronous run starts; otherwise it stays there for the entire run.
        view:submitted()
        return line, keypress_at
      end
      -- The input ended: a closed pipe, or the terminal's own end-of-file. Nothing left to wait
      -- for, and a REPL that keeps prompting for a stream it cannot read is worse than one that
      -- stops, so the loop ends.
      if eof then return nil end
    end
  end

  -- Ask once, on start, and say one line only when this node is actually behind. Pi's version check
  -- is the model (see its `version-check.js`): the answer is cached, a failure is silent rather than
  -- an error on every start, and `unknown` - no recorded release, unreachable feed - prints nothing,
  -- because "I could not ask" repeated at every prompt is noise, not information.
  --
  -- Two checks, one line. `update_banner.lua` compares the installed *commit* with the newest
  -- `node-<sha12>` release and prints the sentence IT owns (`M.LINE`; not restated here, so the
  -- footer, this start line and the window cannot drift). When it cannot decide (a release-bundle install records
  -- a version tag, not a published binary release), `release.lua`'s tag feed answers exactly as it did
  -- before; only one of them ever prints, so the reader is told one fact in one wording.
  -- The session-status-content line has two producers and one row, so it is resolved here in one place:
  -- a pending restart (`updating…`) wins - it is the thing happening right now - and the update notice is
  -- the standing text underneath it. `update_banner.session_content` still owns the build/failure
  -- precedence inside the notice's own half, which is why this delegates rather than re-deciding.
  local banner, seen = nil, nil
  view.session_status = function()
    local updating = cli_restart.line(restart_pending)
    if updating then return updating end
    if banner then return banner.session_content({ notice = seen and seen.line }) end
    return nil
  end
  if not scripted and not host.getenv("WA_SKIP_UPDATE_CHECK") then
    banner = dofile("lua/core/update_banner.lua")
    seen = banner.check({ refresh = true })
    -- No print: the notice is the session-status-content row's line (`start_notice`, #106). What the
    -- line says is still `update_banner.session_content`'s decision through `view.session_status`, because
    -- a rebuild in flight REPLACES the notice on the same row and hands it back afterwards.
    start_notice(view, { banner = banner, seen = seen })
  end

  -- The one overlay every command below draws in (`lua/core/balloon.lua`). `ui.say` is a line of
  -- acknowledgement through the transcript writer (redacted, as every command's output has been);
  -- `ui.show` is the balloon - pages, arrow keys, Enter, Esc - and a pipe gets the same pages as text
  -- from the same renderer. No arm below calls `print`, `host.panel` or `io.write` itself, and
  -- `scripts/test-cli-balloon.lua` fails when one does.
  local balloon = reload.require("lua/core/balloon.lua")
  -- SWITCHING THREADS IN THIS PROCESS (sessions-is-a-balloon, Victor + Fable 26/11).
  --
  -- A thread is entered at start and used to be left only by starting the CLI again: `/session` prints
  -- the id and the resume line because there was nothing else it could do. A switch is that boot's
  -- last third - take the id, remember where we came from, replay that thread's newest messages under
  -- a line that says whose they are - without a new process. Nothing is stopped: a turn running in
  -- another process (a served session, a worker) keeps running, which is why the row says its state.
  local switched_from = nil
  -- One thread's newest messages, drawn once (the resume path's replay, with its own window).
  local function replay_thread(target)
    display_session(target)
    view.last_seq = 0
    local REPLAY = tonumber(host.getenv("WASM_AGENT_CLI_REPLAY")) or 400
    if REPLAY <= 0 then
      view:context_reset()
      view.context_through = tonumber((memory.session_message_bounds(target) or {}).last_seq)
      view:mark_drawn(view.context_through)
      local_views.forget('/context')
      return
    end
    local total = memory.message_count(target)
    local rows = memory.session_messages(target, { limit = REPLAY }) or {}
    local skipped = math.max(0, total - #rows)
    local hold = host.transcript_hold
    if hold then pcall(hold, true) end
    pcall(replay_context, target)
    local replayed, problem = pcall(view.replay_switch, view, rows, { skipped = skipped })
    if hold then pcall(hold, false) end
    if replayed and #rows > 0 then view:mark_drawn(rows[#rows].seq) end
    if not replayed then view:warn(redact.text("could not draw the thread: " .. tostring(problem))) end
  end
  local function session_name(session, id)
    local name = tostring(session and session.title or "")
    if name == "" then name = "(unnamed) " .. tostring(id):sub(1, 8) .. "\u{2026}" end
    return name
  end
  local function switch_to(target, opts)
    target = tostring(target or "")
    if target == "" then return false, "no session given" end
    if target == tostring(agent.session_id) then return true end
    local session = memory.session(target)
    if not session then return false, "no such session: " .. target end
    local parked_hold = dofile("lua/core/selfloop.lua").hold(target)
    if parked_hold and parked_hold.kind == "park" then
      return false, "session " .. target .. " is parked (wa session release " .. target .. ")"
    end
    local came_from = tostring(agent.session_id)
    -- A followed run (or our own turn that ended off screen) no longer owns this editor.
    if view.turn then
      view:pause_turn()
      view.turn = nil
    end
    agent.session_id = target
    tail_state, last_caught = nil, nil
    provider.scope_session(target)
    switched_from = came_from
    -- The mid-run /sessions snapshot marks the session a run is in and queues a switch to the others, so the
    -- one taken before this switch is wrong now: forgotten, it is rebuilt at the next run's start (it stayed
    -- up to MAX_AGE old, and marked the session the reader had left as "here").
    pcall(local_views.forget, "/sessions")
    local name = tostring(session.title or "")
    if name == "" then name = "(unnamed) " .. target:sub(1, 8) .. "\u{2026}" end
    print(cli_view.paint("  \u{2192} switched to " .. redact.text(name) .. "  " .. target:sub(1, 8)
      .. "\u{2026}", "dim", view.live))
    -- The thread's newest messages, drawn once - unless the mid-turn switch already drew them.
    if not (type(opts) == "table" and opts.drawn) then replay_thread(target) end
    refresh_model()
    return true
  end

  -- THE VIEW MOVES, THE TURN STAYS (P0 turn-owns-its-session, Victor 29/11: "fundamental"). A session picked on the
  -- mid-run /sessions page arrives here at the turn's next round boundary (steer_lines). The turn keeps its session:
  -- agent.session_id is not touched, so every row it writes - answer, tools, usage, title - lands in the session that
  -- asked. Only the screen changes: the picked thread is drawn, the turn's own drawing is muted (printer), and lines
  -- typed now wait for the turn's end and run in the session they were typed in. Picking the turn's session again
  -- draws it from the ledger - everything the turn has written so far - and unmutes it.

  -- Esc stops only the turn ON SCREEN (turn-owns-its-session, item 5): the host raises the Esc interrupt only while the
  -- editor's status row is up (rust/wa-capabilities/src/host.rs, escape_interrupt), so the row goes away while another
  -- session is viewed and comes back with the turn's own session. Ctrl+C stays the hard stop it always was.
  mid_turn_switch = function(target)
    target = tostring(target or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if target == "" then return end
    local turn_session = tostring(agent.session_id)
    pcall(local_views.forget, "/sessions")
    if target == turn_session then
      if not view.turn_hidden then return end
      view.turn_hidden = false
      mid_turn.viewing = nil
      print(cli_view.paint("  \u{2190} back to " .. redact.text(session_name(memory.session(target), target))
        .. "  " .. target:sub(1, 8) .. "\u{2026} - its turn is still running", "dim", view.live))
      replay_thread(target)
      view:resume_turn()
      return
    end
    local session = memory.session(target)
    if not session then print(cli_view.paint("  ! no such session: " .. redact.text(target), "warning", view.live)) return end
    local parked_hold = dofile("lua/core/selfloop.lua").hold(target)
    if parked_hold and parked_hold.kind == "park" then
      print(cli_view.paint("  ! session " .. target .. " is parked (wa session release " .. target .. ")", "warning", view.live))
      return
    end
    if not view.turn_hidden then view:pause_turn() end
    view.turn_hidden = true
    mid_turn.viewing = target
    print(cli_view.paint("  \u{2192} viewing " .. redact.text(session_name(session, target)) .. "  " .. target:sub(1, 8)
      .. "\u{2026} - the turn in " .. redact.text(session_name(memory.session(turn_session), turn_session))
      .. " keeps running and its answer stays there; what you send now runs here when it ends", "dim", view.live))
    replay_thread(target)
  end
  -- The turn ended while another session was on screen: its answer is in its own session (nothing of it was drawn
  -- here), and the REPL moves to the session on screen, already drawn.
  mid_turn.finish = function(ok, reply)
    local asked_in, now_on = tostring(agent.session_id), mid_turn.viewing
    view.turn_hidden = false
    mid_turn.viewing = nil
    if now_on then switch_to(now_on, { drawn = true }) end
    print(cli_view.paint("  \u{2713} the turn in " .. redact.text(session_name(memory.session(asked_in), asked_in))
      .. " " .. (ok and "finished" or ("ended: " .. redact.text(run_failure.human_line(tostring(reply)))))
      .. " - its answer is there (/sessions)", ok and "dim" or "warning", view.live))
  end
  -- A line typed while another session was on screen (steer_lines tagged it) runs in that session.
  input.before_line = function(session_for_line)
    if session_for_line and session_for_line ~= tostring(agent.session_id) then
      local switched, why = switch_to(session_for_line)
      if not switched then print(cli_view.paint("  ! " .. redact.text(tostring(why)), "warning", view.live)) end
    end
  end

  local ui = balloon.for_view(view, { print = print, redact = redact })
  update_owed.write = ui.say   -- the owed update line now goes through the overlay's writer too (C3)

  -- The id on the clipboard: OSC 52, which every terminal this CLI runs in understands and which needs no
  -- `wl-copy` beside it (the link click already copies this way). The base64 is the session's own id, so
  -- nothing but an id can ever be put there.
  -- Any text on the clipboard the same way (the /login sign-in link uses it too): OSC 52, then the notice.
  local function copy_text(text, opts)
    text = tostring(text or "")
    if text == "" then return false end
    local encoded = memory.base64_encode(text)
    view:control("\27]52;c;" .. encoded .. "\7")
    -- THE SAME NOTICE THE CLICK USES (the brief: the line confirms "copied", using the copied-notice):
    -- the host notice row, not a transcript line - a copy must not push the conversation down, and
    -- both ways of copying say the same sentence.
    -- A PAGE says it itself (`quiet`): a copy made from an open page is confirmed on that page, never on the
    -- chat's notice row behind it (Victor 29/11, /login's copy fence).
    if host and host.editor_notice and not (type(opts) == "table" and opts.quiet) then
      pcall(host.editor_notice, string.format("Copied (%d characters)", #text))
    end
    return true
  end
  -- From /sessions' page, which says "Copied (N characters)" on itself: quiet on the chat's notice row.
  local function copy_id(id)
    id = tostring(id or "")
    if id == "" then return false end
    return copy_text(id, { quiet = true })
  end
  -- Rename through the panel's own field, then the ledger: the title is what every list shows.
  local function rename_session(id)
    local session = memory.session(tostring(id or ""))
    if not session then ui.say("  no such session") return false end
    local page = {
      title = "Rename " .. (tostring(session.title or "") ~= "" and tostring(session.title) or tostring(id):sub(1, 8)),
      lines = { "the name every list shows for this thread" },
      input = "line",
      placeholder = "name",
      hint = "Enter saves \u{b7} Esc cancels",
    }
    local answer = ui.show({page})
    local text = type(answer) == "table" and answer.action == "submit" and tostring(answer.text or "") or ""
    if text == "" then return false end
    if not memory.rename_session(id, text) then ui.say("  the name was empty; nothing changed") return false end
    ui.say("  renamed to " .. text)
    return true
  end


  -- The idle child publishes /login. Warming it here would block the first input
  -- poll on every configured vault route after the prompt is already visible.
  while true do
    -- WHAT THIS VIEW HAS NOT DRAWN IS DRAWN, NOT SKIPPED (D2, 05/12). This used to be `mark_seen()`: one jump to
    -- the newest row in the ledger, which swallowed every row ANOTHER process wrote while this one was in a turn
    -- (a node wake, a second window, a deploy's host) - the three-TUIs-three-transcripts defect. Every row a turn
    -- writes now arrives with a `checkpoint`, and a `!` line marks its own row, so the cursor already stands
    -- where this window's drawing ended and this call only reads what it has not drawn.
    catch_up()
    -- A save lands here as well as on the next frame: a reload source that only reaches the screen during
    -- a run would miss the idle prompt, which is exactly where a reader is when they edit a command.
    hot()
    local line, keypress_at = read_line()
    if line == nil then break end
    line = line:gsub("^%s+", "")
    if not line:match('^/vault%s') then line = line:gsub("%s+$", "") end
    if line == "" then
      -- keep prompting
    elseif line == "/exit" or line == "/quit" then
      break
    elseif line == "/help" then
      -- The same help text, in the balloon: a screen at a time, arrow keys and Enter, Esc closes. The
      -- rows are not re-wrapped (`nowrap`): they are columns, and a hint that moved to its own line
      -- would stop being one.
      local rows = {}
      for row in (help() .. "\n"):gmatch("([^\n]*)\n") do rows[#rows + 1] = row end
      ui.show(balloon.paged("Help", rows, { per = 14, nowrap = true }))
    elseif line == "/keybindings" then
      -- Every special key the console handles, in the surfaces it handles them in. The rows are not
      -- written here: lua/core/keybindings.lua asks host.keybindings, which answers from the table
      -- the editor and the console dispatch on, so the list cannot disagree with the keys.
      local keys = reload.require("lua/core/keybindings.lua")
      local rows, problem = keys.rows()
      if not rows then ui.say(redact.text(tostring(problem)))
      else ui.show(keys.view(rows)) end
    elseif line == "/fleet" or line:sub(1, 7) == "/fleet " then
      reload.require('lua/core/binding_cli.lua').run('fleet',line:sub(8),read_line,ui.print,
        { role = "master", user_id = USER, session_id = agent.session_id })
    elseif line == "/bind" or line:sub(1, 6) == "/bind " then
      reload.require('lua/core/binding_cli.lua').run('bind',line:sub(7),read_line,ui.print,
        { role = "master", user_id = USER, session_id = agent.session_id })
    elseif line == "/unbind" then
      reload.require('lua/core/binding_cli.lua').run('unbind','',read_line,ui.print,
        { role = "master", user_id = USER, session_id = agent.session_id })
    elseif line == "/nodes" then
      -- The cluster as pages to move through (lua/core/nodes_cli.lua builds them; the walk is the
      -- balloon's). `/nodes pending` stays a binding command.
      local done, problem = pcall(reload.require('lua/core/nodes_cli.lua').run, {
        print = ui.print, show = ui.show,
        paint = function(text, role) return cli_view.paint(text, role, view.live) end,
      })
      if not done then ui.say(redact.text(tostring(problem))) end
    elseif line:sub(1, 7) == "/nodes " then
      reload.require('lua/core/binding_cli.lua').run('nodes',line:sub(8),read_line,ui.print)
    elseif line == "/accept" or line:sub(1, 8) == "/accept " then
      reload.require('lua/core/binding_cli.lua').run('accept',line:sub(9),read_line,ui.print,
        { role = "master", user_id = USER, session_id = agent.session_id })
    elseif line == "/promote" or line:sub(1, 9) == "/promote " then
      reload.require('lua/core/binding_cli.lua').run('promote',line:sub(10),read_line,ui.print,
        { role = "master", user_id = USER, session_id = agent.session_id })
    elseif line == "/demote" or line:sub(1, 8) == "/demote " then
      reload.require('lua/core/binding_cli.lua').run('demote',line:sub(9),read_line,ui.print,
        { role = "master", user_id = USER, session_id = agent.session_id })
    elseif line == "/revoke" or line:sub(1, 8) == "/revoke " then
      reload.require('lua/core/binding_cli.lua').run('revoke',line:sub(9),read_line,ui.print,
        { role = "master", user_id = USER, session_id = agent.session_id })
    elseif line == "/turns" or line:sub(1, 7) == "/turns " then
      -- #33: this session's own friction notes, newest last, from the run journal. One line per note
      -- (the focus, or what hurt when no focus was named) and the three fields on request. A reader who
      -- wants the grouping across sessions has `wa turns --day` for that; this is the session's own.
      local asked = tonumber((line:match("^/turns%s+(%d+)") or "")) or 5
      local journal = reload.require("lua/core/turn_journal.lua")
      local notes = journal.recent({ session_id = agent.session_id, limit = math.max(1, math.min(asked, 50)) })
      if #notes == 0 then
        ui.say("no <turn> note recorded in this session yet")
      else
        for _, note in ipairs(notes) do
          local clock = dofile("lua/core/platform.lua").local_clock(tonumber(note.at) or 0)
          local when = tostring(clock.local_iso or ""):sub(12, 16)
          local focus = tostring(note.focus or "")
          local hurt = tostring(note.hurts or "")
          ui.say(string.format("  %s  %s", when, focus ~= "" and focus or hurt))
          if hurt ~= "" and focus ~= "" then ui.say("        hurt: " .. hurt) end
          local buys = tostring(note.buys or "")
          if buys ~= "" then ui.say("        buys: " .. buys) end
        end
      end
    elseif line == "/undo" then
      -- The door to the undo the window's /diff route already performs (lua/core/undo_command.lua): it
      -- puts back the files of the newest change THIS session recorded - here, or on the peer that holds
      -- them - or refuses by name. A slash command is the reader's, so this never reaches the model.
      local done, report = pcall(reload.require("lua/core/undo_command.lua").run,
        { session_id = agent.session_id })
      if not done then
        ui.say(redact.text(tostring(report)))
      else
        for _, row in ipairs(report.lines or {}) do ui.say(row) end
      end
    elseif line == "/redo" then
      -- The way back through the same door (`lua/core/undo_command.lua`): the files of the newest change
      -- THIS session recorded, applied again - verified on the node that holds them, as the undo verifies
      -- its own work. Like /undo it is the reader's and never reaches the model.
      local done, report = pcall(reload.require("lua/core/undo_command.lua").redo,
        { session_id = agent.session_id })
      if not done then
        ui.say(redact.text(tostring(report)))
      else
        for _, row in ipairs(report.lines or {}) do ui.say(row) end
      end
    elseif line == "/session" then
      ui.say(agent.session_id)
    elseif line:sub(1, 9) == "/session " then
      -- `/session <id>` switches to that thread: the line the mid-run /sessions page queues when a row is
      -- picked during a turn (lua/core/local_views.lua), so the switch is made the moment the turn ends and
      -- the turn's answer stays in the session that asked. Typed by hand it is the same switch.
      local target = line:sub(10):gsub("^%s+", ""):gsub("%s+$", "")
      local switched, why = switch_to(target)
      if not switched then ui.say(redact.text("! " .. tostring(why))) end
    elseif line == "/wakes" or line == "/wake" or line:sub(1, 6) == "/wake " then
      -- The model's own schedule (docs/SELF-LOOP.md), as a balloon: one row per wake, and a cancel is
      -- still `/wake cancel <id>`.
      local ctx = { user_id = USER, role = "master", session_id = agent.session_id }
      local arg = line == "/wakes" and "" or line:sub(6):gsub("^%s+", "")
      if arg ~= "" then
        local verb, id = arg:match("^(%S+)%s+(%S+)$")
        if verb ~= "cancel" or not id then
          ui.say("usage: /wake cancel <id>")
        else
          local result = selfloop.cancel({ id = id }, ctx)
          ui.say(result.ok and ("  cancelled " .. id) or ("  " .. tostring(result.error or "not cancelled")))
        end
      else
        local listed = selfloop.list({}, ctx)
        if listed.error then
          ui.say("  " .. tostring(listed.error))
        else
          local summary = selfloop.summary(agent.session_id)
          local timers = selfloop.countdowns(agent.session_id, host.now(), summary)
          local rows, by_id = {}, {}
          for _, wake in ipairs(listed.wakes) do by_id[wake.id] = wake end
          local function append(id, when)
            local wake = by_id[id]
            if not wake then rows[#rows+1] = when .. '  ' .. id; return end
            by_id[id] = nil
            if #wake.on > 0 then when = when .. ' on ' .. table.concat(wake.on, ', ') end
            rows[#rows+1] = string.format('%s  %s  %s%s%s', when, id, wake.status,
              wake.every_seconds and (' every ' .. wake.every_seconds .. 's') or '',
              wake.last_error ~= '' and ('  ! ' .. wake.last_error) or '')
          end
          for _, timer in ipairs(timers) do append(timer.id, timer.text) end
          for _, wake in ipairs(listed.wakes) do
            if by_id[wake.id] then append(wake.id, wake.due_at and os.date('%Y-%m-%d %H:%M', math.floor(wake.due_at)) or '') end
          end
          if #rows == 0 then
            ui.say('  ' .. selfloop.count_text(summary, {empty='no pending wakes'}))
          else
            local count = selfloop.count_text(summary)
            if count ~= '' then table.insert(rows, 1, count) end
            ui.show(balloon.paged('Wakes', rows, {per=14, nowrap=true}))
          end
        end
      end
    elseif line == "/status" then
      -- A balloon, like every other view. During a run the host shows it by itself from the snapshot
      -- (`status_snapshot` above); this arm is the one between runs, from the same lines.
      local rows = {}
      for _, row in ipairs(status.session_lines(agent.session_id, { color = view.live })) do
        rows[#rows + 1] = redact.text(row)
      end
      if idle._state.diagnostic then rows[#rows + 1] = "Idle refresh: " .. idle._state.diagnostic end
      ui.show(status.pages(balloon, rows))
    elseif line == "/restart" then
      restart_refused = nil
      restart("restart requested from the chat")
    elseif line:sub(1, 1) == "!" then
      -- Bash mode: run here, show it, record it as context; no model turn (lua/core/bash_mode.lua).
      local command = bash_mode.command(line)
      if not command then ui.say("  ! needs a command, e.g. !git status")
      else
        -- The `!` line records a row without a turn, so no `checkpoint` will ever mark it: this process drew it,
        -- so this process counts it (D2). Without this the cursor would stand behind the row and the prompt would
        -- draw it a second time under an "added elsewhere" header - a lie about who wrote it.
        local done, problem = pcall(bash_mode.run, command, { session_id = agent.session_id, cwd = platform.cwd(), view = view,
          record = function(session_id, turn)
            local seq = memory.append_turn(session_id, turn)
            if seq then pcall(view.mark_drawn, view, seq) end
            return seq
          end })
        if not done then ui.say(redact.text("  ! failed: " .. tostring(problem))) end
      end
    elseif line == "/mask" or line:match("^/mask%s") then
      if not keys.top_level(memory.session(agent.session_id)) then ui.say('  mask: top-level session required')
      else ui.say('  mask: ' .. keys.manage_mask(line, function(page) return ui.ask(balloon.page(page)) end)) end
    elseif (line == '/vault' or line:match('^/vault%s')) and not keys.top_level(memory.session(agent.session_id)) then
      ui.say('  vault: top-level session required')
    elseif line:match('^/vault%s+%-%-') then
      ui.say('  vault: ' .. keys.manage(line, function(page) return ui.ask(balloon.page(page)) end))
    elseif line == "/vault" or line:match("^/vault%s") then
      -- Handled here and nowhere else: the line never reaches `turn`, so the value never reaches a
      -- model, a transcript row or the ledger. Without a value, the value is asked for in a secret page
      -- (bullets, no history) of the same balloon every other command uses.
      local name, value = keys.parse(line)
      if not name or name == "" then
        local stored = keys.control({action="list"}).names or {}
        ui.say("usage: /vault <name>:<value> or /vault --list|--show|--add|--update|--remove [name]   (stored: " .. (#stored > 0 and table.concat(stored, ", ") or "none") .. ")")
      else
        if not value or value == "" then
          value = ui.ask(balloon.page({ title = "Key " .. name, input = "secret",
            lines = { "Stored sealed as string/" .. name },
            placeholder = "value" }))
        end
        if not value or value == "" then
          ui.say("usage: /vault " .. name .. " <value>")
        else
          local result = keys.set(name, value)
          value = nil
          if result.ok then
            ui.say((result.replaced and "  replaced " or "  stored ") .. "string/" .. name .. ":" .. keys.MASK)
          else
            ui.say("  vault: " .. result.error .. (result.note and (" - " .. result.note) or ""))
          end
        end
      end
    elseif line == "/new" then
      -- The window's `/new`, in the REPL. The session being left is not closed: `M:close` finishes a
      -- session, and this thread is not finished, only left - `wa chat --session <id>` comes back to
      -- it, and `wa sessions` still lists it.
      local previous = agent.session_id
      local id, notice = commands.new_session({ previous = previous, user = USER, node = NODE })
      agent = agentlib.new(id, printer(view), "master", USER, NODE)
      display_session(id)
      view.last_seq, tail_state, last_caught = 0, nil, nil
      -- The REPL is the operator: `/new` cannot be reached by a script (`--once` never reads a line).
      agent.operator_present = true
      view:context_reset()
      attach_context()
      agent.steering_pending = steering_pending
      agent.steer = function()
        if refresh_status then refresh_status() end
        publish_views({ max_age = local_views.MAX_AGE, cached = true, session_id = views_session(), ctx = { user_id = USER, role = "master", session_id = agent.session_id } })
        return steer_lines()
      end
      ui.say(redact.text(notice))
      view:skills_topic()
    elseif line == "/model" or line:sub(1, 7) == "/model "
      or line == "/reasoning" or line:sub(1, 11) == "/reasoning "
      or line == "/thinking" or line:sub(1, 10) == "/thinking " then
      -- One arm for three names, and for a choice as well as a menu (mission menus-open-mid-run):
      -- with no argument it opens the page; with one (`/reasoning high`, typed by hand or the line a
      -- mid-run page queued when this interpreter was too busy to apply it) it records the choice and
      -- says so, in the one sentence `model_cli.apply` owns.
      local picker = reload.require('lua/core/model_cli.lua')
      local done, problem = pcall(picker.run, line, {
        print = ui.print, show = ui.show,
        paint = function(text, role) return cli_view.paint(text, role, view.live) end,
      })
      refresh_model()
      view:session_draw()
      if not done then ui.say(redact.text(tostring(problem))) end
    elseif line == "/plugins" then
      -- The UX plugins, switched on or off on their own page (lua/core/plugins_view.lua).
      reload.require("lua/core/plugins_view.lua").run(ui)
    elseif line == "/sessions" or line:sub(1, 10) == "/sessions " then
      -- The sessions on this node, as a balloon (lua/core/sessions_view.lua): one row per session,
      -- with its state and age. Picking one switches (the switch itself is the REPL's, below); a pipe
      -- gets the plain list.
      local sessions = reload.require("lua/core/sessions_view.lua")
      -- The list comes back after an action: `c` and `r` finish the panel (a page whose answer has gone to
      -- the caller reads keys and does nothing), so the reader gets the list again, on the same row.
      local focus = nil
      local notice = nil
      local workers_open = false
      local filter = line:sub(11):gsub("^%s+", ""):gsub("%s+$", "")
      if filter == "" then filter = nil end
      while true do
        local answer = sessions.run(ui, { session_id = agent.session_id, user_id = USER, limit = 200,
          back = switched_from, selected = focus, filter = filter, notice = notice,
          workers_open = workers_open })
        if type(answer) ~= "table" then break end
        if answer.action == "key" then
          local option = (sessions.page({ session_id = agent.session_id, user_id = USER, limit = 200,
            back = switched_from, filter = filter })).options[tonumber(answer.index) or 0] or {}
          if answer.key == "copy" then
            local copied = option.copy or option.session
            if copy_id(copied) then notice = string.format("Copied (%d characters)", #tostring(copied)) end
          elseif answer.key == "rename" then rename_session(option.session)
          elseif answer.key == "filter" then
            -- A field of its own: a name typed into the list would be read as letters (they are keys
            -- there), so the filter is asked for on a page that has an input.
            local asked = ui.show({ { title = "Filter sessions",
              lines = { filter and ("now: " .. filter) or "the whole list" },
              input = "line", placeholder = "a name, or the start of an id",
              hint = "Enter filters \u{b7} Esc cancels" } })
            local text = type(asked) == "table" and asked.action == "submit"
              and (tostring(asked.text or ""):gsub("^%s+", ""):gsub("%s+$", "")) or nil
            if text ~= nil then filter = (text ~= "") and text or nil end
            focus = nil
          end
          focus = focus or tonumber(answer.index)
        elseif answer.action == "select" then
          -- The balloon hands back { action, page, index, option }: the id, the origin flag and the
          -- group-heading flag all live on the ROW, not on the answer.
          local row = type(answer.option) == "table" and answer.option or {}
          if row.toggle then
            -- The heading is not a session: Enter folds its group away, or opens it.
            workers_open = not workers_open
            focus, notice = nil, nil
          else
            local chosen = tostring(row.session or "")
            local ok, problem = switch_to(chosen)
            if not ok then ui.say("  " .. tostring(problem)) end
            if ok and row.origin then switched_from = nil end
            break
          end
        else
          break
        end
      end
    elseif line == "/login" or line == "/provider" then
      -- Credentials never pass through this REPL/editor, whose lines have recall history: a ChatGPT
      -- login is a device code entered in the browser, an API key is pasted in the balloon's secret
      -- field or on the vault page.
      local manager = reload.require('lua/core/provider_management.lua')
      local flow = line == "/login" and manager.login_cli or manager.provider_cli
      local done, problem = pcall(flow, {
        session_id = agent.session_id,
        print = ui.print, show = ui.show,
        -- Only a live console has a clipboard to write to: a pipe would get the escape as text.
        copy = function(text, opts) return view.live and copy_text(text, opts) or false end,
        paint = function(text, role) return cli_view.paint(text, role, view.live) end,
      })
      refresh_model()
      if not done then ui.say(redact.text(tostring(problem))) end
    elseif line == "/icons" or line:sub(1, 7) == "/icons " then
      -- Which glyphs the rows draw (item 4 of the wa-fonts mission). The set lives in
      -- lua/core/icons.lua and the rendering in cli_view, so this arm only chooses and reports: no
      -- character is spelled here, which is why adding a set does not touch this file.
      local asked = line:sub(7):gsub("^%s+", ""):gsub("%s+$", "")
      local view_lib = dofile("lua/core/cli_view.lua")
      if asked == "" then
        local set, source = view_lib.icon_set()
        ui.say("  icons " .. tostring(set) .. "  (" .. tostring(source) .. ")")
        ui.say("  choose: wa (wa Icons, glued), nerd, unicode, ascii")
        -- THE FONT ON THE DRAWING MACHINE (item 7, Victor 23/11): while this window is not drawing wa Icons,
        -- the one line that puts the font on the machine whose terminal shows these rows - a container cannot
        -- install it for the window it is drawn in. Nothing is printed when no release can be named.
        if tostring(set) ~= "wa" then
          -- The link, or the reason it cannot stand (Fable, 24/11): `release_fonts` says whether the tree these
          -- bytes were built from carries the font (the publisher refuses a release without it), and the label
          -- says which release tag the assets live under - `node-<sha12>`, or a product tag. Neither, and the
          -- reader is told why instead of being sent to a 404.
          local icons_lib = dofile("lua/core/icons.lua")
          local identity = dofile("lua/core/build_identity.lua").identity()
          local line, why = icons_lib.fetch_line(identity.label, { fonts = identity.fonts })
          if line then ui.say("  wa Icons on this machine: " .. line)
          elseif why then ui.say("  " .. why) end
        end
      else
        local chosen, why = view_lib.use_icons(asked)
        if not chosen then ui.say("  " .. tostring(why))
        else
          -- REMEMBERED FOR THIS NODE'S USER (item 6, Victor 23/11): `icons = <set>` in the config file, so
          -- a reader on a machine whose font cannot be measured types it once and every later start here
          -- draws it - and stops saying why it could not tell.
          local file, problem = dofile("lua/core/icons.lua").remember(asked)
          if file then ui.say("  icons " .. asked .. "  (remembered in " .. file .. ")")
          else ui.say("  icons " .. asked .. "  (this session only: " .. tostring(problem) .. ")") end
        end
      end
    elseif line == "/stats" then
      local stats = memory.stats()
      local rows = {}
      for _, key in ipairs({ "sessions", "messages", "memories", "turns" }) do
        if stats[key] ~= nil then rows[#rows + 1] = string.format("%-10s %s", key, tostring(stats[key])) end
      end
      for key, value in pairs(stats) do
        if type(value) ~= "table" then rows[#rows + 1] = string.format("%-10s %s", tostring(key), tostring(value)) end
      end
      -- The three counters the next mission is planned from (21/11): how often a model step was
      -- caused only by a settled handle, how often a script was cut at its cap, and how often a
      -- pending answer was used as if it had settled.
      local counted = dofile("lua/core/counters.lua").read()
      for _, name in ipairs({ "wake_only_round", "script_cut_at_cap", "handle_mishandled" }) do
        rows[#rows + 1] = string.format("%-16s %d", name, tonumber(counted[name]) or 0)
      end
      rows[#rows + 1] = "Missing tools: wa counters --tool-misses"
      -- WHAT THE DAY COST on a paid route (mission anthropic-api-is-a-provider): today's dollars and tokens
      -- per model, this session's share, and the ceiling in force - read from lua/core/spend.lua's day book,
      -- which is priced from config/model-prices.json. A route with no prices there prints nothing.
      local spend_lib = dofile("lua/core/spend.lua")
      local active = dofile("lua/core/provider.lua").active()
      if spend_lib.priced(active.id) then
        for _, line in ipairs(spend_lib.report(active.id, agent.session_id)) do rows[#rows + 1] = line end
      end
      ui.show(balloon.paged("Database", rows, { per = 18, nowrap = true }))
    elseif line == "/console" then
      -- The console is the raw view of the same run: every event as it arrived, and a tool's
      -- output whole. It is a toggle rather than a flag on the launcher because the question
      -- ("what is it actually doing?") arrives in the middle of a run, not before it.
      local on = view:set_console(not view:console_on())
      ui.say(on and "  console on: every event, and a tool's output unclipped"
        or "  console off: the formatted view")
    elseif line == "/orchestration" or line == "/ochestration" or line:sub(1, 15) == "/orchestration " or line:sub(1, 14) == "/ochestration " then
      -- A screen like /login (Victor, 08/12): this node's default and this session's setting on one balloon,
      -- and the lines its rows queue (`node on|off`, `limit <n>`, `session on|off`) typed directly too.
      local rest = line:match("^/orchestration%s*(.*)$") or line:match("^/ochestration%s*(.*)$") or ""
      local done, problem = pcall(reload.require("lua/core/orchestration_cli.lua").run, rest, {
        print = ui.say, io = ui, ctx = { role = "master", user_id = USER, session_id = agent.session_id } })
      if not done then ui.say(redact.text(tostring(problem))) end
    elseif line == "/options" or line:sub(1, 9) == "/options " then
      -- A screen like /login (docs/EVOLUTION-PLAN.md section 2): one row per switch, its value and where the
      -- value came from, and the lines its rows queue (`/options dev on|off`) typed directly too.
      local rest = line:sub(9):gsub("^%s+", "")
      local done, problem = pcall(reload.require("lua/core/options_cli.lua").run, rest, {
        print = ui.say, io = ui, ctx = { role = "master", user_id = USER, session_id = agent.session_id } })
      if not done then ui.say(redact.text(tostring(problem))) end
    elseif line == "/update" then
      -- What /update says and in which order is lua/core/update_slash.lua's (C2, 03/12): the first line names what
      -- this node runs before anything waits on the network, then the target, then what is true when the request
      -- returns - every sentence from lua/core/update_screen.lua, the owner `wa update` uses.
      dofile("lua/core/update_slash.lua").run({ ui = ui, session_id = agent.session_id, updater = updater,
        redact = redact, json = json })
      update_owed.at = host.now() + 5   -- its one result line is owed to this session now
    elseif line == "/merge" then
      -- Not a node operation: the merge runs outside this process, in the worktrees. The command
      -- is the agent's brief, and it names the skill that holds the procedure.
      turn(merger.brief)
    elseif line == "/merge all" then
      turn(merger.all_brief)
    elseif line == "/context" then
      ui.show(dofile('lua/core/context_topics.lua').pages({session_id=agent.session_id,user_id=USER,role='master'}))
    elseif line == "/efficiency_report" then
      -- Deterministic: it reads the ledger and the transcript, writes the prefix artifact, and
      -- prints. It is not sent to the model, so it cannot spend a token or change the thread.
      local text = efficiency.report({ session_id = agent.session_id, agent = agent, hours = 48 })
      local rows = {}
      for row in tostring(redact.text(text) .. "\n"):gmatch("([^\n]*)\n") do rows[#rows + 1] = row end
      ui.show(balloon.paged("Efficiency", rows, { per = 14, nowrap = true }))
    elseif line == "/memories" then
      local rows = {}
      for _, row in ipairs(memory.memories(nil, 50)) do rows[#rows + 1] = memory_line(row) end
      if #rows == 0 then rows[1] = "(empty)" end
      ui.show(balloon.paged("Memories", rows, { per = 12 }))
    elseif line:sub(1, 10) == "/remember " then
      ui.say((memory.remember(line:sub(11))))
    elseif line:sub(1, 8) == "/recall " then
      local rows = {}
      for _, row in ipairs(memory.recall(line:sub(9), 10)) do rows[#rows + 1] = memory_line(row) end
      if #rows == 0 then rows[1] = "(empty)" end
      ui.show(balloon.paged("Recall", rows, { per = 12 }))
    elseif line == "/hooks" or line:sub(1, 7) == "/hooks " then
      -- What is configured and what happened last (docs/HOOKS.md). A read: no hook runs for it, and
      -- no payload, prompt or hook output is printed - names, events, timeouts and outcomes only.
      local arg = line:sub(7):gsub("^%s+", "")
      if arg == "reload" then
        hooks.reset()
        ui.say("  hooks: configuration reread, footer segment cache cleared")
      elseif arg ~= "" and arg ~= "list" then
        ui.say("usage: /hooks [reload]")
      end
      local rows = {}
      for row in tostring(hooks.report({ session_id = agent.session_id, cwd = platform.cwd() }) .. "\n"):gmatch("([^\n]*)\n") do
        rows[#rows + 1] = row
      end
      ui.show(balloon.paged("Hooks", rows, { per = 14, nowrap = true }))
    elseif line == "/approve" or line:sub(1, 9) == "/approve " then
      -- The operator's gate on outgoing WhatsApp drafts (docs/APPROVE.md): the switch, the queue of
      -- drafts, and the balloon Enter / e / r decide in. Every answer here comes from the node that
      -- HOLDS THE ACCOUNT - the one whose `whatsapp_send` reads the policy - so this arm only asks and
      -- draws; it never changes a policy or a draft of its own.
      --
      -- The command is reloadable (docs/HOTRELOAD.md): `lua/core/approve.lua` is in `reload.UI`, so an
      -- edit to it reaches a running session through `reload.require` above. The GATE is not, and
      -- cannot be: it is the compiled `whatsapp_approve.rs` on the node that holds the account, which a
      -- reload source cannot supply - and a gate that could be swapped at runtime is not a gate.
      local done, problem = pcall(reload.require("lua/core/approve.lua").run, line, ui, {
        user_id = USER, role = "master", session_id = agent.session_id,
      })
      if not done then ui.say(redact.text(tostring(problem))) end
    elseif line == "/reload" then
      -- Live reload, stated (docs/HOTRELOAD.md): which tree the UI comes from, whether a deployed payload
      -- verified, what has been swapped and what failed. The mechanism is invisible by design, so "is it
      -- on, and is it reading the tree I am editing?" has to be a command and not an inference from a
      -- screen that changed on its own.
      ui.show(balloon.paged("Reload", reload.report(), { per = 14, nowrap = true }))
    elseif line == "/mcp" or line:sub(1, 5) == "/mcp " then
      -- Every connector this node can use - its own registry and each peer's - as one balloon
      -- (lua/core/mcp_command.lua builds the pages, lua/core/mcp_cli.lua drives them). A change goes
      -- through mcp.control here or the peer's own registry through the fabric; a running session is
      -- told by the existing [session update] note.
      local done, problem = pcall(reload.require("lua/core/mcp_cli.lua").run, line:sub(5), {
        print = ui.print, io = ui,
        -- operator = true: this is the human at this terminal typing /mcp, and one thing the registry
        -- lets only them do is start a connector that makes the kernel inject a vault value
        -- (lua/core/mcp.lua, vault_gate). A model's own mcp tool never carries this flag.
        ctx = { user_id = USER, role = "master", session_id = agent.session_id, operator = true,
          top_level_master = dofile('lua/core/authority.lua').session_is_top_level_master(agent.session_id, memory) },
        -- From the caches, like /status (operator 17/11 "/mcp should be instant"): a full read refreshed
        -- the federation catalogue when it was older than ten minutes, and offline peers made that 35 s
        -- on work. The catalogue keeps its own refresh rule; the pages say how old the peers' rows are.
        cache_only = true,
      })
      if not done then ui.say(redact.text(tostring(problem))) end
    elseif line:match("^/[%w_-]+$") or line:match("^/[%w_-]+%s") then
      -- A slash word that is not a built-in command: the operator's own command (docs/MODS.md), run
      -- with the payload on stdin, and shown in the balloon. Unknown words stay a refusal rather than a
      -- model turn: a typo like /hlep used to start a full agent run with tools.
      local name, rest = line:match("^(/[%w_-]+)%s*(.*)$")
      local ran = hooks.run_command(name, rest, { session_id = agent.session_id, cwd = platform.cwd() })
      if ran.ok then
        if ran.output ~= "" then
          local rows = {}
          for row in (ran.output .. "\n"):gmatch("([^\n]*)\n") do rows[#rows + 1] = row end
          ui.show(balloon.paged(name, rows, { per = 14, nowrap = true }))
        end
      else
        ui.say("unknown or incomplete command " .. name .. " - /help lists them")
        if ran.error ~= "unknown_hook_command" then
          ui.say(redact.text("  " .. tostring(ran.error) .. (ran.detail and (": " .. tostring(ran.detail)) or "")))
        end
      end
    else
      turn(line, keypress_at)
    end
  end
  -- The hold ends with the loop that beat it (only this process's own row: pid+boot), so the node's tick takes the
  -- session's wakes at once instead of after the freshness window.
  pcall(selfloop.console_release, agent.session_id)
  agent:close()
  -- The screen's scroll region is not this process's to leave set: a shell whose output scrolls only
  -- the top rows of the window is a bug the next reader gets to explain.
  input:stop() -- restore terminal echo before returning the screen to the shell
  view:screen_off()
  -- Tell the host to stop reading stdin. Not required for correctness - the thread dies with the
  -- process - but this is the one place that knows the REPL is finished rather than blocked.
  return 0
end

-- The seam `scripts/test-cli-notice.lua` drives: "start a chat with an update available" without
-- memory, a provider, a binding or a terminal (#106).
M.start_notice = start_notice

-- What a turn's status IS, for the one caller that exits with it. A run that raised failed (ok=false), and
-- a run the harness REFUSED before it could run (`agent.turn_refused`, e.g. no_dispatchable_tools on a
-- resumed thread, #53) failed too: it recorded no answer and ran nothing, so reporting it as a finished
-- turn with exit 0 is the silent success this exists to remove. Exported so the rule has one home and a
-- test can read it without a process.
-- Was this run refused by a WAITING OR INSTALLING BUILD, rather than failed? The sentence is
-- lua/core/deploy_wait.lua's (`deploy_waiting: ...`) and lua/core/deploy_pause.lua's own pause sentence
-- (`deploy waiting: ...`); both start with the same two words, and nothing else in this tree does.
-- THE EXIT CODE OF A SCRIPTED RUN, in one place (Fable's review, 23/11 ~17:10Z): 0 when the turn answered, 2 when
-- it was REFUSED before it started and nothing ran, 1 when it failed. Only a refusal can be 2 - and a turn that
-- PAUSED for a deploy is not one: it answered (lua/core/deploy_pause.lua `at_boundary` sets the reply and
-- `completed`, and `turn_refused` stays nil), so it exits 0 and its work resumes from the wake it scheduled.
-- `scripts/test-thinking-block.lua` asserts all four combinations, and `scripts/test-deploy-wait.sh` step 4
-- asserts the paused one end to end (rc=0 with a deploy waiting).
-- A REFUSED START DOES NOT EAT THE MESSAGE (r8a/12, Fable 24/11). MEASURED at 10:50Z: two briefs were silently
-- lost - one refused `run_resource_refused` because the session's claim was held by its own duplicate node run, one
-- refused `deploy_waiting` because an install was waiting. The CLI printed the refusal, exited, and the message never
-- entered the session. A message a person (or a runner) handed to the CLI is a promise: if the turn could not start,
-- the message becomes the session's next turn as a pending wake, and the CLI says so. It is never dropped.
function M.keep_refused_message(session_id, message, owner, refusal)
  if type(message) ~= "string" or message == "" then return nil end
  if type(session_id) ~= "string" or session_id == "" then return nil end
  local loaded, selfloop = pcall(dofile, "lua/core/selfloop.lua")
  if not loaded or type(selfloop) ~= "table" or type(selfloop.schedule) ~= "function" then return nil end
  -- ONE KEPT TURN PER SESSION (r8c 2): seven refusals of the same session used to mean seven queued copies of
  -- the same message (measured: session 99946441, 16:35-16:49Z). The dedupe lives in the module that owns the
  -- ledger (`selfloop.keep_pending_message`), so a CLI, a runner and a test all get the same rule.
  if type(selfloop.keep_pending_message) ~= "function" then return nil end
  local armed = selfloop.keep_pending_message(session_id, owner, message,
    "kept: the start was refused, so this message is the session's next turn", { in_seconds = 60 })
  if type(armed) == "table" and armed.id then return tostring(armed.id) end
  return nil
end

-- THE RUN ANOTHER PROCESS IS SERVING FOR THIS SESSION, or nil. "Another process" is the whole point: this CLI's
-- own turn takes typed lines through `agent.steer` at its round boundary, so the only run this prompt may steer
-- from OUTSIDE is one whose steering row carries a different boot - the node's (a wake, a completion), the
-- window's. `steering.live_target` applies the ledger's liveness rule (the serving process's presence heartbeat)
-- WITHOUT writing its verdict, so a run whose process died is never handed a note, and looking changes nothing.
function M.live_foreign_run(session_id, owner)
  if type(session_id) ~= "string" or session_id == "" then return nil end
  local loaded, steering = pcall(dofile, "lua/core/steering.lua")
  if not loaded or type(steering) ~= "table" or type(steering.live_target) ~= "function" then return nil end
  local ctx = { user_id = owner or "master", role = "master", session_id = session_id }
  local ok, target = pcall(steering.live_target, ctx.user_id, session_id)
  if not ok or type(target) ~= "table" or not target.run_id then return nil end
  local known, info = pcall(function() return json.decode(host.runtime_info()) end)
  local mine = known and type(info) == "table" and info.boot_id or nil
  -- Unknown is not foreign: a process that cannot name its own boot cannot tell its run from another's.
  if mine == nil or tostring(target.boot or "") == "" or tostring(target.boot) == tostring(mine) then return nil end
  return target, steering, ctx
end

-- Queue `line` for that run. Answers the inbox row ({id, run_id, ...}) when the note was accepted, nil when there
-- is no such run (the caller starts a turn, as before) or the ledger refused it - a refusal is never "sent".
-- `run_id` is pinned in the request, so a run that settled between the two reads refuses
-- (`no_active_steering_target` / `steering_target_changed`) instead of taking a note for a turn that ended.
function M.steer_live_run(session_id, owner, line, images)
  if type(line) ~= "string" or line:match("^%s*$") then return nil end
  local target, steering, ctx = M.live_foreign_run(session_id, owner)
  if not target then return nil end
  local ok, row = pcall(steering.control, { action = "steer_session", session_id = session_id, text = line,
    run_id = target.run_id, images = (type(images) == "table" and #images > 0) and images or nil,
    idempotency_key = "tui:" .. tostring(host.uuid()) }, ctx)
  if not ok or type(row) ~= "table" or row.error or not row.id then
    return nil, ok and type(row) == "table" and row.error or tostring(row)
  end
  return row
end

-- The pictures a line names (`[Image #n]`), as the entries the host kept - what a steering note stores itself.
function M.pasted_images(line)
  local entries = {}
  if not host.input_image then return entries end
  for n in tostring(line):gmatch("%[Image #(%d+)%]") do
    local decoded_ok, entry = pcall(json.decode, host.input_image(tonumber(n)) or "")
    if decoded_ok and type(entry) == "table" then entries[#entries + 1] = entry end
  end
  return entries
end

-- Whether a failed start was THE CLAIM being held by another run (and not any other failure).
function M.claim_refused(reply)
  local text = tostring(reply)
  return text:find("run_resource_refused", 1, true) ~= nil or text:find("resource_busy", 1, true) ~= nil
end

function M.exit_code(ok, agent)
  if ok then return 0 end
  if M.deploy_refused(agent) then return 2 end
  return 1
end

function M.deploy_refused(agent)
  local refused = type(agent) == "table" and agent.turn_refused or nil
  if type(refused) ~= "string" then return false end
  -- The rule itself lives in lua/core/deploy_pause.lua (`is_refusal`), because the wake's deferral asks it too.
  local loaded, pause = pcall(dofile, "lua/core/deploy_pause.lua")
  if loaded and type(pause) == "table" and type(pause.is_refusal) == "function" then
    return pause.is_refusal(refused)
  end
  -- The module could not be loaded: the two sentences both start with these words, so the answer is still
  -- right about them - and a module that cannot be read is not a reason to call a wait a failure.
  return refused:match("^deploy[_ ]wait") ~= nil
end

function M.turn_ok(ok, agent)
  if not ok then return false end
  return not (type(agent) == "table" and agent.turn_refused ~= nil)
end

return M
