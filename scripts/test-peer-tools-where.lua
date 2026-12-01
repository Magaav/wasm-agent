-- A tool that lives on another node says so, says whether that node answers, and is callable by the one
-- name the index prints (mission peer-tools-say-where-they-live, 30/11: "we cannot use our colmeio mcp.
-- colmeio mcp is not even listed"). One fixture peer, one fixture connector whose tool name carries a
-- hyphen - the shape that broke the advertisement - and the network is a stub that answers as work would.
--
-- Fable's read of 49f75388a asked for five things on top of that, and each one has its own section below:
--   1. two tools that map to ONE advertised name: both listed, refused by name; the spelling from before
--      the name rule changed still resolves on call and on select, and the answer names the new one once;
--   2. a kept catalogue expires (a peer unbound from the roster drops out; one away longer than
--      `federation.M.KEEP` folds to one line and its names leave the model's index);
--   3. the offline answer is ONE short true sentence, plus the other node only when it is true;
--   4. the call is bounded: the recheck asks two cheap facts and never the peer's catalogue, so a mark
--      older than RETRY against a black-holed peer answers in well under a second and a half.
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
local online=true          -- does work answer?
local mirror=false         -- is the SAME connector on a second peer (nextcloud)?
local unbound=false        -- has work left the roster (unbound / removed)?
local reachable_answer=true -- what the /lookup precheck says about work
local black_hole=false     -- a call that DOES reach the peer would take 20 s (the relay's attach hold)
local catalog_calls,call_calls=0,0
local nodes=dofile('lua/core/nodes.lua')
nodes.list=function(opts)
  local rows={{node_id='self',name='here',local_node=true,online=true}}
  if not unbound then
    rows[#rows+1]={node_id='peer-1',name='work',online=online,last_seen=1796000000,
      capabilities=online and {'bash','read'} or nil,
      capabilities_reason=online and 'asked' or 'not_attached'}
  end
  if mirror then rows[#rows+1]={node_id='peer-2',name='nextcloud',online=true,last_seen=1796000000} end
  return rows
end
nodes.reachable=function(node)
  if node and node.name=='nextcloud' then return true end
  return reachable_answer
end
nodes.remote_call=function(id,capability,args)
  if args and args.action=='catalog' then
    catalog_calls=catalog_calls+1
    return {ok=true,version='0.1.3',tools=TOOLS,connectors=CONNECTORS}
  end
  call_calls=call_calls+1
  -- BLACK-HOLED: reached, and never answers. The relay holds such a call for ATTACH_HOLD = 20 s, and a call
  -- path that spends that inside its own call is the defect Fable's change 4 names. It is a BUSY WAIT, not
  -- host.sleep: sleeps are ignored inside a script run (measured here: two 20 s sleeps cost 0.04 s), and a
  -- stub that does not actually hold the caller could not fail a bound. In the fixed path this line never
  -- runs - which is the assertion `call_calls == 0` makes.
  if black_hole then
    local frozen = host.now()
    while host.now() - frozen < 20 do end
  end
  return {ok=true,ran_on=id,tool=args and args.name,args=args and args.args}
end
local real_dofile=dofile
dofile=function(path) if path=='lua/core/nodes.lua' then return nodes end return real_dofile(path) end
local federation=dofile('lua/core/federation.lua')
local tools=dofile('lua/core/tools.lua')
local policy=dofile('lua/core/codemode_policy.lua')
local codemode=dofile('lua/core/codemode.lua')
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
local function fold_of(plan,where)
  for _,fold in ipairs(plan.folded) do
    if tostring(fold.kind)=='peers:'..where then return fold end
  end
  return nil
end
local function cache_peer(name)
  for _,peer in pairs(federation.cached().peers or {}) do if peer.name==name then return peer end end
  return nil
end
local function listed_names(text)
  local found={}
  for token in tostring(text):gmatch('peer_[%w_]+') do found[#found+1]=token end
  return found
end
local function lookup()
  return codemode.lookup(tools.all('master',ctx,memory),function() return {status='allowed'} end,
    function() return nil end)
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
local printed=listed_names(index_online)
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
check(placement and placement.peer=='work' and placement.state=='online' and placement.expired==false,
  'the one owner says where it lives: '..json.encode(placement))
local plan_online=select(1,list_plan())
local label_online=(fold_of(plan_online,'work') or {}).label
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
local entry=cache_peer('work')
check(entry and entry.online==false and tonumber(entry.last_seen)>0,'the peer is kept, marked offline, with when it was last seen')
check(entry and #(entry.tools or {})==2,'and its tools stay listed: '..json.encode(entry and entry.tools))
check(federation.expired(entry)==false,'a fresh offline mark does not expire its names')

-- One call learns it, at once, without a probe and without spending the relay hold.
local started=host.now()
local offline=federation.call(target,{q='x'})
local took=host.now()-started
check(offline.ok~=true and tostring(offline.error)=='peer_offline:work','a call answers offline by name: '..json.encode(offline))
check(offline.peer=='work' and offline.state=='offline' and offline.online==false,'the answer carries the peer and its state')
check(offline.effect=='none','nothing ran, so nothing is owed: '..tostring(offline.effect))
check(took<1,'it answers at once, in '..tostring(took)..' s')
check(call_calls==0,'the call never reached the peer: no probe, no relay hold')
-- From a script, the same one call.
local scripted=run('return await tools.'..target..'({q:"x"});')
check(json.encode(scripted):find('peer_offline:work',1,true)~=nil,
  'a script learns it in one call too: '..json.encode(scripted):sub(1,400))

-- ---------------------------------------------------------------- ONE SHORT TRUE SENTENCE (change 3)
check(tostring(offline.message)=='work is offline since 1 min ago: peer_work__mcp_colmeio_cloud_search did not run, nothing was sent.',
  'the offline answer is one sentence, with the peer, the age, the tool AS CALLED and that nothing was sent: '
  ..tostring(offline.message))
-- ONE SPELLING EVERYWHERE: the peer's own tool name has a hyphen in it (mcp_colmeio-cloud_search); that is not a
-- name any surface prints, binds or accepts, so the answer may not teach it. The name the model called is the
-- only one in the words and in the machine fields.
check(not json.encode(offline):find('mcp_colmeio-cloud_search',1,true),
  'the peer\'s own hyphenated spelling appears nowhere in the answer: '..json.encode(offline))
check(offline.tool=='peer_work__mcp_colmeio_cloud_search','and the answer\'s own tool field is that same name: '
  ..tostring(offline.tool))
check(offline.headline==nil and offline.next==nil,'and it is said ONCE: no headline, no next: '..json.encode(offline))
check(not tostring(offline.message):find('Do not look for',1,true),'and nothing false about other nodes')
check(select(2,tostring(offline.message):gsub('%.',''))==1,'one sentence: exactly one full stop, at the end: '
  ..tostring(offline.message))
local offline_bytes=#json.encode(offline)
-- The answer this replaced carried the same fact three times (headline, message, next) and one false
-- sentence: 739 bytes against this one's 297 on the same fixture, measured (REPORT.md has the reading and the
-- script). Nothing here asserts the old number; the report does.
check(offline_bytes<420,'the whole offline answer is short: '..offline_bytes..' bytes')
local plan_offline=select(1,list_plan())
local label_offline=(fold_of(plan_offline,'work') or {}).label
check(label_offline and label_offline:find('^work %(offline since .+ ago%): colmeio%-cloud 2 tools$')~=nil,
  'the list says the peer is offline, since when, and what it holds: '..tostring(label_offline))
check(not tostring(label_offline):find('hidden',1,true),'and never "N hidden": '..tostring(label_offline))
check(plan_offline.counts.peers==1,'its connector is still a row while the peer is down, not a hole: '..json.encode(plan_offline.counts))

-- ---------------------------------------------------------------- THE CALL IS BOUNDED (change 4)
-- A mark older than RETRY, and a peer that is black-holed in both shapes the /lookup precheck can answer:
-- NOT ATTACHED (false) and NO ANSWER ABOUT IT (nil). Neither may cost the relay's 20 s hold, so the recheck
-- asks one cheap fact and stops; the peer's catalogue is a refresh's job, never a call's.
black_hole=true
for _,shape in ipairs({'not_attached','unknown'}) do
  reachable_answer=(shape=='not_attached') and false or nil
  federation.RETRY=-1  -- the mark is older than RETRY: the recheck runs
  call_calls=0
  local began=host.now()
  local refused=federation.call(target,{q='x'})
  local spent=host.now()-began
  federation.RETRY=60
  check(spent<1.5,'a black-holed peer ('..shape..') answers in '..string.format('%.2f',spent)..' s, not the relay hold')
  check(call_calls==0,'and nothing is sent to it: no catalogue question, no relay hold')
  check(tostring(refused.error)=='peer_offline:work' and tostring(refused.message):find('did not run',1,true)~=nil,
    'the bounded answer is the offline sentence ('..shape..'): '..tostring(refused.message))
end
black_hole=false

-- ---------------------------------------------------------------- back online, with no refresh in between
-- VICTOR'S OTHER CASE (30/11): "with work online: it calls the tool in one call". The catalogue on this node
-- still says the peer is down; the roster says online and the precheck says attached; the mark is older than
-- RETRY. The call asks the two cheap facts and then RUNS - and asks NO catalogue, which is what keeps it
-- bounded: the tool's name was already in the kept catalogue.
online=true
reachable_answer=true
local calls_before=call_calls
local catalogs_before=catalog_calls
federation.RETRY=-1
local recovered=federation.call(target,{q='y'})
federation.RETRY=60
check(recovered.ok and call_calls==calls_before+1,
  'a peer that came back runs the call in one call: '..json.encode(recovered):sub(1,300))
check(catalog_calls==catalogs_before,'and it cost no catalogue question - the recheck is bounded (change 4)')
local promoted=federation.placement(target)
check(promoted and promoted.state=='online','the peer is written back as online: '..json.encode(promoted))

-- ---------------------------------------------------------------- the same connector elsewhere, only when TRUE
-- A second peer holding the same connector and the same tool. The offline answer may say so - and must say
-- the callable name - but only when this node can prove it, which is why the false "Do not look for this
-- tool on another node" could not stay either.
mirror=true
online=false
federation.refresh()
local mirrored=federation.call(target,{q='x'})
check(tostring(mirrored.message):find('The same connector is on nextcloud: peer_nextcloud__mcp_colmeio_cloud_search.',1,true)~=nil,
  'the offline answer names the other node that holds this tool, with the name to call: '..tostring(mirrored.message))
check(mirrored.alternative and mirrored.alternative.peer=='nextcloud'
  and mirrored.alternative.tool=='peer_nextcloud__mcp_colmeio_cloud_search','and says it as data too')
mirror=false
unbound=false
federation.refresh()
local alone=federation.call(target,{q='x'})
check(not tostring(alone.message):find('same connector',1,true),'with no such node, no such line: '..tostring(alone.message))
check(alone.alternative==nil,'and no alternative at all')

-- ---------------------------------------------------------------- the OLD SPELLING (change 1)
-- A saved spell or a transcript from before the name rule changed says `peer_work__mcp_colmeio-cloud_search`.
-- It still resolves, on a call and on `select:`, and the answer names the new spelling once.
local old_name='peer_work__mcp_colmeio-cloud_search'
check(federation.old_name('work','mcp_colmeio-cloud_search')==old_name,'the old rule produced that name')
check(federation.local_name('work','mcp_colmeio-cloud_search')==target,'the new rule produces the advertised one')
check(federation.renamed(old_name)==target,'the one owner says what to call it now')
check(federation.renamed(target)==nil,'and says nothing about a name that is already current')
online=true
federation.refresh()
local before_old=call_calls
local via_old=federation.call(old_name,{q='legacy'})
check(via_old.ok and call_calls==before_old+1,'the old spelling still runs the tool: '..json.encode(via_old):sub(1,300))
check(via_old.renamed_to==target,'and the answer names the spelling to use from now on, once: '..json.encode(via_old):sub(1,300))
local current=federation.call(target,{q='now'})
check(current.ok and current.renamed_to==nil,'a current name is never answered with a note')
local described=lookup().describe(old_name)
check(described and described.name==target and described.renamed_from==old_name,
  'select:/describeTool resolves the old spelling and answers the new name: '..json.encode(described):sub(1,300))
check((lookup().discover({'select:'..old_name}))[1].name==target,
  'searchTools("select:<old>") resolves it too')

-- ---------------------------------------------------------------- TWO TOOLS, ONE NAME (change 1)
-- `sanitize` maps every character outside `[%w_]` to `_`, so a peer's `mcp_colmeio_cloud_search` (underscore)
-- and `mcp_colmeio-cloud_search` (hyphen) become ONE advertised name. Neither is silently shadowed by the
-- other: both are listed, the index says which name collides, and a call or a select by that name is refused
-- BY NAME with both tools in the answer.
TOOLS[#TOOLS+1]={name='mcp_colmeio_cloud_search',description='MCP colmeio-cloud / search: the other one',
  parameters={type='object',properties={q={type='string'}}},effect='read'}
CONNECTORS[1].tools[#CONNECTORS[1].tools+1]={name='mcp_colmeio_cloud_search',approval='read'}
CONNECTORS[1].tool_count=3
federation.refresh()
local clash_catalog=select(2,index())
local bearers=0
for _,item in ipairs(clash_catalog) do if item['function'].name==target then bearers=bearers+1 end end
check(bearers==2,'both tools are listed under the one name, neither shadowed: '..bearers)
local clash_index=index()
check(clash_index:find('[name collision: '..target..' stands for more than one tool]',1,true)~=nil,
  'the index says the name is a collision, in one clause: '..clash_index)
local seen_marks=0
for _,item in ipairs(clash_catalog) do
  if item['function'].name==target and tostring(item['function'].description):find('[name collision: ',1,true) then
    seen_marks=seen_marks+1
  end
end
check(seen_marks==2,'both catalogue entries say which name they collide with: '..seen_marks)
local clash=federation.call(target,{q='x'})
check(clash.ok~=true and tostring(clash.error)=='federation_name_collision:'..target,
  'a call by the contested name is refused by name: '..json.encode(clash))
check(type(clash.candidates)=='table' and #clash.candidates==2,'and the refusal names both tools: '..json.encode(clash.candidates))
check(tostring(clash.candidates[1]):find('work: mcp_colmeio%-',1)~=nil and clash.effect=='none','nothing ran')
local clash_select=lookup().describe(target)
check(clash_select and clash_select.error=='federation_name_collision','select: refuses the contested name too: '
  ..json.encode(clash_select))
check(#(clash_select.candidates or {})==2,'with both candidates: '..json.encode(clash_select.candidates))
-- Take the rival away again: a name with one owner resolves, and the collision is gone from the index.
TOOLS[#TOOLS]=nil
CONNECTORS[1].tools[#CONNECTORS[1].tools]=nil
CONNECTORS[1].tool_count=2
federation.refresh()
check(select(2,index())~=clash_catalog,'the catalogue changed back')
check(federation.call(target,{q='x'}).ok==true,'and the name resolves again')

-- ---------------------------------------------------------------- A KEPT CATALOGUE EXPIRES (change 2)
-- Still bound, and this node has not heard from it for NINE DAYS: one line in the person's list, and its
-- names leave the model's index. The entry is kept - nothing is deleted - so the day it answers, the names
-- come back through the same refresh.
online=false
federation.refresh()
local real_now=host.now
local nine_days=9*86400
host.now=function() return real_now()+nine_days end
federation.refresh()
local aged=cache_peer('work')
check(aged~=nil,'a peer away for nine days is still known')
check(federation.expired(aged)==true,'and its catalogue has expired')
local aged_index=index()
check(#listed_names(aged_index)==0,'its names leave the model\'s index: '..aged_index)
local aged_plan=select(1,list_plan())
local aged_fold=fold_of(aged_plan,'work')
check(aged_fold and aged_fold.label:find('^work %(offline 9 days%): 2 tools, not listed$')~=nil,
  'the person\'s list folds it to one line: '..tostring(aged_fold and aged_fold.label))
check(aged_fold and #aged_fold.rows==0,'and lists none of its names')
local aged_call=federation.call(target,{q='x'})
check(tostring(aged_call.error)=='peer_offline:work','and a call still answers the same one sentence: '..tostring(aged_call.message))
host.now=real_now
federation.refresh()
check(#listed_names(index())==2,'the moment it answers again, the same refresh lists its names: '..#listed_names(index()))

-- ---------------------------------------------------------------- UNBOUND LEAVES AT THE NEXT REFRESH (change 2)
-- A node that is no longer in the roster is not asked and not kept. The roster here still knows ANOTHER node:
-- a list that names no peer at all is what a failed rendezvous read looks like, and it removes nothing (a
-- node cannot be shown to have left by a read that did not happen).
unbound=true
mirror=true
online=false
federation.refresh()
check(cache_peer('work')==nil,'a node that left the roster drops out at the next refresh')
check(federation.placement(target)==nil,'and its tools are not names any more')
check(#federation.cached_peers()==1 and federation.cached_peers()[1]=='nextcloud',
  'the peer that is still bound is still named: '..json.encode(federation.cached_peers()))
check(fold_of(select(1,list_plan()),'work')==nil,'and the person\'s list has no row for it')
mirror=false
unbound=false
online=true
federation.refresh()
check(cache_peer('work')~=nil and federation.placement(target)~=nil,'and it comes back at the next refresh that names it')
-- A ROSTER THAT NAMES NO OTHER NODE IS NOT A REMOVAL: it is a read that did not happen. Nothing is dropped.
local named_roster=nodes.list
nodes.list=function() return {{node_id='self',name='here',local_node=true,online=true}} end
federation.refresh()
check(cache_peer('work')~=nil,'a roster that names no peer removed nothing: '..json.encode(federation.cached().peers or {}))
nodes.list=named_roster
federation.refresh()
dofile=real_dofile
print(json.encode({ok=true,checks=checks,offline_answer_bytes=offline_bytes}))

