-- What runs inside code mode and what stays ordinary (29/10, widened 31/10): read-only history/spells/peers
-- open, effects and multi-action tools open with their ordinary checks, connectors code-mode-only,
-- delegation/session-ownership and the outer facades still refused, and the upfront routing hint.
local json=dofile('lua/vendor/json.lua')
local env=host.getenv
host.getenv=function(k)if k=='WASM_AGENT_CODEMODE' then return nil end;return env(k)end
local memory=dofile('lua/core/memory.lua');memory.setup()
local tools=dofile('lua/core/tools.lua')
local policy=dofile('lua/core/codemode_policy.lua')
local checks=0;local function check(v,label)assert(v,label);checks=checks+1 end
local sid=memory.start_session('','codemode boundary',{user_id='master'})
local ctx={session_id=sid,user_id='master'};policy.pin(memory,'master',ctx)
check(policy.enforced(ctx),'default node pins code mode')
local function run(code)return tools.dispatch(memory,'codemode',{code=code},'master',ctx)end
local function first_error(r)local a=r.attempts and r.attempts[1];return a and json.encode(r) or json.encode(r)end

-- Read-only control data is reachable from a script.
local open=run('const r=["sessions","search_messages","session","spell_list","spell_get","nodes","resource","web_search","web_read","at"].map(n=>n==="at"?typeof tools.at==="function":n in tools); return JSON.stringify(r);')
check(open.ok and tostring(open.value):find('[true,true,true,true,true,true,true,true,true,true]',1,true),'read-only, web and tools.at visible inside: '..json.encode(open):sub(1,300))
local listed=run('const r=await tools.sessions({limit:5}); return Array.isArray(r.sessions||r)||typeof r==="object";')
check(listed.ok,'sessions runs inside code mode: '..json.encode(listed):sub(1,300))

-- Direct-call-only names are now *members* that refuse with their reason (11/11): a script can see
-- them and ask about them instead of meeting a TypeError that reads as "does not exist". The fence is
-- unchanged - the call is still refused - and `capabilities`, which is a read, executes.
local direct_names={}
for _,item in ipairs(dofile('lua/core/tools.lua').all('master',ctx))do local name=item['function'].name
 local in_scope=false;for _,candidate in ipairs({'node_update','integrate','session_worktree','resume_session','session_debug','session_fixture','wave_autoflush','tool_call','tool_search','codemode'})do if candidate==name then in_scope=true end end
 if in_scope then direct_names[#direct_names+1]=name end
end
check(#direct_names>=3,'the control plane is in this catalogue: '..json.encode(direct_names))
local closed=run('const names='..json.encode(direct_names)..'; return JSON.stringify(names.filter(n=>!(n in tools)));')
check(closed.ok and tostring(closed.value):find('%[%]',1)~=nil,'every direct-call name is a member inside, none absent: '..json.encode(closed):sub(1,300))
local refusal=run('try{ await tools.session_worktree({}); return "NO_ERROR"; }catch(e){ return String((e&&e.message)||e); }')
check(refusal.ok and tostring(refusal.value):find('Direct call only',1,true),'a direct-call member refuses with its stated reason: '..json.encode(refusal):sub(1,400))
local grants=run('const r=await tools.capabilities({}); text(JSON.stringify({role:r.role,count:(r.capabilities||[]).length})); return 1;')
local granted=grants.items and grants.items[1] and grants.items[1].text or ''
check(grants.ok and granted:find('"role":"master"',1,true)~=nil,'capabilities executes inside and returns the grant list: '..granted:sub(1,200))
local widened=run('return JSON.stringify(["shell","client","spell_save","spell_run","resource"].map(n=>n in tools));')
check(widened.ok and tostring(widened.value):find('[true,true,true,true,true]',1,true),'effects, shell/client, spells and multi-action tools are callable inside: '..json.encode(widened):sub(1,300))
-- ...but discoverable, with its route (29/10): never indistinguishable from "does not exist".
-- `subagent` left the outside set 08/12 (phase 4, lua/core/tool_policy.lua); `session_worktree` and `node_update`
-- are still outside. The search example is `session_worktree`: a script's `node_update` now files an operator
-- request (item 29, asserted at the end of this file), so it is no longer the plain "outside" example.
local found=run('const s=await searchTools("session_worktree"); const d=await describeTool("session_worktree"); const all=await searchTools("*",{limit:200}); return JSON.stringify({s:s.find(t=>t.name==="session_worktree"),d,listed:all.filter(t=>t.callable===false).map(t=>t.name),inside:all.filter(t=>t.callable===true).map(t=>t.name)});')
local fv=found.value;for _=1,2 do if type(fv)=='string' then fv=json.decode(fv) end end;fv=type(fv)=='table' and fv or {}
-- A word search is compact (14/11): its parameters, not the whole schema a second time; select: has that.
check(fv.s and fv.s.callable==false and tostring(fv.s.route):find('Direct call only',1,true) and type(fv.s.parameters)=='table' and fv.s.schema==nil,'searchTools finds an outside tool with its parameters and route: '..json.encode(found):sub(1,400))
check(fv.d and fv.d.callable==false and fv.d.parameters and tostring(fv.d.route):find('Direct call only',1,true),'describeTool gives an outside tool its schema and route')
local listed_outside={};for _,n in ipairs(fv.listed or {}) do listed_outside[n]=true end
check(listed_outside.session_worktree and listed_outside.node_update and listed_outside.tool_call and not listed_outside.remote,'the full listing marks outside tools (node_update still direct-call only); remote is callable')
local listed_inside={};for _,n in ipairs(fv.inside or {}) do listed_inside[n]=true end
check(listed_inside.subagent and not listed_outside.subagent,'and subagent is listed callable inside a top-level script (phase 4)')
check(not listed_outside.shell and not listed_outside.spell_run and not listed_outside.client,'the widened set is not listed as outside: '..json.encode(fv.listed))
-- P3 (mission peer-is-local): a call on a peer is the tool's own call with the node. An effect on a peer from a
-- script is not fenced inside; it reaches the ordinary node lookup.
local eff=run('return await tools.at("nowhere").write({path:"/x",content:"y"});')
-- P5: there is no peer-only fence left to meet (the `calls` batch and remote_read_refusal are gone), so both calls
-- reach the node lookup and nothing else: unknown_node is the answer for a read and for an effect alike.
check(json.encode(eff):find('unknown_node',1,true),'a peer write is not fenced inside; it reaches the ordinary unknown-node answer: '..json.encode(eff):sub(1,300))
local rb=run('return await tools.at("nowhere").bash({command:"git status --short"});')
check(json.encode(rb):find('unknown_node',1,true),'a peer read-only bash reaches the same node lookup: '..json.encode(rb):sub(1,300))

-- Multi-action tools: every action is admitted with its ordinary checks (31/10); the tool refuses what it
-- refuses anywhere else, not a code-mode-only rule.
-- `operation` is no tool (mission peer-is-local P2): a script that still spells it is told the one handle spelling.
local gone=run('return await tools.operation({action:"list"});')
-- P3: the harness says a retired name's own sentence (lua/core/retired.lua), not "not a tool here".
check(json.encode(gone):find('retired: operation',1,true)~=nil and #(gone.calls or {})==0,
  'operation is not a tool inside, and nothing was dispatched: '..json.encode(gone):sub(1,300))
local retired=dofile('lua/core/retired.lua')
local told=run([[const names=["operation","remote","read_many","peer_example__read"];
const described=await Promise.all(names.map(n=>describeTool(n)));
const selected=await searchTools("select:sessions,operation,remote,read_many,peer_example__read,no_such_tool");
return JSON.stringify({described,selected});]])
check(told.ok and #(told.calls or {})==0,'retirement discovery dispatches no tools')
local discovery=json.decode(json.decode(told.value))
local names={'operation','remote','read_many','peer_example__read'}
local function retired_miss(row,name)
 return row.name==name and row.found==false and row.error=='unknown_tool'
  and not row.callable and row.parameters==nil and row.retired==retired.text(name)
end
for i,name in ipairs(names) do
 check(retired_miss(discovery.described[i],name) and retired_miss(discovery.selected[i+1],name),
  'describeTool and mixed select carry retirement guidance for '..name)
end
check(#discovery.selected==6 and discovery.selected[1].name=='sessions' and discovery.selected[1].callable==true
 and discovery.selected[6].found==false and discovery.selected[6].retired==nil,
 'mixed select preserves the permitted hit and ordinary miss')
local reconcile=run('return await tools.resource({action:"reconcile",key:"k"});')
check(not json.encode(reconcile):find('codemode_action_not_available',1,true),'resource reconcile is admitted inside')
local claims=run('return await tools.resource({action:"list"});')
check(#(claims.calls or {})==1,'resource list admitted inside')

-- Connectors: direct or routed calls are pointed at code mode; nested calls pass the gate.
local direct=tools.dispatch(memory,'mcp_mail_list_messages_deadbeef',{},'master',ctx)
check(not tostring(direct.error):find('codemode_only',1,true),'a direct connector call runs as its one-line script, never refused (14/11)')
local peer=tools.dispatch(memory,'peer_box__mail',{},'master',ctx)
check(not tostring(peer.error):find('codemode_only',1,true),'a direct peer connector call also runs as its one-line script')
ctx.codemode_nested=true
local nested=tools.dispatch(memory,'mcp_mail_list_messages_deadbeef',{},'master',ctx)
ctx.codemode_nested=nil
check(not tostring(nested.error):find('codemode_only',1,true),'nested connector call passes the gate')
local off={session_id=sid,user_id='master',codemode_policy={enabled=false}}
check(not tostring(tools.dispatch(memory,'mcp_mail_list_messages_deadbeef',{},'master',off).error):find('codemode_only',1,true),'code mode off keeps connectors ordinary')
check(not policy.connector('web_search') and not policy.connector('web_read'),'web is not gated: outer calls stay allowed')

-- Prompt projection drops connectors; the hint names them.
local catalog={
 {type='function',['function']={name='read',description='Read a file',parameters={type='object',properties={}}}},
 {type='function',['function']={name='mcp_mail_list_messages_deadbeef',description='MCP mail / list_messages: list',parameters={type='object',properties={}}}},
 {type='function',['function']={name='mcp_whatsapp_read_messages_cafebabe',description='MCP whatsapp / read_messages: read',parameters={type='object',properties={}}}},
 {type='function',['function']={name='web_search',description='Search public web sources',parameters={type='object',properties={}}}},
 -- A peer's connector keeps its own name (P3), and its description names the node that serves it.
 {type='function',['function']={name='mcp_box_fetch_0badf00d',description='[on box] fetch a page',parameters={type='object',properties={}}}},
}
local prior=tools.all;tools.all=function()return catalog end
local projected=tools.envelope('master',{session_id=sid,user_id='master',codemode_policy={enabled=true}})
tools.all=prior
local names={};for _,s in ipairs(projected)do names[s['function'].name]=true end
check(not names.mcp_mail_list_messages_deadbeef and not names.mcp_box_fetch_0badf00d,'connectors left out of the outer tool list')
check(not names.web_search and not names.read,'minimal envelope (14/11): web_search and read are reached inside the script, not as outer tools')
local prompt=policy.prompt(catalog)
-- The names in the hint are the CALLABLE ones, verbatim (12bae363: a shortened tool name made the envelope
-- say `mcp_whatsapp_*` while the callable name carried its peer prefix and pinned hash, and the model spent
-- six calls guessing). The group label is still what groups them, so this asserts both halves: the label the
-- model routes by, and the exact name it must call.
check(prompt:find('- mail: mcp_mail_list_messages(',1,true) and not prompt:find('deadbeef',1,true) and prompt:find('- whatsapp: mcp_whatsapp_read_messages',1,true) and prompt:find('- box: mcp_box_fetch(',1,true) and prompt:find('tools.at("<node>").<name>(args)',1,true),'hint lists connectors by their exact callable names: '..prompt:sub(-300))
check(not prompt:find('- mail: list_messages',1,true),'and never the shortened tool name, which is not callable')
check(prompt:find('Work in code: call the run tool',1,true) and prompt:find('tools.<name>(args)',1,true),'hint names the one tool and says how every tool is reached inside it')
check(prompt:find('A message with no tool call is your answer',1,true)~=nil and prompt:find('also works',1,true)==nil,'hint states the one pathway and offers no second door')
check(policy.prompt({catalog[1]})==dofile('lua/core/raw_code.lua').guidance_for(),'no connectors, no index line: the one guidance and nothing else')
-- The model-facing guidance is policy text, not documentation: keep it in step with the fence above, or the
-- model is told about a rule that no longer exists (31/10: the guidance still promised the retired peer
-- fence). Both halves are asserted so a one-sided edit fails here.
check(not policy.guidance:find('ordinary remote calls outside the script',1,true) and not policy.guidance:find('read-only command (git status',1,true),'the routing hint does not describe the retired read-only peer fence')
check(policy.guidance:find('tools.at(node).<tool>(args)',1,true) and policy.guidance:find('never replayed',1,true),'the routing hint states the peer path and the no-replay rule')
-- Item 29 (operator 14/12): node_update is still direct-call only, but a script's call files ONE operator request
-- (lua/core/approve.lua REQUESTABLE) and runs nothing, instead of refusing. scripts/test-node-update-request.lua
-- owns the decision and the wake; this is the boundary's view of it.
local asked=run('return await tools.node_update({node:"peer-nowhere",action:"request",reason:"boundary row"});')
local av=asked.value;for _=1,2 do if type(av)=='string' then av=json.decode(av) end end;av=type(av)=='table' and av or {}
check(asked.ok and av.state=='waiting_operator' and av.effect=='none' and tostring(av.request):match('^req%-'),'a script node_update files an operator request and runs nothing: '..json.encode(asked):sub(1,400))
print(json.encode({ok=true,checks=checks}))
