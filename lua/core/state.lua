-- Per-node state.
--
-- State belongs to a *node*, not to a machine: two nodes on one box (a host and
-- a test peer, or a future multi-tenant install) must not share their provider
-- selection or their spells. Everything is keyed by node_id under
-- ~/.wasm-agent/nodes/<node_id>/, with the legacy flat files as a read
-- fallback so existing selections survive the move.
local json = dofile("lua/vendor/json.lua")
-- A setting is read and written while runs, lanes and the window all touch the one ledger, so this
-- store takes the node's contention policy too (`lua/core/sqlite_busy.lua`).
local sqlite_busy = dofile("lua/core/sqlite_busy.lua")
local M = {}

local function base()
  return dofile("lua/core/paths.lua").config()
end

local function node_id()
  local ok, raw = pcall(host.node_identity)
  if not ok or not raw then return nil end
  local identity = json.decode(raw)
  return identity and identity.node_id or nil
end

function M.dir()
  local id = node_id()
  if id then return base() .. "/nodes/" .. id end
  return base()
end

function M.path(name)
  return M.dir() .. "/" .. name
end

local function clean(text)
  if not text or text == "" then return nil end
  local value = text:gsub("^%s+", ""):gsub("%s+$", "")
  if value == "" then return nil end
  return value
end

local function legacy_read(name)
  for _, dir in ipairs({ M.dir(), base() }) do
    if host.read_file then
      local value = clean(host.read_file(dir .. "/" .. name))
      if value then return value end
    end
  end
  return nil
end

local function selection_key(name)
  return name == 'provider' or name:match('^model%.') or name:match('^reasoning%.')
end

local function sql_once(verb, statement, params)
  local result = host[verb](statement, json.encode(params or {}))
  if type(result) == 'string' then result = json.decode(result) end
  if type(result) ~= 'table' or result.error then error('selection_store: ' .. tostring(result and result.error)) end
  return result
end

-- One statement, retried while the reason is a lock. A refused statement applied nothing, so
-- repeating THIS statement is safe - the surrounding transaction in `M.mutate` is never repeated.
local function sql(verb, statement, params)
  return sqlite_busy.retry(verb == 'sql_exec' and 'selection write' or 'selection read', function()
    return sql_once(verb, statement, params)
  end)
end

local frozen, writing, ready
-- THE SCOPE IS THE INTERPRETER'S, NOT THIS TABLE'S. `dofile` hands every caller its own copy of this
-- module (provider.lua has one, the /model picker another), so a scope kept in a local was invisible to
-- the copy that did the write: a mid-run `/reasoning` changed the node default and not the session it
-- was typed in (scripts/test-reasoning-midrun-pty.mjs). One table on _G is the one place they share.
local shared = rawget(_G, '__wa_selection')
if type(shared) ~= 'table' then
  shared = { scope = nil, pending = {} }
  rawset(_G, '__wa_selection', shared)
end

local function setup()
  if ready then return end
  sql('sql_exec', 'CREATE TABLE IF NOT EXISTS node_selection(node TEXT PRIMARY KEY,revision INTEGER NOT NULL,selections TEXT NOT NULL)')
  ready = true
end

-- A SESSION OWNS ITS SELECTION (Victor 06/12). The node row used to be the only answer, so `/provider`
-- or `/model` typed in one session changed every session on the node - opening a second session on
-- another provider moved the first one too. The node row is now only the DEFAULT a new session starts
-- from; a session that has run, or has chosen, reads its own row and nothing else. The table is in
-- schema.sql; this is for a ledger that predates it, and it runs only on a path that writes anyway.
local session_table
local function ensure_session_table()
  if session_table then return end
  sql('sql_exec', "CREATE TABLE IF NOT EXISTS session_selection(session TEXT PRIMARY KEY,selections TEXT NOT NULL,origin TEXT NOT NULL DEFAULT '')")
  session_table = true
end

local function copy(values)
  local out = {}
  for key, value in pairs(values or {}) do out[key] = value end
  return out
end

local function decode_values(text)
  local ok, values = pcall(json.decode, text or '')
  if ok and type(values) == 'table' then return values end
  return {}
end

-- The session's stored row, or nil. A ledger with no such table yet has no rows: that is an answer,
-- not an error, and reading must never be the thing that creates the table (a read holds no write lock).
local function stored_values(session)
  local ok, rows = pcall(sql, 'sql_query', 'SELECT selections FROM session_selection WHERE session=?', {session})
  if not ok then
    if tostring(rows):find('no such table', 1, true) then return nil end
    error(rows, 0)
  end
  if rows[1] then return decode_values(rows[1].selections) end
  return nil
end

-- What the session reads: its row, else what it adopted in this process and has not written yet.
local function session_values(session)
  return stored_values(session) or shared.pending[session]
end

-- Which session the selection is read and written for. nil is "no session named": the node default.
-- Returns the scope it replaced, so a caller restores exactly what it found.
function M.scope() return shared.scope end
function M.set_scope(session)
  local before = shared.scope
  if session == '' then session = nil end
  shared.scope = session
  return before
end

function M.snapshot()
  -- Capability-free fixtures retain the old file contract. A present but broken
  -- database is an error, never a silent fallback to another settings authority.
  if not host.sql_query then return {revision=0, values={}, node_values={}} end
  setup()
  local rows = sql('sql_query', 'SELECT revision,selections FROM node_selection WHERE node=?', {M.dir()})
  local row = rows[1]
  local node_values = row and decode_values(row.selections) or {}
  local scope = shared.scope
  local own = scope and session_values(scope) or nil
  -- `values` is what a reader sees: the session's own selection once it has one, else the node default.
  -- There is no key-by-key fall-through: a session that owns a selection never reads a later default.
  return {revision=row and row.revision or 0, values=own or node_values, node_values=node_values, own=own, scope=scope}
end

-- Give a session its own selection, once: a copy of what it would have read at this moment - its
-- parent's when it is a child and the parent has one, else the node default - with `values` laid over it
-- (a child placed on another route). READ-ONLY: it is called where a run starts, and a run must start
-- while another process holds the write lock (scripts/test-start-instant.lua measures 10 s of it). The
-- copy is held for this process and written by M.persist, when the run ends. It moves no default and no
-- revision, so adopting never looks like a settings change to anyone else. Answers whether it adopted.
function M.adopt(session, opts)
  if not host.sql_query or not session or session == '' then return false end
  setup()
  opts = opts or {}
  if session_values(session) then return false end
  local base = (opts.from and opts.from ~= '') and session_values(opts.from) or nil
  if not base then
    local rows = sql('sql_query', 'SELECT selections FROM node_selection WHERE node=?', {M.dir()})
    base = rows[1] and decode_values(rows[1].selections) or {}
  end
  base = copy(base)
  for key, value in pairs(opts.values or {}) do base[key] = value end
  shared.pending[session] = base
  return true
end

-- Write what M.adopt held. INSERT OR IGNORE: a row another process wrote meanwhile wins, and this
-- session reads that one from now on. A ledger that is busy keeps the copy and says so - the session
-- still reads its own selection in this process, and the next run's end tries again.
function M.persist(session)
  if not host.sql_query or not session or session == '' then return true end
  local values = shared.pending[session]
  if not values then return true end
  local ok, problem = pcall(function()
    ensure_session_table()
    sql('sql_exec', 'INSERT OR IGNORE INTO session_selection(session,selections,origin) VALUES(?,?,?)', {session, json.encode(values), ''})
  end)
  if not ok then return false, tostring(problem) end
  shared.pending[session] = nil
  return true
end

-- Whether this session has a selection of its own (stored, or adopted and not yet written).
function M.owned(session)
  if not host.sql_query or not session or session == '' then return false end
  setup()
  return session_values(session) ~= nil
end

function M.with_snapshot(fn)
  if frozen then return fn() end
  frozen = M.snapshot()
  local ok, result = pcall(fn)
  frozen = nil
  if not ok then error(result) end
  return result
end

function M.revision() return (frozen or M.snapshot()).revision end

function M.read(name)
  if selection_key(name) and host.sql_query then
    local snapshot = frozen or M.snapshot()
    if snapshot.values[name] ~= nil then return clean(snapshot.values[name]) end
  end
  return legacy_read(name)
end

-- Validation and the write share SQLite's writer lock across all interpreters.
-- Optional CAS prevents an old window's model choice applying to a new provider.
--
-- `BEGIN IMMEDIATE` here is where a UI settings write met `database is locked` while a run held the
-- lock for a moment; it now waits (and fails, if it must, as `database_busy: ... (retryable)`) instead
-- of raising SQLite's sentence into a settings panel.
function M.mutate(fn, expected_revision)
  if not host.sql_query then return fn() end
  setup()
  sql('sql_exec', 'BEGIN IMMEDIATE')
  local old = frozen
  local ok, result = pcall(function()
    frozen = M.snapshot()
    if expected_revision ~= nil and tonumber(expected_revision) ~= tonumber(frozen.revision) then
      return {ok=false, error='settings_conflict'}
    end
    writing = true
    return fn()
  end)
  writing = nil
  frozen = old
  if not ok then pcall(sql, 'sql_exec', 'ROLLBACK'); error(result) end
  local committed, problem = pcall(sql, 'sql_exec', 'COMMIT')
  if not committed then pcall(sql, 'sql_exec', 'ROLLBACK'); error(problem) end
  return result
end

function M.write(name, value)
  if selection_key(name) and host.sql_query then
    if not writing then return M.mutate(function() M.write(name, value); return true end) end
    -- A choice made in a session is that session's, and it is also the default the NEXT new session
    -- starts from. The session's row is built from what it was already reading (what it adopted, else
    -- the default as it stood BEFORE this write), so its first choice changes one key and not the rest.
    if frozen.scope then
      if not frozen.own then frozen.own = copy(frozen.node_values) end
      frozen.own[name] = value or ''
      frozen.values = frozen.own
      ensure_session_table()
      sql('sql_exec', 'INSERT INTO session_selection(session,selections,origin) VALUES(?,?,?) ON CONFLICT(session) DO UPDATE SET selections=excluded.selections',
        {frozen.scope, json.encode(frozen.own), ''})
      -- The row now carries everything the held copy did, plus this choice.
      shared.pending[frozen.scope] = nil
    end
    frozen.node_values[name] = value or ''
    -- One revision for the node: every write moves it, so a stale window is still refused by CAS.
    frozen.revision = tonumber(frozen.revision) + 1
    sql('sql_exec', 'INSERT INTO node_selection(node,revision,selections) VALUES(?,?,?) ON CONFLICT(node) DO UPDATE SET revision=excluded.revision,selections=excluded.selections',
      {M.dir(), frozen.revision, json.encode(frozen.node_values)})
    return true
  end
  if host.write_file then return host.write_file(M.path(name), value) end
end

return M
