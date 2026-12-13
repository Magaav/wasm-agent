-- WHEN THE CONNECTOR REGISTRY MOVES (mission connector-token-via-vault, item 3c).
--
-- Measured 13/12 on avell: a token stored or a connector turned on in one process left every other open chat's /mcp
-- page as it was until its one-minute prefetch came round (lua/core/idle_reads.lua, MAX_AGE), and a reader looking at
-- "needs token" right after storing one had no way to tell an old page from a failed store.
--
-- ONE function says that something changed: M.changed(kind, names). It carries NAMES only (connector ids), never a
-- definition, a header, an entry's value or anything a definition holds, so mission console-stream can later publish
-- it on its event stream as it is. M.poll is the cheap watcher the chat's idle tick (cli_restart.CHECK_SECONDS) runs:
-- one read of the registry's revision, and the rows only when that moved.
local json = dofile('lua/vendor/json.lua')
local M = {}

M.KEY = 'mcp.extensions.v1' -- lua/core/mcp.lua M.KEY: the registry row this watches

local function decode(raw) local ok, value = pcall(json.decode, tostring(raw or '')); return ok and value or nil end

-- Per-process state: what the last poll saw, and who listens. Kept on _G so a hot reload keeps the baseline.
local state = rawget(_G, '__wa_mcp_events')
if type(state) ~= 'table' then
  state = { revision = nil, rows = nil, listeners = {}, last = nil }
  rawset(_G, '__wa_mcp_events', state)
end

-- The registry's revision with one small read: 0 before the first connector is written (so the first write is a
-- move), nil only when the store cannot be read.
local function revision()
  local rows = decode(host.sql_query("SELECT json_extract(value,'$.revision') AS revision FROM meta WHERE key=?", json.encode({ M.KEY })))
  if type(rows) ~= 'table' or rows.error then return nil end
  if not rows[1] then return 0 end
  return tonumber(rows[1].revision)
end

-- id -> what a reader of /mcp would see change: the row's own revision, on/off, the last probe and call, the stored
-- token's generation. Never the definition's values.
local function signatures()
  local rows = decode(host.sql_query('SELECT value FROM meta WHERE key=?', json.encode({ M.KEY })))
  local store = type(rows) == 'table' and rows[1] and decode(rows[1].value) or nil
  local out = {}
  for id, row in pairs(type(store) == 'table' and type(store.servers) == 'table' and store.servers or {}) do
    if type(row) == 'table' then
      local probe = type(row.probe) == 'table' and row.probe or {}
      local call = type(row.last_call) == 'table' and row.last_call or {}
      local token = type(row.vault_token) == 'table' and row.vault_token or {}
      out[tostring(id)] = table.concat({ tostring(row.revision), tostring(row.enabled), tostring(row.probe_at), tostring(probe.ok),
        tostring(probe.error), tostring(call.at), tostring(call.error), tostring(token.generation) }, '|')
    end
  end
  return out
end

-- THE ONE EVENT. kind is a word ('registry'); names are connector ids. Anything else in `names` is dropped.
function M.changed(kind, names)
  local clean = {}
  for _, name in ipairs(type(names) == 'table' and names or {}) do
    if type(name) == 'string' and name:match('^[%w._-]+$') and #name <= 128 then clean[#clean + 1] = name end
  end
  table.sort(clean)
  local event = { kind = tostring(kind or 'registry'), names = clean, at = host.now() }
  state.last = event
  for _, listener in ipairs(state.listeners) do pcall(listener, event) end
  return event
end

function M.listen(fn) if type(fn) == 'function' then state.listeners[#state.listeners + 1] = fn end end
function M.last() return state.last end
function M.forget() state.revision, state.rows, state.last = nil, nil, nil; state.listeners = {} end

-- The watcher: nil while nothing moved (the first call only takes the baseline), else the event M.changed made.
function M.poll()
  local now = revision()
  if now == nil then return nil end
  if state.revision == nil then state.revision, state.rows = now, signatures(); return nil end
  if now == state.revision then return nil end
  local rows = signatures()
  local names, seen = {}, {}
  for id, signature in pairs(rows) do
    seen[id] = true
    if (state.rows or {})[id] ~= signature then names[#names + 1] = id end
  end
  for id in pairs(state.rows or {}) do if not seen[id] then names[#names + 1] = id end end
  state.revision, state.rows = now, rows
  return M.changed('registry', names)
end

-- The chat's idle tick: when the registry moved, the /mcp page this process publishes is read again now (from the
-- caches, as /mcp itself does), not at the end of its minute. `views` is the chat's own lua/core/local_views.lua.
function M.tick(views, opts)
  local event = M.poll()
  if event and type(views) == 'table' and type(views.forget) == 'function' then
    views.forget('/mcp')
    if type(views.refresh) == 'function' then pcall(views.refresh, opts or {}) end
  end
  return event
end

return M
