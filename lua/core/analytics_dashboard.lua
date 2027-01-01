-- Aggregate on the serving node, not by copying the conversations to the coordinator.
-- Both projections below are allowlists. Even an upgraded or malformed peer cannot add
-- fields to the dashboard, and no CLI arguments are ever forwarded for execution.
local M = {schema='wa.analytics.daily/v1'}
local day = 86400
local function date(t) return os.date('!%Y-%m-%d',math.floor(t)) end
local function module(name) return dofile('lua/core/analytics_'..name..'.lua') end
local tool_fields={'calls','attempts','failures','ms','estimated_tokens','token_calls','ms_calls'}
local task_fields={'tasks','answered','verified','passed','corrections','interventions','signals_missing','cost_usd','cost_known_tasks','usage_known_tasks','list_priced_calls'}
local fields={table.unpack(tool_fields)}
for _,k in ipairs(task_fields) do fields[#fields+1]=k end
local function number(v) return type(v)=='number' and v>=0 and v<1e16 end
local function ratio(a,b) if a and b and b>0 then return a/b end end
local function rates(r)
  r.failure_rate=ratio(r.failures,r.attempts)
  r.success_rate=ratio(r.passed,r.verified)
  r.coverage=ratio(r.verified,r.tasks)
  r.cost_coverage=ratio(r.cost_known_tasks,r.tasks)
  if (r.signals_missing or 0)==0 then
    r.correction_rate=ratio(r.corrections,r.tasks)
    r.intervention_rate=ratio(r.interventions,r.tasks)
  end
  r.cost_per_success=ratio(r.cost_usd,r.passed)
  return r
end

-- Sparse dates: no observation is not a measured zero. A missing price in any task
-- bucket invalidates the combined cost, never the other nodes' completion counts.
local function add(dst,row)
  for _,k in ipairs(fields) do
    if number(row[k]) then dst[k]=(dst[k] or 0)+row[k] end
  end
  if (row.tasks or 0)>0 and row.cost_usd==nil then dst.unpriced=true end
  if dst.unpriced then dst.cost_usd=nil end
  return dst
end

local function days(opts,tools,tasks)
  local rows={}
  for t=opts.since,opts.until_at-1,day do
    local d=date(t)
    local a,b=tools.daily[d],tasks.daily[d]
    if a or b then
      local row={day=d}
      local function copy(source,keys)
        for _,k in ipairs(keys) do
          if source and number(source[k]) then row[k]=source[k] end
        end
      end
      copy(a,tool_fields);copy(b,task_fields)
      rows[#rows+1]=row
    end
  end
  return {schema=M.schema,since=opts.since,until_at=opts.until_at,rows=rows,
    complete=tools.complete==true and tasks.complete==true}
end

function M.serve(args)
  if type(args)~='table' or args.schema~=M.schema or not number(args.since) or not number(args.until_at)
    or args.since%day~=0 or args.until_at%1~=0 or args.until_at<=args.since
    or args.until_at>host.now()+300 or args.until_at-args.since>90*day then
    return {error='analytics_invalid_window'}
  end
  local opts={since=args.since,until_at=args.until_at,top=1}
  local ok,result=pcall(function()
    return days(opts,assert(module('tools').snapshot(opts)),assert(module('tasks').snapshot(opts)))
  end)
  if not ok then return {error='analytics_unavailable'} end
  return result
end

local function checked(reply,opts)
  if type(reply)~='table' or reply.error or reply.schema~=M.schema or type(reply.rows)~='table'
    or reply.since~=opts.since or reply.until_at~=opts.until_at or type(reply.complete)~='boolean'
    or #reply.rows>math.ceil((opts.until_at-opts.since)/day) then return nil end
  for index in pairs(reply.rows) do
    if type(index)~='number' or index%1~=0 or index<1 or index>#reply.rows then return nil end
  end
  local allowed,seen,out={},{},{}
  for t=opts.since,opts.until_at-1,day do allowed[date(t)]=true end
  for _,r in ipairs(reply.rows) do
    if type(r)~='table' or not allowed[r.day] or seen[r.day] then return nil end
    seen[r.day]=true
    local row={day=r.day}
    for _,k in ipairs(fields) do
      if r[k]~=nil and (not number(r[k]) or (k~='cost_usd' and k~='ms' and r[k]%1~=0)) then return nil end
      row[k]=r[k]
    end
    if not row.calls and not row.tasks then return nil end
    if (row.failures or 0)>(row.attempts or 0) or (row.attempts or 0)>(row.calls or 0)
      or (row.passed or 0)>(row.verified or 0) or (row.cost_usd and not row.tasks) then return nil end
    for _,k in ipairs({'verified','answered','corrections','interventions','cost_known_tasks','usage_known_tasks'}) do
      if (row[k] or 0)>(row.tasks or 0) then return nil end
    end
    out[#out+1]=row
  end
  return out
end

function M.history(opts,tools,tasks,network)
  network=network or dofile('lua/core/nodes.lua')
  local report={schema=M.schema,since=opts.since,until_at=opts.until_at,scope=opts.fleet and 'fleet' or 'local',
    complete=true,nodes={},daily={},totals={},included=0}
  local by_day={}
  local function include(name,reply,reason)
    local rows=checked(reply,opts)
    local node={name=tostring(name):gsub('%c','?'):sub(1,80),daily=rows}
    report.nodes[#report.nodes+1]=node
    if not rows then node.unavailable=reason or 'unavailable or incompatible';report.complete=false;return end
    node.complete=reply.complete
    if not node.complete then report.complete=false end
    report.included=report.included+1
    node.totals={}
    for _,r in ipairs(rows) do
      add(node.totals,r);add(report.totals,r)
      by_day[r.day]=add(by_day[r.day] or {day=r.day},r)
    end
    rates(node.totals)
  end
  local local_name=network.node_name() or 'local'
  if tools.unavailable and tasks.unavailable then include(local_name,nil,'local ledgers unavailable')
  else include(local_name,days(opts,tools,tasks)) end
  if opts.fleet then
    local ok,peers=pcall(network.list,{live_capabilities=false})
    if not ok or type(peers)~='table' or (network.roster_unreadable and network.roster_unreadable()) then
      include('roster',nil,'roster unreadable')
    end
    local seen={}
    for _,peer in ipairs(ok and type(peers)=='table' and peers or {}) do
      local id=peer.node_id or peer.id or peer.name
      if not peer.local_node and id and not seen[id] then
        seen[id]=true
        local success,reply
        if peer.online~=false then
          success,reply=pcall(network.remote_call,id,'analytics',{schema=M.schema,since=opts.since,until_at=opts.until_at})
        end
        include(peer.name or id,success and reply or nil,peer.online==false and 'offline' or nil)
      end
    end
  end
  for t=opts.since,opts.until_at-1,day do
    local d=date(t)
    report.daily[#report.daily+1]=by_day[d] and rates(by_day[d]) or {day=d,unobserved=true}
  end
  rates(report.totals)
  return report
end

-- Compare closed UTC days only. Exclude the cutover day: a commit timestamp is
-- a useful marker, never evidence of which build was actually in use on a node.
function M.compare(marker,n,now,history)
  local cut=math.floor(marker.at/day)*day
  local today=math.floor(now/day)*day
  local width=math.min(n,math.floor((today-cut)/day)-1)
  local out={issue=marker.cluster,sha=marker.sha,at=marker.at,source=marker.at_source,days=math.max(0,width)}
  if width<1 then out.state='awaiting full days';return out end
  local before,after={},{}
  for _,row in ipairs(history.daily) do
    if not row.unobserved then
      if row.day>=date(cut-width*day) and row.day<date(cut) then add(before,row) end
      if row.day>date(cut) and row.day<=date(cut+width*day) then add(after,row) end
    end
  end
  out.before=rates(before);out.after=rates(after);out.delta={}
  out.state=history.complete and 'observed' or 'partial'
  if not next(before) or not next(after) then out.state='insufficient data' end
  for _,key in ipairs({'tasks','calls','verified','passed','failure_rate','success_rate','coverage','correction_rate','intervention_rate','cost_per_success','cost_usd','corrections','interventions','ms','estimated_tokens'}) do
    if before[key] and after[key] then out.delta[key]=after[key]-before[key] end
  end
  return out
end

-- Compare verified local installs and the operator's recorded fixes. Neither
-- the mission text nor the free-form labels are safe aggregate dimensions.
function M.markers(since,until_at)
  local fixed,why=dofile('lua/core/turnfeed.lua').fixed()
  local sql=dofile('lua/core/sql_answer.lua')
  local rows,problem=sql.run('sql_query',[[SELECT lower(sha) AS sha,min(at) AS at
    FROM ledger_events WHERE kind='land' AND step='install-verified' AND result='green'
    AND at>=? AND at<? GROUP BY lower(sha) ORDER BY min(at) DESC]],{since,until_at})
  local installed,out={},{}
  local function valid(sha)
    return type(sha)=='string' and #sha>=7 and #sha<=64 and sha:match('^%x+$')
  end
  for _,r in ipairs(rows or {}) do
    if valid(r.sha) and number(r.at) then installed[r.sha]={sha=r.sha,at=r.at,at_source='install-verified'} end
  end
  for id,r in pairs(fixed) do
    if type(r)=='table' and valid(r.sha) and number(r.at) and r.at>=since and r.at<until_at then
      local key=r.sha:lower()
      local change=installed[key] or {sha=key,at=r.at,at_source=r.at_source=='commit' and 'commit' or 'marked_at'}
      installed[key]=nil
      if type(id)=='string' and #id==18 and id:match('^T%-%x+$') then change.cluster=id end
      out[#out+1]=change
    end
  end
  for _,r in pairs(installed) do out[#out+1]=r end
  table.sort(out,function(a,b) if a.at~=b.at then return a.at>b.at end;return a.sha<b.sha end)
  if why or (not rows and problem~='no such table: ledger_events') then return out,'change_history_partial' end
  return out
end
return M
