-- Local, incoming mesh restrictions. The UI never writes an allow, edits operator
-- grants, changes a level, or sends policy.json to another machine.
local json = dofile('lua/vendor/json.lua')
local ast = dofile('lua/core/json_contract.lua')
local paths = dofile('lua/core/paths.lua')
local nodes = dofile('lua/core/nodes.lua')
local M = {}
local label='wa:fleet-console:inbound:v1'
local modes={['read-only']={'call','control'},blocked={'*'},default={}}
local function fail(e) return {ok=false,error=e} end

-- Splice only the grants array. A Lua JSON round trip would change nulls, large
-- numbers and empty objects in unrelated component policies.
local function plan(raw,caller,target,mode)
  local tree=ast.parse(raw)
  local mesh=ast.at(tree,{'mesh'})
  if not mesh or mesh.kind~='object' then return nil,'policy_invalid' end
  local grants=mesh.children.grants
  if grants and grants.kind~='array' then return nil,'policy_invalid' end
  local kept,ours={},{}
  for _,item in ipairs(grants and grants.children or {}) do
    if item.kind~='object' then return nil,'policy_invalid' end
    local bytes=ast.raw(raw,item)
    local row=json.decode(bytes)
    if row.note==label and row.caller==caller and row.target==target then
      if row.effect~='deny' or not ({['*']=true,control=true,call=true})[row.verb] then return nil,'profile_conflict' end
      ours[#ours+1]=row.verb
    else kept[#kept+1]=bytes end
  end
  table.sort(ours)
  local signature=table.concat(ours,',')
  local prior=({['']='default',['*']='blocked',['call,control']='read-only'})[signature]
  if not prior then return nil,'profile_conflict' end
  if not mode or prior==mode then return raw,prior end
  for _,verb in ipairs(modes[mode]) do
    kept[#kept+1]=json.encode({caller=caller,target=target,verb=verb,effect='deny',note=label})
  end
  local value='['..table.concat(kept,',')..']'
  local proposed
  if grants then proposed=raw:sub(1,grants.first-1)..value..raw:sub(grants.last+1)
  else proposed=raw:sub(1,mesh.last-1)..',"grants":'..value..raw:sub(mesh.last) end
  if not ast.parse(proposed) then return nil,'invalid_policy_update' end
  return proposed,prior
end

local function replace(path,before,after,record)
  -- Refuse an occupied console lock and re-read before writing. Other policy editors
  -- do not take this advisory lock. Do not run concurrent external edits.
  local lock=path..'.fleet-lock'
  local tmp=lock..'.'..host.uuid()
  if not host.write_file(tmp,'fleet-console') then return fail('lock_unavailable') end
  if not host.rename_file(tmp,lock) then host.remove_file(tmp);return fail('policy_busy') end
  local ok,result=pcall(function()
    if host.read_file(path)~=before then return fail('policy_changed') end
    local backup=path..'.before-fleet-'..host.uuid()
    if not host.append_file(backup,before) or host.read_file(backup)~=before then return fail('backup_failed') end
    local meta=json.decode(host.path_facts(backup))
    if meta.unix and meta.mode~=384 then return fail('backup_not_private') end
    local audit=dofile('lua/core/telemetry.lua').audit
    if not audit('fleet-console',nil,nil,'fleet.permissions','intent',record) then return fail('audit_unavailable') end
    if host.read_file(path)~=before then return fail('policy_changed') end
    if not host.write_file(path,after) then return fail('policy_write_failed') end
    if host.read_file(path)~=after then return fail('policy_readback_unconfirmed') end
    return {ok=true,backup=backup,audited=audit('fleet-console',nil,nil,'fleet.permissions','saved',record)}
  end)
  host.remove_file(lock)
  return ok and result or fail('policy_outcome_unknown')
end

function M.run(peer,mode,read,out,ctx,approve)
  if mode=='permissions' then mode=nil end
  if mode and not modes[mode] then return fail('usage_fleet_help') end
  if not nodes.is_master() then return fail('master_required') end
  local id=peer.node_id
  local me=(nodes.identity() or {}).node_id
  local saved,problem=dofile('lua/core/binding.lua').saved()
  if problem or (saved and (not saved.active or not saved.consent or saved.phase~='accepted' or saved.network_role~='master' or saved.expires_at<=host.now())) then
    return fail(problem or 'active_network_master_required')
  end
  local check=json.decode(host.mesh_call(json.encode({node=id,capability='status',dry_run=true})))
  if not check or check.ok~=true or check.reason=='revoked' or not check.from or not check.to
    or check.from.node_id~=me or check.to.node_id~=id or id==me then return fail('signed_members_required') end
  -- Never infer a name or a path to edit from an untrusted peer.
  local path=paths.config()..'/policy.json'
  local override=host.getenv('WA_GRANT_POLICY') or ''
  if override~='' and override~=path then return fail('custom_policy_read_only') end
  local facts=json.decode(host.path_facts(path))
  if facts.kind~='file' or facts.path~=path:gsub('\\','/') then return fail('policy_path_not_local') end
  local before=host.read_file(path)
  local after,prior=plan(before,id,me,mode)
  if not after then return fail(prior) end
  out('Incoming mesh · '..id..' → this node · '..prior)
  if not mode then
    out('/fleet '..id..' read-only | blocked | default')
    out('Only limits access. Default restores existing policy. SSH is separate.')
    return {ok=true,profile=prior}
  end
  if before==after then out('Already '..prior..'. Nothing changed.');return {ok=true} end
  out('Change to '..mode..' here only. '..(mode=='default' and 'Existing policy may permit control again.'
    or mode=='read-only' and 'Deny call and control. Existing read denials still apply.' or 'Deny all three mesh verbs.'))
  local record={caller=id,target=me,prior=prior,profile=mode,before=host.sha256(before),after=host.sha256(after),
    peer_key=peer.public_key}
  if approve(ctx,read,out,'PERMISSIONS',record)~='PERMISSIONS' then
    if ctx.changed then return fail('preview_changed') end
    if not ctx.served then out('Cancelled.') end
    return {ok=false,reported=true}
  end
  local saved_result=replace(path,before,after,record)
  if saved_result.ok then
    out('Saved here · '..mode..' · backup: '..saved_result.backup)
    if not saved_result.audited then out('Completion audit not confirmed.') end
  end
  return saved_result
end
return M
