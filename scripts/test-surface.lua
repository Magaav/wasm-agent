-- No desktop or network required. Exercise the real catalogue, CodeMode
-- argument contract, role/binding walls and receipts against a fake supervisor.
local json=dofile('lua/vendor/json.lua')
local contract=dofile('lua/core/json_contract.lua')
local tools=dofile('lua/core/tools.lua')
local surface=dofile('lua/core/surface.lua')
local checks=0
local function check(ok,label)
  assert(ok,label)
  checks=checks+1
end
local function send(a,ctx,role,memory)
  return tools.dispatch(memory,'surface',a,role or 'master',ctx or {session_id='A'})
end
local params=assert(tools.parameters('surface','master'))
check(tools.snippet('surface') and not tools.parameters('surface','guest'),'master discovery only')
local inspect={action='inspect'}
local text='literal <&> $(date) 🐦'
local draw={action='draw',ms=2000,view={800,600},layers={
  {kind='spot',at={250,300},radius=40,dim=.2},
  {kind='arrow',at={95,120},to={225,225},draw=250},
  {kind='circle',at={525,200},radius=40},
  {kind='box',at={640,75},to={735,220}},
  {kind='ink',points={{125,312},{350,230},{700,450}},width=5,color='#ff66bb',start=50,draw=250},
  {kind='label',at={270,400},text=text,['end']=1700}}}
local mesh={kind='mesh',at={400,300},radius=120,color='#70f6d7',camera=3,light=-45,spin=800,start=100,['end']=900}
local crystal={action='draw',ms=1000,layers={{kind='label',text=text,at={50,50}},mesh}}
for _,a in ipairs({inspect,draw,crystal,{action='targets'},{action='halo',ms=500},{action='cancel',op='op-1'}}) do
  local node,why=contract.validate(params,json.encode(a))
  check(node,why)
  check(not surface.validate(a),a.action)
end
-- Use the same interpreter and GI imports as the shipped adapter. On a
-- non-adapter host still exercise every contract and supervisor check below.
if host.platform().os=='linux' then
  local result=json.decode(host.exec('/usr/bin/python3 -I -B scripts/test-surface-wayland.py','',10))
  if result.code==127 or (result.stdout or ''):find('surface_needs_gtk4_layer_shell_gi_cairo',1,true) then
    print('SKIP Surface pixels: Python/GTK4 layer-shell GI bindings absent')
  else
    check(result.code==0 and (result.stdout or ''):find('surface Wayland ok',1,true),json.encode(result))
    print(result.stdout)
  end
else
  print('SKIP Surface pixels: not a Linux adapter host')
end
-- WA_SCRIPT uses a fresh, uninitialised DB. Exercise the node's actual receipt SQL.
assert(json.decode(host.sql_exec('CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY,value TEXT NOT NULL)','[]')).ok)
local launches,reads,cancels,waits=0,0,0,0
local remaining=5000
local updates,elapsed,old,reply=0,10,false,nil
local request
local out=''
local state='running'
local os_name='linux'
host.platform=function() return {os=os_name} end
host.operation=function(verb,raw)
  local a=json.decode(raw)
  assert(a.owner=='surface:'..a.session and not a.node_scope)
  if verb=='surface_circles' then
    updates=updates+1
    assert(a.id=='op-1' and a.session=='A' and a.layers[1].radius==40)
    return reply or json.encode({queued=true,operation_id=a.id,state='painted'})
  end
  if old and verb=='surface_start' then return '{"error":"unknown_operation_action"}' end
  if verb=='start' or verb=='surface_start' then
    assert(old or (verb=='surface_start')==(json.decode(a.stdin).action=='draw'))
    launches=launches+1
    request=a
    return json.encode({operation_id='op-'..launches,state='accepted'})
  end
  if a.session~='A' then return json.encode({error='operation_not_yours'}) end
  if verb=='wait' then waits=waits+1 end
  if verb=='read' then
    reads=reads+1
    return json.encode({content=out})
  end
  if verb=='cancel' then cancels=cancels+1; state='cancelled' end
  -- The runner stamps the current task owner, not the caller's owner hint.
  -- Both the overlay and unrelated bash in one turn have this SAME owner.
  return json.encode({session=a.session,owner='run:27354',operation_id=a.id,state=state,
    elapsed_ms=elapsed,remaining_ms=remaining,output_bytes=#out,ok=state=='completed',settled=state~='running'})
end
check(send(inspect,nil,'guest').error=='forbidden_for_role:guest','no guest')
check(send(inspect,{peer_call=true,session_id='A'}).error=='surface_local_only','no peer')
check(send(inspect,{subagent={allowed={surface=true}},session_id='A'}).error=='surface_local_only','no child')
check(send(inspect,{}).error=='surface_session_required','no anonymous owner')
local bound={session_workspace=function()return {required=true,state='allocated',worktree='/bound'} end}
check(send(inspect,nil,nil,bound).error=='workspace_execution_context_unsupported','bound workspace')
for _,platform in ipairs({'windows','macos','android','unknown'}) do
  os_name=platform
  check(send(inspect).error=='surface_unsupported_platform' and send(crystal).error=='surface_unsupported_platform',platform)
end
os_name='linux'
for _,a in ipairs({{action='halo',ms=60001},{action='targets',ms=1},{action='draw',layers={}},
  {action='cancel',op='../op-1'},{action='status',op='op-1',ms=750},
  {action='halo',ms=0/0},{action='halo',ms=false},{action='halo',monitor='HDMI'},
  {action='inspect',layers={}},{action='draw',layers={draw.layers[1],draw.layers[1]}},
  {action='draw',layers={draw.layers[3]},view={400,400}}}) do
  check(surface.validate(a),'bad request')
end
for _,l in ipairs({{kind='path'},{kind='ink',points={{1,2},{1,2}}},
  {kind='box',at={1,2},to={1,100}},{kind='spot',at={10,10},radius=10,dim=.99},
  {kind='label',at={1,2},text='abc\n'},{kind='circle',at={10,20},radius=12,color='red'},
  {kind='label',at={1,2},text='hi',font='typo'},{kind='ink',points={{1,2},{2,3}},start=1,draw=8000},
  {kind='arrow',at={1,2},to={2,3},['end']=false}}) do
  check(send({action='draw',layers={l}}).error=='surface_invalid','bad layer')
end
for field,value in pairs({camera=2.49,light=181,spin=801,draw=100,shader='x',vertices={},code='x',device='x'}) do
  local invalid={}
  for k,v in pairs(mesh) do invalid[k]=v end
  invalid[field]=value
  check(send({action='draw',layers={invalid}}).error=='surface_invalid','mesh '..field)
end
for _,bad in ipairs({{camera=8},{light=-181},{spin=599},{spin=600.5},{camera=0/0},{spin=false}}) do
  bad.kind,bad.radius,bad.at='mesh',20,{50,50}
  check(surface.validate({action='draw',layers={bad}}),'mesh bounds')
end
check(send({action='draw',layers={mesh,mesh}}).error=='surface_invalid','one mesh')
check(send({action='circles',op='op-1',layers={mesh}}).error=='surface_invalid','no mesh appends')
check(launches==0,'refusal before launch')
local result=send(draw)
check(result.state=='starting' and result.op=='op-1' and launches==1 and waits==12,'bounded, no false paint/retry')
check(request.cwd=='/' and request.program=='/usr/bin/env' and not request.command and request.timeout_seconds==7,'fixed runner')
check(json.decode(request.stdin).layers[6].text==text and not json.encode(request.args):find(text,1,true),'data only')
check(request.args[#request.args]==dofile('lua/core/surface_wayland.lua'),'shipped presenter')
local circles={action='circles',op=result.op,layers={draw.layers[3]}}
check(contract.validate(params,json.encode(circles)),'catalogue circles')
check(send(circles,nil,'guest').error=='forbidden_for_role:guest','guest update')
check(send(circles,{session_id='B'}).error=='surface_not_owned','wrong session')
check(send({action='circles',op='op-2',layers=circles.layers}).error=='surface_not_owned','ordinary op')
for _,layers in ipairs({{}, {draw.layers[2]}, {draw.layers[3],draw.layers[1]},
  {{kind='circle',at={1,2},radius=1,width=1}},{{kind='circle',at={801,1},radius=2}},
  {{kind='circle',at={1,2},radius=0}},{{kind='circle',at={1,2},radius=0/0}}}) do
  check(send({action='circles',op=result.op,layers=layers}).error=='surface_invalid','invalid circles')
end
check(send({action='circles',op=result.op,layers=circles.layers,ms=500}).error=='surface_invalid','no renewal')
elapsed=2000
check(send(circles).error=='surface_closed' and updates==0,'expired despite running')
elapsed=10
remaining=0
check(send(circles).error=='surface_closed' and updates==0,'operation deadline')
remaining=5000
local queued=send(circles)
check(queued.queued and queued.op==result.op and not queued.state and updates==1,'queued only')
reply='{"operation_id":"op-2","queued":true}'
check(send(circles).error=='surface_delivery_unknown' and updates==2,'no replay')
reply='{"error":"surface_closed"}'
check(send(circles).error=='surface_closed' and updates==3,'cancel race')
local cancel={action='cancel',op=result.op}
local before=reads
check(send(cancel,{session_id='B'}).error=='operation_not_yours','another session')
check(send({action='status',op='op-2'}).error=='surface_not_owned','no read of same-run bash')
check(send({action='cancel',op='op-2'}).error=='surface_not_owned','no cancel of same-run bash')
check(reads==before and cancels==0,'no unrelated reads or cancels')
out='{"state":"painted","first_ms":30}\n{"state":"fin'
local status={action='status',op=result.op}
check(send(status).first_ms==30,'ignore partial last line')
check(send(cancel).state=='cancelled' and cancels==1,'owned cancel')
check(send(circles).error=='surface_closed' and updates==3,'cancel closes updates')
state='completed';out=out..'ished","paints":5}\n'
check(send(status).paints==5 and send(cancel).settled and cancels==1,'expiry, no duplicate cancellation')
state='failed';out='{"error":"surface_no_wayland_display"}\n'
check(send(status).error=='surface_no_wayland_display','named failure')
local sql_query,sql_exec=host.sql_query,host.sql_exec
local priorReads,priorCancels=reads,cancels
host.sql_query=function() error('no receipt store') end
check(send(cancel).error=='surface_not_owned' and reads==priorReads and cancels==priorCancels,'no access without a receipt')
host.sql_query=sql_query
host.sql_exec=function() return '{"error":"store unavailable"}' end
state='running'
check(send(draw).error=='surface_operation_unavailable' and cancels==priorCancels+1,'stop fresh launch if receipt write failed')
host.sql_exec=sql_exec
-- Each dispatch loads a fresh module. The last 128 launches remain available,
-- including concurrent inspection results, but neither an evicted nor a failed
-- registration can authorize the session to act on another operation.
state='completed';out='{"state":"inspected"}\n'
local last
for _=1,128 do last=send(inspect) end
check(last.state=='inspected' and send({action='status',op=last.op}).settled,'newest receipt survives reload')
check(send({action='status',op='op-3'}).state=='inspected','oldest retained receipt')
check(send(status).error=='surface_not_owned','oldest receipt evicted')
check(send({action='status',op='op-2'}).error=='surface_not_owned','failed launch not registered')
check(send(circles).error=='surface_not_owned','stale receipt')
state='running';out='{"state":"painted"}\n';old=true
local static=send(draw)
old=false
check(static.state=='painted' and send({action='circles',op=static.op,layers=circles.layers}).error=='surface_not_owned' and updates==3,'legacy static draw only')
out='{"state":"painted","mesh_adapter":"cpu"}\n'
local rendered=send(crystal)
check(rendered.mesh_adapter=='cpu' and json.decode(request.stdin).layers[2].spin==800,'mesh data and report')
check(request.args[#request.args]==dofile('lua/core/surface_mesh.lua')..dofile('lua/core/surface_wayland.lua'),'pinned mesh presenter')
check(send({action='cancel',op=rendered.op},{session_id='B'}).error=='operation_not_yours','mesh ownership')
check(send({action='cancel',op=rendered.op}).state=='cancelled','mesh cancel')
-- Exercise the nested dispatcher with the claim on the same context as CodeMode.
-- A rejected draw must not make the outer call treat the client as uncertain.
local claimed,uncertain=false,false
local ctx={session_id='A',user_id='master',run_id='run-a',codemode_nested=true,resource_effect_generation=7}
local originalResource=host.resource
host.resource=function(verb,raw)
  local a=json.decode(raw)
  if verb=='claim' then
    assert(a.keys[1]=='client:local' and a.run=='run-a')
    claimed=true
    if uncertain then return '{"error":"resource_busy"}' end
  elseif verb=='uncertain' then uncertain=true
  else error('unexpected resource action '..verb) end
  return '{"ok":true}'
end
state='failed';out='{"error":"surface_busy","effect":"none"}\n'
local busy=send(draw,ctx)
check(claimed and busy.error=='surface_busy' and busy.effect=='none','overlap is an explicit no-effect refusal')
check(not uncertain and ctx.resource_effect_generation==7,'no new effect leaks to CodeMode; prior effects still count')
state='running';out='{"state":"painted","first_ms":23}\n'
check(send(draw,ctx).state=='painted' and ctx.resource_effect_generation==8,'same run can present after overlap ends')
state='failed';out='{"state":"painted"}\n{"error":"surface_callback_failed"}\n'
check(send(draw,ctx).error=='surface_callback_failed' and uncertain,'unknown effects remain guarded')
local started=launches
check(send(draw,ctx).error=='resource_busy' and launches==started,'uncertain claim still refuses before launch')
host.resource=originalResource
print('surface ok ('..checks..' checks)')
