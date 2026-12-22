-- A managed guest converts to a two-sided binding only by explicit consent (22/12).
--
-- A Windows managed guest carries WASM_AGENT_MANAGED=1 and enrollment.json, with no binding.json. That
-- used to refuse every /bind with binding_existing_managed_enrollment_preserved, so the owner could not
-- turn the expiring enrollment into a permanent binding. An explicit /bind (the human typed PERMANENT
-- or BIND after the preview) now submits the request under the same identity and pins; the registry
-- still needs an administrator's acceptance, and from that submission binding.json is the consent
-- record (enrollment.profile defers to it). The consent word is still required before anything is
-- stored, and a managed node with no consent word stores nothing.
local json=dofile('lua/vendor/json.lua')
local paths=dofile('lua/core/paths.lua')
local binding=dofile('lua/core/binding.lua')
local enrollment=dofile('lua/core/enrollment.lua')
local id=json.decode(host.node_identity())
local pin={node_id=id.node_id,public_key=id.public_key}
local service='http://127.0.0.1:12432'
local preflight_error='binding_existing_server_owned; bind in its owner runtime or stop it explicitly'
local posted=nil
local checks=0
local function check(v,label) assert(v,label); checks=checks+1 end

local real_getenv=host.getenv
host.getenv=function(name)
  if name=='WASM_AGENT_MANAGED' then return '1' end
  return real_getenv(name)
end

-- The managed enrollment the guest already consented to (owner ran wa connect).
check(host.write_file(paths.config()..'/enrollment.json',json.encode({
  schema=1,active=true,service=service,operators={pin},local_role='guest',
  consented_at=1797966479,expires_at=1829502479,port=60508,
  authority='full-user-account',consent_id='fixture-consent'})),'the fixture writes enrollment.json')
check(not binding.present(),'no binding.json exists before the conversion')

host.http=function(method,url,headers,payload)
  local value
  if url:match('/service$') then
    value={protocol=1,binding_protocol=1,binding_lifetimes={'standard','permanent'},enrollment_ready=true,operators={pin}}
  elseif method=='POST' and url:match('/bindings/request$') then
    posted=json.decode(payload)
    value={ok=true,binding={digest=host.sha256(payload),request=posted,state='pending',revision=1}}
  elseif method=='GET' and url:find('/bindings/request?',1,true) then
    local stored=json.decode(host.binding_state('read','{}')).state or {}
    value={ok=true,binding={digest=stored.digest,request=stored.request or {},state='pending',revision=stored.revision or 1}}
  else error('unexpected request '..tostring(method)..' '..url) end
  return json.encode({status=200,body=json.encode(value)})
end
host.binding_transport=function(action)
  if action=='preflight' then return json.encode({ok=false,error=preflight_error}) end
  if action=='start' then return json.encode({ok=true,state='standby',owner='another process'}) end
  if action=='status' then return json.encode({state='standby',owner='another process'}) end
  return json.encode({ok=false,error='binding_transport_action_invalid'})
end

local preview=binding.inspect(service)
check(preview.ok,'the managed guest inspects the service: '..json.encode(preview))

-- The ordinary word cannot carry the no-expiry intent, and a refusal stores nothing.
local refused=binding.begin(preview,'BIND',nil,'permanent')
check(refused.error=='binding_permanent_consent_required','the ordinary BIND word refuses the permanent intent: '..json.encode(refused))
check(posted==nil and not binding.present(),'a refused conversion posts and stores nothing')

-- The explicit PERMANENT word converts the managed enrollment into a submitted binding request.
local submitted=binding.begin(preview,'PERMANENT',nil,'permanent')
check(submitted.ok and submitted.state=='pending','the explicit permanent bind submits on a managed guest: '..json.encode(submitted))
check(submitted.error~='binding_existing_managed_enrollment_preserved','the old managed-enrollment refusal is gone')
check(submitted.lifetime=='permanent','the submitted intent is permanent: '..json.encode(submitted))
check(submitted.attachment=='standby','the running node keeps the transport: '..json.encode(submitted))
check(posted~=nil and posted.lifetime=='permanent','the registry request carries lifetime=permanent')
check(posted and posted.node_id==pin.node_id and posted.public_key==pin.public_key,'the request is signed for the same identity')
check(posted and #posted.operators==1 and posted.operators[1].node_id==pin.node_id,'the request pins the service operators')
local stored=json.decode(host.binding_state('read','{}')).state or {}
check(stored.phase=='pending' and stored.request and stored.request.lifetime=='permanent','the pending request was persisted: '..json.encode(stored.phase))
check(enrollment.managed(),'the converted node is still managed (binding present)')
local profile,problem=enrollment.profile()
check(profile==nil and problem=='binding_inactive_or_expired','while pending the binding owns consent and admission is inactive: '..tostring(problem))

print(json.encode({ok=true,checks=checks}))
