-- `/options`, the `dev` switch, and the dev envelope (docs/EVOLUTION-PLAN.md sections 2 and 3).
--
-- WHAT THIS PROVES, in the operator's own list:
--
--   * the balloon opens and lists every switch with its value and WHERE the value came from;
--   * a flip writes the NODE DEFAULT into the node's env file, and a session started afterwards reads it
--     as inherited;
--   * the block is APPENDED once - a second flip appends nothing - and flipping off appends the two-line
--     dev-off note, while the rows already in the transcript are untouched (nothing is rebuilt);
--   * the provenance line names the session and the time that set the value, in the words `wa status` and
--     `wa --build-info` print;
--   * NO REBUILD AND NO RESTART: a flip runs no command at all (a stubbed host.exec fails the row), the
--     frozen prompt-cache record is byte-identical afterwards, and no session was created;
--   * a child of a dev session is dev and is told the same block, and a child or a peer's call cannot write
--     the node default (section 1's law: one step down, never sideways).
--
-- Hermetic: the env file is a scratch file this row owns (`opts.config_file`), the clock and the environment
-- are seams, and the ledger is the row's own `--db`. It never reads the operator's ~/.wasm-agent/env and
-- never writes one.
local json = dofile("lua/vendor/json.lua")
local why_home = dofile("scripts/lib/scratch-home.lua").guard("test-options-dev")
if why_home then print("REFUSED test-options-dev: " .. why_home); os.exit(2) end

local memory = dofile("lua/core/memory.lua"); memory.setup()
local dev = dofile("lua/core/dev_mode.lua")
local cli = dofile("lua/core/options_cli.lua")
local commands = dofile("lua/core/commands.lua")
local local_views = dofile("lua/core/local_views.lua")
local status = dofile("lua/core/status.lua")
local prompt_cache = dofile("lua/core/prompt_cache.lua")

local checks, failed = 0, 0
local function check(condition, label)
  checks = checks + 1
  if not condition then failed = failed + 1; print("FAIL " .. label) end
end
local function has(text, needle) return type(text) == "string" and text:find(needle, 1, true) ~= nil end

-- THE NODE'S ENV FILE, as a scratch file this row owns: the gate's home is shared by every row in a run,
-- so nothing here points at the node's own ~/.wasm-agent/env. A line that is not ours must survive every
-- write, which is the other half of "the flip writes the default and nothing else".
local file = host.paths().home .. "/options-dev-env"
host.write_file(file, "WASM_AGENT_LLM_API_KEY=fixture-preserved\n")
local opts = { config_file = file, getenv = function() return nil end }
local function file_text() return tostring(host.read_file(file) or "") end

local function session(objective)
  return memory.start_session("", objective or "chat", { user_id = "master" })
end
local function notes(id)
  local rows = memory.session_messages(id, { all = true }) or {}
  local list = {}
  for _, row in ipairs(rows) do if row.phase == "session_update" then list[#list + 1] = row end end
  return list
end
local function rows_of(id) return memory.session_messages(id, { all = true }) or {} end

-- ---- the registry and the balloon ---------------------------------------------------------
local row = commands.row("/options")
check(row ~= nil, "the slash registry promises /options")
check(commands.effect("/options") == "after_turn", "/options waits for the turn: it writes state and appends a row")
check(type(row.why) == "string" and row.why ~= "", "its row says WHY the effect waits")
check(has(commands.help(), "/options dev on|off"), "the help lists the usage")
local published = false
for _, name in ipairs(local_views.names()) do if name == "/options" then published = true end end
check(published, "the page is published, so a run in flight can draw it")
check(cli.SWITCHES[1] ~= nil and cli.SWITCHES[1].name == "dev", "dev is the first switch")

local first = session()
local ctx = { role = "master", user_id = "master", session_id = first, config_file = file, getenv = opts.getenv }
local views = cli.views(ctx)
local root = views[1]
check(root.title == "Options", "the balloon has its title")
check(#root.options == #cli.SWITCHES, "one row per switch (" .. #root.options .. ")")
local dev_row = root.options[1]
check(dev_row ~= nil and has(dev_row.label, "dev:"), "the first row is the dev switch: " .. tostring(dev_row and dev_row.label))
check(has(dev_row.hint, "default"), "and it says where the value came from: " .. tostring(dev_row.hint))
check(dev_row.run == "/options dev on", "its row queues the flip the reader wants: " .. tostring(dev_row.run))
local printed = {}
cli.run("", { print = function(text) printed[#printed + 1] = text end, ctx = ctx })
check(has(table.concat(printed, "\n"), "Options"), "a pipe gets the same page as text")

-- ---- a flip writes the node default, and a later session inherits it ----------------------
local said = {}
local function sink(text) said[#said + 1] = tostring(text) end
local before = file_text()
local flipped = cli.run("dev on", { print = sink, ctx = ctx })
check(flipped.ok == true, "dev on is accepted: " .. tostring(flipped.error))
local after = file_text()
check(has(after, "WASM_AGENT_OPTIONS_DEV=on"), "the node default is written into the env file: " .. after)
check(has(after, "WASM_AGENT_OPTIONS_DEV_SET_BY=" .. first), "with the session that set it")
check(has(after, "WASM_AGENT_OPTIONS_DEV_AT="), "and the time")
check(has(after, "WASM_AGENT_LLM_API_KEY=fixture-preserved"), "and nothing else in the file moved")
check(has(table.concat(said, "\n"), "node default written to " .. file), "it says where the default went: " .. table.concat(said, "\n"))
check(dev.word(dev.file_values(opts)[dev.VALUE_KEY]) == "on", "the reader sees the file's own value")

local later = session()
local inherited = dev.enter(later, opts)
check(inherited.value == "on" and inherited.source == "node default",
  "a session started afterwards inherits it: " .. json.encode(inherited))
check(has(dev.describe(inherited), "node default, set by session " .. first),
  "and the words name the session that set it: " .. dev.describe(inherited))
check(#notes(later) == 1 and has(notes(later)[1].content, "wa factory land"),
  "and that session is told the block too")

-- ---- the block is appended ONCE, and flipping off appends the two-line note -----------------
check(#notes(first) == 1, "the flip appended one row: " .. #notes(first))
local block_text = notes(first)[1].content
check(has(block_text, dev.NOTE_PREFIX), "it is node state, and says so")
check(has(block_text, "this node is evolving its own harness"), "it says what this node is: " .. block_text)
check(has(block_text, "wa factory land <branch>"), "it names the one way onto main")
check(has(block_text, "wa factory --help"), "and points at the help instead of restating it")
check(has(block_text, "Do not prove your own branch with the full suite"), "and says what a worker must not do")
check(has(block_text, "hand off when the work is committed and pushed"), "and what it hands off instead")
-- A note starts with its own paragraph break (prompt_cache.NOTE_BREAK, 15/12: a merged user message must not
-- splice two rows into one run of text); the size contract is about the note's CONTENT lines.
local function body_of(text) return (tostring(text):gsub("^%s+", "")) end
check(block_text:match("^\n\n%[session update%]") ~= nil, "it starts its own paragraph")
check(#body_of(block_text):gsub("[^\n]+", "") == 3, "short on purpose: four lines (" .. #body_of(block_text):gsub("[^\n]+", "") + 1 .. ")")
local snapshot = rows_of(first)
cli.run("dev on", { print = sink, ctx = ctx })
check(#notes(first) == 1, "flipping on again appends nothing: " .. #notes(first))
local unchanged = true
for _, row_before in ipairs(snapshot) do
  local found = false
  for _, row_after in ipairs(rows_of(first)) do
    if row_after.id == row_before.id and row_after.content ~= row_before.content then found = true end
  end
  if found then unchanged = false end
end
check(unchanged, "and the rows already in the transcript are untouched: nothing is rebuilt")
local off = cli.run("dev off", { print = sink, ctx = ctx })
check(off.ok == true, "dev off is accepted")
check(#notes(first) == 2, "the flip off appended exactly one more row: " .. #notes(first))
local off_text = notes(first)[2].content
check(has(off_text, "dev mode is OFF"), "it says the switch is off: " .. off_text)
check(#body_of(off_text):gsub("[^\n]+", "") == 1, "in exactly two lines")
check(has(file_text(), "WASM_AGENT_OPTIONS_DEV=off"), "and the node default is written back: " .. file_text())
check(has(table.concat(said, "\n"), "prompt prefix is unchanged"), "the sentence says the prefix is unchanged")
local offstate = dev.resolve(first, opts)
check(offstate.value == "off" and offstate.source == "session", "this session is off now (session): " .. json.encode(offstate))

-- A FLIP THAT HAS NOTHING TO SAY SAYS NOTHING: a session that was never dev is flipped off, no row is
-- written, and the sentence does not claim one - "appended" is a fact or it is not said.
local quiet = session()
local quiet_said = {}
local quiet_ctx = { role = "master", user_id = "master", session_id = quiet, config_file = file, getenv = opts.getenv }
cli.run("dev off", { print = function(text) quiet_said[#quiet_said + 1] = tostring(text) end, ctx = quiet_ctx })
check(#notes(quiet) == 0, "a session that was never dev gets no row when it is flipped off: " .. #notes(quiet))
check(has(table.concat(quiet_said, "\n"), "nothing appended"),
  "and the sentence does not claim one: " .. table.concat(quiet_said, "\n"))

-- ---- the provenance line names the setting session and the time ---------------------------
cli.run("dev on", { print = sink, ctx = ctx })
local node_now = dev.node_default(opts)
local line = dev.line(node_now)
-- The id is matched LITERALLY: a session id has dashes, and `-` in a Lua pattern is a quantifier, so an
-- unescaped id would make this row fail on a line it printed itself.
local id_pattern = (first:gsub("(%W)", "%%%1"))
check(line:find("^on %(node default, set by session " .. id_pattern .. " at %d%d%d%d%-%d%d%-%d%dT%d%d:%d%d%)") ~= nil,
  "the provenance line names the session and the time: " .. line)
check(has(dev.status_line(opts), "node default, set by session " .. first),
  "wa status's own line is the same sentence: " .. dev.status_line(opts))
-- `wa status` prints it, always: a node cannot be left in dev mode without the page saying so.
local status_lines = status.lines()
local dev_status = nil
for _, row_line in ipairs(status_lines) do if tostring(row_line):find("^dev%s") then dev_status = tostring(row_line) end end
check(dev_status ~= nil, "wa status carries a dev line: " .. table.concat(status_lines, " | "))
if dev_status then
  check(dev_status:find("%s[onf][nf]+%s*%(") ~= nil, "and it starts with the value: " .. dev_status)
end
-- The balloon's own hint is the same vocabulary, so the page that changed it shows what it changed.
local after_views = cli.views(ctx)
check(has(after_views[1].options[1].hint, "session"), "the balloon names the session as the source: " .. tostring(after_views[1].options[1].hint))
check(after_views[1].options[1].run == "/options dev off", "and its row now flips it off")

-- ---- nothing is rebuilt and no restart happens ---------------------------------------------
local second = session()
local second_opts = { config_file = host.paths().home .. "/options-dev-env-2",
  getenv = function() return nil end }
local cache_key = prompt_cache.key({ session_id = second, user_id = "master", role = "master" })
memory.meta_set(cache_key, json.encode({ v = 1, at = 1, system = "frozen system text",
  system_sha256 = "x", tools = "[]", tools_sha256 = "y", state = "z", parts = {}, orchestration = false }))
local frozen_before = memory.meta_get(cache_key)
local sessions_before = memory.stats().sessions
local real_exec = host.exec
host.exec = function() error("a flip ran a command: a build or a restart has no business in a switch") end
local quiet
local ran = pcall(function()
  quiet = dev.set(second, "on", { config_file = second_opts.config_file, getenv = second_opts.getenv })
end)
host.exec = real_exec
check(ran and quiet and quiet.ok == true, "a flip runs no command at all (host.exec was stubbed to fail)")
check(memory.meta_get(cache_key) == frozen_before,
  "the frozen prompt-cache record is byte-identical: the prefix survived the switch")
check(memory.stats().sessions == sessions_before, "and no session was created: nothing restarted")
check(#notes(second) == 1, "the second session got one appended row, and no rebuild")

-- ---- a child of a dev session is dev, and a child cannot write the node default -------------
local child_id = memory.start_session("", "subagent", { user_id = "master", parent_session_id = first })
local parent_file = file_text()
local child_state = dev.child(child_id, first, opts)
check(child_state.value == "on" and child_state.source == "parent",
  "a child of a dev session is dev: " .. json.encode(child_state))
check(has(dev.describe(child_state), "session, inherited from the parent"),
  "and its provenance says where it came from: " .. dev.describe(child_state))
check(#notes(child_id) == 1 and has(notes(child_id)[1].content, "wa factory land"),
  "the child is told the same block")
check(file_text() == parent_file, "the child wrote no node default")
local child_two = memory.start_session("", "subagent", { user_id = "master", parent_session_id = first })
dev.child(child_two, first, opts)
check(#notes(child_two) == 1, "and it is told once, not once per attempt")
local plain_parent = session()
local plain_child = memory.start_session("", "subagent", { user_id = "master", parent_session_id = plain_parent })
local plain_state = dev.child(plain_child, plain_parent, { config_file = host.paths().home .. "/options-dev-env-3",
  getenv = function() return nil end })
check(plain_state.value == "off" and #notes(plain_child) == 0,
  "a child of a session that is not dev is off, and is told nothing")

-- ---- a child and a peer's call flip nothing -------------------------------------------------
check(dev.set(first, "on", { subagent = {} }).error == "options_operator_only", "a child cannot flip it")
check(dev.set(first, "on", { remote = true }).error == "options_operator_only", "a peer's call cannot flip it")
check(dev.set(first, "sideways").error ~= nil, "an unknown value is refused by name")
check(dev.set(first, "off").error == nil, "...and the operator still can")

-- ---- the environment is the third place a value can come from -------------------------------
local env_file = "WASM_AGENT_OPTIONS_DEV=on\n"
local from_env = dev.node_default({ text = env_file, config_file = file,
  getenv = function(name) if name == dev.VALUE_KEY then return "off" end return nil end })
check(from_env.value == "off" and from_env.source == "env", "a value that differs from the file is the env: " .. json.encode(from_env))
check(dev.describe(from_env) == "env", "and it says env, in the one vocabulary: " .. dev.describe(from_env))
local agreeing = dev.node_default({ text = env_file, config_file = file,
  getenv = function(name) if name == dev.VALUE_KEY then return "on" end return nil end })
check(agreeing.source == "node default", "a value that agrees with the file is the node default")

print("options dev ok (" .. (checks - failed) .. " checks, " .. failed .. " failed)")
if failed > 0 then os.exit(1) end
