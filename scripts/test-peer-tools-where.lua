-- A tool that lives on another node says so, says whether that node answers, and is callable by the one
-- name the index prints (mission peer-tools-say-where-they-live, 30/11: "we cannot use our colmeio mcp.
-- colmeio mcp is not even listed"). One fixture peer, one fixture connector whose tool name carries a
-- hyphen - the shape that broke the advertisement - and the network is a stub that answers as work would.
local json=dofile('lua/vendor/json.lua')
local memory=dofile('lua/core/memory.lua');memory.setup()
local checks=0
local function check(v,label) checks=checks+1; if not v then error('PEER TOOLS CHECK FAILED: '..label) end end

-- The fixture: work holds colmeio-cloud, whose own tool names have a hyphen in them.
local TOOLS={
  {name='mcp_colmeio-cloud_search',description='MCP colmeio-cloud / search: search the base',
   parameters={type='object',properties={q={type='string'},limit={type='integer'}}},effect='read'},
  {name='mcp_colmeio-cloud_get',description='MCP colmeio-cloud / get: read one record',
   parameters={type='object',properties={id={type='string'}}},effect='read'}}
-- The connector declares its own tools, as a real peer's `federation catalog` answer does: the master counts
-- the tools it actually received, so a connector without them would report zero (measured here first).
local CONNECTORS={{name='colmeio-cloud',id='colmeio-cloud',state='enabled',scope='local',tool_count=2,enabled=true,
  tools={{name='mcp_colmeio-cloud_search',approval='read'},{name='mcp_colmeio-cloud_get',approval='read'}}}}
local online=true
local catalog_calls,call_calls=0,0
local nodes=dofile('lua/core/nodes.lua')
nodes.list=function(opts) return {
  {node_id='self',name='here',local_node=true,online=true},
  {node_id='peer-1',name='work',online=online,last_seen=1796000000,
   capabilities=online and {'bash','read'} or nil,
   capabilities_reason=online and 'asked' or 'not_attached'}} end
nodes.reachable=function() if online then return true end return false,'not_attached' end
nodes.remote_call=function(id,capability,args)
  if args and args.action=='catalog' then
    catalog_calls=catalog_calls+1
    return {ok=true,version='0.1.3',tools=TOOLS,connectors=CONNECTORS}
  end
  call_calls=call_calls+1
  return {ok=true,ran_on=id,tool=args and args.name,args=args and args.args}
end
local real_dofile=dofile
dofile=function(path) if path=='lua/core/nodes.lua' then return nodes end return real_dofile(path) end
local federation=dofile('lua/core/federation.lua')
local tools=dofile('lua/core/tools.lua')
local policy=dofile('lua/core/codemode_policy.lua')
local mcp_command=dofile('lua/core/mcp_command.lua')
local mcp_list=dofile('lua/core/mcp_list.lua')
local sid=memory.start_session('','peer-where',{user_id='master'})
local ctx={session_id=sid,user_id='master'};policy.pin(memory,'master',ctx)
local function index()
  local catalog=tools.all('master',ctx,memory)
  return policy.connector_index(catalog) or '',catalog
end
local function run(code) local r=tools.dispatch(memory,'codemode',{code=code},'master',ctx) return r end
local function list_plan()
  local view=mcp_command.list({role='master'},{cache_only=true})
  return mcp_list.plan(view,{state_label=mcp_command.state_label}),view
end

-- ---------------------------------------------------------------- peer online
federation.refresh()
local index_online,catalog=index()
local peer_names={}
for _,item in ipairs(catalog) do
  local name=item['function'].name
  if name:sub(1,5)=='peer_' then peer_names[#peer_names+1]=name end
end
check(#peer_names==2,'the peer tools are offered: '..json.encode(peer_names))
check(index_online:find('- work: ',1,true)~=nil,'the group label is the peer itself (<peer>: <tool>): '..index_online)
check(index_online:find('on this node',1,true)==nil,'nothing in the index claims this node: '..index_online)
check(index_online:find('peer work',1,true)==nil,'the old "peer work" label is gone: '..index_online)

-- The name the index PRINTS is the name the sandbox binds (item 3). It is read back out of the index text
-- itself: a test that re-derived it would pass while the printed one stayed wrong.
local printed={}
for token in index_online:gmatch('peer_[%w_]+') do printed[#printed+1]=token end
check(#printed==2,'the index prints both peer names: '..json.encode(printed))
for _,name in ipairs(printed) do
  check(name:match('^[%w_]+$')~=nil,'an advertised name is a JavaScript identifier: '..name)
  check(name:find('colmeio_cloud',1,true)~=nil,'the hyphen of the connector id is mapped, not dropped: '..name)
end
local target
for _,name in ipairs(printed) do if name:find('search',1,true) and not target then target=name end end
check(target~=nil,'the search tool is advertised under a bindable name: '..json.encode(printed))
local probe=run('var r={}; try{ r.t=typeof tools["'..target..'"]; }catch(e){ r.t=String(e.message).slice(0,90); } return r.t;')
check(tostring(probe.value):find('function',1,true)~=nil,'the printed name is a member of tools: '..json.encode(probe):sub(1,300))
-- ONE CALL, from the advertised form, reaches the peer's tool with the arguments the index gave.
-- The peer's own line, as the index prints it: the one string this test compares across the online and the
-- offline reading. (`return_shapes` appends a LEARNED shape to a tool's entry once this node has called it,
-- which is a result-time fact by design; the peer's own line, names and order are what availability must not
-- move, so they are compared directly.)
local function work_line(text)
  for line in tostring(text):gmatch("[^\n]+") do
    if line:sub(1,7)=="- work:" then return line end
  end
  return nil
end
local group_online=work_line(index_online)
check(group_online~=nil,'the peer\'s group line is found in the index: '..tostring(group_online))
local called=run('return await tools.'..target..'({q:"x"});')
check(called.ok and tostring(called.value):find('ran_on',1,true)~=nil,'the advertised form runs it in one call: '..json.encode(called):sub(1,400))
local placement=federation.placement(target)
check(placement and placement.peer=='work' and placement.state=='online','the one owner says where it lives: '..json.encode(placement))
local plan_online=select(1,list_plan())
local label_online
for _,fold in ipairs(plan_online.folded) do
  if tostring(fold.kind):sub(1,6)=='peers:' then label_online=fold.label end
end
check(label_online and label_online:find('^work %(online%): colmeio%-cloud 2 tools$')~=nil,
  'the person\'s list names the peer, its state and its tool count: '..tostring(label_online))
check(not tostring(label_online):find('hidden',1,true),'nothing is "N hidden" any more: '..tostring(label_online))

-- ---------------------------------------------------------------- peer offline
online=false
catalog_calls,call_calls=0,0
federation.refresh()
check(catalog_calls==0,'an offline peer is not asked')
local index_called=index()
local group_called=work_line(index_called)
local index_offline=index()
-- THE HARD PART (item 5): a peer going down does not move one byte of the cached prefix. The names stay,
-- the order stays, and availability is answered at result time instead of being written into the prompt.
check(work_line(index_offline)==group_called,'the peer\'s own line is unchanged with the peer offline: '..tostring(work_line(index_offline)))
check(index_offline==index_called,'and not one byte of the connector index moved when it went down: '..index_offline)
check(index_offline:find('on this node',1,true)==nil,'and it still claims nothing about a home')
local entry
for _,peer in pairs(federation.cached().peers or {}) do if peer.name=='work' then entry=peer end end
check(entry and entry.online==false and tonumber(entry.last_seen)>0,'the peer is kept, marked offline, with when it was last seen')
check(entry and #(entry.tools or {})==2,'and its tools stay listed: '..json.encode(entry and entry.tools))

-- One call learns it, at once, without a probe and without spending the relay hold.
local started=host.now()
local offline=federation.call(target,{q='x'})
local took=host.now()-started
check(offline.ok~=true and tostring(offline.error):find('peer_offline:work',1,true)~=nil,'a call answers offline by name: '..json.encode(offline))
check(offline.peer=='work' and offline.state=='offline' and offline.online==false,'the answer carries the peer and its state')
check(tostring(offline.message):find('did not run',1,true)~=nil and tostring(offline.next):find('tools.nodes',1,true)~=nil,
  'and says what happened and what the caller can do: '..tostring(offline.message))
check(offline.effect=='none','nothing ran, so nothing is owed: '..tostring(offline.effect))
check(took<1,'it answers at once, in '..tostring(took)..' s')
check(call_calls==0,'the call never reached the peer: no probe, no relay hold')
-- From a script, the same one call.
local scripted=run('return await tools.'..target..'({q:"x"});')
-- A refusal THROWS inside the script (a script must not read a dead peer's answer as data), so the one call
-- answers either as a settled value or as the script's own error - both are this fact, said once.
check(json.encode(scripted):find('peer_offline:work',1,true)~=nil,
  'a script learns it in one call too: '..json.encode(scripted):sub(1,400))

-- The person's list names the peer, says it is down and since when - instead of "N hidden".
local plan_offline=select(1,list_plan())
local label_offline
for _,fold in ipairs(plan_offline.folded) do
  if tostring(fold.kind):sub(1,6)=='peers:' then label_offline=fold.label end
end
check(label_offline and label_offline:find('^work %(offline since .+ ago%): colmeio%-cloud 2 tools$')~=nil,
  'the list says the peer is offline, since when, and what it holds: '..tostring(label_offline))
check(not tostring(label_offline):find('hidden',1,true),'and never "N hidden": '..tostring(label_offline))
check(plan_offline.counts.peers==1,'its connector is still a row while the peer is down, not a hole: '..json.encode(plan_offline.counts))

-- ---------------------------------------------------------------- back online, with no refresh in between
-- VICTOR'S OTHER CASE (30/11): "with work online: it calls the tool in one call". The catalogue on this node
-- still says the peer is down; the roster is current; the mark is older than RETRY (set to -1 here so the
-- test does not wait a minute). The call asks the one cheap question (`federation.recheck`) and then RUNS -
-- no operator action, no ten-minute wait for the next refresh.
online=true
local calls_before=call_calls
local catalogs_before=catalog_calls
federation.RETRY=-1
local recovered=federation.call(target,{q='y'})
federation.RETRY=60
check(recovered.ok and call_calls==calls_before+1,
  'a peer that came back runs the call in one call: '..json.encode(recovered):sub(1,300))
check(catalog_calls==catalogs_before+1,'and it cost one catalogue question, asked because the mark was old')
local promoted=federation.placement(target)
check(promoted and promoted.state=='online','the peer is written back as online: '..json.encode(promoted))

-- ---------------------------------------------------------------- back online, by the refresh itself
online=true
federation.refresh()
local final_before=call_calls
local again=federation.call(target,{q='x'})
check(again.ok and call_calls==final_before+1,
  'the same name works again the moment the peer answers: '..json.encode(again):sub(1,300))
check(index()==index_called,'and the prefix never moved through any of it')
check(work_line(index())==group_called,'the peer\'s line is the same one it came back with')
dofile=real_dofile
print(json.encode({ok=true,checks=checks}))
