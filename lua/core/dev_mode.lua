-- Dev mode: this node is evolving its own harness (docs/EVOLUTION-PLAN.md, sections 2 and 3).
--
-- ONE SWITCH, THREE ANSWERS THAT MUST NEVER DISAGREE: what THIS session is, what this node's future
-- sessions are (the NODE DEFAULT, written into ~/.wasm-agent/env so the host loads it at its next
-- start), and what the model is told. `/options` draws them (lua/core/options_cli.lua), `wa status` and
-- `wa --build-info` print the provenance line, and this file owns all three. The Rust half of the
-- `--build-info` line (rust/wa-host/src/build_info.rs) reads the same three keys with the same words,
-- because that command answers before the interpreter exists: one record, two readers, and the env file's
-- own name is already spelled in two places for the same reason (lua/core/paths.lua says why).
--
-- DEV IS AN ENVELOPE, NOT A PERMISSION. It appends a block to the session's context and grants nothing:
-- the build lock, a child's `build` grant and every landing still go through section 1's law, where each
-- restriction is a default the layer above may lift, one step, never sideways, and a grant is a fact in
-- the receipt. A child of a dev session is dev and is told the same thing; a child never writes the node
-- default, because that is the operator's act on THIS node.
--
-- APPEND, NEVER REBUILD. A flip writes ONE durable user-role row in the session's own transcript, in the
-- shape lua/core/prompt_cache.lua already uses for policy changes (`[session update] ...`, phase
-- `session_update`), so the frozen prompt prefix the provider caches is untouched, nothing is rewritten,
-- no process restarts, and the note survives a restart as an ordinary row. Flipping on twice appends
-- nothing the second time; flipping off appends a two-line note.
local json = dofile("lua/vendor/json.lua")
local memory = dofile("lua/core/memory.lua")

local M = {}

-- THE NODE DEFAULT, in ~/.wasm-agent/env: three keys, one record, so a reader can say WHO and WHEN and
-- not only WHAT. A value with no author is exactly the thing an experiment leaves behind.
M.VALUE_KEY = "WASM_AGENT_OPTIONS_DEV"
M.AUTHOR_KEY = "WASM_AGENT_OPTIONS_DEV_SET_BY"
M.AT_KEY = "WASM_AGENT_OPTIONS_DEV_AT"

-- The session's own value ("options.dev:<id>") and what it has already been TOLD ("options.dev.noted:<id>"),
-- both in the ledger's meta table so they survive a restart, like every other per-session setting.
M.SESSION_KEY = "options.dev:"
M.NOTED_KEY = "options.dev.noted:"

-- The prefix every node-state row this file writes carries: `orchestration_mode.is_task` and the run path
-- already read this shape as node state rather than as a task the reader asked for.
M.NOTE_PREFIX = "[session update]"

-- The words a provenance may use. `/options` shows them, `wa status` prints them, and the block and the
-- notes repeat them, so the three surfaces cannot describe one value in three vocabularies.
M.SOURCES = { "session", "node default", "env", "default" }

local function getenv(name, opts)
  if type(opts.getenv) == "function" then return opts.getenv(name) end
  if type(host) == "table" and type(host.getenv) == "function" then return host.getenv(name) end
  return nil
end

local function read_file(path)
  if type(host) ~= "table" or type(host.read_file) ~= "function" then return nil end
  local ok, text = pcall(host.read_file, path)
  if ok and type(text) == "string" then return text end
  return nil
end

-- The file the host loads at start, KEY=VALUE per line. `opts.config_file` is a row's seam: the gate's home
-- is shared by every row in a run, so a row points this at a scratch file instead of the node's.
function M.config_file(opts)
  opts = opts or {}
  if type(opts.config_file) == "string" and opts.config_file ~= "" then return opts.config_file end
  local ok, paths = pcall(dofile, "lua/core/paths.lua")
  if ok and type(paths) == "table" and type(paths.config_file) == "function" then
    local answered, file = pcall(paths.config_file)
    if answered and type(file) == "string" then return file end
  end
  return nil
end

-- The whole file as a table of KEY -> value (the last line for a key wins, as the host's loader does).
-- A file that is not there is an empty table, never an error: a node with no env file has no default.
function M.file_values(opts)
  opts = opts or {}
  local values = {}
  local text = opts.text
  if type(text) ~= "string" then
    local file = M.config_file(opts)
    text = file and read_file(file) or nil
  end
  for line in tostring(text or ""):gmatch("[^\n]+") do
    local trimmed = line:gsub("^%s+", "")
    if trimmed ~= "" and trimmed:sub(1, 1) ~= "#" then
      local key, value = trimmed:match("^([%w_]+)%s*=%s*(.-)%s*$")
      if key then values[key] = (value or ""):gsub("^[\"']", ""):gsub("[\"']$", "") end
    end
  end
  return values
end

-- `on` or `off`, and nil for anything else: a word this file does not understand is not silently "off",
-- it is not known, and the readers say so.
function M.word(value)
  local low = tostring(value or ""):lower():gsub("%s+", "")
  if low == "on" or low == "1" or low == "true" or low == "yes" then return "on" end
  if low == "off" or low == "0" or low == "false" or low == "no" then return "off" end
  return nil
end

-- The clock, in the one shape both readers print: minutes place a flip, and neither reader has to format
-- an epoch in its own language (the Rust side prints this text, not a number).
function M.stamp(at)
  return os.date("%Y-%m-%dT%H:%M", math.floor(tonumber(at) or host.now()))
end

-- WHAT THIS NODE'S FUTURE SESSIONS ARE. The process environment wins over the file, exactly as the host's
-- own loader does (`load_env_file` never overwrites the real environment), so a value that comes from the
-- file IS the node default and one that differs from it is the environment.
function M.node_default(opts)
  opts = opts or {}
  local values = M.file_values(opts)
  local file_word = M.word(values[M.VALUE_KEY])
  local env_raw = getenv(M.VALUE_KEY, opts)
  local env_word = M.word(env_raw)
  if env_word and file_word ~= env_word then
    return { value = env_word, source = "env", set_by = "", at = "",
      from_env = tostring(env_raw or ""), file = M.config_file(opts) }
  end
  if file_word then
    return { value = file_word, source = "node default", set_by = tostring(values[M.AUTHOR_KEY] or ""),
      at = tostring(values[M.AT_KEY] or ""), file = M.config_file(opts) }
  end
  return { value = "off", source = "default", set_by = "", at = "", file = M.config_file(opts) }
end

-- The session's own record, or nil when it has none. A corrupt record is nil as well - a switch that
-- cannot be read is not a switch that is off - and the caller falls back to the node default.
function M.session_record(session_id, opts)
  if type(session_id) ~= "string" or session_id == "" then return nil end
  local raw_value = memory.meta_get(M.SESSION_KEY .. session_id)
  if type(raw_value) ~= "string" or raw_value == "" then return nil end
  local ok, value = pcall(json.decode, raw_value)
  if not ok or type(value) ~= "table" then return nil end
  local word = M.word(value.value)
  if not word then return nil end
  return { value = word, source = tostring(value.source or "session"),
    set_by = tostring(value.set_by or ""), at = tostring(value.at or ""),
    revision = tonumber(value.revision) or 0, session = session_id }
end

-- WHAT THIS SESSION IS, and where the answer came from: its own record first, then the node default.
function M.resolve(session_id, opts)
  opts = opts or {}
  local own = M.session_record(session_id, opts)
  if own then return own end
  local node = M.node_default(opts)
  return { value = node.value, source = node.source, set_by = node.set_by, at = node.at,
    revision = 0, session = type(session_id) == "string" and session_id or "", node = node }
end

-- The provenance in words, after the value. ONE spelling for the balloon, `wa status`, the block and the
-- notes: `node default, set by session <id> at <time>` is the sentence the operator asked for, and a value
-- nobody signed says only what it is.
function M.describe(state)
  state = state or {}
  local source = tostring(state.source or "default")
  if source == "session" then
    return tostring(state.at or "") ~= "" and ("session, flipped at " .. tostring(state.at)) or "session"
  end
  if source == "parent" then
    return "session, inherited from the parent"
      .. (tostring(state.set_by or "") ~= "" and (" session " .. tostring(state.set_by)) or "")
  end
  if source == "node default" then
    if tostring(state.set_by or "") ~= "" then
      return "node default, set by session " .. tostring(state.set_by)
        .. (tostring(state.at or "") ~= "" and (" at " .. tostring(state.at)) or "")
    end
    return "node default"
  end
  if source == "env" then return "env" end
  return "default"
end

-- The one line `wa status` and `wa --build-info` print, e.g.
-- `on (node default, set by session d7026e19 at 2025-12-12T10:52)`. The VALUE FIRST, so a reader who reads
-- only the first word already knows whether this node is in dev mode.
function M.line(state)
  state = state or M.node_default()
  return tostring(state.value or "off") .. " (" .. M.describe(state) .. ")"
end

-- `wa status`'s line: the NODE's fact, because that is the one a session started here inherits.
function M.status_line(opts)
  return M.line(M.node_default(opts or {}))
end

-- WRITE THE NODE DEFAULT, with its author and its time. The three lines are rewritten in place (a key that
-- is already there keeps its position, so the file's diff is one line per key), nothing else in the file is
-- touched, and a write that cannot land answers why instead of pretending.
function M.write_node_default(word, session_id, opts)
  opts = opts or {}
  local file = M.config_file(opts)
  if not file then return nil, "options_no_config_file" end
  local writer = opts.writer
  local text = opts.text
  if type(text) ~= "string" then text = read_file(file) or "" end
  local at = M.stamp(opts.at)
  local wanted = { [M.VALUE_KEY] = tostring(word), [M.AUTHOR_KEY] = tostring(session_id or ""), [M.AT_KEY] = at }
  local seen, lines = {}, {}
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    local key = line:match("^%s*([%w_]+)%s*=")
    if key and wanted[key] ~= nil then
      if not seen[key] then lines[#lines + 1] = key .. "=" .. wanted[key]; seen[key] = true end
      -- a second line for the same key is dropped: the record is one line per key
    elseif not (line == "" and #lines == 0 and text == "") then
      lines[#lines + 1] = line
    end
  end
  while #lines > 0 and lines[#lines] == "" do table.remove(lines) end
  for _, key in ipairs({ M.VALUE_KEY, M.AUTHOR_KEY, M.AT_KEY }) do
    if not seen[key] then lines[#lines + 1] = key .. "=" .. wanted[key] end
  end
  local written = table.concat(lines, "\n") .. "\n"
  local ok, problem
  if type(writer) == "function" then
    ok, problem = writer(file, written)
  elseif type(host) == "table" and type(host.write_file) == "function" then
    ok, problem = pcall(host.write_file, file, written)
  else
    ok, problem = false, "options_no_writer"
  end
  if ok == false or ok == nil then return nil, "options_cannot_write: " .. file .. ": " .. tostring(problem) end
  return { file = file, value = tostring(word), set_by = tostring(session_id or ""), at = at, text = written }
end

-- The block a dev session is told, and the two-line note that turns it off. SHORT ON PURPOSE: it points at
-- `wa factory --help` instead of restating the verb surface, and it says the one thing a worker gets wrong
-- on this node - proving its own branch.
function M.block(state)
  return table.concat({
    "\n\n" .. M.NOTE_PREFIX .. " Automated node state, not a message from the reader and not a new task.",
    "Dev mode is ON for this session (" .. M.describe(state) .. "): this node is evolving its own harness, "
      .. "and the checkout you are in is the repo that builds `wa`.",
    "Land work through `wa factory land <branch>`; `wa factory --help` is the whole surface.",
    "Do not prove your own branch with the full suite - hand off when the work is committed and pushed.",
  }, "\n")
end

function M.off_note(state)
  return table.concat({
    "\n\n" .. M.NOTE_PREFIX .. " Automated node state: dev mode is OFF for this session (" .. M.describe(state)
      .. "), and this node's default was written back to off.",
    "Work here is ordinary work again: prove it the usual way, and `wa factory --help` still names the door.",
  }, "\n")
end

-- Append one node-state row to a session's transcript. This is the whole of "the context gains a block":
-- a durable row at the end, never a rebuild of anything the provider already has.
function M.append_note(session_id, text)
  if type(session_id) ~= "string" or session_id == "" then return false, "no_session" end
  if not memory.session(session_id) then return false, "unknown_session" end
  local ok = pcall(memory.append_turn, session_id, { id = host.uuid(), role = "user", content = text,
    debug = false, phase = "session_update" })
  if not ok then return false, "append_failed" end
  return true, text
end

-- THE TOLD MARKER: what this session was last told, so a flip appends once and only when the answer moved.
function M.noted(session_id)
  if type(session_id) ~= "string" or session_id == "" then return nil end
  return M.word(memory.meta_get(M.NOTED_KEY .. session_id))
end

local function remember(session_id, state)
  local record = { value = state.value, source = state.source, set_by = state.set_by or "",
    at = state.at or "", revision = state.revision or 0 }
  memory.meta_set(M.SESSION_KEY .. session_id, json.encode(record))
  return record
end

-- TELL THIS SESSION, IF IT HAS NOT BEEN TOLD THIS. The block when dev is on, the two-line note when it was
-- on and is now off; nothing when the answer is the one it already has. Returns whether a row was written.
function M.explain(session_id, state)
  state = state or M.resolve(session_id)
  local was = M.noted(session_id)
  if state.value == "on" then
    if was == "on" then return false end
    local ok = M.append_note(session_id, M.block(state))
    if not ok then return false end
    memory.meta_set(M.NOTED_KEY .. session_id, "on")
    return true
  end
  if was == "on" then
    local ok = M.append_note(session_id, M.off_note(state))
    memory.meta_set(M.NOTED_KEY .. session_id, "off")
    return ok and true or false
  end
  -- Never told anything, and nothing to tell: the marker records that this session is not dev, and NO row
  -- was written - so a caller that says "appended" is saying a thing that happened.
  memory.meta_set(M.NOTED_KEY .. session_id, "off")
  return false
end

-- THIS PROCESS IS NOW IN THAT SESSION (wa chat, /new, a resume). A session with no record of its own takes
-- the node default as its record - so a session started before a flip keeps what it started with, and one
-- started after inherits it - and is told, once.
function M.enter(session_id, opts)
  opts = opts or {}
  if type(session_id) ~= "string" or session_id == "" then return nil, "no_session" end
  local state = M.session_record(session_id, opts)
  if not state then
    local node = M.node_default(opts)
    state = { value = node.value, source = node.source, set_by = node.set_by, at = node.at, revision = 1,
      session = session_id }
    remember(session_id, state)
  end
  local told = opts.tell ~= false and M.explain(session_id, state) or false
  state.told = told
  return state
end

-- A CHILD OF A DEV SESSION IS DEV (section 3), and is told the same block. One step down only: the child's
-- record says where it came from, and nothing here writes the node default.
function M.child(session_id, parent_session_id, opts)
  opts = opts or {}
  if type(session_id) ~= "string" or session_id == "" then return nil, "no_session" end
  local parent = M.resolve(parent_session_id, opts)
  if parent.value ~= "on" then
    -- A child of a non-dev parent is off, and is told nothing: silence is the ordinary case.
    local off = { value = "off", source = "default", set_by = "", at = M.stamp(opts.at), revision = 1,
      session = session_id }
    remember(session_id, off)
    return off
  end
  local state = { value = "on", source = "parent", set_by = tostring(parent_session_id or ""),
    at = M.stamp(opts.at), revision = 1, session = session_id }
  remember(session_id, state)
  state.told = M.explain(session_id, state)
  return state
end

-- THE FLIP. `/options dev on|off`: this session at once, the node default for the sessions this node starts
-- after this one, and one appended row saying which. A child or a peer's call flips nothing here: the default
-- is the operator's act on THIS node (section 1's law, one step, never sideways).
function M.set(session_id, want, opts)
  opts = opts or {}
  local word = M.word(want)
  if not word then return { error = "options_value_unknown: " .. tostring(want) } end
  if opts.subagent or opts.remote then return { error = "options_operator_only" } end
  if type(session_id) ~= "string" or session_id == "" then return { error = "options_no_session" } end
  local previous = M.resolve(session_id, opts)
  local at = opts.at or host.now()
  local stamp = M.stamp(at)
  local written, problem
  if opts.node ~= false then
    written, problem = M.write_node_default(word, session_id, { config_file = opts.config_file,
      writer = opts.writer, text = opts.text, getenv = opts.getenv, at = at })
    if not written then return { error = problem, effect = "none" } end
  end
  local state = { value = word, source = "session", set_by = session_id, at = stamp,
    revision = (tonumber(previous.revision) or 0) + 1, session = session_id }
  remember(session_id, state)
  state.told = M.explain(session_id, state)
  return { ok = true, value = word, previous = previous.value, state = state,
    node = M.node_default({ config_file = opts.config_file, getenv = opts.getenv }),
    written = written, appended = state.told == true }
end

return M
