-- No real registry or peer traffic. Exercise the shared accept and existing-binding paths.
local json=dofile('lua/vendor/json.lua')
local id=string.rep('a',32)
local peer={node_id=id,public_key=string.rep('b',64),name='apps-vnic',binding={state='accepted'}}
local preview={ok=true,service='https://registry.invalid',binding={request=peer}}
local verdict,posts,checks=nil,0,0
host.node_identity=function() return json.encode(peer) end
host.sign=function() return '{"signature":"fixture"}' end
host.http=function(method,url)
  if method=='POST' then
    assert(url==preview.service..'/bindings/accept');posts=posts+1
  else
    assert(method=='GET' and url==preview.service..'/lookup?node_id='..id)
  end
  return json.encode({status=200,body=json.encode({ok=true,node_id=id,public_key=peer.public_key,binding=peer.binding})})
end
host.mesh_call=function(raw)
  local q=json.decode(raw)
  assert(q.dry_run and q.node==id and q.capability=='status')
  checks=checks+1
  return json.encode(verdict)
end
local original=dofile
dofile=function(path)
  if path=='lua/core/nodes.lua' then
    return {peers=function(opts) assert(opts.fresh);return {peer} end,rendezvous_url=function() return preview.service end}
  end
  return original(path)
end
local binding=dofile('lua/core/binding.lua')
local cli=dofile('lua/core/binding_cli.lua')
local function check() return cli.run('bind','check apps-vnic',nil,function() end) end
verdict={ok=false,error='mesh_unknown_node'}
local missing=binding.accept(preview,'ACCEPT')
assert(missing.binding_accepted and not missing.ok and missing.enrollment=='incomplete')
assert(missing.mesh_reason=='mesh_unknown_node' and missing.next_step:find('authorized fleet signer'))
assert(check().error=='mesh_enrollment_incomplete')
verdict={ok=false,error='mesh_unavailable',reason='roster_unverified'}
assert(check().mesh_reason=='roster_unverified')
verdict={ok=true,decision='deny',reason='revoked',to={node_id=id}}
assert(check().next_step:find('Stop'))
verdict={ok=true,decision='allow',to={node_id='another'}}
assert(not check().ok)
verdict.to.node_id=id
local verified=check()
assert(verified.ok and verified.enrollment=='signed_member' and verified.next_step:find('push-roster '..id,1,true))
assert(posts==1 and checks==6)
assert(binding.accept(preview,'ACCEPT').enrollment=='signed_member')
assert(posts==2 and checks==7)
print('binding mesh: missing, unsigned, denied, wrong identity and verified member passed')
