-- The command surface of `wa chat`: how a session is chosen, and the `/` commands the REPL answers.
--
-- One list, read by three readers: the REPL's `/help`, the parity check
-- (`scripts/test-command-parity.cjs`) that fails when the window offers a command the CLI does not,
-- and whoever adds the next command. Before this the commands lived twice inside `chat.lua` - once as
-- prose in the help string, once as `elseif` arms - so a command could be listed without an arm or
-- armed without being listed, and the window's `/new` was absent from the CLI entirely with nothing
-- in the repo saying so. Two surfaces kept in step by memory is how *the* one they forget drifts.
--
-- A row is the name, the usage and the promise - not the behaviour. The arm that keeps the promise
-- stays in `lua/core/chat.lua`, beside the REPL it belongs to, and the parity check is what notices
-- when a row has no arm. Adding a command is therefore two edits (a row, an arm) and the check
-- refuses the change that makes only one.
--
-- The promises are deliberately narrow, and each says what the node can do to itself and nothing
-- more: `/new` moves the REPL, `/update` *queues* an install for the sentinel (a process cannot
-- replace itself while it is the process being replaced), and `/merge` is a brief rather than an
-- operation because the worktrees live outside this process. Nothing here deletes a transcript: the
-- ledger is append-only, so a command that removed history would make the record a claim it cannot
-- support.
local memory = dofile("lua/core/memory.lua")

local M = {}

-- The session-selecting flags, and the usage line above them. Kept here with the commands so
-- `M.help()` aligns the whole block once; the parser for them is in `chat.lua`, and the parity check
-- asserts every flag named below is a flag `chat.lua` actually accepts.
M.usage = "usage: wa [chat] [--continue | --resume <id> | --session <id>] [--once] [--dev <dir>] [prompt]"
M.sessions = {
  { "(default)", "start a new session" },
  { "--continue, -c", "continue the most recent thread with messages, its transcript printed again" },
  { "--resume <id>", "continue exactly that session, its transcript printed again (see: wa sessions)" },
  { "--session <id>", "the same as --resume" },
  { "--once, -p", "run this turn (and any lines on stdin) then exit with the run's status - what a stdin that is not a terminal already means, for a caller whose stdin is one" },
  { "--dev <dir>", "reload the UI and command layer from that checkout (the directory that contains lua/) at the next frame or command; the status bar says dev reload" },
}

-- Input modes: what the first character of a line does. Not `/` commands, so not in the slash menu or
-- the window's list; `chat.lua` handles them before the commands.
M.modes = {
  { "!<command>", "bash mode: run it here, show the output, keep it as context for the next turn (no model turn)" },
}

-- The `/` commands, in the order the help lists them. `alias` holds a second spelling the REPL
-- accepts and the parity check therefore also requires an arm for.
M.commands = {
  { name = "/session", usage = "/session", hint = "print the session id (resume with wa --resume <id>)" },
  { name = "/sessions", usage = "/sessions", local_view = true, -- drawn by the client mid-run (28/11)
    hint = "the sessions on this node: pick one, c copies its id, r renames it" },
  { name = "/status", usage = "/status", hint = "this session's id, the model, and each provider's usage and limits" },
  { name = "/context", usage = "/context", local_view = true,
    hint = "last model input by source: characters, shares and reported token total" },
  { name = "/turns", usage = "/turns [N]", hint = "the last N <turn> notes of this session (#33): what hurt, what it buys, what to focus on" },
  { name = "/wakes", usage = "/wakes", hint = "list this session's pending self-wakes (next due, cadence, last error)" },
  {
    name = "/undo",
    usage = "/undo",
    effect = "after_turn", why = "it rewrites files the running turn may still be writing",
    hint = "put back the last file change this session recorded: here, or on the node that holds the file",
  },
  {
    name = "/redo",
    usage = "/redo",
    effect = "after_turn", why = "it rewrites files the running turn may still be writing",
    hint = "apply that change again after an undo: here, or on the node that holds the file",
  },
  { name = "/wake", usage = "/wake cancel <id>", hint = "cancel one pending self-wake" },
  { name = "/mask", usage = "/mask add|remove|list", effect = "after_turn", why = "it changes secret masking for later turns",
    hint = "add a named regex privately, remove one by name, or list names" },
  { name = "/vault", usage = "/vault <name>", effect = "after_turn", why = "it changes a credential the running turn was pinned to",
    hint = "store a private value in wa-vault; only the name and mask are shown" },
  {
    name = "/new",
    usage = "/new",
    effect = "after_turn", why = "it moves the REPL to a new session, and the running turn owns the one it is in",
    hint = "start a new session: the next turn lands in an empty session, the one you left is untouched",
  },
  { name = "/remember", usage = "/remember <text>", hint = "store a memory" },
  { name = "/recall", usage = "/recall <query>", hint = "search memories" },
  { name = "/memories", usage = "/memories", hint = "list recent memories" },
  {
    name = "/login",
    usage = "/login",
    effect = "after_turn", why = "it changes the credential lane the running turn is pinned to",
    hint = "sign in to a provider: ChatGPT by device code, or paste an API key (kept in wa-vault)",
  },
  { name = "/model", usage = "/model", effect = "next_request", menu = true, -- opens mid-run; the pick applies at the next request
    hint = "pick the model from what the active provider serves" },
  {
    name = "/reasoning",
    usage = "/reasoning",
    alias = { "/thinking" },
    effect = "next_request", -- opens mid-run; the level applies at the next request
    menu = true,
    hint = "set how much the model reasons (low, high, max...)",
  },
  { name = "/provider", usage = "/provider", effect = "after_turn", why = "it changes the provider lane the running turn is pinned to",
    hint = "pick the provider for the next turns" },
  { name = "/stats", usage = "/stats", hint = "database counts" },
  {
    name = "/icons",
    usage = "/icons [set]",
    effect = "after_turn", why = "it writes the glyph set the running turn's output is drawn with",
    hint = "which glyphs the status and footer rows draw: wa = wa Icons (glued), nerd, unicode or ascii (no argument: say which set is in force)",
  },
  { name = "/console", usage = "/console", effect = "after_turn", why = "it changes what this console draws of the running turn",
    hint = "toggle the console: every event and a tool's whole output, unclipped" },
  {
    name = "/efficiency_report",
    usage = "/efficiency_report",
    hint = "deterministic cost/context report: token domination, KV cache, USD, and a readable prefix artifact",
  },
  { name = "/orchestration", usage = "/orchestration [node on|off | limit <n> | session on|off]", alias = { "/ochestration" }, effect = "after_turn", why = "it changes how turns route, and the running one already routed",
    hint = "the screen: this node's default for new sessions (on, 1 subagent at a time) and this session's setting" },
  {
    name = "/options",
    usage = "/options dev on|off",
    effect = "after_turn", why = "it writes this node's default and appends a row to the transcript the running turn is in",
    hint = "every switch this node has, its value and where the value came from (session, node default, env); dev is the harness evolving itself",
  },
  { name = "/update", usage = "/update", effect = "after_turn", why = "it installs a build and the sentinel restarts this process, which is mid-turn",
    hint = "install the newest build in this node's tree (the sentinel does it, once idle); the footer shows 'Update available (<sha>)' when a newer release is published" },
  { name = "/merge", usage = "/merge", effect = "after_turn", why = "it lands branches in the tree the running turn lives in",
    hint = "merge internal branches; leave open PR work for review" },
  { name = "/merge all", usage = "/merge all", effect = "after_turn", why = "it lands branches in the tree the running turn lives in",
    hint = "include all open PRs after review and required checks" },
  { name = "/fleet", usage = "/fleet [node] [master|guest|permissions|ssh|revoke]", effect = "after_turn", why = "a role or permission change must not race a running turn",
    hint = "list peers, check signed status or manage one node" },
  { name = "/bind", usage = "/bind [node|code|service]", effect = "after_turn", why = "it changes access with another node while this process is mid-turn",
    hint = "two-sided fabric consent; permanent asks for no expiry; status/renew/run stay local" },
  { name = "/unbind", usage = "/unbind", effect = "after_turn", why = "it changes access with another node while this process is mid-turn",
    hint = "revoke remote access; retain local identity and history" },
  { name = "/nodes", usage = "/nodes [pending]", local_view = true, hint = "browse the cluster's nodes, or administrator pairing requests" },
  { name = "/accept", usage = "/accept <code>", effect = "after_turn", why = "it changes access with another node while this process is mid-turn",
    hint = "confirm exact pairing request as network guest" },
  { name = "/promote", usage = "/promote <node>", effect = "after_turn", why = "it changes access with another node while this process is mid-turn",
    hint = "confirm network master, never administrator" },
  { name = "/demote", usage = "/demote <node>", effect = "after_turn", why = "it changes access with another node while this process is mid-turn",
    hint = "confirm network guest; preserve local CLI" },
  { name = "/revoke", usage = "/revoke <node>", effect = "after_turn", why = "it changes access with another node while this process is mid-turn",
    hint = "confirm exact binding revocation" },
  { name = "/restart", usage = "/restart", effect = "after_turn", why = "it ends and restarts this process, which is running a turn",
    hint = "restart wa into this session (also automatic when a new build is installed)" },
  {
    name = "/hooks",
    usage = "/hooks [reload]",
    hint = "list the active hook points and mods, and the last outcome; `reload` rereads the config files",
  },
  {
    name = "/approve",
    usage = "/approve [on|off]",
    effect = "after_turn", -- its page still opens mid-run (lua/core/approve.lua's publish)
    why = "a decision is applied by the interpreter, after the turn",
    hint = "approve outgoing WhatsApp drafts: the switch, the queue, and Enter / e / r to send, edit or reject",
  },
  {
    name = "/reload",
    usage = "/reload",
    effect = "after_turn", why = "it swaps the command layer the running turn is executing",
    hint = "live reload: which tree the UI comes from, what was swapped and what failed",
  },
  {
    name = "/mcp",
    usage = "/mcp [<key>] [on|off]",
    effect = "after_turn", why = "on/off switches a connector the running turn's tool set was read from",
    hint = "every MCP connector, here and from peers: state, tools, and the exact names the model is given; on/off changes one",
  },
  {
    name = "/keybindings",
    usage = "/keybindings",
    local_view = true, -- a read-only view: the window draws it mid-run from the published rows
    hint = "every special key the console handles: what it does and where, generated from the table the editor dispatches on",
  },
  {
    name = "/plugins",
    usage = "/plugins",
    effect = "after_turn", why = "its keys write the UX plugin switches the reader's screen is using",
    hint = "the UX plugins (links: neon links and paths that open on a click), each turned on or off on its page",
  },
  { name = "/help", usage = "/help", hint = "this help, and /keybindings for the keys" },
  { name = "/exit", usage = "/exit", alias = { "/quit" }, effect = "after_turn", why = "it ends this process, whose turn is running",
    hint = "quit" },
}

-- WHEN A COMMAND'S EFFECT LANDS, relative to a turn that is already running (mission
-- menus-open-mid-run, Victor 30/11: "/reasoning gets queued after triggered, it should get queued
-- after we open the menu, pick a different reasoning then select it ... fix it").
--
-- The rule, in Victor's own words for the same day: a command with a MENU or a PAGE opens at once,
-- even mid-run - the reader may look while the turn thinks. What can wait is an EFFECT, and each
-- command that has one declares it on its row (`effect`, with `why` for the one that has to wait):
--
--   "now" (the default)   the answer is the reader's as soon as it is given: a read-only view, a
--                         copy, a session switch. Nothing is queued.
--   "next_request"        the pick is RECORDED at once and applies to the next request. The running
--                         turn keeps the model and the reasoning level it was pinned to at its start
--                         (`provider.pin`), so nothing already sent changes and no prompt prefix moves.
--   "after_turn"          the effect cannot be applied while this interpreter is inside the model
--                         call, or applying it would change what the running turn is doing. `why`
--                         carries the one reason; the rows are the whole list (`M.after_turn()`).
--
-- Only a page the CLIENT can draw from a snapshot opens mid-run: the reader thread draws it while
-- this interpreter is blocked (`lua/core/local_views.lua`, `host.local_view`), the way `/nodes`,
-- `/sessions` and `/mcp` already do. A command that only PRINTS (a `/turns`, a `/stats`) has no such
-- page, so it still waits for the turn to end - its row says "now" and what is missing is the
-- channel, not the intent. `scripts/test-menus-midrun.lua` holds the two lists together.
M.EFFECTS = { "now", "next_request", "after_turn" }

-- Where a hint starts. A fixed column, and wide enough for the longest row, so the list reads as a
-- table: a column that shifts with every long usage makes a one-command change a diff of every line.
-- A usage longer than the column pushes the hints right rather than running into them, and the parity
-- check refuses a row that wide so the help is never quietly unreadable.
M.COLUMN = 21

-- The help the REPL prints, generated from the rows above so a command cannot be documented without
-- being listed or listed without a promise.
function M.help()
  local width = M.COLUMN
  for _, row in ipairs(M.sessions) do width = math.max(width, #row[1]) end
  for _, row in ipairs(M.commands) do width = math.max(width, #row.usage) end
  local lines = { M.usage, "", "sessions:" }
  for _, row in ipairs(M.sessions) do
    lines[#lines + 1] = string.format("%-" .. width .. "s%s", row[1], row[2])
  end
  lines[#lines + 1] = ""
  lines[#lines + 1] = "commands:"
  for _, row in ipairs(M.commands) do
    lines[#lines + 1] = string.format("%-" .. width .. "s%s", row.usage, row.hint)
  end
  lines[#lines + 1] = ""
  lines[#lines + 1] = "modes:"
  for _, row in ipairs(M.modes) do
    lines[#lines + 1] = string.format("%-" .. width .. "s%s", row[1], row[2])
  end
  lines[#lines + 1] = "anything else is sent to the model."
  -- The keys are not this list's business, and a reader asking "how do I copy this" needs them here:
  -- /keybindings is generated from the table the editor dispatches on, so it is the answer.
  lines[#lines + 1] = "the keys: /keybindings lists every special key, what it does and where it applies."
  return table.concat(lines, "\n")
end

-- What the editor's slash menu offers (`host.input_commands`): the same rows, with whether a command
-- takes arguments (so Tab completes it with a space rather than running it).
function M.menu()
  local list = {}
  for _, row in ipairs(M.commands) do
    list[#list + 1] = { name = row.name, args = row.usage ~= row.name, hint = row.hint }
  end
  return list
end

-- The row for a name or an alias, or nil when this file does not promise it.
function M.row(name)
  name = tostring(name or "")
  for _, row in ipairs(M.commands) do
    if row.name == name then return row end
    for _, alias in ipairs(row.alias or {}) do
      if alias == name then return row end
    end
  end
  return nil
end

-- When a command's effect lands relative to a running turn (`M.EFFECTS`): "now" (the default, and
-- what an unknown name gets), "next_request", or "after_turn". Nothing here decides behaviour on its
-- own - `chat.lua`'s mid-turn door and `lua/core/local_views.lua`'s builders read this one answer.
function M.effect(name)
  local row = M.row(name)
  local effect = row and row.effect or "now"
  for _, known in ipairs(M.EFFECTS) do
    if known == effect then return effect end
  end
  return "now"
end

-- The commands that open a MENU mid-run: the row says so (`menu = true`), its alias included, and
-- `lua/core/local_views.lua` publishes exactly these as pages the client can draw while a run holds
-- the interpreter. A name here with no builder is a page the reader would never see, which
-- `scripts/test-menus-midrun.lua` refuses.
function M.menus()
  local names = {}
  for _, row in ipairs(M.commands) do
    if row.menu then
      names[#names + 1] = row.name
      for _, alias in ipairs(row.alias or {}) do names[#names + 1] = alias end
    end
  end
  return names
end

-- The commands whose effect waits for the turn's end, each with its one reason - the short named
-- list, read from the rows rather than kept beside them.
function M.after_turn()
  local list = {}
  for _, row in ipairs(M.commands) do
    if row.effect == "after_turn" then list[#list + 1] = { name = row.name, why = tostring(row.why or "") } end
  end
  return list
end

-- Every name this file promises, with its aliases: the list `chat.lua` must have an arm for.
function M.names()
  local names = {}
  for _, row in ipairs(M.commands) do
    names[#names + 1] = row.name
    for _, alias in ipairs(row.alias or {}) do names[#names + 1] = alias end
  end
  return names
end

-- The commands that are a read-only view rather than an operation (`local_view = true`).
--
-- The distinction is the whole point of `lua/core/local_views.lua`: a read-only view can be drawn by
-- the client from a snapshot while a run is in flight, and an operation cannot - it changes state,
-- so it keeps queuing behind the turn, which is correct. `/status` is the same class but has had its
-- own one-panel channel for longer (`host.status_snapshot`), so it is not published here.
function M.local_views()
  local names = {}
  for _, row in ipairs(M.commands) do
    if row.local_view then names[#names + 1] = row.name end
  end
  return names
end

-- `/new`: start an empty session, and leave the one being left exactly as it is.
--
-- The promise the window's `/new` makes is the promise here: the *next* turn lands in a new session,
-- and the previous one keeps its messages, its id and its place in the ledger. Nothing is deleted -
-- the ledger is append-only, so a command that removed a transcript would make the record a claim it
-- cannot support - and `memory.finish_session` is deliberately *not* called on the session being
-- left: "finished" is a statement about a conversation, and the CLI does not know this one is over.
-- The reader may come back to it with `wa chat --session <id>`.
--
-- Returns the new id and the sentence to print. The caller owns the REPL: moving its agent to the new
-- session is what makes the promise observable, and that belongs beside the loop it changes.
function M.new_session(opts)
  opts = opts or {}
  local node = opts.node or ""
  local id = memory.start_session(node, "chat", {
    user_id = opts.user or "master", node_id = node, title = "chat",
  })
  -- A new top-level session takes this node's orchestration default (lua/core/orchestration_mode.lua).
  pcall(function() dofile("lua/core/orchestration_mode.lua").apply_default(id, { role = "master", user_id = opts.user or "master" }) end)
  -- ...and this node's dev default (docs/EVOLUTION-PLAN.md section 2), told once as an appended block. The
  -- REPL's front door does the same for a session it opens; /new is the third way a session starts.
  pcall(function() dofile("lua/core/dev_mode.lua").enter(id, { role = "master", user_id = opts.user or "master" }) end)
  return id, M.started_notice(id, opts.previous)
end

-- Says which session the REPL moved to, and where the one it left still is. Both ids are printed in
-- full and both instructions are the CLI's own: a window prints a pointer to its engine view here,
-- and this prints a pointer to the two commands that resume a thread (`wa sessions`, `wa chat
-- --session <id>`), because a reader of one cannot use the other's.
function M.started_notice(id, previous)
  local message = string.format("  new session %s - the next turn lands in an empty session.", id)
  if previous and previous ~= "" then
    message = message .. string.format(
      "\n  the session you left (%s) is unchanged and still listed by `wa sessions`:" ..
      "\n  resume it with `wa --resume %s`", previous, previous)
  end
  return message
end

return M
