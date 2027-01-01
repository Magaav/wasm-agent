-- Real schema, real run/message identity and telemetry payloads, no provider.
local json=dofile('lua/vendor/json.lua')
local memory=dofile('lua/core/memory.lua'); memory.setup()
local telemetry=dofile('lua/core/telemetry.lua'); telemetry.setup()
local sql=dofile('lua/core/sql_answer.lua')
local checks=0
local function check(test,name) assert(test,name); checks=checks+1 end
local function null(value) return value~=nil and json.encode(value)=='null' end
local function exec(stmt,params) assert(sql.run('sql_exec',stmt,params)) end
local function query(stmt,params) return assert(sql.run('sql_query',stmt,params)) end
local function module() return dofile('lua/core/analytics_tasks.lua') end
local tasks=module()
local midnight=1735776000 -- 2025-01-02 00:00 UTC
local opts={since=midnight-10,until_at=midnight+50,top=10}
local empty=assert(tasks.snapshot(opts))
check(empty.complete and empty.totals.tasks==0 and json.encode(empty.daily)=='{}','empty ledger')
for _,field in ipairs({'success_rate','cost_per_success','correction_rate','intervention_rate','answered_rate'}) do
  check(null(empty.totals[field]),'empty '..field)
end
check(#query("SELECT name FROM sqlite_master WHERE name='analytics_task_verdicts'")==0,'no DDL on read')
local sid=memory.start_session('','chat')
local secret='PRIVATE-CANARY-FIXTURE'
local function message(session,id,at,text,trace,phase)
  memory.append_turn(session,{id=id,role='user',content=text,trace=trace,phase=phase})
  exec('UPDATE messages SET created_at=? WHERE id=?',{at,id})
end
local function event(session,id,at,kind,phase,payload,span)
  telemetry.event(session,id,span or id..'-'..kind,kind,phase,payload,at)
end
local function run(session,id,at,extra)
  extra=extra or {}
  event(session,id,at,'run','start',{})
  local trace=extra.trace or {}
  if not extra.legacy then
    trace[#trace+1]={kind='run_counts',version=1,run_id=id,model_calls=0,complete=false,started_at=at}
  end
  message(session,id,at,extra.text or secret,trace,extra.phase)
  event(session,id,at+1,'model_call','start',{model=extra.model or 'test-a'})
  if extra.steer then extra.steer(session,id,at+1) end
  if extra.tool then event(session,id,at+1,'tool','start',{name=extra.tool,arguments=secret}) end
  if extra.pending then return end
  local usage=telemetry.normalize({input_tokens=5,output_tokens=3,cache_read_tokens=0},{input=1000000,output=1000000})
  event(session,id,at+2,'model_call','end',{ok=not extra.failed,error=secret,normalized=extra.usage or usage,
    transport_failed_attempts=extra.retries})
  if not extra.failed then
    memory.record_run(id,session,'completed','answered',secret)
    exec('UPDATE runs SET started_at=? WHERE id=?',{at+3,id})
    event(session,id,at+3,'step','end',{outcome='answered',assistant_message_id=host.uuid()})
  end
  event(session,id,at+4,'run','end',{ok=not extra.failed,ms=extra.ms or 300})
end
local function steering(session,run_id,at,source,key,text)
  local id=host.uuid()
  message(session,id,at,text,{{kind='steering',state='read',id=id,run_id=run_id}})
  exec([[INSERT INTO steering_inbox(id,owner,session_id,run_id,request_key,text,attribution,state,created_at)
         VALUES(?,'master',?,?,?,?,?,'read',?)]],{id,session,run_id,key,text,source,at})
end
run(sid,'ordinary-a',opts.since,{tool='edit',steer=function(s,r,at)
  steering(s,r,at,'','cli:1',secret)
  steering(s,r,at,s,'tui:2',secret)
  message(s,host.uuid(),at,'Wrong! '..secret,nil,'session_update')
end})
run(sid,'ordinary-b',midnight,{legacy=true,text='No, that is wrong. '..secret,failed=true,ms=600,
  steer=function(s,r,at)
    steering(s,r,at,'other-session','from-agent','Wrong! '..secret)
    event(s,r,at,'step','end',{outcome='steering_boundary'})
    event(s,r,at,'run','stopped',{})
  end})
run(sid,'ordinary-c',midnight+10,{model='test-b',tool='web_search',steer=function(s,r,at)
  message(s,host.uuid(),at,'also include '..secret,{{kind='run_counts',run_id=r,model_calls=1}})
end})
run(sid,'wake',midnight+20,{trace={{kind='self_wake',reason=secret}}})
run(sid,'completion',midnight+25,{text='[Child completion notice] '..secret})
run(sid,'update',midnight+30,{phase='session_update'})
run(sid,'outside',opts.until_at)
local child=memory.start_session('','subagent',{parent_session_id=sid})
run(child,'child-run',midnight)
run(memory.start_session('','canary: chat'),'canary',midnight)
run(memory.start_session('remote','remote'),'remote',midnight)
message(sid,'replica',midnight,secret)
memory.record_run('replica',sid,'completed','answered',secret)
event(sid,'orphan',midnight,'run','end',{ok=true,ms=100})
local initial=assert(tasks.snapshot(opts))
local t=initial.totals
check(initial.complete and t.tasks==3 and t.answered==2 and t.answered_rate==2/3,'ordinary cohort, failure without runs row')
check(t.verified==0 and t.passed==0 and null(t.success_rate) and null(t.cost_per_success),'answered is not a verdict')
check(t.reader_steering==1 and t.agent_steering==1 and t.stopped==1 and t.mid_run_heuristics==1,'distinct steering sources')
check(t.interventions==2 and t.corrections==1 and t.intervention_rate==2/3 and t.correction_rate==1/3,'deduplicated rates')
for _,id in ipairs({'missing','child-run','completion','wake','update','orphan','replica','remote','canary'}) do
  local v,why=tasks.verdict(id,true)
  check(v==nil and why=='not_a_settled_local_task','refuse '..id)
end
check(not tasks.verdict('ordinary-a',1) and not tasks.verdict('ordinary-a',false,secret),'validate before write')
check(assert(tasks.verdict('ordinary-a',true)).category=='coding','auto category')
check(assert(tasks.verdict('ordinary-b',false,'review')).passed==false,'explicit failure')
local snap=assert(module().snapshot(opts)); t=snap.totals
check(t.verified==2 and t.passed==1 and t.success_rate==0.5 and t.verification_coverage==2/3,'local labels survive reload')
check(t.tokens==24 and t.avg_latency_ms==400 and t.cost_usd==24 and t.cost_per_success==24,'all spend per verified pass')
check(snap.daily['2025-01-01'].passed==1 and snap.daily['2025-01-02'].tasks==2,'UTC day keys')
check(snap.models[1].model=='test-a' and snap.models[1].avg_latency_ms==450 and snap.models[1].tokens==16
  and snap.models[1].cost_per_success==16 and snap.models[1].categories[1].passed==1,'model and category')
check(snap.categories[2].category=='research' and snap.categories[3].category=='review','category ranking')
local list=assert(tasks.recent(opts))
check(#list==3 and list[1].run_id=='ordinary-c' and null(list[1].verdict) and list[2].verdict==false
  and list[3].verdict==true and list[2].category=='review','recent eligible only')
local aggregate=json.encode(snap)
for _,s in ipairs({secret,sid,'ordinary-a','other-session','cli:1','that is wrong'}) do
  check(not aggregate:find(s,1,true),'private aggregate')
end
check(not json.encode(list):find(secret,1,true),'private recent')
assert(tasks.verdict('ordinary-a',false))
t=assert(tasks.snapshot(opts)).totals
check(t.verified==2 and t.passed==0 and t.success_rate==0 and null(t.cost_per_success),'replace, not duplicate')
assert(tasks.verdict('ordinary-a',true))
local clipped=assert(tasks.snapshot({since=opts.since,until_at=midnight+2,top=1}))
check(not clipped.complete and #clipped.errors>0 and clipped.totals.tasks==2
  and clipped.totals.partial_tasks==1 and clipped.totals.cost_coverage==0.5
  and clipped.totals.observed_cost_usd==8 and null(clipped.totals.cost_per_success),'exclusive end clips failed attempt')
check(clipped.daily['2025-01-01'].cost_per_success==8 and #clipped.categories==1,'complete day remains usable')
local window={since=midnight+60,until_at=midnight+100,top=2}
run(sid,'priced',midnight+60,{usage={known=true,prompt=4,output=2,list_cost_known=true,list_cost=2}})
run(sid,'unpriced',midnight+70,{usage={known=true,prompt=4,output=2,cost_known=false}})
local pricing=assert(tasks.snapshot(window)).totals
check(pricing.usage_coverage==1 and pricing.cost_coverage==0.5 and pricing.tokens==12 and null(pricing.cost_usd)
  and pricing.list_priced_calls==1 and pricing.observed_cost_usd==2,'coverage and provider list price fallback')
run(sid,'unknown',midnight+80,{usage=telemetry.normalize(nil),model='sk-'..secret})
run(sid,'pending',midnight+90,{pending=true})
local partial=assert(tasks.snapshot(window)); t=partial.totals
check(not partial.complete and #partial.errors>0 and t.missing_usage==2 and t.usage_coverage==0.5
  and null(t.tokens) and null(t.cost_usd) and t.observed_tokens==12,'missing usage and in-flight tasks not zeros')
check(not tasks.verdict('pending',true),'in-flight is not eligible')
local recent=assert(tasks.recent(window))
check(#recent==2 and recent[1].run_id=='unknown' and recent[1].model=='unknown'
  and not json.encode(partial):find(secret,1,true),'recent bound, credential-shaped metadata suppressed')
run(sid,'retries',midnight+100,{retries=1})
local retry=assert(tasks.snapshot({since=midnight+100,until_at=midnight+110,top=1}))
check(not retry.complete and null(retry.totals.cost_usd),'failed transport attempts have uncertain cost')
run(sid,'paged',midnight+110,{steer=function(s,r,at)
  for i=1,265 do event(s,r,at,'tool','start',{name='read',arguments=secret},host.uuid()) end
  event(s,r,at,'summary','end',{model='compact',normalized={known=true,prompt=3,output=2,cost_known=true,cost=1}})
end})
local last={since=midnight+110,until_at=midnight+200,top=1}
local page=assert(tasks.snapshot(last))
check(page.complete and page.totals.tasks==1 and page.totals.calls==2 and page.models[1].model=='test-a'
  and page.models[1].tokens==13 and page.models[1].cost_usd==9,'one task across pages, compactor spend included')
exec("UPDATE harness_events SET payload=? WHERE run_id='paged' AND kind='model_call' AND phase='end'",{secret})
local broken=assert(tasks.snapshot(last))
check(not broken.complete and null(broken.totals.cost_usd) and not json.encode(broken):find(secret,1,true),'malformed usage')
local native=host.sql_query
host.sql_query=function() error(secret) end
local result,why=tasks.snapshot(opts)
host.sql_query=native
check(not result and why=='task_ledger_unavailable','do not surface database diagnostics')
print('analytics tasks ok ('..checks..' checks)')
