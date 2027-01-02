-- Ordinary, local tasks. agent.lua gives the initial user message the run ID;
-- harness_events is local while messages AND runs replicate. runs is written at
-- answer time only, so starting there would erase failed attempts from spend.
local sql = dofile('lua/core/sql_answer.lua')
local redact = dofile('lua/core/redact.lua')
local M = {}
local NULL = setmetatable({}, {__json_empty='null'})
local function query(statement, params)
  return sql.run('sql_query', statement, params)
end
local function number(n)
  return type(n)=='number' and n>=0 and n<math.huge
end
local function valid(opts)
  return type(opts)=='table' and number(opts.since) and number(opts.until_at) and opts.since<opts.until_at
    and opts.until_at<=253402300800
    and number(opts.top) and opts.top>=1 and opts.top<=100 and opts.top%1==0
end
local function identifier(s)
  return type(s)=='string' and #s<=128 and s:match('^[%w][%w_.:%-]*$') and redact.text(s)==s
end
local function model_name(s, task)
  if type(s)~='string' or #s>96 or not s:match('^[%w][%w_.:/+%-]*$') or redact.text(s)~=s
    or s==task.run_id or s==task.session_id or s:find('%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-')
    or s:find('%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x') then return 'unknown' end
  local lower=s:lower()
  for _,marker in ipairs({'secret','private','password','token','api_key','bearer','ghp_','github_pat_','glpat-','akia','sk-'}) do
    if lower:find(marker,1,true) then return 'unknown' end
  end
  return s
end

-- A fixed vocabulary: an operator label can become an aggregate dimension,
-- never an arbitrary string. Automatic categories use tool names, not arguments.
local categories = {coding=true, debugging=true, testing=true, review=true, research=true,
  analysis=true, writing=true, planning=true, operations=true, automation=true, communication=true,
  conversation=true, other=true, general=true, documentation=true, data=true, design=true, support=true}
local tool_class = {edit='coding',write='coding',apply_patch='coding',integrate='coding',
  web_search='research',web_fetch='research',read='research',grep='research',graph='research',
  bash='operations',shell='operations',operation='operations',client='operations',
  wake='automation',subscribe='automation',spell_run='automation',email_send='communication'}
local priority = {conversation=0,other=1,operations=2,automation=3,communication=4,research=5,coding=6}

-- Reservation headers also cover older untagged automation. Today self-wakes
-- and consumed steering have a trace, session updates and inbox rows a phase.
local function automated(prefix)
  local text=prefix:lower():gsub('^%s+','')
  for _,s in ipairs({'[self-wake','[sentinel notice]','[child completion notice]','[child_stalled]',
    '[automatic recovery]','[run failure]','[session update]','[done gate','[hook context','[stop hook',
    '[automation','[synthetic','[scheduled job','canary:','act as the git orchestrator for this repository.'}) do
    if text:sub(1,#s)==s then return true end
  end
  return false
end
local function corrective(prefix)
  local text=prefix:lower():gsub('^%s+','')..' '
  for _,cue in ipairs({'no','wrong','incorrect','not quite','not what','that is wrong',"that's wrong",
    "that's not",'that did not work',"that didn't work",'still broken','try again','you missed',
    'i meant','please fix','correction','actually','undo that','stop'}) do
    if text:sub(1,#cue)==cue and text:sub(#cue+1,#cue+1):match('[%s%p]') then return true end
  end
  return false
end

-- Inspect only short prefixes, never return them. CLI mid-run lines are plain
-- user rows. steering.consume writes a traced user row with the inbox ID;
-- a steering_boundary event alone says nothing about the author or delivery.
local function signals(task, until_at, partial)
  local rows=query([[SELECT m.seq,m.created_at,substr(m.content,1,128) AS prefix,
      CASE WHEN m.phase='steering' THEN 'tagged'
        WHEN m.trace IN ('','[]','{}') THEN 'plain'
        WHEN json_valid(m.trace) THEN CASE WHEN json_array_length(m.trace)=1
            AND json_extract(m.trace,'$[0].kind')='run_counts'
          THEN CASE WHEN json_extract(m.trace,'$[0].run_id')=?1 THEN 'mid_run'
            WHEN json_extract(m.trace,'$[0].run_id')=m.id THEN 'plain' END END END AS origin,
      CASE WHEN i.run_id=?1 AND i.state='read' THEN
        CASE WHEN i.attribution='' OR (i.attribution=i.session_id AND i.request_key LIKE 'tui:%')
          THEN 'reader' ELSE 'agent' END END AS source
    FROM messages m LEFT JOIN steering_inbox i ON i.id=m.id AND i.session_id=m.session_id
    WHERE m.session_id=? AND m.seq>? AND m.seq<=? AND m.role='user' AND m.phase IN ('','steering')
      AND m.created_at<? ORDER BY m.seq LIMIT 129]],{task.run_id,task.session_id,task.seq,task.next_seq or math.maxinteger,until_at})
  if not rows then partial('conversation_unreadable'); task.signals_missing=true; return end
  for index,row in ipairs(rows) do
    if index>128 then partial('conversation_limit'); task.signals_missing=true; break end
    if row.source=='agent' then task.agent_steering=true
    elseif row.source=='reader' then
      task.reader_steering=true
      if corrective(row.prefix) then task.correction=true end
    elseif (row.origin=='plain' or row.origin=='mid_run') and not automated(row.prefix) then
      if corrective(row.prefix) then task.correction=true end
      -- Only the immediate next ordinary request can correct the preceding
      -- task. A neutral follow-up isn't itself an intervention.
      if row.origin~='mid_run' and (row.seq==task.next_seq or not task.ended_at or row.created_at>=task.ended_at) then break end
      task.mid_run=true
    end
  end
end

-- Only scalar metadata crosses the SQL boundary from telemetry. Match pending
-- calls by span (a missing end can otherwise masquerade as a fully priced run).
local function numeric(path)
  -- Do not transfer arbitrary JSON in a counter slot, or coerce a string to zero.
  return ("CASE WHEN json_valid(e.payload) THEN CASE WHEN json_type(e.payload,'$.%s') IN ('integer','real') "
    .."THEN json_extract(e.payload,'$.%s') END END"):format(path,path)
end
local events = [[
  SELECT e.session_id,e.seq,e.at,e.run_id,e.kind,e.phase,m.seq AS message_seq,m.created_at,
    substr(m.content,1,96) AS prefix, r.outcome='answered' AS recorded,
    json_valid(e.payload) AS readable,
    CASE WHEN e.phase='start' AND e.kind IN ('model_call','summary') THEN NOT EXISTS(
      SELECT 1 FROM harness_events f WHERE f.span_id=e.span_id AND f.phase='end'
        AND f.session_id=e.session_id AND f.run_id=e.run_id AND f.kind=e.kind AND f.seq<=?1
        AND f.at>=?2 AND f.at<?3) END AS pending,
    CASE WHEN e.kind='model_call' AND json_valid(e.payload) THEN substr(json_extract(e.payload,'$.model'),1,97) END AS model,
    CASE WHEN json_valid(e.payload) THEN substr(json_extract(e.payload,'$.name'),1,48) END AS tool,
    CASE WHEN json_valid(e.payload) THEN json_extract(e.payload,'$.outcome')='answered' END AS answered,
    ]]..numeric('ms')..[[ AS ms,
    CASE WHEN json_valid(e.payload) THEN json_extract(e.payload,'$.transport_failed_attempts')>0 END AS retries,
    CASE WHEN json_valid(e.payload) THEN json_extract(e.payload,'$.normalized.known')=1 END AS known,
    ]]..numeric('normalized.prompt')..[[ AS prompt,
    ]]..numeric('normalized.output')..[[ AS output,
    CASE WHEN json_valid(e.payload) THEN json_extract(e.payload,'$.normalized.cost_known')=1 END AS priced,
    ]]..numeric('normalized.cost')..[[ AS cost,
    CASE WHEN json_valid(e.payload) THEN json_extract(e.payload,'$.normalized.list_cost_known')=1 END AS listed,
    ]]..numeric('normalized.list_cost')..[[ AS list_cost
    %s
  FROM harness_events e INDEXED BY harness_events_session
  JOIN messages m ON m.id=e.run_id AND m.session_id=e.session_id
  JOIN sessions s ON s.id=m.session_id
  LEFT JOIN runs r ON r.id=m.id AND r.session_id=m.session_id AND r.started_at<?3
    %s
  WHERE (e.session_id,e.seq)>(?4,?5) AND e.seq<=?1 %s
    AND e.kind IN ('run','step','model_call','summary','tool') AND e.phase IN ('start','end','stopped','refused')
    AND m.created_at>=?2 AND m.created_at<?3 AND m.role='user' AND m.phase=''
    -- record_turn appends a run_counts snapshot even to the opening user
    -- message. A wake carries its own span in addition to that snapshot.
    AND (m.trace IN ('[]','{}','') OR CASE WHEN json_valid(m.trace) THEN
      json_array_length(m.trace)=1 AND json_extract(m.trace,'$[0].kind')='run_counts'
        AND json_extract(m.trace,'$[0].run_id')=m.id END)
    AND s.parent_session_id IS NULL AND s.kind='main' AND s.child_id=''
    AND lower(s.objective) NOT IN ('remote','subagent','automation','synthetic','benchmark','eval','job','canary','self_wake','automation_job')
    AND s.objective NOT LIKE 'canary:%%' AND s.objective NOT LIKE 'synthetic:%%'
  ORDER BY e.session_id,e.seq LIMIT 256]]

local function observe(t,row,opts)
  if row.at<opts.since or row.at>=opts.until_at then t.clipped=true; return end
  if row.readable~=1 then t.corrupt=true end
  if row.kind=='run' then
    if row.phase=='end' then
      t.ended_at=row.at
      if number(row.ms) then t.ms=row.ms end
    elseif row.phase=='stopped' then t.stopped=true end
  elseif row.kind=='step' then
    if row.phase=='end' and row.answered==1 then t.answered=true end
  elseif row.kind=='tool' then
    local class=tool_class[row.tool] or 'other'
    if priority[class]>priority[t.auto] then t.auto=class end
  else
    -- Attribute the whole task, including retries and summary calls, to the
    -- final foreground model, not the (possibly different) compactor.
    if row.kind=='model_call' and row.model then t.model=model_name(row.model,t) end
    if row.phase=='end' or row.pending==1 then
      t.calls=t.calls+1
      if row.pending==1 or row.retries==1 then t.gap=true end
      if row.known==1 and number(row.prompt) and number(row.output) then
        t.prompt=t.prompt+row.prompt; t.output=t.output+row.output
      else t.missing=t.missing+1 end
      if row.priced==1 and number(row.cost) then t.cost=t.cost+row.cost
      elseif row.listed==1 and number(row.list_cost) then t.cost=t.cost+row.list_cost; t.listed=t.listed+1
      else t.unpriced=t.unpriced+1 end
    end
  end
end

-- Session claims serialize ordinary runs. Walk the session/seq index with a
-- high-water fence, retaining a single task across page boundaries. A late
-- out-of-order span cannot create a second task or silently inflate spend.
local function scan(opts, only, visit, partial)
  local meta=query([[SELECT max(seq) AS last,
    EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='analytics_task_verdicts') AS labels
    FROM harness_events]])
  if not meta or not meta[1] then return nil,'task_ledger_unavailable' end
  local labelled=meta[1].labels==1
  local stmt=events:format(labelled and ',v.passed,substr(v.category,1,32) AS category' or '',
    labelled and 'LEFT JOIN analytics_task_verdicts v ON v.run_id=m.id AND v.session_id=m.session_id' or '',
    only and 'AND e.run_id=?6 AND e.session_id=(SELECT session_id FROM messages WHERE id=?6)' or '')
  local params={meta[1].last or 0,opts.since,opts.until_at,'',0,only}
  local t
  local function flush(next_row)
    if not t or t.skip then return end
    -- Stop at the next local request, even if it belongs to automation.
    if next_row and next_row.session_id==t.session_id then t.next_seq=next_row.message_seq end
    t.category=t.category or t.auto
    t.settled=t.ended_at~=nil or t.answered
    t.partial=t.clipped or t.corrupt or t.gap or not t.ended_at
    visit(t)
  end
  while true do
    local rows=query(stmt,params)
    if not rows then return nil,'task_events_unreadable' end
    for _,row in ipairs(rows) do
      params[4],params[5]=row.session_id,row.seq
      if not t or row.session_id~=t.session_id or row.run_id~=t.run_id then
        if t and row.session_id==t.session_id and row.message_seq<=t.seq then
          partial('out_of_order_events')
        else
          flush(row)
          t={session_id=row.session_id,run_id=row.run_id,seq=row.message_seq,at=row.created_at,
            skip=automated(row.prefix),answered=row.recorded==1,model='unknown',auto='conversation',
            calls=0,missing=0,unpriced=0,listed=0,cost=0,prompt=0,output=0}
          if not t.skip and not identifier(t.run_id) then t.skip=true; partial('invalid_run_id') end
          if row.passed~=nil then
            if categories[row.category] and (row.passed==0 or row.passed==1) then
              t.category=row.category; t.passed=row.passed==1
            else partial('invalid_verdict') end
          end
        end
      end
      if not t.skip and row.run_id==t.run_id then observe(t,row,opts) end
    end
    if #rows<256 then break end
  end
  flush()
  return true
end

local function describe(t)
  local verdict=NULL
  if t.passed~=nil then verdict=t.passed end
  return {run_id=t.run_id,at=t.at,category=t.category,model=t.model,verdict=verdict}
end

function M.recent(opts)
  if not valid(opts) then return nil,'invalid_window' end
  local result,issue={}
  local ok,why=scan(opts,nil,function(t)
    if not t.settled then return end
    local item=describe(t)
    local index=#result+1
    while index>1 do
      local previous=result[index-1]
      if previous.at>t.at or (previous.at==t.at and previous.run_id>t.run_id) then break end
      result[index]=previous; index=index-1
    end
    result[index]=item; result[opts.top+1]=nil
  end,function(reason) issue=reason end)
  if not ok or issue then return nil,why or issue end
  return result
end

-- The sole write path, no replication journal entry or retrospective edits to
-- the transcript. One replaceable human judgement per eligible run.
function M.verdict(run_id, passed, category)
  if not identifier(run_id) then return nil,'invalid_run_id' end
  if type(passed)~='boolean' then return nil,'boolean_verdict_required' end
  if category~=nil and not categories[category] then return nil,'invalid_category' end
  local ok,result,reason=pcall(dofile('lua/core/memory.lua').transaction,function()
    local task,issue
    local found,why=scan({since=0,until_at=253402300800},run_id,function(t) task=t end,function(e) issue=e end)
    if not found or issue then return nil,why or issue end
    if not task or not task.settled then return nil,'not_a_settled_local_task' end
    task.category=category or task.auto
    task.passed=passed
    assert(sql.run('sql_exec',[[CREATE TABLE IF NOT EXISTS analytics_task_verdicts (
      run_id TEXT PRIMARY KEY, session_id TEXT NOT NULL, passed INTEGER NOT NULL CHECK(passed IN (0,1)),
      category TEXT NOT NULL, updated_at REAL NOT NULL)]]))
    assert(sql.run('sql_exec',[[INSERT INTO analytics_task_verdicts(run_id,session_id,passed,category,updated_at)
      VALUES(?,?,?,?,?) ON CONFLICT(run_id) DO UPDATE SET session_id=excluded.session_id,
      passed=excluded.passed,category=excluded.category,updated_at=excluded.updated_at]],
      {run_id,task.session_id,passed and 1 or 0,task.category,host.now()}))
    local item=describe(task); item.passed=passed; return item
  end)
  if not ok then return nil,'verdict_write_failed' end
  return result,reason
end

local function bucket()
  return {tasks=0,answered=0,verified=0,passed=0,interventions=0,corrections=0,
    reader_steering=0,agent_steering=0,mid_run_heuristics=0,stopped=0,signals_missing=0,
    calls=0,missing_usage=0,unpriced=0,list_priced_calls=0,partial_tasks=0,
    observed_prompt_tokens=0,observed_output_tokens=0,observed_cost_usd=0,
    usage_known_tasks=0,cost_known_tasks=0,latency_ms=0,latency_tasks=0}
end
local function add(b,t)
  b.tasks=b.tasks+1
  if t.answered then b.answered=b.answered+1 end
  if t.passed~=nil then b.verified=b.verified+1 end
  if t.passed then b.passed=b.passed+1 end
  if t.reader_steering then b.reader_steering=b.reader_steering+1 end
  if t.agent_steering then b.agent_steering=b.agent_steering+1 end
  if t.mid_run then b.mid_run_heuristics=b.mid_run_heuristics+1 end
  if t.stopped then b.stopped=b.stopped+1 end
  if t.correction then b.corrections=b.corrections+1 end
  if t.correction or t.reader_steering or t.mid_run then b.interventions=b.interventions+1 end
  if t.signals_missing then b.signals_missing=b.signals_missing+1 end
  if t.partial then b.partial_tasks=b.partial_tasks+1 end
  if t.ms then b.latency_tasks=b.latency_tasks+1; b.latency_ms=b.latency_ms+t.ms end
  b.calls=b.calls+t.calls
  b.unpriced=b.unpriced+t.unpriced; b.missing_usage=b.missing_usage+t.missing
  b.list_priced_calls=b.list_priced_calls+t.listed
  b.observed_cost_usd=b.observed_cost_usd+t.cost
  b.observed_prompt_tokens=b.observed_prompt_tokens+t.prompt
  b.observed_output_tokens=b.observed_output_tokens+t.output
  if not t.partial and t.calls>0 and t.missing==0 then
    b.usage_known_tasks=b.usage_known_tasks+1
    if t.unpriced==0 then b.cost_known_tasks=b.cost_known_tasks+1 end
  end
end
local function ratio(n,d) return d>0 and n/d or NULL end
local function finish(b,incomplete)
  b.success_rate=ratio(b.passed,b.verified)
  b.verification_coverage=ratio(b.verified,b.tasks)
  b.answered_rate=ratio(b.answered,b.tasks)
  b.correction_rate=b.signals_missing==0 and ratio(b.corrections,b.tasks) or NULL
  b.intervention_rate=b.signals_missing==0 and ratio(b.interventions,b.tasks) or NULL
  b.usage_coverage=ratio(b.usage_known_tasks,b.tasks)
  b.cost_coverage=ratio(b.cost_known_tasks,b.tasks)
  b.latency_coverage=ratio(b.latency_tasks,b.tasks)
  b.avg_latency_ms=ratio(b.latency_ms,b.latency_tasks)
  b.observed_tokens=b.observed_prompt_tokens+b.observed_output_tokens
  b.tokens=b.usage_coverage==1 and not incomplete and b.observed_tokens or NULL
  b.cost_usd=b.cost_coverage==1 and not incomplete and b.observed_cost_usd or NULL
  -- All task spend, including failures and unlabelled attempts, not just the
  -- lucky subset that passed. A partial price is not a price per success.
  b.cost_per_success=b.cost_usd~=NULL and ratio(b.cost_usd,b.passed) or NULL
  return b
end
local function ranked(map,key,top,incomplete)
  local rows={}
  for name,b in pairs(map) do
    b[key]=name
    rows[#rows+1]=finish(b,incomplete)
  end
  table.sort(rows,function(a,b)
    if a.tasks~=b.tasks then return a.tasks>b.tasks end
    return a[key]<b[key]
  end)
  while #rows>top do rows[#rows]=nil end
  return rows
end

function M.snapshot(opts)
  if not valid(opts) then return nil,'invalid_window' end
  local result={complete=true,errors={},totals=bucket(),daily=setmetatable({}, {__json_empty='object'})}
  local models,classes,issues={},{},{}
  local days,model_count=0,0
  local function partial(reason)
    result.complete=false
    if not issues[reason] then result.errors[#result.errors+1]=reason; issues[reason]=true end
  end
  local ok,why=scan(opts,nil,function(t)
    signals(t,opts.until_at,partial)
    add(result.totals,t)
    local date=os.date('!%Y-%m-%d',math.floor(t.at))
    if not result.daily[date] then
      if days<3660 then result.daily[date]=bucket(); days=days+1 else partial('daily_limit') end
    end
    if result.daily[date] then add(result.daily[date],t) end
    classes[t.category]=classes[t.category] or bucket()
    add(classes[t.category],t)
    if not models[t.model] then
      if model_count>=256 then partial('model_limit'); return end
      models[t.model]=bucket(); models[t.model].categories={}; model_count=model_count+1
    end
    local model=models[t.model]
    add(model,t)
    model.categories[t.category]=model.categories[t.category] or bucket()
    add(model.categories[t.category],t)
  end,partial)
  if not ok then return nil,why end
  local total=result.totals
  if total.partial_tasks>0 then partial('partial_tasks') end
  if total.usage_known_tasks<total.tasks then partial('incomplete_usage') end
  if total.cost_known_tasks<total.tasks then partial('incomplete_pricing') end
  local incomplete=issues.out_of_order_events or issues.invalid_run_id
  finish(total,incomplete)
  for _,b in pairs(result.daily) do finish(b,incomplete) end
  result.models=ranked(models,'model',opts.top,incomplete)
  for _,b in ipairs(result.models) do b.categories=ranked(b.categories,'category',opts.top,incomplete) end
  result.categories=ranked(classes,'category',opts.top,incomplete)
  return result
end
return M
