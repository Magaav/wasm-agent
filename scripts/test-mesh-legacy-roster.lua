-- A master's `wa fleet push-roster` to a node with NO roster yet arrives as a relayed mesh envelope;
-- the target's admission answers mesh_legacy (no roster: today's pins decide) and the inner call must
-- reach `roster_call` - the pins authorize the one call that installs the roster.
--
-- Measured on bound-node (24/12): the mesh_legacy fallback handed the inner `roster` call to
-- `wa_node_call`, whose managed capability list has no `roster` name, and the master's push-roster
-- was answered `capability_not_granted`. Hermetic: no registry, no peer, no model.
local json=dofile('lua/vendor/json.lua')
local binding=dofile('lua/core/binding.lua')
local checks=0
local function ok(value,label) checks=checks+1;if not value then error('FAILED: '..tostring(label),2) end end

local identity=json.decode(host.node_identity())
local master={node_id=string.rep('a',32),public_key=string.rep('b',64)}
-- The binding's accepted operators (today's pins) admit this one master; nothing else.
binding.authorize=function(id,key)
  if id==master.node_id and key==master.public_key then return {node_id=id,public_key=key,role='master'} end
  return nil
end

-- If the legacy fallback reaches the managed capability list, it answers capability_not_granted.
local node_calls={}
function wa_node_call(payload)
  local asked=json.decode(payload) or {}
  node_calls[#node_calls+1]=tostring(asked.capability)
  return json.encode({reply=json.encode({error='capability_not_granted'})})
end
function wa_mesh_admit() return json.encode({ok=true}) end
function wa_mesh_clear() end
host.sign=function(message) return json.encode({signature='sig-'..host.sha256(message):sub(1,16)}) end
host.verify=function() return true end

local verify_calls,install_calls=0,0
local inner_body,inner_headers
local function legacy_admission()
  return json.encode({ok=false,error='mesh_legacy',reason='roster_unreadable:no policy.json:legacy_pins',
    inner_body=inner_body,inner_headers=inner_headers})
end
host.mesh_call=function(raw)
  local q=json.decode(raw)
  if q.admit then
    assert(q.admit.transport=='relay','the mesh admission runs on the relay path')
    return legacy_admission()
  elseif q.verify_roster then
    verify_calls=verify_calls+1
    return json.encode({ok=true,fingerprint='a29cdebe93795b57'})
  elseif q.install_roster then
    install_calls=install_calls+1
    local r=q.install_roster
    assert(r.caller_node_id==master.node_id,'install_roster carries the accepted operator as caller')
    assert(r.caller_public_key==master.public_key,'and the key the pins carry for it')
    assert(r.target_node_id==identity.node_id,'and the target is this node')
    return json.encode({ok=true,fleet='ohana',fingerprint='a29cdebe93795b57',nodes=11,roster_key=string.rep('c',64)})
  end
  error('unexpected mesh_call: '..tostring(raw))
end

local function push_request(from,key,nonce)
  inner_body=json.encode({from_node_id=from,to_node_id=identity.node_id,request_id='r-'..nonce,
    capability='roster',args={action='push',roster=string.rep('R',40),roster_key=string.rep('c',64)}})
  inner_headers={{'x-wa-node',from},{'x-wa-pub',key},{'x-wa-ts',tostring(math.floor(host.now()))},{'x-wa-sig','sig-'..nonce}}
  return build_request(from,key,nonce)
end

function build_request(from,key,nonce)
  local stamp=tostring(math.floor(host.now()))
  return json.encode({id='rid-'..nonce,method='POST',path='/node/call',
    headers={{'x-wa-mesh','1'},{'x-wa-node',from},{'x-wa-pub',key},{'x-wa-ts',stamp},{'x-wa-sig','sig-'..nonce}},
    body=json.encode({schema=1,request_id='m-'..nonce,from_node_id=from,to_node_id=identity.node_id,
      capability='roster',args={},inner_body=inner_body,inner_headers=inner_headers}),
    budget_ms=40000,deadline_ms=(host.now()*1000)+40000})
end

-- 1. The accepted operator's push reaches roster_call: verified, installed, answered with its own
-- signed reply, and the managed capability list is never asked about a name it does not carry.
local answer=binding.serve(push_request(master.node_id,master.public_key,'1'))
ok(answer.status==200,'the relayed roster push is answered')
ok(verify_calls==1,'the roster was verified before anything was written')
ok(install_calls==1,'the roster was installed through roster_call')
ok(#node_calls==0,'wa_node_call was not asked about roster: '..json.encode(node_calls))
local envelope=json.decode(answer.body) or {}
ok(type(envelope.reply)=='string' and type(envelope.reply_sig)=='string','the answer is a signed reply envelope')
ok(not tostring(answer.body):find('capability_not_granted',1,true),'and not capability_not_granted')
local reply=json.decode(envelope.reply) or {}
ok(reply.ok==true and reply.fleet=='ohana','the installed roster is the answer')

-- 2. A caller the pins do not accept is refused by name before verify or install is reached.
verify_calls,install_calls=0,0
local stranger=string.rep('d',32)
local denied=binding.serve(push_request(stranger,string.rep('e',64),'2'))
local refused=json.decode(denied.body or '') or {}
ok(refused.error=='unknown_caller','a stranger is refused by name: '..json.encode(refused))
ok(verify_calls==0 and install_calls==0,'and nothing is verified or installed')
ok(#node_calls==0,'still never the managed capability list')

-- 3. A non-roster inner call on the legacy path still goes to wa_node_call, as before.
inner_body=json.encode({from_node_id=master.node_id,to_node_id=identity.node_id,request_id='r-status',
  capability='status',args={}})
inner_headers={{'x-wa-node',master.node_id},{'x-wa-pub',master.public_key},{'x-wa-ts',tostring(math.floor(host.now()))},{'x-wa-sig','sig-s'}}
local plain=binding.serve(build_request(master.node_id,master.public_key,'3'))
ok(#node_calls==1 and node_calls[1]=='status','a status call on the legacy path still reaches wa_node_call: '..json.encode(node_calls))

print(('mesh legacy roster push ok (%d checks, 0 skipped)'):format(checks))
