-- Actual agent loop, deterministic mock provider; native tools and private workspace.
local json=dofile('lua/vendor/json.lua')
local env=host.getenv;local setting=nil;local asset_override=nil
host.getenv=function(k)
 if k=='WASM_AGENT_RAW_CODE' then return setting end
 if k=='WASM_AGENT_CODEMODE' then return setting end
 if k=='WASM_AGENT_CODEMODE_ASSETS' then return asset_override end
 if k=='WASM_AGENT_LLM_API_KEY' then return 'private-fixture' end
 if k=='WASM_AGENT_PROVIDER' then return 'opencode-go' end
 if k=='WASM_AGENT_LLM_MODEL' then return 'deepseek-v4.1-flash' end
 return env(k)
end
host.http=function()error('network forbidden')end;host.http_stream=host.http
local memory=dofile('lua/core/memory.lua');memory.setup()
local provider=dofile('lua/core/provider.lua')
local original=dofile
dofile=function(p)if p=='lua/core/provider.lua' then return provider end;return original(p)end
local agent=original('lua/core/agent.lua');dofile=original
local tools=dofile('lua/core/tools.lua')
local checks=0;local function check(v,label)assert(v,label);checks=checks+1 end
local root=dofile('lua/core/paths.lua').data()..'/coding';assert(host.write_file(root..'/sum.txt','a-b'))
local sid=memory.start_session('','native default coding',{user_id='master'})
memory.set_session_workspace(sid,{required=true,state='allocated',worktree=root})
local rounds=0;local nested
local examples={}
local function example(prompt,name)
 local code=prompt:match('`(return await tools%.'..name..'%b())`')
 check(code,'first request has a runnable '..name..' example without schema discovery')
 local args=json.decode(code:match('%((.*)%)'))
 return code,args
end
provider.complete_with=function(_,messages,schemas)
 rounds=rounds+1;local names={};for _,s in ipairs(schemas)do names[s['function'].name]=true end
 check(names.run,'DEFAULT_POSITIVE: eligible coding exposes the run tool without opt-in')
 check(names.run and names.session_worktree and not names.read and not names.bash and not names.tool_call,'one way to act: the run tool and the control plane, no ordinary tools beside it')
 check(messages[1].content:find('Work in code: call the run tool',1,true),'runtime guidance names the one door')
 if rounds==1 then
  local bash,command=example(messages[1].content,'bash')
  local edit,patch=example(messages[1].content,'edit')
  check(command.command and command.cwd and type(command.timeout_seconds)=='number','shell example includes cwd and timeout in seconds')
  check(patch.path and patch.edits[1].old_text and patch.edits[1].new_text,'edit example shows nested keys')
  examples={bash=bash,edit=edit,patch=patch}
  setting='off' -- active admissions must not follow a later setting change
  return {content='',finish_reason='tool_calls',tool_calls={{id='native-default-call',type='function',['function']={name='run',arguments=json.encode({code='const r=await tools.read({path:"sum.txt"}); await tools.edit({path:"sum.txt",edits:[{old_text:r.content,new_text:"a+b"}]}); return (await tools.read({path:"sum.txt"})).content;'})}}}}
 end
 check(rounds==2,'no replay or extra model rounds')
 for _,m in ipairs(messages)do if m.role=='tool' and m.tool_call_id=='native-default-call' then nested=dofile('lua/core/tool_output.lua').parse_view(m.content) end end
 -- The model's view is the outcome (14/11): summary + calls (their evidence references) + full_result;
 -- the complete result - backend and every attempt included - is the stored file it names.
 check(nested and nested.ok and type(nested.summary)=='string' and nested.attempts==nil and nested.backend==nil,'the script result reaches the agent loop as its lean view: '..json.encode(nested or {}):sub(1,200))
 local full=nested.full_result and host.read_file(dofile('lua/core/paths.lua').data()..'/tool-results/'..nested.full_result.sha256..'.txt')
 local complete=full and json.decode(full)
 check(complete and complete.backend=='rust-wasmtime-quickjs-wasi' and #complete.attempts==3,'real native backend result is kept whole in the file the view names')
 check(#nested.calls==3,'all nested results retained')
 -- The view names each nested original by its hash (lighter evidence, 14/11); the file is where tool_result reads it.
 for _,call in ipairs(nested.calls)do local bytes=host.read_file(dofile('lua/core/paths.lua').data()..'/tool-results/'..call.sha256..'.txt');check(bytes and host.sha256(bytes)==call.sha256 and call.evidence==nil and call.status==200,'nested original matches exact hash')end
 return {content='FIXTURE-DONE',finish_reason='stop',tool_calls={}}
end
local bot=agent.new(sid,function()end,'master','master','')
check(bot:run('Repair the private coding fixture')=='FIXTURE-DONE','actual agent finishes mock-provider loop')
check(host.read_file(root..'/sum.txt')=='a+b','real workspace edit verified')
local policy=dofile('lua/core/codemode_policy.lua')
local function context(child)return {session_id=sid,user_id='master',subagent=child}end
local function visible(role,c)local names={};for _,s in ipairs(tools.all(role,c,memory))do names[s['function'].name]=true end;return names end
local off=context()
check(visible('master',off).run and not visible('master',off).codemode,'legacy off cannot remove run')
check(tools.dispatch(memory,'run',{code='return 1'},'master',off).ok,'legacy off still executes')
local opt=context()
-- Execute the advertised scripts verbatim against the native guest. Reading before editing
-- supplies the real anchor, not a schema lookup or an argument repair.
local function advertised(script,tool)
 local r=tools.dispatch(memory,'codemode',{code=script},'master',opt)
 check(r.ok and #r.calls==1 and r.calls[1].name==tool and r.calls[1].status==200,
  'advertised '..tool..' is exactly one successful call: '..json.encode(r):sub(1,250))
end
advertised(examples.bash,'bash')
local sample=examples.patch
check(sample.path=='sum.txt' and sample.edits[1].old_text=='a-b','example edit targets the scratch fixture')
assert(host.write_file(root..'/sum.txt','a-b'))
check(tools.dispatch(memory,'read',{path=sample.path},'master',opt).content=='a-b','read the edit anchor')
advertised(examples.edit,'edit')
check(host.read_file(root..'/sum.txt')=='a+b','advertised edit changed the selected bytes')
local prior_dispatch=tools.dispatch;local prior_cancel=host.run_cancelled;local cancelled=false
host.run_cancelled=function()return json.encode({cancelled=cancelled})end
tools.dispatch=function(m,n,a,r,c)local result=prior_dispatch(m,n,a,r,c);if n=='read' then cancelled=true end;return result end
local interrupted=tools.dispatch(memory,'codemode',{code='await tools.read({path:"sum.txt"}); await tools.write({path:"cancelled.txt",content:"never"});'},'master',opt)
tools.dispatch=prior_dispatch;host.run_cancelled=prior_cancel
check(not interrupted.ok and #interrupted.calls==1 and host.read_file(root..'/cancelled.txt')==nil,'cancellation after completed read never admits or replays following effect')
setting='invalid';check(policy.pin(memory,'master',context()).enabled,'obsolete setting has no effect')
setting=nil
check(visible('guest',context()).run and not visible('guest',context()).bash,'guest receives transport only')
local guest=tools.dispatch(memory,'run',{code='return await tools.read({path:"sum.txt"})'},'guest',{session_id=sid,user_id='guest'})
check(not guest.ok and #guest.calls==0,'guest cannot read files')
local restricted=context({id='explore',allowed={read=true}})
restricted.model_call=true
local read=tools.dispatch(memory,'run',{code='return (await tools.read({path:"sum.txt"})).content'},'master',restricted)
check(read.ok and read.value=='"a+b"','child uses run for its one grant: '..json.encode(read):sub(1,300))
for _,script in ipairs({'return await tools.bash({command:"pwd"})','return await tools.write({path:"sum.txt",content:"forbidden"})','return await tools.at("other").read({path:"sum.txt"})','return await results.get("op-other")','return await read("op-other")'})do
 local denied=tools.dispatch(memory,'run',{code=script},'master',restricted)
 check(not denied.ok,'transport does not grant: '..script)
end
check(host.read_file(root..'/sum.txt')=='a+b' and not restricted.subagent.allowed.run,'no mutation of file or grants')
for _,name in ipairs({'read','write','bash','tool_call','tool_search','codemode'}) do
 local rejected=tools.dispatch(memory,name,{},'master',{model_call=true})
 check(rejected.error=='codemode_only' and rejected.effect=='none','direct model call refused: '..name)
end
local cmd={['function']={name='bash',arguments='{"command":"pwd"}'}}
check(not tools.start_parallel_bash({cmd,cmd},memory,'master',{model_call=true}),'no parallel direct route')
local allowed={codemode=true,read=true,write=true,edit=true,bash=true,integrate=true,session_worktree=true}
check(not visible('master',context({id='specialized',allowed=allowed})).codemode,'specialized profile not promoted')
check(not visible('master',context({id='self-reporter',allowed=allowed})).codemode,'other specialist profile not promoted')
local worker=context({id='orchestration-worker',allowed=allowed})
check(visible('master',worker).run,'authorized coding-worker gets default')
local bounded=tools.dispatch(memory,'codemode',{code='let fenced=false; try{ await tools.session_worktree({}); }catch(e){ fenced=/Direct call only/.test(String((e&&e.message)||e)); } return String(fenced);'},'master',worker)
check(bounded.ok and bounded.value=='"true"','worker ceiling retained: the control plane is visible and still refuses: '..json.encode(bounded):sub(1,300))
local discovery=tools.dispatch(memory,'codemode',{code='const r=await searchTools("read",{limit:8}); return r.some(t=>t.name==="read") && !r.some(t=>t.name==="integrate");'},'master',worker)
-- Description hits (bash, edit, programResult) used to fill the page before read.
local first=tools.dispatch(memory,'codemode',{code='const r=await searchTools("READ",{limit:1}); return r.length===1 && r[0].name==="read";'},'master',worker)
check(first.ok and first.value=='true','exact tool name wins even with limit 1')
-- The tool_search shape and a listing: both used to be refused (28/10).
local shapes=tools.dispatch(memory,'codemode',{code='const a=await searchTools({query:"read",limit:3}); const b=await searchTools("*"); const c=await searchTools(""); const d=await searchTools({query:"*",limit:1,offset:1}); return JSON.stringify([Array.isArray(a)&&a[0]?.name==="read"&&a[1]?.name==="read_op", b.length>0 && b.length<=50, JSON.stringify(c)===JSON.stringify(b), d.length===1 && d[0].name===b[1].name]);'},'master',worker)
check(shapes.ok and tostring(shapes.result or shapes.value or ''):find('[true,true,true,true]',1,true) or json.encode(shapes):find('[true,true,true,true]',1,true),'searchTools takes {query,limit} and lists the catalogue with "*" or "": '..json.encode(shapes):sub(1,400))
check(discovery.ok and discovery.value=='true','worker guest-local discovery needs no facade or new delegation authority')
local denied=tools.dispatch(memory,'codemode',{code='return await tools.grep({pattern:"x"});'},'master',worker)
check(not denied.ok and #denied.calls==0,'wrapper grants no missing primitive')
local effect=tools.dispatch(memory,'codemode',{code='await tools.write({path:'..json.encode(root..'/../outside.txt')..',content:"forbidden"});'},'master',worker)
check(not effect.ok and host.read_file(root..'/../outside.txt')==nil,'native nested workspace effect refuses without writing outside binding')
local unknown=context();local p=policy.pin(memory,'master',unknown)
check(p.enabled,'default policy pinned')
unknown.subagent={id='explore',allowed={read=true}}
check(not policy.admit(memory,'master',unknown),'profile authority drift denied despite pin')
local role_ctx=context();policy.pin(memory,'master',role_ctx)
check(not policy.admit(memory,'guest',role_ctx),'role drift denied despite prior MASTER pin')
local unbound=memory.start_session('','unbound',{user_id='master'})
-- The default of a node is code mode on. An unbound session is offered the capability rather than
-- silently classified as coding: the VM carries no authority, so naming a session does not grant it.
local unpinned=policy.pin(memory,'master',{session_id=unbound})
check(unpinned.enabled and unpinned.mode=='native','unbound session gets code mode by default')
-- An engine-off prefix could record raw_mode=native while offering direct tools beside run.
local cache=dofile('lua/core/prompt_cache.lua')
local c={session_id=unbound,user_id='master',role='master'}
cache.enforce(c,{system='old instructions',tools=tools.all('master'),raw_mode='native',raw_decided=true})
setting='off'
local oldbot=agent.new(unbound,function()end,'master','master','')
oldbot:build_context()
local migrated=cache.read(c)
check(#migrated.tools==1 and migrated.tools[1]['function'].name=='run','legacy off prefix refrozen without direct tools')
setting=nil
asset_override=root..'/missing'
local missing=policy.pin(memory,'master',context())
check(not missing.enabled and tostring(missing.unavailable):find('codemode_sandbox',1,true),'missing assets refuse visibly before advertising')
local ready,reason=pcall(function() return agent.new(unbound,function()end,'master','master',''):build_context() end)
check(not ready and tostring(reason):find('codemode_unavailable',1,true),'unready engine refuses before inference, no fallback')
assert(host.write_file(root..'/corrupt/quickjs.wasm','corrupt'));assert(host.write_file(root..'/corrupt/prelude.js','corrupt'))
asset_override=root..'/corrupt'
local corrupt=policy.pin(memory,'master',context())
check(not corrupt.enabled and tostring(corrupt.unavailable):find('hash mismatch',1,true),'corrupt assets fail readiness with the reason kept')
asset_override=nil
print(json.encode({ok=true,checks=checks,rounds=rounds,backend=nested.backend,paid_calls=0}))
