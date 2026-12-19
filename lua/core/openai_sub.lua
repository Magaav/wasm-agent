-- Native WA Responses transport restored from a042b8d42. No Pi or CLI fallback.
local catalogue=dofile("lua/core/openai_sub_catalogue.lua")
local wire=dofile("lua/core/subscription_wire.lua")
local auth=dofile("lua/core/openai_sub_auth.lua")
local M={id="openai-sub", label="OpenAI (ChatGPT subscription)",
  models={"gpt-6.3-astra","gpt-6.2-astra","gpt-6.2-sol","gpt-6.1-sol"}}
function M.transport() return "native" end
function M.catalogue() return catalogue end
function M.wire() return wire end
function M.signed_in(identity) return (identity or auth.identity()).present==true end
function M.configured() return M.signed_in() end
function M.levels(model)
  local levels={}
  for k,v in pairs(catalogue.thinking_level_map(model) or {}) do
    if k~="minimal" and k~="off" then levels[k]=v end
  end
  return levels
end
function M.profile()
  local status=auth.identity()
  return {id=M.id,label=M.label,transport="native-codex-responses",subscription=true,key_less=true,
    base_url=wire.ENDPOINT,api_key=M.signed_in(status) and "native-owned" or "",
    credential_generation=status.generation or "absent",models=M.models,default_model=M.models[1],
    reports_limits=true}
end
function M.login(owner)
  local pending=auth.management_state(owner)
  local operation=pending and pending.operation or host.uuid()
  local flow,err=auth.manage_device("begin",operation,owner)
  if not flow then return nil,tostring(err) end
  return {url=flow.verification_url,code=flow.user_code,operation=operation}
end
function M.finish(action,operation,owner)
  local result,err=auth.manage_device(action,operation,owner)
  if not result then return nil,tostring(err) end
  return result.state
end
function M.limits() return wire.limits() end
function M.complete(...)
  local result=wire.complete(...)
  local replay=result.reasoning_items
  if replay and replay.items then
    for _,item in ipairs(replay.items) do item.wa_model=replay.model end
    result.reasoning_items=replay.items
  end
  return result
end
return M
