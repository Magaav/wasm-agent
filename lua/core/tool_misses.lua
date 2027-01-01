-- A search miss is data, not a tool failure. The native and component loops both hand
-- misses to Lua. Count what the lookup actually answered, not what a script chose to print.
local sql = dofile('lua/core/sql_answer.lua')
local counters = dofile('lua/core/counters.lua')
local json = dofile('lua/vendor/json.lua')
local M = {}

-- Coalesce within a script; concurrent scripts increment in SQLite, never read/modify/write
-- a shared Lua document. The dispatcher guards the whole flush: never fail a search for a stat.
function M.record(session, misses, now)
  if not next(misses) or type(session) ~= 'string' or session == '' then return end
  now = now or host.now()
  local day = counters.day_of(now)
  local session_hash = host.sha256('tool-misses:' .. session)
  local redact = dofile('lua/core/redact.lua')
  local values, params = {}, {}
  for name, counts in pairs(misses) do
    -- Even a tool-shaped string can be a credential. Never save a partial mask or a prefix.
    if #name <= 64 and name:match('^[%a_][%w_%-]*$')
      and redact.value(name, {}) == name and redact.text(name) == name then
      values[#values + 1] = '(?,?,?,?,?,?)'
      for _, v in ipairs({day, name, session_hash, counts.exact, counts.keyword, now}) do
        params[#params + 1] = v
      end
    end
  end
  if #values == 0 then return end
  -- The host can carry an older embedded schema. Only a writer initializes this local table.
  assert(sql.run('sql_exec', [[CREATE TABLE IF NOT EXISTS tool_search_misses (
    day TEXT NOT NULL, name TEXT NOT NULL, session_hash TEXT NOT NULL,
    exact INTEGER NOT NULL, keyword INTEGER NOT NULL, last_seen REAL NOT NULL,
    PRIMARY KEY(day, name, session_hash)) WITHOUT ROWID]]))
  assert(sql.run('sql_exec', [[INSERT INTO tool_search_misses(day,name,session_hash,exact,keyword,last_seen)
    VALUES ]] .. table.concat(values, ',') .. [[ ON CONFLICT(day,name,session_hash) DO UPDATE SET
    exact=exact+excluded.exact, keyword=keyword+excluded.keyword,
    last_seen=MAX(last_seen,excluded.last_seen)]], params))
  assert(sql.run('sql_exec', 'DELETE FROM tool_search_misses WHERE day < ?',
    {counters.day_back(counters.DAYS_KEPT - 1, now)}))
end

function M.snapshot(opts)
  opts = opts or {}
  local days, top = opts.days or counters.DAYS_KEPT, opts.top or 10
  local now = opts.now or host.now()
  local first, last = counters.day_back(days - 1, now), counters.day_of(now)
  local rows, why = sql.run('sql_query', [[SELECT name, SUM(exact + keyword) AS searches,
    SUM(exact) AS exact, SUM(keyword) AS keyword, COUNT(DISTINCT session_hash) AS sessions,
    MAX(last_seen) AS last_seen FROM tool_search_misses WHERE day BETWEEN ? AND ?
    GROUP BY name ORDER BY searches DESC, sessions DESC, last_seen DESC, name LIMIT ?]],
    {first, last, top})
  if why == 'no such table: tool_search_misses' then rows = {} end
  if not rows then return nil, why end
  return {days=days, first_day=first, last_day=last, top=top, rows=rows}
end

function M.cli(opts, as_json)
  if opts.top and (opts.top < 1 or opts.top > 100 or opts.top % 1 ~= 0) then
    print('counters: --top must be 1..100'); return 2
  end
  local result, why = M.snapshot(opts)
  if not result then
    print(as_json and json.encode({error='tool_misses_unavailable'}) or 'counters: cannot read tool misses: ' .. tostring(why))
    return 1
  end
  if as_json then print(json.encode(result)); return 0 end
  print('Tool search misses on this node, ' .. result.first_day .. ' through ' .. result.last_day)
  if #result.rows == 0 then print('  No eligible misses recorded in this window.'); return 0 end
  print('searches  sessions  exact  keyword  last seen (local)          name')
  for _, row in ipairs(result.rows) do
    print(string.format('%8d  %8d  %5d  %7d  %s  %s', row.searches, row.sessions, row.exact, row.keyword,
      os.date('%Y-%m-%d %H:%M:%S %z', math.floor(row.last_seen)), row.name))
  end
  return 0
end

return M
