-- The CLI is the only place that resolves old command names. A peer can ask
-- for daily numbers, never a CLI report, a transcript, or a task write.
local json=dofile('lua/vendor/json.lua')
local dashboard=dofile('lua/core/analytics_dashboard.lua')
local M={}
local DAY=86400
local usage=[[wa analytics [report] [--days 1..90] [--top 1..100] [--json]
  dashboard (default)                 local summary, 7 UTC dates including today
  tools | failures | expensive        usage, failure rate, estimated tokens and time
  mistakes | bash | searches          probable errors, native candidates, unused hits
  tasks | corrections | models        ordinary conversations, verification and costs
  recent                              settled local task IDs, newest first
  verdict RUN_ID pass|fail [CATEGORY] [--json]  record/replace a local verification
  history | fleet                     daily counts and rates; fleet contacts peers
  impact [--window 1..30] [--sha SHA] compare full days around installs/fixes or a commit
  reports                             catalog of legacy and specialist reports
  stats | status | counters | misses | spend | stalls | turns | features | eval
  nodes | events | factory | disk | access | services | stt | mcp | capabilities
  efficiency [--session ID] | patches | lessons | journal | fleetview
See docs/OBSERVABILITY.md. Existing report aliases retain their own options.]]
local catalog={
  'stats, status, nodes, capabilities: ledger, node health, roster and inventory',
  'stalls --since HOURS; spend --day YYYY-MM-DD; counters --days N; misses --days N --top N',
  'turns --since 24h --top N; turns markers; features --json; eval report RUN; eval list',
  'events --kind land,mission,factory; factory status; disk --json; access log',
  'services list|status NAME; stt status; mcp list; lessons; patches; journal; fleetview',
  'efficiency --session ID; in chat: /context, /status, /stats, /efficiency_report',
  'Offline: scripts/audit-tokens.cjs, scripts/rows-cost.sh, scripts/factory-speed.py',
  'Opt-in experiments: wa conform MODEL, wa eval run (not run by analytics)',
  'Infrastructure spans and export: docs/TELEMETRY.md; evaluation: docs/HARNESS-EVALUATOR.md',
}
local function refuse(reason)
  io.stderr:write('wa analytics: '..reason..' (see wa analytics --help)\n')
  return nil,2
end
local function module(name) return dofile('lua/core/analytics_'..name..'.lua') end
local function integer(s,max)
  local n=type(s)=='string' and s:match('^%d+$') and tonumber(s)
  if n and n>=1 and n<=max then return n end
end
local function legacy(args)
  local key,verb=args[2],args[3]
  local basic={stats=true,status=true,counters=true,spend=true,stalls=true,nodes=true,capabilities=true}
  local modes={services={list=true,status=true},access={log=true,status=true},mcp={list=true},
    stt={status=true},factory={status=true},eval={list=true,report=true}}
  if basic[key] then return {table.unpack(args,2)} end
  if key=='misses' then return {'counters','--tool-misses',table.unpack(args,3)} end
  if key=='features' then
    if not verb then return {'features'} end
    if (verb=='json' or verb=='--json') and not args[4] then return {'features','json'} end
  elseif key=='events' then
    for i=3,#args do if args[i]=='record' then return false end end
    return {table.unpack(args,2)}
  elseif key=='turns' then
    if not verb or verb:sub(1,2)=='--' or verb=='markers' or verb=='day' then return {table.unpack(args,2)} end
  elseif key=='disk' or key=='clean' then
    if verb=='--status' then verb=args[4];if args[5] then return false end
    elseif args[4] then return false end
    if not verb or verb=='--json' then return {'clean','--status',verb} end
  elseif modes[key] then
    if modes[key][verb] then return {table.unpack(args,2)} end
    if not verb or verb=='--json' then
      local defaults={services='list',access='log',mcp='list',eval='list'}
      return {key,defaults[key] or 'status',verb}
    end
  else return nil end
  return false
end

local ranks={tools={'used'},failures={'failures'},expensive={'tokens','time'},mistakes={'mistakes'},bash={'bash'}}
local task_views={models=true,corrections=true,tasks=true}
local function parse(args)
  local i,name=2,args[2]
  if not name or name:sub(1,2)=='--' then name='dashboard' else i=3 end
  local opts={name=name,days=7,top=10,window=3,fleet=name=='fleet'}
  local numbers={['--days']=90,['--top']=100}
  if name=='impact' then numbers['--window']=30 end
  while args[i] do
    local flag,v=args[i],args[i+1]
    if flag=='--json' then opts.json=true
    elseif numbers[flag] then
      local n=integer(v,numbers[flag]);if not n then return nil,'invalid '..flag end
      opts[flag:sub(3)]=n;i=i+1
    elseif name=='impact' and flag=='--sha' and v and #v>=7 and #v<=64 and v:match('^%x+$') then
      opts.sha=v;i=i+1
    elseif name=='efficiency' and flag=='--session' and v and v:match('^[%w._:%-]+$') then
      opts.session_id=v;i=i+1
    else return nil,'invalid option' end
    i=i+1
  end
  local now=math.floor(host.now())
  opts.until_at=now+1
  opts.since=(math.floor(now/DAY)-opts.days+1)*DAY
  return opts
end

local function impact(opts,report)
  local markers,why
  if opts.sha then
    local at,err=dofile('lua/core/turnfeed.lua').commit_time(opts.sha)
    if not at then return nil,err end
    markers={{sha=opts.sha,at=at,at_source='commit'}}
  else markers,why=dashboard.markers(opts.since,opts.until_at) end
  local result={complete=not why,errors={why},changes={},window=opts.window,available=#markers,
    basis='Closed UTC days, excluding change date. Observational; changes may overlap.'}
  if #markers==0 then return result end
  local first=math.floor(markers[math.min(#markers,opts.top)].at/DAY)-opts.window
  local last=math.floor(markers[1].at/DAY)+opts.window+1
  local interval={since=math.max(0,first*DAY),until_at=math.min(last*DAY,opts.until_at),top=1}
  if interval.since>=interval.until_at then return nil,'invalid_change_time' end
  local history=report(interval)
  for i=1,math.min(#markers,opts.top) do
    local item=dashboard.compare(markers[i],opts.window,opts.until_at-1,history)
    result.changes[#result.changes+1]=item
    if item.state~='observed' then result.complete=false end
  end
  return result
end

function M.build(opts)
  local name=opts.name
  local r={schema='wa.analytics/v1',report=name,since=opts.since,until_at=opts.until_at,complete=true,errors={}}
  local function partial(why)
    r.errors[#r.errors+1]=why;r.complete=false
  end
  local function load(key,window)
    local ok,value=pcall(function() return module(key).snapshot(window) end)
    if not ok or not value then
      partial(key..'_unavailable');return {complete=false,daily={},unavailable=true}
    end
    if not value.complete then for _,why in ipairs(value.errors or {}) do partial(why) end;r.complete=false end
    return value
  end
  local function history(window)
    return dashboard.history(window,load('tools',window),load('tasks',window))
  end
  if name=='history' or name=='fleet' then
    r.history=history(opts)
    if not r.history.complete then partial('incomplete_history') end
  elseif name=='impact' then
    local data,why=impact(opts,history);if not data then return nil,why end
    r.impact=data
    if not data.complete then partial('incomplete_comparison') end
  elseif name=='recent' then
    local rows,why=module('tasks').recent(opts);if not rows then return nil,why end
    r.recent=rows
  elseif name=='dashboard' or ranks[name] or task_views[name] or name=='searches' then
    if name=='dashboard' or ranks[name] then
      local t=load('tools',opts);r.tools={totals=t.totals,unavailable=t.unavailable}
      for _,k in ipairs(ranks[name] or {'used','failures','tokens','time','mistakes','bash'}) do r.tools[k]=t[k] end
    end
    if name=='dashboard' or task_views[name] then
      local t=load('tasks',opts);r.tasks={totals=t.totals,unavailable=t.unavailable}
      if name~='corrections' then r.tasks.categories=t.categories;r.tasks.models=t.models end
    end
    if name=='dashboard' or name=='searches' then r.searches=load('search',opts) end
  else return nil,'unknown report' end
  return r
end

local function show(value,pattern)
  if type(value)~='number' then return '-' end
  return string.format(pattern or '%d',value)
end
local function percent(v) return type(v)=='number' and show(100*v,'%.1f%%') or '-' end
local function taskline(label,t)
  print(string.format('%s: %s tasks, %s answered, %s/%s verified passed (%s); $/success %s',
    label,show(t.tasks),show(t.answered),show(t.passed),show(t.verified),percent(t.success_rate),show(t.cost_per_success,'%.4f')))
end
local function line(label,t)
  print(string.format('%-16s %7s %7s %9s %6s %7s %7s %8s %9s',label,show(t.calls),percent(t.failure_rate),
    show(t.estimated_tokens),show(t.tasks),show(t.verified),show(t.passed),percent(t.success_rate),show(t.cost_per_success,'%.4f')))
end
local function render(r)
  print('WA analytics / '..r.report..'  '..os.date('!%Y-%m-%d',r.since)..' to '..os.date('!%Y-%m-%d',r.until_at-1)..' UTC  (- = unknown)')
  if not r.complete then print('Partial: '..table.concat(r.errors,', ')) end
  if r.history then
    local h=r.history
    print(string.format('%s: %d/%d nodes included',h.scope,h.included,#h.nodes))
    print('Node / day         calls    fail   ~tokens  tasks  graded  passed  success $/success')
    for _,n in ipairs(h.nodes) do
      if n.unavailable then print(n.name..': '..n.unavailable)
      else line(n.name..(n.complete and '' or ' *partial'),n.totals) end
    end
    for _,d in ipairs(h.daily) do line(d.day,d) end
    line('Total',h.totals)
  end
  if r.impact then
    print(r.impact.basis)
    if #r.impact.changes==0 then print('No recorded installs or fixes. Try impact --sha COMMIT.') end
    for _,c in ipairs(r.impact.changes) do
      print(string.format('%s %s %s: %d days each side (%s)',c.sha,c.source,os.date('!%Y-%m-%d',c.at),c.days,c.state))
      if c.before then
        print('                    calls    fail   ~tokens  tasks  graded  passed  success $/success')
        line('before',c.before);line('after',c.after);line('change',c.delta)
      end
    end
  end
  if r.recent then
    print('Run ID / date UTC / category / model / verdict')
    for _,t in ipairs(r.recent) do print(t.run_id,os.date('!%Y-%m-%d',t.at),t.category,t.model,
      t.verdict==true and 'pass' or t.verdict==false and 'fail' or 'unverified') end
  end
  local t=r.tools
  if t and t.totals then
    print(string.format('Tools: %d calls in %d sessions; %d/%d failed (%s)',t.totals.calls,t.totals.sessions,
      t.totals.failures,t.totals.attempts,percent(t.totals.failure_rate)))
    local titles={used='Most used',failures='Highest failure rate',time='Elapsed time',tokens='Estimated result tokens',
      mistakes='Probable mistakes',bash='Bash native candidates (observed programs only)'}
    for _,key in ipairs({'used','failures','tokens','time','mistakes','bash'}) do
      if t[key] then
        print(titles[key]..'  |  calls  sessions  failed/attempts  rate  ~tokens  ms')
        if #t[key]==0 then print('  (none observed)') end
        for _,b in ipairs(t[key]) do print('  '..b.name,b.calls,b.sessions,b.failures..'/'..b.attempts,
          percent(b.failure_rate),show(b.estimated_tokens),show(b.ms)) end
      end
    end
  end
  if r.searches and r.searches.totals then
    local s=r.searches
    print('No later call: '..s.totals.unused..'/'..s.totals.searches..' impressions (exact / keyword / sessions)')
    for _,b in ipairs(s.rows) do print('  '..b.name,b.unused_exact,b.unused_keyword,b.sessions) end
  end
  if r.tasks and r.tasks.totals then
    local b=r.tasks.totals
    taskline('Ordinary',b)
    print('Correction signals: '..percent(b.correction_rate)..'; intervention signals: '..percent(b.intervention_rate)
      ..'; verified: '..percent(b.verification_coverage)..'; priced: '..percent(b.cost_coverage))
    for _,m in ipairs(r.tasks.models or {}) do
      for _,c in ipairs(m.categories) do taskline('  '..m.model..' / '..c.category,c) end
    end
  end
end

local function verdict(args)
  local last=#args
  if args[last]=='--json' then last=last-1 end
  if (last~=4 and last~=5) or (args[4]~='pass' and args[4]~='fail') then return refuse('verdict RUN_ID pass|fail [CATEGORY]') end
  local item,why=module('tasks').verdict(args[3],args[4]=='pass',last==5 and args[5] or nil)
  if not item then return refuse(why) end
  print(json.encode(item));return nil,0
end

function M.run(args)
  local key=args[2]
  if key=='--help' or key=='help' or key=='-h' then print(usage);return nil,0 end
  if key=='verdict' then return verdict(args) end
  local route=legacy(args)
  if route==false then return refuse('only report modes are available here') end
  if route then return route end
  local opts,why=parse(args);if not opts then return refuse(why) end
  if key=='reports' then print(opts.json and json.encode({usage=usage,reports=catalog}) or usage..'\n\n'..table.concat(catalog,'\n'))
  elseif key=='efficiency' then
    local text,data=dofile('lua/core/efficiency.lua').report({session_id=opts.session_id,hours=opts.days*24})
    print(opts.json and json.encode(data) or text)
  elseif key=='lessons' then print(json.encode(dofile('lua/core/lessons.lua').stats()))
  elseif key=='journal' then print(json.encode(dofile('lua/core/journal.lua').read({view='incidents'})))
  elseif key=='fleetview' then print(json.encode(dofile('lua/core/fleetview.lua').view()))
  elseif key=='patches' then print(json.encode(dofile('lua/core/patch_audit.lua').report(opts.days*24)))
  else
    local r,err=M.build(opts);if not r then return refuse(err) end
    if opts.json then print(json.encode(r)) else render(r) end
    if r.tools and r.tools.unavailable or r.tasks and r.tasks.unavailable or r.searches and r.searches.unavailable then return nil,1 end
  end
  return nil,0
end
return M
