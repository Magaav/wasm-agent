-- One impression per real name in a successful, non-listing discovery answer.
-- A keyword hit is exposure, not evidence the caller wanted that particular tool.
-- Neither the query nor the answer crosses this boundary. Calls have no rows of
-- their own: dispatch closes every earlier open impression for this session/name.
local sql = dofile('lua/core/sql_answer.lua')
local M = {}
local RETENTION, MAX_ROWS, BATCH = 30 * 86400, 100000, 128

-- dofile creates separate module instances for discovery and dispatch. Keep a
-- small run-local index across them, not a database lookup per tool. A new run
-- (including a resumed session on another worker) reloads its pending names.
local shared = rawget(_G, '__wa_search_impressions')
if not shared then
  shared = {runs={}, order={}}
  rawset(_G, '__wa_search_impressions', shared)
end

local function dropped()
  shared.dropped = host.now()
  if host.log then pcall(host.log, 'analytics: dropped search measurement') end
end

local function local_session(ctx,role)
  role=role or (ctx and ctx.role)
  return ctx and (role=='master' or role=='admin') and not (ctx.subagent or ctx.remote
    or ctx.peer or ctx.peer_call or ctx.hidden) and type(ctx.session_id)=='string' and ctx.session_id~=''
end

local function state(ctx)
  local id = ctx.session_id
  local s = shared.runs[id]
  if s and s.run==ctx.run_id then return s end
  local row = assert(sql.run('sql_query', [[SELECT EXISTS(SELECT 1 FROM sessions WHERE id=?
    AND parent_session_id IS NULL AND kind='main' AND objective NOT IN ('remote','subagent')) AS eligible,
    EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='tool_search_hits') AS installed]], {id}))[1]
  local run = {run=ctx.run_id, eligible=row.eligible==1, hash=host.sha256('search-hits:'..id), pending={}, buffer={}}
  if run.eligible and row.installed==1 then
    local names = assert(sql.run('sql_query', [[SELECT DISTINCT name FROM tool_search_hits
      WHERE session_hash=? AND called_at IS NULL]], {run.hash}))
    for _,v in ipairs(names) do run.pending[v.name]=true end
  end
  if not s then
    if #shared.order>=32 then shared.runs[table.remove(shared.order,1)]=nil end
    shared.order[#shared.order+1]=id
  end
  shared.runs[id]=run
  return run
end

local function ensure()
  if shared.ready then return end
  assert(sql.run('sql_exec', [[CREATE TABLE IF NOT EXISTS tool_search_hits (
    seq INTEGER PRIMARY KEY, session_hash TEXT NOT NULL, name TEXT NOT NULL,
    at REAL NOT NULL, exact INTEGER NOT NULL, called_at REAL);
    CREATE INDEX IF NOT EXISTS tool_hits_open ON tool_search_hits(session_hash,name) WHERE called_at IS NULL;
    CREATE INDEX IF NOT EXISTS tool_hits_at ON tool_search_hits(at);]]))
  shared.ready=true
end

local function safe(name)
  return type(name)=='string' and #name<=64 and name:match('^[%a_][%w_%-]*$')
    and name~='integrate' and name~='route_task' and name~='tool_call' and name~='tool_search'
end

-- Batch the secret check as well as the write. Only the real catalogue's names
-- enter the buffer, never a miss (even when the miss looks like a tool name).
local function flush(s)
  local batch = s.buffer
  s.buffer = {}
  local names, values, params, pending = {}, {}, {}, {}
  for i,h in ipairs(batch) do names[i]=h.name end
  local redact = dofile('lua/core/redact.lua')
  local clean = redact.value(names,{})
  for i,h in ipairs(batch) do
    if clean[i]==h.name and redact.text(h.name)==h.name then
      values[#values+1]='(?,?,?,?,NULLIF(?,0))'
      for _,v in ipairs({s.hash,h.name,h.at,h.exact,h.called_at or 0}) do params[#params+1]=v end
      if not h.called_at then pending[h.name]=true end
    end
  end
  if #values==0 then return end
  ensure()
  assert(sql.run('sql_exec', [[INSERT INTO tool_search_hits(session_hash,name,at,exact,called_at) VALUES ]]
    ..table.concat(values,','), params))
  for name in pairs(pending) do s.pending[name]=true end
  assert(sql.run('sql_exec', [[DELETE FROM tool_search_hits WHERE at < ?
    OR seq <= (SELECT MAX(seq)-? FROM tool_search_hits)]], {host.now()-RETENTION,MAX_ROWS}))
end

local function record(ctx,names,exact)
  local s = state(ctx)
  if not s.eligible then return end
  local seen, at = {}, host.now()
  for _,name in ipairs(names) do
    if safe(name) and not seen[name] then
      seen[name]=true
      s.buffer[#s.buffer+1]={name=name,at=at,exact=exact and 1 or 0}
      if #s.buffer>=BATCH then flush(s) end
    end
  end
end

function M.hits(ctx,names,exact)
  if local_session(ctx) and #names>0 and not pcall(record,ctx,names,exact) then dropped() end
end

function M.flush(ctx)
  local s = local_session(ctx) and shared.runs[ctx.session_id]
  if s and #s.buffer>0 and not pcall(flush,s) then dropped() end
end

local function called(ctx,name)
  local s = state(ctx)
  -- Mark at dispatch, not by comparing timestamps: even a search, call and
  -- second search within one clock tick must leave the second search open.
  for _,h in ipairs(s.buffer) do
    if h.name==name and not h.called_at then h.called_at=host.now() end
  end
  if s.pending[name] then
    assert(sql.run('sql_exec', [[UPDATE tool_search_hits SET called_at=?
      WHERE session_hash=? AND name=? AND called_at IS NULL]], {host.now(),s.hash,name}))
    s.pending[name]=nil
  end
end

function M.called(ctx,name,role)
  if local_session(ctx,role) and safe(name) and not pcall(called,ctx,name) then dropped() end
end

-- Searches and subsequent calls are both as of the exclusive upper bound.
-- Totals include even fully converted tools; only unused impressions are ranked.
function M.snapshot(opts)
  local result = {complete=true, rows={}, totals={searches=0,unused=0,sessions=0,
    exact=0,keyword=0,unused_exact=0,unused_keyword=0}}
  local errors = {}
  local cutoff = host.now()-RETENTION
  local rows,why = sql.run('sql_query', [[WITH hits AS (
    SELECT session_hash,name,exact,(called_at IS NULL OR called_at>=?) AS unused
    FROM tool_search_hits WHERE at>=? AND at<?), groups AS (
    SELECT name,COUNT(*) AS searches,COUNT(DISTINCT session_hash) AS sessions,
      SUM(unused) AS unused,SUM(exact) AS exact,SUM(exact*unused) AS unused_exact
    FROM hits GROUP BY name HAVING SUM(unused)>0
    ORDER BY unused DESC, searches DESC, name LIMIT ?)
    SELECT '' AS name,COUNT(*) AS searches,COUNT(DISTINCT session_hash) AS sessions,
      COALESCE(SUM(unused),0) AS unused,COALESCE(SUM(exact),0) AS exact,
      COALESCE(SUM(exact*unused),0) AS unused_exact,
      (SELECT at FROM tool_search_hits ORDER BY seq LIMIT 1) AS oldest,
      (SELECT MIN(seq) FROM tool_search_hits) AS first_seq FROM hits
    UNION ALL SELECT *,NULL,NULL FROM groups]], {opts.until_at,math.max(opts.since,cutoff),opts.until_at,opts.top})
  if why=='no such table: tool_search_hits' then rows={} end
  if not rows then return nil,'search_analytics_unavailable' end
  if opts.since<cutoff then errors[#errors+1]='search_retention' end
  if shared.dropped and shared.dropped>=opts.since and shared.dropped<opts.until_at then
    errors[#errors+1]='search_measurements_dropped'
  end
  for _,row in ipairs(rows) do
    row.keyword=row.searches-row.exact
    row.unused_keyword=row.unused-row.unused_exact
    if row.name=='' then
      if row.first_seq and row.first_seq>1 and row.oldest>opts.since and #errors==0 then
        errors[#errors+1]='search_retention'
      end
      row.name,row.oldest,row.first_seq=nil,nil,nil
      result.totals=row
    elseif safe(row.name) then
      result.rows[#result.rows+1]=row
    end
  end
  if #errors>0 then result.complete=false;result.errors=errors end
  return result
end

return M
