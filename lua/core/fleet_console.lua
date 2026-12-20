-- Human slash controls. Presence is not admission. A network role is not an SSH grant.
-- One directory read for the board, one selected peer for a live check. Never execute a shell.
local json = dofile('lua/vendor/json.lua')
local nodes = dofile('lua/core/nodes.lua')
local binding = dofile('lua/core/binding.lua')
local M = {}

local function text(s)
  return (tostring(s or '?'):gsub('[^%w_.:@%-]', '?'):sub(1, 80))
end
local function fail(code) return {ok=false, error=code} end
local function hex(value, len)
  return type(value)=='string' and #value==len and value:match('^%x+$')~=nil
end
local function mesh(query)
  local ok, raw = pcall(host.mesh_call, json.encode(query))
  if ok then
    local parsed, reply = pcall(json.decode, raw or '')
    if parsed and type(reply)=='table' then return reply end
  end
  return fail('mesh_unavailable')
end
local function verdict(id, capability)
  local r = mesh({node=id, capability=capability, dry_run=true})
  if r.ok~=true then return r end
  if type(r.to)~='table' or r.to.node_id~=id then return fail('mesh_target_mismatch') end
  return r
end
local function decision(v) return text(v.decision or v.error) end
local function board(out)
  local me = nodes.identity() or {}
  local peers = nodes.peers({fresh=true})
  local rows, up = {}, 0
  for _, p in ipairs(peers) do
    if p.node_id~=me.node_id then
      local state = p.roster_stale and 'stale' or (p.online==true and 'online' or 'offline')
      if state=='online' then up=up+1 end
      rows[#rows+1] = string.format('%-19s  %-7s  %-7s  %s', text(p.name), text(p.role), state, text(p.node_id))
    end
  end
  table.sort(rows)
  out('Fleet · '..text(nodes.node_name())..' (here) · '..up..'/'..#rows..' peers online')
  if nodes.roster_last_read and not nodes.roster_last_read.ok then out('Directory unavailable. Cached rows are not live.') end
  for _, row in ipairs(rows) do out(row) end
  out('Presence only.  /fleet <node>  check access  ·  /bind  pair  ·  /fleet pending  requests')
  return {ok=true, count=#rows}
end
local function select_peer(selector)
  local peers = nodes.peers({fresh=true})
  if nodes.roster_last_read and not nodes.roster_last_read.ok then return nil, 'roster_unavailable' end
  local found
  for _,peer in ipairs(peers) do
    if peer.name==selector or peer.node_id==selector then
      if found then return nil, 'ambiguous_node_use_full_id' end
      found=peer
    end
  end
  if not found then return nil, 'unknown_node' end
  if found.roster_stale or not hex(found.node_id,32) or not hex(found.public_key,64) then return nil,'invalid_identity' end
  if found.node_id==(nodes.identity() or {}).node_id then return nil,'select_another_node' end
  return found
end

-- Verify the outer mesh and inner WA signatures. No relay/pin retry after a refusal.
local function probe(peer)
  local me = nodes.identity() or {}
  local id = peer.node_id
  local body = json.encode({from_node_id=me.node_id,to_node_id=id,request_id=host.uuid(),capability='status',args={}})
  local headers, problem = nodes.signed_headers('call',body)
  if not headers then return fail(problem or 'identity_unavailable') end
  local pairs_list = {}
  for k,v in pairs(headers) do pairs_list[#pairs_list+1]={k,tostring(v)} end
  local r = mesh({node=id,capability='status',args={},inner_body=body,inner_headers=pairs_list,
    timeout_seconds=5,peers={nodes={peer}}})
  if r.ok~=true then return fail(r.code or r.reason or r.error or 'mesh_refused') end
  if r.verified~=true or r.decision~='allow' or r.status~=200 or r.node_id~=id then return fail('mesh_unverified') end
  local reply, reason = nodes.verified_reply(peer,headers,r.body or '')
  if not reply then return fail(reason or 'unsigned_reply') end
  if reply.error or reply.ok==false or reply.serving==nil or (reply.node_id and reply.node_id~=id) then
    return fail('invalid_status')
  end
  if reply.serving==false then return fail('peer_not_serving') end
  return {ok=true, node_id=id, verified=true}
end

local function inspect(peer, out)
  local id=peer.node_id
  local pins=nodes.operator_status(peer,{fresh=true}) or {}
  local status=verdict(id,'status')
  out(text(peer.name)..' · '..text(peer.role)..' · '..(peer.online and 'online' or 'offline')..' · '..id)
  out('Binding: '..text(pins.peer_binding)..' · operator here: '..text(tostring(pins.operator_of_peer or false)))
  if status.ok~=true then
    local why=status.error or 'mesh_unavailable'
    out('Mesh not verified · '..text(why))
    if why=='mesh_unknown_node' then
      out('Signer needed. Verify this ID and public key with the owner before adding to the signed roster: '..peer.public_key)
      out('Then run /bind '..id..'. Do not accept the same request again.')
    end
    return fail(why)
  end
  local control=verdict(id,'set_role')
  out('Local policy → peer: status '..decision(status)..' · control '..decision(control)..' · SSH separate')
  local result
  if status.decision~='allow' then result=fail(status.reason or 'mesh_denied')
  elseif peer.online~=true then result=fail('offline')
  else result=probe(peer) end
  out(result.ok and 'Mesh verified · signed status · recovery not tested' or ('Not verified · '..text(result.error)))
  if pins.peer_binding=='accepted' and pins.operator_of_peer==true then
    if result.error=='mesh_unreachable' then out('If not installed: /bind '..id..' sync') end
    out('/fleet '..text(peer.name)..' permissions  ·  /fleet '..text(peer.name)..' ssh')
    out('/fleet '..id..(peer.role=='master' and ' guest' or ' master')..'  ·  /fleet '..id..' revoke')
  end
  return result
end

local function sync(peer,read,out,ctx,approve)
  if peer.online~=true then return fail('offline') end
  local id=peer.node_id
  local pins=nodes.operator_status(peer,{fresh=true}) or {}
  if pins.operator_of_peer~=true then return fail('active_pinned_operator_required') end
  local function eligible()
    local target=binding.target(id)
    if not target.ok then return nil,target.error end
    local req=target.binding.request
    if not req or req.node_id~=id or req.public_key~=peer.public_key or target.node.public_key~=peer.public_key
       or (tonumber(req.expires_at) or 0)<=host.now() then return nil,'active_binding_required' end
    local allowed=verdict(id,'status')
    if allowed.ok~=true or allowed.decision~='allow' then return nil,allowed.reason or allowed.error or 'mesh_denied' end
    return target.binding
  end
  local consent,problem=eligible()
  if not consent then return fail(problem) end
  local fleet=dofile('lua/core/fleet.lua')
  local preview,why=fleet.sync_preview(peer)
  if not preview then return fail(why) end
  out('Install signed roster '..text(preview.fingerprint)..' on '..text(peer.name)..' · '..id..' · level '..text(preview.level))
  out('Key: '..peer.public_key..' · replaces that peer’s roster and enables its mesh listener. No key replacement.')
  if approve(ctx,read,out,'SYNC',{preview,consent})~='SYNC' then
    if ctx.changed then return fail('preview_changed') end
    if not ctx.served then out('Cancelled.') end
    return {ok=false,reported=true}
  end
  local fresh=eligible()
  if not fresh or json.encode(fresh)~=json.encode(consent) then return fail('binding_changed') end
  local installed,err=fleet.sync_approved(peer,preview)
  if not installed then out('Sync not confirmed. Check the peer before retrying.');return fail(err) end
  local result=probe(peer)
  out(result.ok and 'Installed · mesh verified · signed status' or 'Installed · status unverified. Do not repeat sync.')
  return result
end

local function run(arg, read, out, context, dispatch, approve)
  if not nodes.is_master() then return fail('master_required') end
  if arg=='' then return board(out) end
  if arg=='help' then
    out('/bind on the joining node → /bind <code> here. Check: /fleet <node> · install signed roster: /bind <node> sync')
    out('/fleet <node> master | guest | revoke  ·  /fleet <node> read-only | blocked | default  ·  /fleet <node> ssh')
    return {ok=true}
  end
  if arg=='pending' then
    local r=binding.pending()
    if r.ok~=true then return r end
    if r.truncated then return fail('binding_pending_inventory_incomplete') end
    for _,b in ipairs(r.bindings or {}) do
      local request=b.request
      out(text(request.name)..' · '..text(request.node_id)..' · compare the phrase on the other device')
    end
    out('Use /bind <code> with the code from the other device.')
    return {ok=true}
  end
  local selector, action=arg:match('^(%S+)%s*(%S*)$')
  if not selector then return fail('usage_fleet_help') end
  local peer, reason=select_peer(selector)
  if not peer then
    if reason=='unknown_node' then out('Not registered. Run /bind on the joining node, then /bind <code> here.') end
    return fail(reason)
  end
  if action=='' then return inspect(peer,out) end
  if action=='sync' then return sync(peer,read,out,context,approve) end
  if action=='ssh' then
    out('Recovery SSH · terminal only · not a fallback for an access denial.')
    out('Check the signed roster and pinned host with wa vault fleet list. Network promotion does not grant SSH.')
    if not peer.name or not peer.name:match('^[%w][%w_.%-]*$') then return fail('unsafe_node_name') end
    local named=select_peer(peer.name)
    if not named or named.node_id~=peer.node_id then return fail('ambiguous_node_use_full_id') end
    out('For an enrolled, authorized target: wa ssh '..peer.name)
    out('Guest access is off by default. Grants are per target and must be revoked in the owning vault.')
    return {ok=true,executed=false}
  end
  if action=='permissions' or action=='read-only' or action=='blocked' or action=='default' then
    return dofile('lua/core/fleet_permissions.lua').run(peer,action,read,out,context,approve)
  end
  local op=({master='promote',guest='demote',revoke='revoke'})[action]
  if not op then return fail('usage_fleet_help') end
  local pins=nodes.operator_status(peer,{fresh=true}) or {}
  if pins.operator_of_peer~=true then return fail('active_pinned_operator_required') end
  if op~='revoke' then
    if peer.online~=true then return fail('offline') end
    if peer.role==action then out('Already network '..action..'. Nothing changed.');return {ok=true} end
    local allowed=verdict(peer.node_id,'set_role')
    if allowed.ok~=true or allowed.decision~='allow' then return fail(allowed.reason or allowed.error or 'mesh_denied') end
  end
  context.selected_key=peer.public_key
  return dispatch(op,peer.node_id,read,out,context)
end
function M.run(arg,read,out,context,dispatch,approve)
  local r=run(arg,read,out,context,dispatch,approve)
  if r.error and not r.reported then out('Fleet · '..text(r.error)) end
  return r
end
return M
