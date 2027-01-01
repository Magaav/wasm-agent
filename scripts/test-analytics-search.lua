-- Scratch ledger only. Exercise the actual native/component search loops, not a
-- reconstruction from the script, its output, or the tool span journal.
local guard = dofile('scripts/lib/test-home-guard.lua')
local why = guard.reason({home=os.getenv('WASM_AGENT_HOME') or '', root=os.getenv('WA_ROW_SCRATCH_ROOT'),
  scratch=os.getenv('GATE_ROOT') or os.getenv('TMPDIR') or ''})
assert(not why,why)
local memory = dofile('lua/core/memory.lua'); memory.setup()
local tools = dofile('lua/core/tools.lua')
local script = dofile('lua/core/codemode.lua')
local stats = dofile('lua/core/analytics_search.lua')
local json = dofile('lua/vendor/json.lua')
local sql = dofile('lua/core/sql_answer.lua')
local checks = 0
local function check(ok,label) assert(ok,label); checks=checks+1 end
local function session(objective)
  return {session_id=memory.start_session('',objective or 'discovery',{user_id='master'}),role='master',user_id='master'}
end
local a,b=session(),session()
local now = math.floor(host.now())
local function snapshot(top,since,until_at)
  return assert(stats.snapshot({since=since or now-60,until_at=until_at or now+60,top=top or 100}))
end
check(#snapshot().rows==0 and snapshot().totals.searches==0,'no backfill or schema needed')
local catalog = {}
local secret = 'ghp_'..string.rep('Z',32)
for _,name in ipairs({'alpha','bravo','charlie','zblocked',secret}) do
  catalog[#catalog+1]={type='function',['function']={name=name,description='needle_private',
    parameters={type='object',properties={}}}}
end
local function execution(name)
  return {scope='workspace_policy_only',workspace_binding='not_applicable',
    status=name=='zblocked' and 'blocked' or 'not_blocked'}
end
-- Dispatch is the seam the parent tools.lua calls. Use a separate dofile here
-- to test ordered matching even within one script and one wall-clock tick.
local function dispatch(name)
  stats.called(a,name)
  return {ok=true,text='output_private'}
end
local component = (os.getenv('WA_CODEMODE_COMPONENT_WASM') or '')~=''
script.seam_override=function() return component, component and 'active_component' or 'seam_disabled' end
local code = [=[
  await tools.alpha();
  await searchTools('select:alpha,bravo,bravo');
  await searchTools('needle_private',{limit:2});
  await describeTool('alpha');
  await searchTools({names:['bravo','missing_private']});
  await tools.alpha();
  await searchTools({names:['alpha']});
  await searchTools({query:'alpha',limit:1});
  await searchTools('*'); await searchTools(''); await searchTools();
  await searchTools('select:wait,results,zblocked,showCall');
  await searchTools('showCall',{limit:1});
  await searchTools('select:ghp_]=]..string.rep('Z',32)..[=[');
  return 1;
]=]
local answer = script.run(memory,{code=code},'master',a,catalog,function() return catalog end,dispatch,execution)
check(answer.ok,'sandbox: '..json.encode(answer):sub(1,300))
check((type(answer.sandbox_calls)=='number')==component,'requested backend actually executed')
local report=snapshot()
local t=report.totals
check(report.complete and t.searches==8 and t.unused==5 and t.exact==5 and t.keyword==3,
  'only the returned visible tools, once per search: '..json.encode(report))
check(#report.rows==2 and report.rows[1].name=='bravo' and report.rows[1].unused==3,'rank unused first')
local alpha=report.rows[2]
check(alpha.name=='alpha' and alpha.searches==5 and alpha.unused_exact==1 and alpha.unused_keyword==1,
  'actual dispatch closes earlier impressions only')
check(#snapshot(1).rows==1 and snapshot(1).totals.searches==8,'top does not truncate totals')

local function search(ctx,args,role)
  return tools.dispatch(memory,'tool_search',args,role or 'master',ctx)
end
local mixed=search(b,{names={'time','time','integrate','tool_call','missing_private'}})
check(mixed.matches==1 and #mixed.missing==3,'facade still answers mixed requests')
check(search(b,{query='time',limit=1}).tools[1].name=='time','facade keyword rank')
check(search(b,{query='time',limit=0}).error~=nil,'invalid request')
search(a,{names={'time'}})
local scoped=session()
search(scoped,{names={'time'}},'guest')
for _,flag in ipairs({'subagent','peer','peer_call','remote','hidden'}) do
  scoped[flag]=flag=='subagent' and {allowed={time=true,tool_search=true}} or true
  search(scoped,{names={'time'}})
  scoped[flag]=nil
end
search(session('remote'),{names={'time'}})
report=snapshot()
check(report.totals.searches==11 and report.totals.sessions==2 and report.rows[2].name=='time'
  and report.rows[2].sessions==2 and report.rows[2].exact==2 and report.rows[2].keyword==1,
  'facade pages, exclusions and distinct session reach: '..json.encode(report))
local stored=json.encode(assert(sql.run('sql_query','SELECT * FROM tool_search_hits')))
for _,label in ipairs({a.session_id,b.session_id,'needle_private','missing_private','output_private',secret}) do
  check(not stored:find(label,1,true) and not json.encode(report):find(label,1,true),'no raw ids, secrets, query or output')
end
b.run_id='resumed'
stats.called(b,'time')
a.peer_call=true; stats.called(a,'time'); a.peer_call=nil
check(snapshot().totals.unused==6,'cold run recovers open hits; peer calls do not match')
local query,exec=host.sql_query,host.sql_exec
local calls=0
host.sql_query=function(...) calls=calls+1; return query(...) end
host.sql_exec=function(...) calls=calls+1; return exec(...) end
stats.called(b,'time');stats.called(b,'read');stats.called(a,'write')
host.sql_query,host.sql_exec=query,exec
check(calls==0,'no SQL on unrelated dispatches or repeated calls')
stats.called(a,'bravo')
check(#snapshot().rows==2 and snapshot().totals.unused==3,'fully converted tools leave the ranking')

local function exec_sql(statement,params) return assert(sql.run('sql_exec',statement,params)) end
exec_sql([[UPDATE tool_search_hits SET at=?,called_at=? WHERE name='bravo']],{now-5,now-3})
check(snapshot(10,now-5,now-3).totals.unused==3 and snapshot(10,now-5,now-2).totals.unused==0
  and snapshot(10,now-4,now-2).totals.searches==0,'inclusive since, exclusive until for both events')
exec_sql('UPDATE tool_search_hits SET at=? WHERE seq=1',{now-31*86400})
search(a,{names={'time'}})
check(#assert(sql.run('sql_query','SELECT 1 FROM tool_search_hits WHERE seq=1'))==0
  and not snapshot(10,now-31*86400).complete,'retention and partial coverage')
exec_sql([[CREATE TRIGGER reject_hit BEFORE INSERT ON tool_search_hits
  BEGIN SELECT RAISE(ABORT,'private failure text'); END;]])
local refused=search(a,{names={'time'}})
check(refused.matches==1 and not snapshot().complete and not json.encode(snapshot()):find('private failure text',1,true),
  'measurement failure never affects discovery or discloses SQL errors')
print('analytics search ok ('..checks..' checks; '..(component and 'component' or 'native')..')')
