-- Scratch state and synthetic process outputs. No Codex login, key, inference or child process.
local reason = dofile("scripts/lib/scratch-home.lua").guard("test-openai-sub.lua")
if reason then error(reason) end
local json=dofile("lua/vendor/json.lua")
host.getenv=dofile("scripts/lib/test-provider.lua").getenv({WASM_AGENT_PROVIDER="opencode-go",
  OPENAI_API_KEY="fixture-only",WASM_AGENT_LLM_MODEL="other-provider-model"})
host.http=function() error("unexpected HTTP") end
host.http_stream=host.http
dofile("lua/core/memory.lua").setup()
local seat=dofile("lua/core/openai_sub.lua")
local signed=false
seat.signed_in=function() return signed end
seat.login=function() return {url="https://auth.openai.com/codex/device",code="TEST-XXXX"} end
local load_file=dofile
dofile=function(path)
  if path=="lua/core/openai_sub.lua" then return seat end
  return load_file(path)
end
local pm=dofile("lua/core/provider_management.lua")
local p=dofile("lua/core/provider.lua")
local n=0
local function check(v,label) assert(v,label); n=n+1 end
p.scope_session("seat-unrelated")
p.scope_session("seat-parent")
local state=pm.state()
local row=state.providers[4]
check(row.id==seat.id and not row.configured and not row.operator_url,"no API credential or vault fallback")
local login=pm.login_views(state,{})[5].options[1].act()
check(login.lines[4]=="TEST-XXXX","device instructions shown only on login page")
login.options[1].act()
check(p.active().id=="opencode-go","failed authentication does not switch")
signed=true
pm.provider_views(pm.state(),{})[5].options[2].act()
check(p.active().id==seat.id and p.configured(),"select ChatGPT")
check(p.settings().model==seat.models[1] and #p.list_models(nil,{cached=true})>0,"own catalog")
check(p.serves("other-provider-model")==false,"no cross-route model")
check(p.set_reasoning("high",p.selection_revision()),"effort accepted")
check(not p.set_reasoning("unknown",p.selection_revision()),"invalid effort refused")
local lines=dofile("lua/core/status.lua").session_lines("seat-parent",{cached=true})
local report=table.concat(lines," ")
check(report:find("ChatGPT") and report:find("reasoning high") and not report:find("TEST%-XXXX"),"status without code")
local child=dofile("lua/core/subagents.lua").selection({}, {model=p.settings().model,reasoning="high"}, {})
check(child and child.provider==seat.id and child.reasoning=="high","child selection")
p.pin({session_id="seat-child",parent_session_id="seat-parent"})
check(p.settings().provider==seat.id and p.reasoning().selected=="high","inherited pin")
local tools={{type="function",["function"]={name="run"}}}
local function decision(name,args)
  return json.encode({action=name,text="",arguments=args})
end
seat.complete=function(model,effort,_,declared)
  check(effort=="high" and model==seat.models[1],"effort reaches the provider")
  return seat.decode(decision("run",'{"code":"return 42"}'),declared,model,{prompt_tokens=30,completion_tokens=10})
end
local result=p.complete({{role="user",content="fixture"}},tools,true,{})
check(result.finish_reason=="tool_calls" and result.tool_calls[1]["function"].name=="run","normal WA tool call")
check(not pcall(seat.decode,decision("bash","{}"),tools),"undeclared tool refused")
check(not pcall(seat.decode,decision("run","[]"),tools),"array refused")
check(not pcall(seat.decode,'{"action":"run"',tools),"truncated response refused")
check(seat.decode('{"action":"answer","text":"done","arguments":"{}"}',tools).content=="done","final reply")
local function script(code,args,name)
  return seat.decode(json.encode({action=name or "run",code=code,text="",arguments=args}),tools)
end
local code=[=[const a="quoted";
return await tools.bash({command:"echo 'ok'"})]=]
local decoded=script(code,'{"raw":{"src":"line"}}')
local args=json.decode(decoded.tool_calls[1]["function"].arguments)
check(args.code==code and args.raw.src=="line","script and raw bytes survive")
check(not pcall(script,code,'{"code":"other"}'),"ambiguous script refused")
check(not pcall(script,code,"{}","bash"),"undeclared script refused")
check(not pcall(script,code,"{"),"malformed object refused")
check(not pcall(script,"","{}"),"empty script refused")
p.unpin()
p.scope_session("seat-unrelated")
check(p.active().id=="opencode-go","unrelated session keeps default")
p.scope_session("seat-new")
check(p.active().id==seat.id and p.reasoning().selected=="high","new sessions take the node default")
print("OpenAI subscription: "..n.." checks, no network calls")
