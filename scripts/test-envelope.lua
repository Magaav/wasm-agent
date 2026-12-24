-- The declared-tool (codemode) path is what this test is about; CodeAct is the default since 17/11.
do local real=host.getenv; host.getenv=function(k) if k=='WASM_AGENT_RAW_CODE' then return nil end return real(k) end end
local json=dofile('lua/vendor/json.lua')
local memory=dofile('lua/core/memory.lua');memory.setup()
local tools=dofile('lua/core/tools.lua')
local envelope=dofile('lua/core/envelope.lua')
local agent=dofile('lua/core/agent.lua')
local checks=0;local function check(v,label)assert(v,label);checks=checks+1 end
local function session(title)return memory.start_session('',title,{user_id='master',node_id='',title=title})end
local sid=session('empty');local ctx={session_id=sid,user_id='master',role='master'}
-- The run's own surface: without a context tools.all is the schema-only view (codemode whenever the
-- setting is native), which capabilities and tool_call, run with this ctx, never see (29/10).
local all=tools.all('master',ctx,memory);local bootstrap,mode=tools.envelope('master',ctx)
for _,tool in ipairs(all)do assert(tool['function'].name~='done_criteria','retired acceptance tool in catalogue')end
local retired=tools.dispatch(memory,'tool_call',{name='done_criteria',arguments={action='status'}},'master',ctx)
check(retired.error and retired.error:find('tool_not_available',1,true)==1,'old acceptance tool is not callable')
local found_tables=json.decode(host.sql_query("SELECT name FROM sqlite_master WHERE name IN ('done_gates','done_checks')",'[]'))
check(not found_tables.error and #found_tables==0,'no acceptance-check tables created in a fresh ledger')
check(mode=='progressive','empty session progressive')
-- The lean set by name (13 since web_search/web_read joined it, 7703ce23; 14 with time, so the clock
-- rule never names an undeclared tool), plus codemode only when this run admits it.
local LEAN_NAMES={'time','remember','recall','skill','tool_search','tool_call','read','write','edit','bash','session_worktree','web_search','web_read'}
local function lean_exact(list)
  local declared={};for _,item in ipairs(list)do declared[(item['function'] or item).name or '']=true end
  for _,name in ipairs(LEAN_NAMES)do if not declared[name] then return false end end
  local known={codemode=true};for _,name in ipairs(LEAN_NAMES)do known[name]=true end
  for name in pairs(declared)do if not known[name] then return false end end
  return true
end
-- Code mode (14/11, one way to act): codemode plus the control plane only; otherwise the lean set.
local function code_mode_exact(list)
  local declared={};for _,item in ipairs(list)do declared[(item['function'] or item).name or '']=true end
  if not declared.codemode or declared.read or declared.bash or declared.tool_call or declared.tool_search then return false end
  for name in pairs(declared)do if name~='codemode' and name~='session_worktree' then return false end end
  return true
end
local declared_names={}
for _,item in ipairs(bootstrap) do declared_names[(item['function'] or {}).name or '']=true end
check(declared_names.run==true and #bootstrap==1 and #all>#bootstrap,
  'bootstrap: the one declared tool is run, and every capability is retained ('..#bootstrap..' declared, '..#all..' in the catalogue)')
local before=json.encode(bootstrap)
local unknown=tools.dispatch(memory,'tool_call',{name='web_searchd',arguments={}},'master',ctx)
check(unknown.error:find('tool_not_available',1,true)==1 and unknown.error:find('web_search',1,true)~=nil,'an unknown name refuses and lists the closest permitted name')
-- Discovery is a convenience, not a precondition: a name the model already knows routes directly.
local known=tools.dispatch(memory,'tool_call',{name='memories',arguments={}},'master',ctx)
check(type(known)=='table' and known.error==nil,'a known name is callable without discovery')
local found=tools.dispatch(memory,'tool_search',{query='web search read',limit=2},'master',ctx)
check(found.loaded==2 and found.tools[1].schema~=nil,'exact definitions load on demand')
local names={};for _,r in ipairs(found.tools)do names[r.name]=true end
check(names.web_search and names.web_read,'web fixture discovery reaches both tools')
check(json.encode(tools.envelope('master',ctx))==before,'schema prefix does not expand')
local first=agent.new(sid,function()end,'master','master',''):build_context()[1].content
-- Code mode is the rule now (11/11): with it admitted, the prompt states it and points discovery at the
-- guest's own globals instead of restating a seventy-line catalogue every request.
check(first:find('is ONE codemode script',1,true)~=nil and first:find('capabilities()',1,true)~=nil
  and first:find('`searchTools(query)` returns an array of {name, description, callable, route}',1,true)~=nil
  and first:find('`searchTools("select:a,b")` adds each one\'s full schema',1,true)~=nil
  and first:find('describeTool',1,true)==nil,
  'model instructed about code mode and the one discovery tool, with no second name')
check(first:find('\n- memories: ',1,true)==nil,'the on-demand catalogue is not restated under code mode')
-- The examples must fit the active catalogue, not a global master schema. Use a private copy
-- to simulate both a role without a tool and field drift, including inside an array.
do
 local catalog=json.decode(json.encode(all))
 local function examples()
  local prompt=agent.system_prompt('master',nil,nil,{},'progressive',{codemode=true,catalog=catalog})
  return assert(prompt:match('<tools.-</tools>'))
 end
 local initial=examples()
 check(initial:find('tools.bash(',1,true) and initial:find('tools.edit(',1,true),'first-call examples visible')
 for _,item in ipairs(catalog)do
  local f=item['function']
  if f.name=='bash' then f.parameters.properties.timeout_seconds=nil end
  if f.name=='edit' then f.parameters.properties.edits.items.properties.old_text=nil end
 end
 local changed=examples()
 check(not changed:find('tools.bash(',1,true) and not changed:find('tools.edit(',1,true),'no stale outer or nested argument examples')
 catalog={}
 local empty=examples()
 check(not empty:find('tools.bash(',1,true) and not empty:find('tools.edit(',1,true) and not empty:find('tools.read(',1,true),'no examples for missing tools')
end
-- Without code mode there is no in-guest discovery to point at, so the on-demand index returns intact.
local without=agent.system_prompt('master',nil,nil,tools.envelope('master',ctx),'progressive',
  {codemode=false,catalog=tools.all('master',ctx,memory),workdir='/work'})
check(without:find('are called with tool_call(name, arguments)',1,true)~=nil
  and without:find('\n- memories: ',1,true)~=nil,'without code mode the on-demand index is still listed')
check(not first:find('done_criteria',1,true) and not without:find('done_criteria',1,true),'no acceptance-tool instructions in either prompt')
check(not first:find('web_search -',1,true),'no full optional tool index')
local second=agent.new(sid,function()end,'master','master',''):build_context()[1].content
check(first==second,'stable system before/after discovery')
local persisted=dofile('lua/core/envelope.lua')
check(persisted.resolve(all,'web_read',ctx)~=nil,'definitions survive module restart')
local other={session_id=session('other'),user_id='master',role='master'}
local fresh,_=persisted.resolve(all,'web_read',other);check(fresh~=nil,'a permitted definition resolves without a prior load in a fresh session')
local guest={session_id=session('guest'),user_id='guest',role='guest'}
local denied=tools.dispatch(memory,'tool_search',{query='web_search',limit=1},'guest',guest)
check(denied.loaded==0,'guest cannot discover operator web tools')
check(tools.dispatch(memory,'tool_call',{name='web_search',arguments={query='x'}},'guest',guest).error:find('tool_not_available',1,true)==1,'guest cannot route privileged tools')
local hidden=tools.dispatch(memory,'tool_search',{query='integrate',limit=1},'master',ctx)
check(hidden.loaded==0,'parent cannot load a task-owner-only tool')
local child={session_id=sid,user_id='master',role='master',subagent={allowed={tool_call=true,tool_search=true,web_read=true}}}
check(tools.dispatch(memory,'tool_call',{name='web_search',arguments={query='x'}},'master',child).error:find('tool_not_available',1,true)==1,'profile ceiling rechecked on target')
check(tools.dispatch(memory,'tool_search',{query='',limit=1},'master',ctx).error=='tool_search_query_required','invalid discovery visible')
check(tools.dispatch(memory,'tool_search',{query='read',limit=99},'master',ctx).error=='invalid_tool_search_limit','discovery bound')
check(envelope.argument_fragment('{"name":"echo","arguments":{"x":[null,{},[]],"s":"\\\"}\\\""}}')=='{"x":[null,{},[]],"s":"\\\"}\\\""}','raw argument null/array/object and quotes preserved')
local loaded=tools.dispatch(memory,'tool_search',{query='capabilities',limit=1},'master',ctx)
check(loaded.loaded==1,'load ordinary capability')
local routed=tools.dispatch(memory,'tool_call',{name='capabilities',arguments={}},'master',ctx)
check(#routed.capabilities==#all,'full catalogue remains reachable')
check(not pcall(envelope.argument_fragment,'{"arguments":{},"arguments":{"different":true}}'),'duplicate routed arguments refused')
check(tools.dispatch(memory,'tool_call',{name='tool_call',arguments={}},'master',ctx).error=='invalid_routed_tool','no recursive facade')
local boundary_root=dofile('lua/core/paths.lua').data()..'/envelope-scope'
assert(host.write_file(boundary_root..'/inside.txt','inside'))
local bound={session_workspace=function()return {required=true,state='allocated',worktree=boundary_root}end}
check(tools.dispatch(memory,'tool_search',{query='write',limit=1},'master',ctx).loaded==1,'write definition reachable without execution')
local outside=dofile('lua/core/paths.lua').data()..'/outside-envelope.txt'
local blocked=tools.dispatch(bound,'tool_call',{name='write',arguments={path=outside,content='forbidden'}},'master',ctx)
check(blocked.error~=nil and host.read_file(outside)==nil,'routed writes retain required-workspace fence')
local corecount=0;for _,item in ipairs(all)do local name=item['function'].name;if name~='tool_call' and name~='tool_search' then
 local s=tools.dispatch(memory,'tool_search',{query=name,limit=1},'master',ctx);check(s.tools[1] and s.tools[1].name==name,'every permitted native definition discoverable: '..name);corecount=corecount+1 end end
check(corecount==#all-2,'complete catalogue reached without invoking effects')
local copy={};for _,item in ipairs(all)do if item['function'].name=='web_read' then item['function'].description=item['function'].description..' changed' end;copy[#copy+1]=item end
local _,changed=envelope.resolve(copy,'web_read',ctx);check(changed:find('definition_changed',1,true)~=nil,'schema/definition change requires rediscovery')
local legacy=session('legacy');memory.append_turn(legacy,{role='assistant',content='historical answer'})
local _,legacyMode=tools.envelope('master',{session_id=legacy,user_id='master',role='master'})
check(legacyMode=='full','existing conversation retains full surface')
check(envelope.mode({session_id=legacy,subagent={}})=='full','child exact declarations unchanged')
-- Peers are discoverable outside with how to reach them from a script (29/10).
-- P3 (mission peer-is-local): remote is retired; the nodes tool's guidance names the one spelling of a peer call.
local peers=tools.dispatch(memory,'tool_search',{query='nodes',limit=1},'master',ctx)
check(peers.tools[1] and peers.tools[1].name=='nodes','tool_search finds nodes')
check(table.concat(peers.guidance,' '):find('tools.at(node).<tool>(args)',1,true) and table.concat(peers.guidance,' '):find('take node',1,true),'nodes guidance names tools.at and peer history')
local history=tools.dispatch(memory,'tool_search',{query='search_messages',limit=1},'master',ctx)
check(history.tools[1].schema['function'].parameters.properties.node,'search_messages declares node')
-- ---------------------------------------------------------------- code mode OFF keeps a way to act
-- This row was in scripts/test-codeact-default.lua, which died with the CodeAct mode; the rule it
-- guarded is still the node's (18/11): a node whose code mode is OFF declares the ordinary tools, so a
-- run that cannot execute a script still has a way to work (review r1, item 6 asks whether it survives -
-- it does, and it is judged here now).
local env_real=host.getenv
host.getenv=function(k) if k=='WASM_AGENT_CODEMODE' then return 'off' end return env_real(k) end
local off_sid=session('code mode off')
local off_list=tools.envelope('master',{session_id=off_sid,user_id='master',role='master'})
host.getenv=env_real
local off_names={}
for _,item in ipairs(off_list or {}) do off_names[(item['function'] or {}).name or '']=true end
check(#(off_list or {})>0 and (off_names.read==true or off_names.bash==true),
  'code mode off: the ordinary tools stay declared ('..tostring(#(off_list or {}))..'), so the node still has a way to act')

print('envelope ok ('..checks..' checks)')
