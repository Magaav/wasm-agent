-- Phase 4 of the harness-tool-policy mission: `subagent` inside a code-mode script (08/12).
-- The judges, each named by its letter in the mission brief:
--   (a) one start in a script succeeds and the script ends;
--   (b) a second start while the first child runs is refused with the limit in the text - in the SAME
--       script, in a LATER script, and as a direct call: all three draw on one per-session limit;
--   (b2) once the child settles the slot is free; a child in state `unknown` keeps it;
--   (c) a worker is refused by name as not granted to workers - direct, inside a script, in discovery;
--   (d) after a start, the parent's own effect in the same script is refused by name with effect:none;
--   (g) a read after a start in the same script runs (awaiting the child is the point);
--   and the door itself (run, codemode, tool_call, tool_search) stays closed inside a script.
-- The native child runtime is FAKED here (host.subagent): no child process and no model call, so this
-- row proves the fence, the slots and the last-effect rule - not a child's own work.
local json=dofile('lua/vendor/json.lua')
local env=host.getenv
host.getenv=function(k) if k=='WASM_AGENT_CODEMODE' then return nil end return env(k) end
local memory=dofile('lua/core/memory.lua');memory.setup()
local checks=0;local function check(v,label) assert(v,label);checks=checks+1 end

local children,order={},{}
host.subagent=function(action,payload)
 local a=json.decode(payload or '{}')
 if action=='start' then
  local id='child-'..(#order+1)
  local row={subagent_id=id,task_id=id,session_id=a.session_id,parent_session_id=a.parent_session_id,
   state='running',settled=false,profile=a.profile}
  children[id]=row;order[#order+1]=id;return json.encode(row)
 elseif action=='list' then
  local rows={}
  for _,id in ipairs(order)do
   local r=children[id]
   if (a.session or '')=='' or r.parent_session_id==a.session then rows[#rows+1]=r end
  end
  return json.encode({subagents=rows,count=#rows})
 elseif action=='status' or action=='result' or action=='await' then
  local r=children[a.id];if not r then return json.encode({error='subagent_not_found'}) end
  return json.encode(r)
 elseif action=='resolve' then return json.encode({found=false}) end
 return json.encode({error='fixture_unhandled:'..tostring(action)})
end

local tools=dofile('lua/core/tools.lua')
local policy=dofile('lua/core/codemode_policy.lua')
local tool_policy=dofile('lua/core/tool_policy.lua')
local function session(title)
 local sid=memory.start_session('',title,{user_id='master'})
 local ctx={session_id=sid,user_id='master',role='master'}
 -- Phase 6: the model's subagent start is permitted by orchestration mode only, so each judge's session
 -- turns it on (the mode-off refusal is test-orchestration-mode.lua's row).
 local on=dofile('lua/core/orchestration_mode.lua').control({mode_action='set',enabled=true,revision=0},ctx)
 assert(on.ok,'orchestration on for the judge session: '..json.encode(on))
 policy.pin(memory,'master',ctx)
 return sid,ctx
end
local function run(code,ctx) return tools.dispatch(memory,'codemode',{code=code},'master',ctx) end
-- What the script printed with text(...): the guest's own bytes.
local function printed(result)
 local item=result.items and result.items[1]
 return item and item.text or ''
end
local START='{action:"start",prompt:"bounded task",profile:"explore"}'
local LIMIT=tool_policy.limit('subagent')
check(LIMIT==1,'the limit is one running child per session: '..tostring(LIMIT))

-- (a) one start succeeds and the script ends.
do
 local _,ctx=session('judge a')
 local r=run('const k=await tools.subagent('..START..'); text(k.subagent_id); return 1;',ctx)
 check(r.ok==true,'(a) the script that starts a child ends ok: '..json.encode(r):sub(1,400))
 check(printed(r)=='child-1','(a) and it got the receipt: '..printed(r))
end

-- (g) a read after the start, in the same script, runs.
do
 local _,ctx=session('judge g')
 local r=run('const k=await tools.subagent('..START..'); const d=await tools.subagent({action:"await",id:k.subagent_id});'
  ..' const t=await tools.time({}); text(JSON.stringify({state:d.state,time:typeof t})); return 1;',ctx)
 check(r.ok==true,'(g) await and a read after a start run: '..json.encode(r):sub(1,400))
 local seen=json.decode(printed(r))
 check(seen.state=='running' and seen.time=='object','(g) the await answered the child, the read answered: '..printed(r))
end

-- (d) the parent's own effect after a start is refused by name, with effect:none, and does not run.
do
 local _,ctx=session('judge d')
 local target=(host.getenv('WASM_AGENT_HOME') or '/tmp')..'/judge-d-must-not-exist.txt'
 os.remove(target)
 local r=run('const k=await tools.subagent('..START..');'
  ..' try { await tools.write({path:'..json.encode(target)..',content:"x"}); text("wrote"); }'
  ..' catch (e) { text(String(e && e.message || e)); } return 1;',ctx)
 local said=printed(r)
 check(said:find('codemode_after_last: write was not run',1,true)~=nil,'(d) the write is refused by name: '..said)
 check(said:find('subagent started a child earlier in this script',1,true)~=nil,'(d) and says why: '..said)
 -- factory-boring item 28: the refusal says the reorder that works, and the rule is written where code mode is
 -- introduced (docs/CODEMODE.md), not only learned from this refusal.
 check(said:find('put it before the start',1,true)~=nil,'(d) and names the order that works: '..said)
 local doc=host.read_file('docs/CODEMODE.md') or ''
 check(doc:find('codemode_after_last',1,true)~=nil and doc:find("A child start is the script's last effect",1,true)~=nil,
  '(d) and docs/CODEMODE.md states the rule under the heading the refusal names')
 local f=io.open(target,'r');if f then f:close() end
 check(f==nil,'(d) and nothing was written')
 local write_attempt
 for _,attempt in ipairs(r.attempts or {})do if attempt.name=='write' then write_attempt=attempt end end
 check(write_attempt and write_attempt.admitted==false,'(d) the write was never admitted: '..json.encode(write_attempt or {}))
 local stored=write_attempt and tools.dispatch(memory,'tool_result',{sha256=write_attempt.result.sha256},'master',ctx)
 local body=stored and (stored.content or stored.text or json.encode(stored)) or ''
 check(body:find('"effect":"none"',1,true)~=nil,'(d) and the refusal says effect:none: '..body:sub(1,300))
end

-- (b) the limit, three ways, one count.
local held_ctx
do
 local _,ctx=session('judge b')
 held_ctx=ctx
 local r=run('const a=await tools.subagent('..START..');'
  ..' try { await tools.subagent('..START..'); text("second started"); } catch (e) { text(String(e && e.message || e)); } return 1;',ctx)
 local said=printed(r)
 check(said:find('subagent_session_limit: this session may run 1 child at a time',1,true)~=nil,
  '(b) a second start in the SAME script is refused with the limit in the text: '..said)
 local later=run('try { await tools.subagent('..START..'); text("started"); } catch (e) { text(String(e && e.message || e)); } return 1;',ctx)
 check(printed(later):find('subagent_session_limit',1,true)~=nil,'(b) and in a LATER script of the same session: '..printed(later))
 local direct=tools.dispatch(memory,'subagent',{action='start',prompt='x',profile='explore'},'master',ctx)
 check(tostring(direct.error):find('subagent_session_limit',1,true)==1 and direct.effect=='none' and direct.not_started==true,
  '(b) and as a DIRECT call - the same limit: '..json.encode(direct):sub(1,300))
 check(type(direct.running)=='table' and #direct.running==1,'(b) the refusal names the child holding the slot: '..json.encode(direct.running))
end

-- (b2) a settled child frees its slot; a child in state `unknown` keeps it.
do
 local holder
 for _,id in ipairs(order)do if children[id].parent_session_id==held_ctx.session_id then holder=children[id] end end
 holder.state='unknown'
 local still=tools.dispatch(memory,'subagent',{action='start',prompt='x',profile='explore'},'master',held_ctx)
 check(tostring(still.error):find('subagent_session_limit',1,true)==1,'(b2) a child in state unknown keeps its slot: '..json.encode(still):sub(1,200))
 holder.state='completed';holder.settled=true
 local r=run('const k=await tools.subagent('..START..'); text(k.subagent_id); return 1;',held_ctx)
 check(r.ok==true and printed(r):find('child-',1,true)==1,'(b2) once it settled, a new start runs: '..json.encode(r):sub(1,300))
end

-- (c) a worker is refused by name as not granted to workers.
do
 local wsid=memory.start_session('','judge c worker',{user_id='master'})
 -- The only child profile code mode admits (lua/core/codemode_policy.lua, eligible): the orchestration worker.
 local worker={session_id=wsid,user_id='master',role='master',subagent={id='orchestration-worker',
  allowed={read=true,write=true,edit=true,bash=true,run=true,codemode=true}}}
 local direct=tools.dispatch(memory,'subagent',{action='start',prompt='x'},'master',worker)
 check(tostring(direct.error):find('not_granted_to_workers: subagent is not granted to workers: one delegation decision belongs to the coordinator',1,true)==1
  and direct.effect=='none','(c) a worker\'s direct call is refused by name: '..json.encode(direct):sub(1,300))
 policy.pin(memory,'master',worker)
 local before=#order
 local r=run('try { await tools.subagent('..START..'); text("started"); } catch (e) { text(String(e && e.message || e)); }'
  ..' const d=await searchTools("select:subagent"); text(JSON.stringify(d[0])); return 1;',worker)
 check(#order==before,'(c) no child was started from the worker\'s script')
 local said=json.encode(r.items or {})
 check(said:find('not granted to workers',1,true)~=nil,'(c) inside the worker\'s script it is refused by name: '..said:sub(1,500))
 check(said:find('\\"callable\\":false',1,true)~=nil,'(c) and discovery says it is not callable: '..said:sub(1,500))
end

-- A parent's catalogue is not a child's. Exercise the actual sandbox and both
-- discovery spellings with a synthetic connector. No connector call is made.
do
 local catalog=tools.catalog
 tools.catalog=function(role)
  local list=catalog(role)
  for _,name in ipairs({'mcp_fixture_visible_1234','mcp_fixture_private_5678'}) do
   list[#list+1]={type='function',['function']={name=name,description='Fixture',parameters={type='object',properties={}}}}
  end
  return list
 end
 for _,grant in ipairs({false,true}) do
  local sid=memory.start_session('','judge grants',{user_id='master'})
  local ctx={role='master',session_id=sid,user_id='master',subagent={id='orchestration-worker',
    allowed={read=true,write=true,edit=true,bash=true,capabilities=true,run=true,codemode=true,mcp_fixture_visible_1234=grant}}}
  policy.pin(memory,'master',ctx)
  local r=run([[
   const list=(await searchTools("*",{limit:200})).map(x=>x.name);
   const grants=(await capabilities()).capabilities;
   const a=(await searchTools("select:mcp_fixture_visible"))[0];
   const b=await describeTool("mcp_fixture_private_5678");
   text(JSON.stringify({list,grants,ok:a.callable===true,miss:b.found===false})); return 1
  ]],ctx)
  check(r.ok==true,'discovery completed: '..json.encode(r):sub(1,500))
  local view=json.decode(printed(r))
  check(view.ok==grant and view.miss,'exact and stem discovery respect grants: '..printed(r))
  for _,names in ipairs({view.list,view.grants}) do
   local set={};for _,name in ipairs(names) do set[name]=true end
   check((set.mcp_fixture_visible_1234==true)==grant and not set.mcp_fixture_private_5678 and not set.mcp,'wildcard and capabilities match grants')
  end
 end
 tools.catalog=catalog
end

-- Local children discover the layer control surface, not the operator's
-- complete schema. Visibility never implies permission to start children.
for _,parent in ipairs({false,true}) do
 local sid=memory.start_session('','judge control',{user_id='master'})
 local ctx={role='master',session_id=sid,user_id='master',subagent={id='orchestration-worker',depth=1,may_spawn=parent,
  allowed={read=true,write=true,edit=true,bash=true,run=true,codemode=true,capabilities=true}}}
 policy.pin(memory,'master',ctx)
 local r=run([[const d=(await searchTools("select:subagent"))[0];
   const caps=await capabilities();
   text(JSON.stringify({ok:d.callable,actions:d.parameters.properties.action.enum,has:caps.capabilities.includes("subagent")})); return 1]],ctx)
 check(r.ok,'child discovery: '..json.encode(r):sub(1,450))
 local view=json.decode(printed(r));local actions={}
 for _,action in ipairs(view.actions) do actions[action]=true end
 check(view.ok and view.has and actions.report and actions.status and not actions.steer_session,'layered control, report only upwards')
 check((actions.start==true)==parent,'only a delegating parent is shown start')
end

-- The door stays closed inside a script.
do
 local _,ctx=session('door')
 for _,name in ipairs({'run','codemode','tool_call','tool_search'})do
  local r=run('try { await tools.'..name..'({}); text("ran"); } catch (e) { text(String(e && e.message || e)); } return 1;',ctx)
  -- Refused either as fenced (codemode_target_not_available) or as a name the guest has no member for: closed.
  check(printed(r)~='ran' and printed(r)~='' and (printed(r):find('codemode_target_not_available',1,true)~=nil
   or printed(r):find('is not a tool here',1,true)~=nil),name..' stays refused inside a script: '..printed(r))
 end
end

-- A raised node limit applies to the next start in an existing session, not to the node as a whole.
do
 local _,ctx=session('maximum slots')
 local changed=dofile('lua/core/orchestration_mode.lua').set_node_default({limit=12},ctx)
 check(changed.ok,'set limit 12: '..json.encode(changed))
 local function start(parent)
  return tools.dispatch(memory,'subagent',{action='start',prompt='bounded task',profile='explore'},'master',parent)
 end
 local before=#order
 for n=1,12 do
  local receipt=start(ctx)
  check(receipt.subagent_id and #order==before+n,'admit child '..n..': '..json.encode(receipt):sub(1,300))
 end
 local denied=start(ctx)
 check(tostring(denied.error):find('subagent_session_limit',1,true)==1 and denied.limit==12 and #denied.running==12
  and denied.not_started and denied.effect=='none' and #order==before+12,'refuse child 13 before native start: '..json.encode(denied))
 local _,other=session('separate slots')
 check(start(other).subagent_id,'another session still has a slot')
end

print('subagent in script ok ('..checks..' checks; native child runtime faked, no model call)')
