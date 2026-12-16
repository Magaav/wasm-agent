-- The official Codex client owns device login, refresh and inference. WA owns
-- session selection, tool authorization, dispatch and transcript replay.
local json = dofile("lua/vendor/json.lua")
local paths = dofile("lua/core/paths.lua")
local M = { id = "openai-sub", label = "OpenAI (ChatGPT subscription)",
  models = {"gpt-6.3-astra","gpt-6.2-astra","gpt-6.2-sol","gpt-6.1-sol"},
}
-- This bootstrap list mirrors the installed Codex catalog. Authorization and
-- actual model availability remain the signed-in account's decision.
function M.levels(model)
  local levels={low="low",medium="medium",high="high",xhigh="xhigh",max="max",ultra="ultra"}
  if model=="gpt-6.3-astra" then levels.persistent="persistent" end
  return levels
end
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function home() return paths.data() .. "/openai-sub/codex" end
local function command(seconds)
  -- Never inherit a pay-as-you-go key or another client's signed-in profile.
  return "env -u OPENAI_API_KEY -u CODEX_API_KEY -u CODEX_ACCESS_TOKEN -u OPENAI_BASE_URL " ..
    "CODEX_HOME=" .. q(home()) .. " timeout -k 5 " .. seconds ..
    " codex -c 'forced_login_method=\"chatgpt\"' -c 'cli_auth_credentials_store=\"file\"' "
end
local function capture(cmd)
  local p = io.popen(cmd, "r")
  if not p then return "", false end
  local text = p:read("a") or ""
  local ok = p:close()
  return text, ok == true
end
local function supported() return package and package.config:sub(1,1) == "/" and io and type(io.popen) == "function" end
local seen
function M.signed_in(refresh)
  if not supported() then return false end
  if not host.path_kind or host.path_kind(home() .. "/auth.json") ~= "file" then seen=nil; return false end
  local now = os.time()
  if not refresh and seen and seen.home == home() and now-seen.at < 15 then return seen.ok end
  local text, ok = capture(command(5) .. "login status </dev/null 2>&1")
  local valid = ok and text:find("Logged in using ChatGPT",1,true) ~= nil
  seen = {home=home(),at=now,ok=valid}
  return valid
end

function M.login()
  if not supported() then return nil, "This seat needs Codex CLI on Linux." end
  -- The CLI keeps polling after the balloon opens. Only the public link and
  -- the temporary device code cross back. The private log is unlinked on exit.
  local h = q(home())
  local script = "umask 077; command -v codex >/dev/null || exit 1; mkdir -p " .. h ..
    " && cd " .. h .. [[ || exit 1
    log=$(mktemp ./login.XXXXXXXX) || exit 1
    (trap 'rm -f "$log"' EXIT; ]] .. command(930) .. [=[login --device-auth >"$log" 2>&1) </dev/null >/dev/null 2>&1 &
    for i in $(seq 1 100); do
      test -f "$log" || break
      code=$(sed -E 's/\x1B\[[0-9;]*[a-zA-Z]//g' "$log" | grep -Eo '^[[:space:]]*[A-Z0-9]{4,6}-[A-Z0-9]{4,6}[[:space:]]*$' | head -1)
      if test -n "$code" && grep -Fq 'https://auth.openai.com/codex/device' "$log"; then printf '%s' "$code"; exit 0; fi
      sleep .1
    done
    exit 1]=]
  local text, ok = capture(script)
  local code = text:match("^%s*([A-Z0-9]+%-[A-Z0-9]+)%s*$")
  if not ok or not code then return nil, "Device sign-in unavailable. Check Codex CLI, network and device authentication." end
  return {url="https://auth.openai.com/codex/device",code=code}
end

function M.profile()
  return {id=M.id,label=M.label,transport="codex-cli",subscription=true,key_less=true,
    base_url="codex-cli:",api_key=M.signed_in() and "cli-owned" or "",
    models=M.models,default_model=M.models[1],reports_limits=false}
end

-- A single structured decision per WA round. Tool results are carried forward
-- by WA, so a child receives only the tools its own envelope exposes.
local function schema(tools)
  local names = {"answer"}
  for _, tool in ipairs(tools or {}) do
    local fn = tool["function"] or tool
    if type(fn.name) == "string" then names[#names+1] = fn.name end
  end
  return {type="object",additionalProperties=false,required={"action","text","arguments","code"},
    properties={action={type="string",enum=names},code={type="string"},text={type="string"},arguments={type="string"}}}
end

function M.decode(text, tools, model, usage)
  local ok, decision = pcall(json.decode, text)
  if not ok or type(decision)~="table" or type(decision.text)~="string" or type(decision.arguments)~="string" then
    error("openai_sub_invalid_response",0)
  end
  local calls = {}
  if decision.action ~= "answer" then
    local allowed = false
    for _,tool in ipairs(tools or {}) do
      local fn=tool["function"] or tool
      if fn.name and fn.name==decision.action then allowed=true end
    end
    if not allowed then error("openai_sub_undeclared_tool: no tool dispatched",0) end
    local valid,obj=pcall(json.decode,decision.arguments)
    if not valid or type(obj)~="table" or not decision.arguments:match("^%s*{") then
      error("openai_sub_invalid_tool_arguments: expected a JSON object, no tool dispatched",0)
    end
    -- Keep the script out of nested JSON. Preserve any raw map and accept older envelopes.
    if decision.code~=nil and decision.code~="" then
      if decision.action~="run" or type(decision.code)~="string" or obj.code~=nil then
        error("openai_sub_ambiguous_script: no tool dispatched",0)
      end
      obj.code=decision.code
      decision.arguments=json.encode(obj)
    end
    if decision.action=="run" and (type(obj.code)~="string" or not obj.code:match("%S")) then
      error("openai_sub_missing_script: no tool dispatched",0)
    end
    calls[1]={id="call_"..host.sha256(text..tostring(host.now())):sub(1,24),type="function",
      ["function"]={name=decision.action,arguments=decision.arguments}}
  elseif not decision.text:match("%S") then error("openai_sub_empty_response",0) end
  return {content=decision.text,commentary="",reasoning="",model=model,serving_response_model=model,
    tool_calls=calls,finish_reason=#calls>0 and "tool_calls" or "stop",usage=usage,stream_complete=true}
end

function M.complete(model, effort, messages, tools)
  if not M.signed_in() then error("openai_sub_login_required: sign in with /login",0) end
  assert(M.levels(model)[effort], "unsupported OpenAI reasoning level")
  local dir,ok=capture("umask 077; mktemp -d /tmp/wa-openai.XXXXXXXXXX")
  dir=dir:gsub("[\r\n]+$","")
  if not ok or dir=="" then error("openai_sub_scratch_unavailable",0) end
  local function run(repair)
    local function put(name, data)
      local f=assert(io.open(dir.."/"..name,"wb"))
      assert(f:write(data)); assert(f:close())
    end
    put("schema",json.encode(schema(tools)))
    put("input", (repair and "Previous tool arguments were invalid. Nothing ran. For run use code for the script and arguments set to {}.\n" or "") .. [[Respond as the model for this WA conversation. Follow the system messages in order.
Return one decision. Set code to the empty string except for run.
For the declared run tool put the JavaScript directly in code. Use arguments "{}" unless supplying a raw map.
Never put the script inside arguments or send both forms. Do not use Markdown fences.
To finish, set action to answer, text to your reply, arguments to "{}".
To use another declared WA tool, set action to its name, arguments to its JSON object encoded as a string,
and text to optional commentary. WA executes the action and returns the result. Do not act independently.
]] .. json.encode({messages=messages,tools=tools or {}}))
    local cmd="cd "..q(dir).." && "..command(600)..
      "exec --ignore-user-config --ephemeral --skip-git-repo-check --sandbox read-only "..
      "--disable shell_tool --disable unified_exec --disable multi_agent -c 'web_search=\"disabled\"' "..
      "-c "..q('model_reasoning_effort="'..effort..'"').." --model "..q(model)..
      " --output-schema schema --output-last-message answer --json - <input 2>/dev/null"
    local pipe=assert(io.popen(cmd,"r"))
    local usage,finished,failed
    for line in pipe:lines() do
      local parsed,event=pcall(json.decode,line)
      if parsed and type(event)=="table" then
        if event.type=="turn.completed" then
          finished=true
          local u=event.usage or {}
          usage={prompt_tokens=u.input_tokens,completion_tokens=u.output_tokens,
            prompt_tokens_details={cached_tokens=u.cached_input_tokens}}
        elseif event.type=="turn.failed" then failed=true end
      end
    end
    if not pipe:close() or not finished or failed then
      error("openai_sub_incomplete: check Codex access, model and network; no tool was dispatched",0)
    end
    local file=assert(io.open(dir.."/answer","rb"))
    local output=file:read("a"); file:close()
    return M.decode(output,tools,model,usage)
  end
  local success,reply=pcall(run)
  -- Only decoding failures qualify. No tool has been handed to WA at this point.
  if not success and type(reply)=="string" and (reply:match("^openai_sub_invalid_tool_arguments:")
      or reply:match("^openai_sub_missing_script:") or reply:match("^openai_sub_ambiguous_script:")) then
    os.remove(dir.."/answer")
    success,reply=pcall(run,true)
  end
  for _,name in ipairs({"input","schema","answer"}) do os.remove(dir.."/"..name) end
  os.remove(dir)
  if not success then error(reply,0) end
  return reply
end
return M
