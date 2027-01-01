-- Scratch-only. The fleet seam is a synthetic roster; never contact real peers.
local guard=dofile('scripts/lib/test-home-guard.lua')
local why=guard.reason({home=os.getenv('WASM_AGENT_HOME') or '',root=os.getenv('WA_ROW_SCRATCH_ROOT'),
  scratch=os.getenv('GATE_ROOT') or os.getenv('TMPDIR') or ''})
assert(not why,why)
local memory=dofile('lua/core/memory.lua'); memory.setup()
local hub=dofile('lua/core/analytics.lua')
local dash=dofile('lua/core/analytics_dashboard.lua')
local json=dofile('lua/vendor/json.lua')
local checks=0
local function check(ok,label) assert(ok,label);checks=checks+1 end
local function run(...)
  local lines,save={},print
  print=function(s) lines[#lines+1]=s end
  local ok,route,code=pcall(hub.run,{'analytics',...})
  print=save
  assert(ok,route)
  return table.concat(lines,'\n'),route,code
end
for _,case in ipairs({{'stats','stats'},{'counters','counters'},{'misses','counters --tool-misses'},
  {'disk','clean --status'},{'factory','factory status'},{'eval','eval list'},{'features','features json'},
  {'services','services list'},{'turns','turns'},{'events','events'}}) do
  local _,route=run(case[1],'--json')
  check(route and table.concat(route,' ')==case[2]..(case[1]=='features' and '' or ' --json'),case[1])
end
for _,args in ipairs({{'factory','deploy'},{'events','--json','record'},{'services','stop','x'},
  {'turns','fixed'},{'features','canary'},{'eval','run'},{'disk','--pin','xx'},{'verdict','missing','maybe'},
  {'fleet','--days','91'},{'tools','--top','0'},{'impact','--sha','bad;echo'}}) do
  local _,route,code=run(table.unpack(args))
  check(not route and code==2,'refuse '..args[1])
end
local intro=run('--help')
check(intro:find('fleet',1,true) and intro:find('verdict',1,true),'help')
local ctx={session_id=memory.start_session('','analytics test',{user_id='master'}),user_id='master'}
local tools=dofile('lua/core/tools.lua')
local answer=tools.dispatch(memory,'run',{code=[=[
  await searchTools('select:time,read'); await tools.time({});
  await tools.bash({command:'echo PRIVATE_ARGUMENT'}); return 1;
]=]},'master',ctx)
check(answer.ok,'real run: '..json.encode(answer):sub(1,300))
local summary,_,code=run('--json')
local r=json.decode(summary)
check(code==0 and r.report=='dashboard' and r.tools.totals.calls>=2,summary:sub(1,500))
check(r.searches.totals.searches==2 and r.searches.totals.unused==1 and r.searches.rows[1].name=='read',summary:sub(1,500))
check(r.tools.bash[1] and r.tools.bash[1].name=='echo','bash executable observed')
check(not summary:find('PRIVATE_ARGUMENT',1,true) and not summary:find(ctx.session_id,1,true),'no raw arguments or session')
local audit=dofile('lua/core/analytics_tools.lua')
check(audit.failure_code({error='invalid_arguments: private'})=='invalid_arguments' and
  audit.failure_code({error='private'})==nil,'nested failure codes are allowlisted')
for _,name in ipairs({'tools','failures','expensive','mistakes','bash','tasks','corrections','models','searches','recent','history','impact'}) do
  local text,_,exit=run(name,'--days','1')
  check(exit==0 and text:find('WA analytics / '..name,1,true),name)
end
local day=86400
local now=math.floor(host.now())
local today=now-now%day
local opts={schema=dash.schema,since=today-3*day,until_at=now+1,fleet=true}
local published=dash.serve(opts)
check(published.schema==dash.schema and published.rows[1].calls>=2,'local projection')
check(not json.encode(published):find('echo',1,true) and not published.nodes,'no names or recursive fetch')
check(dash.serve({schema=dash.schema,since=today-90*day,until_at=now+1}).error,'90-date cap')
check(dash.serve({schema=dash.schema,since=today+1,until_at=now+1}).error,'midday start')
local function date(n) return os.date('!%Y-%m-%d',today-n*day) end
local peers={{local_node=true,node_id='self'},{node_id='ok'},{node_id='ok'},{node_id='off',online=false},
  {node_id='old'},{node_id='broken'},{node_id='refused'}}
local requests=0
local network={node_name=function() return 'self' end,list=function(o)
  assert(not o.cached and o.live_capabilities==false);return peers end,
  remote_call=function(node,verb,args)
    requests=requests+1
    assert(verb=='analytics' and not args.fleet and args.since==opts.since)
    if node=='old' then return {schema='old'} end
    if node=='refused' then error('private peer error') end
    local row={day=date(3),calls=8,attempts=7,failures=1,tasks=3,answered=2,verified=2,passed=1,
      corrections=0,interventions=0,content='PRIVATE_ARGUMENT'}
    return {schema=dash.schema,since=args.since,until_at=args.until_at,complete=true,
      rows=node=='broken' and {row,row} or {row}}
  end}
local t={complete=true,daily={[date(3)]={calls=3,attempts=3,failures=1},[date(2)]={calls=99},[date(1)]={calls=2,attempts=2,failures=0}}}
local tasks={complete=true,daily={[date(3)]={tasks=1,verified=1,passed=1,cost_usd=10},
  [date(1)]={tasks=5,verified=1,passed=0,cost_usd=2}}}
local h=dash.history(opts,t,tasks,network)
check(requests==4 and #h.nodes==6 and h.included==2 and not h.complete,'one request per online peer')
check(h.nodes[3].unavailable=='offline' and h.nodes[4].unavailable and h.nodes[5].unavailable,'named gaps')
check(h.daily[1].calls==11 and h.daily[1].failure_rate==0.2 and h.daily[1].success_rate==2/3,'weighted by denominators')
check(h.totals.cost_usd==nil and not h.totals.cost_per_success and h.daily[4].unobserved,'missing cost or day never zero')
check(not json.encode(h):find('PRIVATE_ARGUMENT',1,true) and not json.encode(h):find('private peer',1,true),'peer allowlist')
local comparison=dash.compare({at=today-2*day+120},3,now,h)
check(comparison.days==1 and comparison.before.calls==11 and comparison.after.calls==2 and comparison.delta.calls==-9,'equal windows excluding cutover and today')
check(comparison.delta.success_rate==-2/3 and comparison.state=='partial','rate delta')
check(dash.compare({at=today-day},1,now,h).state=='awaiting full days','no future data')
local ledger=dofile('lua/core/event_ledger.lua')
ledger.setup()
local sql=dofile('lua/core/sql_answer.lua')
assert(sql.run('sql_exec',[[INSERT INTO ledger_events(kind,step,result,sha,at) VALUES
  ('land','install-verified','green','abc12345',?),('land','installed','green','deadbeef',?)]],{today-2*day,today-day}))
local markers=dash.markers(opts.since,opts.until_at)
check(#markers==1 and markers[1].sha=='abc12345','only verified installs')
local result=json.decode((run('impact','--json')))
check(result.impact.changes[1].state=='insufficient data','empty comparison not a win')
print('analytics hub ok ('..checks..' checks)')
