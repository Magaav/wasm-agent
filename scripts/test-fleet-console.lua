-- Both chat surfaces, real user tokens, real policy files, no external directory.
local json=dofile('lua/vendor/json.lua')
local users=dofile('lua/core/users.lua')
local paths=dofile('lua/core/paths.lua')
local master=assert(users.login('master'))
local guest=assert(users.login('guest'))
local me=json.decode(host.node_identity())
local checks=0
local function check(value,label) assert(value,label);checks=checks+1 end
local function has(value,token) check(value and value:find(token,1,true),token..' not in '..tostring(value)) end
local function same(a,b,label) check(a==b,label..': '..tostring(a)..' != '..tostring(b)) end
local peer={name='sensor',node_id=('b'):rep(32),public_key=('a'):rep(64),role='guest',online=true}
local req={name=peer.name,id='pair',node_id=peer.node_id,public_key=peer.public_key,operators={me},
  code='1234abcd5678',expires_at=host.now()+1200,scope='user-account-tools'}
local accepted={state='accepted',request=req,revision=1,digest='abc'}
local roster={peer}
local writes,dials=0,0
local pushes,signature=0,true
local verdict='allow'
local outage,forged,wrong,partial=false,false,false,false
local getenv=host.getenv
host.getenv=function(k)
  if k=='WASM_AGENT_RENDEZVOUS' then return 'http://127.0.0.1:14567' end
  return getenv(k)
end
local function web(value) return json.encode({status=200,body=json.encode(value)}) end
host.http=function(method,url,_,body)
  if method=='GET' then
    if url:match('/nodes$') then return web({nodes=roster}) end
    if url:find('/lookup?',1,true) then
      return web({node_id=peer.node_id,role=peer.role,public_key=peer.public_key,binding=accepted,online=peer.online})
    end
    if url:match('/service$') then return web({protocol=1,binding_protocol=1,enrollment_ready=true,operators={me}}) end
    if url:match('/bindings/pending$') then return web({ok=true,bindings={accepted}}) end
  elseif method=='POST' and url:match('/role$') then
    local request=json.decode(body)
    same(request.binding_revision,accepted.revision,'expected revision')
    same(request.node_id,peer.node_id,'exact id')
    same(request.expected_role,peer.role,'expected role')
    writes=writes+1;peer.role=request.role;return web({ok=true})
  elseif method=='POST' and url:match('/bindings/accept$') then
    local request=json.decode(body)
    same(request.code,req.code,'phrase normalized')
    writes=writes+1;return web({ok=true,binding=accepted})
  end
  error('unexpected network request: '..method..' '..url)
end
host.mesh_call=function(raw)
  local q=json.decode(raw)
  if q.verify_roster then return json.encode({ok=signature,fingerprint='abc'}) end
  if q.dry_run then
    if outage then return json.encode({ok=false,error='mesh_unknown_node'}) end
    return json.encode({ok=true,decision=verdict,reason=verdict=='deny' and 'grant_denied' or 'hierarchy_allowed',
      from={node_id=me.node_id},to={node_id=wrong and 'wrong' or q.node}})
  end
  same(q.capability,'status','only status is probed');dials=dials+1
  return json.encode({ok=true,node_id=peer.node_id,status=200,verified=true,decision='allow',body='test'})
end
local load=dofile
_G.dofile=function(path)
  if path=='lua/core/access.lua' then return {sync=function()return {ok=true}end} end
  if path=='lua/core/federation.lua' then return {refresh=function()return {peers={}}end} end
  local mod=load(path)
  if path=='lua/core/nodes.lua' then
    mod.request=function(node,route,raw)
      local request=json.decode(raw)
      same(node.node_id,peer.node_id,'matched recipient')
      same(request.capability,'roster','roster only')
      check(not request.args.replace_key_signature,'no re-anchor')
      pushes=pushes+1;return {body='installed'}
    end
    mod.remote_call=function(id,cap,args)
      same(cap,'set_role','role update');same(id,peer.node_id,'role id')
      return {ok=not partial,node_id=id,role=args.role}
    end
    mod.verified_reply=function(_,_,body)
      if body=='installed' then return {ok=true,fingerprint='abc'} end
      if forged then return nil,'remote_reply_unverified' end
      return {ok=true,serving=true,node_id=peer.node_id}
    end
  end
  return mod
end
dofile('lua/core/server.lua')
local function send(line,token)
  local r=json.decode(wa_reply(line,token or master))
  check(r.local_control==true,'not a local control: '..line)
  return r.reply
end
local function console(line,answer)
  local lines={}
  local result=dofile('lua/core/binding_cli.lua').run('fleet',line,function()return answer end,
    function(v)lines[#lines+1]=v end)
  return table.concat(lines,'\n'),result
end
local commands=dofile('lua/core/commands.lua')
same(commands.effect('/fleet'),'after_turn','not during a running turn')
has(send('/fleet'),'sensor');same(dials,0,'no fanout')
has(send('/fleet sensor master',guest),'master_required')
has(send('/fleet sensor','invalid-token'),'invalid_session')
has(send('/fleet sensor'),'Mesh verified');same(dials,1,'one verification')
forged=true;has(send('/bind sensor'),'remote_reply_unverified');forged=false
outage=true;has(send('/bind sensor'),'mesh_unknown_node');has(send('/fleet sensor master'),'mesh_unknown_node');outage=false
wrong=true;has(send('/bind sensor'),'mesh_target_mismatch');wrong=false
verdict='deny';has(send('/fleet sensor'),'grant_denied');has(send('/fleet sensor master'),'grant_denied');verdict='allow'
same(dials,2,'no dial after refusal');same(writes,0,'no implicit repair')
roster[2]=peer;has(send('/fleet sensor master'),'ambiguous');roster[2]=nil
peer.online=false;has(send('/fleet sensor master'),'offline');peer.online=true
has(send('/fleet sensor ssh'),'wa ssh sensor');same(writes,0,'ssh not executed')
has(send('/fleet sensor master'),'Type PROMOTE');has(send('CANCEL'),'cancelled')
has(send('/fleet sensor master'),'Type PROMOTE');accepted.revision=2
has(send('PROMOTE'),'Preview changed');same(writes,0,'no stale approval')
has(send('/fleet sensor master'),'Type PROMOTE');has(send('PROMOTE'),'Network role: master');same(writes,1,'one promotion')
has(send('/fleet sensor master'),'Already');same(writes,1,'idempotent')
partial=true;has(send('/fleet sensor guest'),'Type DEMOTE');has(send('DEMOTE'),'peer update unconfirmed');partial=false
same(writes,2,'no retry after partial commit')
has(send('/bind 1234-abcd-5678'),'Type ACCEPT');outage=true
has(send('ACCEPT'),'Do not repeat acceptance');outage=false;same(writes,3,'only one acceptance')
local policy=paths.config()..'/policy.json'
assert(not host.read_file(policy),'disposable profile required')
local base='{"version":1,"components":{},"other":[null,{},10000000000000001],"mesh":{"version":1,"grants":[{"caller":"*","target":"*","verb":"control","effect":"deny"}]}}'
assert(host.write_file(policy,base))
has(send('/fleet sensor permissions'),'default')
has(send('/fleet sensor blocked'),'Type PERMISSIONS');same(host.read_file(policy),base,'unchanged before approval')
assert(host.write_file(policy,base..' '));has(send('PERMISSIONS'),'preview_changed');same(host.read_file(policy),base..' ','respects concurrent edit')
has(send('/fleet sensor read-only'),'Type PERMISSIONS');has(send('PERMISSIONS'),'Saved here')
local grants=json.decode(host.read_file(policy)).mesh.grants
same(#grants,3,'preserve unrelated rule');same(grants[2].caller,peer.node_id,'inbound caller');same(grants[2].target,me.node_id,'local target')
local out,result=console('sensor blocked','PERMISSIONS');has(out,'Saved here');check(host.read_file(result.backup)~=nil,'backup')
local row=json.decode(host.read_file(policy)).mesh.grants[2]
same(row.verb,'*','all verbs');same(row.effect,'deny','deny only')
has(console('sensor default','PERMISSIONS'),'Saved here');same(host.read_file(policy),base..' ','unrelated JSON preserved')
local signed=paths.config()..'/mesh-roster.json'
local function fixture()
  assert(host.write_file(signed,json.encode({nodes={{name=peer.name,node_id=peer.node_id,public_key=peer.public_key,level=2}}})))
end
fixture()
assert(host.write_file(policy,'{"mesh":{"version":1,"roster_key":"test"}}'))
outage=true;has(send('/bind sensor sync'),'mesh_unknown_node');outage=false
signature=false;has(send('/bind sensor sync'),'roster_unverified');signature=true
has(send('/bind sensor sync'),'Type SYNC')
assert(host.write_file(signed,host.read_file(signed)..' '))
has(send('SYNC'),'preview_changed');same(pushes,0,'no stale push')
has(send('/bind sensor sync'),'Type SYNC');has(send('SYNC'),'Installed · mesh verified');same(pushes,1,'one explicit sync')
forged=true;has(send('/bind sensor sync'),'Type SYNC');has(send('SYNC'),'status unverified');forged=false
same(pushes,2,'no automatic resubmission')
req.operators={};has(send('/fleet sensor master'),'active_pinned_operator_required');req.operators={me}
req.expires_at=host.now()-1;has(send('/bind sensor sync'),'active_pinned_operator_required');req.expires_at=host.now()+600
local fresh=host.read_file(policy)
has(console('sensor read-only','PERMISSIONS'),'Saved here');has(console('sensor default','PERMISSIONS'),'Saved here')
has(host.read_file(policy),'"grants":[]')
assert(host.write_file(policy,fresh))
local lock=policy..'.fleet-lock';assert(host.write_file(lock,'occupied'))
has(console('sensor blocked','PERMISSIONS'),'policy_busy');same(host.read_file(policy),fresh,'lock preserves original')
assert(host.remove_file(lock))
check(host.write_file(policy,'{"mesh":{"version":1,"grants":[],"grants":[]}}'),'create invalid fixture')
has(console('sensor read-only','PERMISSIONS'),'policy_invalid')
assert(host.write_file(policy,base))
local memory=dofile('lua/core/memory.lua')
local top=host.uuid();local other=host.uuid();local child=host.uuid()
memory.start_session('chat','chat',{id=top,user_id='master'})
memory.start_session('chat','chat',{id=other,user_id='master'})
memory.start_session('subagent','subagent',{id=child,parent_session_id=top,user_id='master'})
has(wa_served_control('/fleet sensor master',master,child),'top_level_owner_required')
has(wa_served_control('/fleet sensor master',master,top),'Type PROMOTE')
has(wa_served_control('PROMOTE',master,other),'confirmation cancelled')
same(writes,3,'no cross-thread approval')
local old=master;has(send('/fleet sensor master'),'Type PROMOTE');users.logout(old)
has(send('PROMOTE',old),'invalid_session');same(writes,3,'logout cancels mutation')
print('fleet console ok ('..checks..' checks)')
