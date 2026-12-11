-- Coordinator-owned closure, not a scheduler, child approval, or installer.
-- A closure never requests an install (Fable 30/11, option D): it records the source it needs, satisfied when the
-- installed commit contains it. Old reservations from before still read through observe/reconcile, never replayed.
local json=dofile('lua/vendor/json.lua')
local memory=dofile('lua/core/memory.lua')
local users=dofile('lua/core/users.lua')
local nodes=dofile('lua/core/nodes.lua')
local command_output=dofile('lua/core/command_output.lua')
local git_repository=dofile('lua/core/git_repository.lua')
-- THE SUBAGENT CAPABILITY'S ONE ENTRY POINT (lua/core/subagent.lua). Loaded at FIRST USE, never while this
-- file loads: the implementation of the capability loads this module too, so a load-time cycle would never
-- end.
local subagent_module
local function subagent()
  subagent_module = subagent_module or dofile('lua/core/subagent.lua')
  return subagent_module
end
local M={}
local terminal={completed=true,failed=true,refused=true,cancelled=true,unknown=true}
local function q(s) return "'"..tostring(s):gsub("'","'\\''").."'" end
local function decode(raw)
  local ok,v=pcall(json.decode,raw or '')
  if ok and type(v)=='table' then return v end
end
local function run_result(cmd,cwd)
  local r,why=command_output.run(cmd,cwd or '',120)
  assert(r,'wave_command_failed: '..tostring(why))
  assert(r.code==0 and r.ok~=false,'wave_command_failed: '..tostring(r.stderr or r.stdout))
  return r
end
-- Text read below is a token, an emptiness check or a trailer, and all of them live in the two
-- ends the bounded exec view keeps. A listing, path set or manifest goes through `git_output`.
local function run(cmd,cwd) return (command_output.preview(run_result(cmd,cwd)):gsub('[\r\n]+$','')) end
local function git(root,args) return run('git -C '..q(root)..' '..args,root) end
local function git_result(root,args) return run_result('git -C '..q(root)..' '..args,root) end
-- A single-token fact. If the host clipped the view the refusal names the clipping instead of
-- letting the caller report a missing value that the repository actually has.
local function git_fact(root,args,what)
  local r=git_result(root,args)
  if command_output.truncated(r) then error(git_repository.TRUNCATED..': '..what..' output was clipped by the bounded exec view',0) end
  return (command_output.preview(r):gsub('[\r\n]+$',''))
end
-- A whole listing, path set or manifest: complete by construction, so absence in the answer means
-- absence from the output rather than absence from a clipped view.
local function git_output(root,args,what) return command_output.complete(git_result(root,args),what) end
local function hash(v) return host.sha256(json.encode(v)) end
local function key(ctx) return 'wave-autoflush:v2:'..ctx.session_id end
local function load(ctx)
  local raw=memory.meta_get(key(ctx))
  if not raw then return {schema=2,enabled=false,revision=0,children={},requests={},history={}} end
  local s=assert(decode(raw),'wave_state_unreadable')
  assert(s.schema==2 and type(s.enabled)=='boolean' and type(s.revision)=='number' and s.revision>=0 and s.revision%1==0 and type(s.children)=='table' and type(s.requests)=='table','wave_state_unsupported')
  return s
end
local function save(ctx,s) memory.meta_set(key(ctx),json.encode(s)) end
local function authority(ctx)
  local origin=(decode(host.runtime_info()) or {}).run_origin
  if origin~='cli' and origin~='interactive' and origin~='completion' and origin~='control' then return nil,'wave_origin_not_applicable' end
  if ctx.subagent or ctx.remote or ctx.profile or ctx.job_id or ctx.delivery_id or not users.is_master(ctx.role) or not nodes.is_master() then return nil,'wave_coordinator_only' end
  local user=users.find(ctx.user_id)
  if not user or not users.is_master(user.role) then return nil,'wave_owner_revoked' end
  local p=memory.session(ctx.session_id)
  if not p or p.user_id~=ctx.user_id or p.objective=='subagent' or tostring(p.route_id):lower():find('whatsapp',1,true) or (p.parent_session_id or '')~='' then return nil,'wave_parent_forbidden' end
  local node=(nodes.identity() or {}).node_id
  if not node or node=='' or (p.node_id~='' and p.node_id~=node) then return nil,'wave_node_mismatch' end
  return {owner=ctx.user_id,parent=ctx.session_id,node=node}
end
local function repository(ctx)
  local root=memory.session_worktree(ctx.session_id)
  if not root or root=='' then
    local update=dofile('lua/core/update.lua');root=update.runtime_tree(update.install_dir())
  end
  if not root or root=='' then return nil,'selected_repository_unavailable' end
  local ok_identity,repository=pcall(git_repository.identity,root)
  if not ok_identity then
    -- A clipped view is never reported as "this is not our repository": that wrong-reason refusal
    -- is what made the first-line parse expensive to diagnose. Only git's own answer is.
    if tostring(repository):find(git_repository.TRUNCATED,1,true) then error(tostring(repository),0) end
    return nil,'not_a_self_repository'
  end
  local update=dofile('lua/core/update.lua')
  local runtime=update.runtime_tree(update.install_dir())
  assert(runtime and runtime~='','wave_runtime_identity_unavailable')
  local runtime_repository=git_repository.identity(runtime)
  if repository.key~=runtime_repository.key then return nil,'other_repository' end
  -- Same derivation as the integrator's, shared in `lua/core/git_repository.lua`: from the bounded
  -- common-dir fact, never from the first line of `worktree list`, whose unbounded output (26 KB,
  -- 145 worktrees here) cannot fit the bounded exec view. The requirement below is unchanged.
  local main=runtime_repository.main
  assert(main and git_fact(main,'branch --show-current','canonical main branch')=='main','wave_canonical_main_missing')
  return {main=main,common=repository.common,id=host.sha256(repository.key),runtime_common=runtime_repository.common}
end
local function source(repo)
  -- An emptiness check is clip-insensitive: a clipped view is never empty, so a `==''` test cannot
  -- be fooled into calling a dirty tree clean. Tokens go through `git_fact`.
  assert(git(repo.main,'status --porcelain --untracked-files=all')=='','wave_source_dirty')
  local sha=git_fact(repo.main,'rev-parse HEAD','source head')
  assert(#sha==40 and sha==git_fact(repo.main,'rev-parse origin/main','origin main'),'wave_source_not_published')
  assert(sha==git_fact(repo.main,'ls-remote origin refs/heads/main','remote main'):match('^(%x+)'),'wave_remote_source_mismatch')
  return {sha=sha,tree=git_fact(repo.main,'rev-parse HEAD^{tree}','source tree'),repository=repo.id}
end
local function same(a,b) return hash(a)==hash(b) end
local function bound(s,scope,repo)
  assert(s.scope and same(s.scope,scope) and s.repository and same(s.repository,repo),'wave_scope_mismatch')
end
local function shipped(path,m)
  for _,d in ipairs(m.directories or {}) do if path:sub(1,#d)==d then return true end end
  for _,field in ipairs({'files','wave_closure_files'}) do for _,f in ipairs(m[field] or {}) do if path==f then return true end end end
  for _,g in ipairs(m.globs or {}) do
    local prefix=g:match('^(.-)%*$')
    if prefix and path:sub(1,#prefix)==prefix then local tail=path:sub(#prefix+1);if tail~='' and not tail:find('/',1,true) then return true end end
  end
  return false
end
-- Native admission base, not merge-base with today's main. Save before integration ff.
function M.capture(mem,ctx,root,tip,base)
  local fact={schema=1,session=ctx.session_id,owner=ctx.user_id,tip=tip,base=base,verdict='unknown'}
  local ok,err=pcall(function()
    assert(type(base)=='string' and #base==40 and not base:find('[^%x]'),'admission_base_missing')
    assert(type(tip)=='string' and #tip==40 and not tip:find('[^%x]'),'own_tip_missing')
    fact.repository=git_fact(root,'rev-parse --path-format=absolute --git-common-dir','child common dir')
    fact.tree=git_fact(root,'rev-parse '..tip..'^{tree}','child tip tree')
    -- Emptiness check: a clipped view is non-empty, so this cannot read dirty as clean.
    assert(git(root,'status --porcelain --untracked-files=all')=='','child_dirty')
    fact.comparison_base=base
    fact.merge_base=git_fact(root,'merge-base '..base..' '..tip,'merge base')
    assert(fact.merge_base~=tip,'already_merged_own_tip_unmeasured')
    local manifest=assert(decode(git_output(root,'show '..base..':scripts/deploy-shipped.json','shipped rules manifest')),'shipped_rules_unreadable')
    assert(manifest.schema==1 and type(manifest.directories)=='table' and type(manifest.files)=='table' and type(manifest.globs)=='table','shipped_rules_unsupported')
    fact.rules_sha256=hash(manifest);fact.paths={};fact.shipped={}
    -- The path set must be COMPLETE: a clipped view would silently drop paths and could turn a
    -- `required` verdict into `none`. `git_output` reads the retained original when clipped, and
    -- refuses by name when it cannot, so the verdict is measured instead of guessed.
    for path in git_output(root,'diff --name-only -z '..fact.merge_base..' '..tip,'changed path set'):gmatch('[^%z]+') do
      fact.paths[#fact.paths+1]=path
      if shipped(path,manifest) then fact.shipped[#fact.shipped+1]=path end
    end
    fact.verdict=#fact.shipped>0 and 'required' or 'none'
  end)
  if not ok then fact.error=tostring(err) end
  fact.digest=hash(fact)
  -- Original facts are append-only; the session pointer is only an index.
  mem.meta_set('wave-impact-fact:'..fact.digest,json.encode(fact))
  mem.meta_set('wave-impact:'..ctx.session_id,json.encode(fact))
  return fact
end
function M.settlement(result,owner,parent)
  local sid=tostring(result.session_id or '')
  local fact=decode(memory.meta_get('wave-impact:'..sid))
  if fact and (not fact.comparison_base or not fact.merge_base) then
    fact={schema=1,session=sid,owner=owner,verdict='unknown',error='legacy_own_impact_unmeasured',original_fact_digest=fact.digest}
  end
  if not fact then
    fact={schema=1,session=sid,owner=owner,verdict='unknown',error='original_own_tip_integration_comparison_unmeasured'}
  end
  local envelope={child=result.subagent_id,owner=owner,parent=parent,node=(nodes.identity() or {}).node_id,session=sid,state=result.state,impact=fact}
  envelope.digest=hash(envelope)
  memory.meta_set('wave-settlement:'..envelope.digest,json.encode(envelope))
  return envelope
end
-- Native list is unpaginated and owner-scoped. Never infer activity from our owed rows.
local function native_children(ctx)
  -- A BULK, OWNER-SCOPED SNAPSHOT, through the capability's one door (lua/core/subagent.lua, M.runtime): the
  -- wave never reaches the runtime seam itself, and this read stays the unpaginated owner-scoped list it was.
  local view=assert(subagent().runtime('list',{owner_user=ctx.user_id}),'wave_native_list_unreadable')
  assert(not view.error and type(view.subagents)=='table','wave_native_list_unavailable')
  return view.subagents
end
local function relevant(child,ctx,repo)
  if child.parent_session_id~=ctx.session_id or child.profile~='orchestration-worker' then return false end
  if child.run_origin~='cli' and child.run_origin~='interactive' and child.run_origin~='completion' and child.run_origin~='control' then return false end
  local w=memory.session_workspace(child.session_id)
  if not w or not w.worktree then return false end
  local ok,common=pcall(git,w.worktree,'rev-parse --path-format=absolute --git-common-dir')
  return ok and common==repo.common
end
local function generation(ctx,s,repo,admitted)
  if s.generation then s.history[#s.history+1]={generation=s.generation,children=s.children,obligation=s.obligation} end
  s.children={};s.qualified=nil
  s.generation={id=host.uuid(),opened_at=host.now(),baseline={},included={}}
  for _,c in ipairs(native_children(ctx)) do
    s.generation.baseline[c.subagent_id]=true
    if c.subagent_id==admitted or (not c.settled and c.state~='unknown' and relevant(c,ctx,repo)) then
      s.generation.included[c.subagent_id]=true
      -- Enabling while current native work is already running must not demand
      -- another build merely because policy activation happened after its build.
      if type(c.created_at)=='number' and c.created_at>0 and c.created_at<=host.now() then
        s.generation.opened_at=math.min(s.generation.opened_at,c.created_at)
      end
    end
  end
end
local function refresh(ctx,s)
  local repo=assert(s.repository,'wave_scope_required')
  local native=native_children(ctx)
  if s.generation and s.generation.closed then
    for _,c in ipairs(native) do
      if not s.generation.baseline[c.subagent_id] and not s.children[c.subagent_id] and relevant(c,ctx,repo) then generation(ctx,s,repo,c.subagent_id);break end
    end
  end
  local ids,active={},0
  for _,child in ipairs(native) do
    local member=s.generation and (s.children[child.subagent_id] or s.enabled and (s.generation.included[child.subagent_id] or not s.generation.baseline[child.subagent_id] and relevant(child,ctx,repo)))
    if member then
      local id=assert(child.subagent_id,'wave_native_id_missing');ids[#ids+1]=id
      local old=s.children[id] or {}
      local settled=child.settled==true or child.state=='unknown'
      if not settled then active=active+1 end
      local e=old.settlement
      if settled and (not e or e.state~=child.state or e.session~=child.session_id) then e=M.settlement(child,ctx.user_id,ctx.session_id) end
      local fingerprint=hash({id=id,state=child.state,session=child.session_id,settled=settled,settlement=e and e.digest})
      if old.fingerprint~=fingerprint then old.acceptance=nil;s.qualified=nil;s.revision=s.revision+1 end
      old.fingerprint=fingerprint;old.state=child.state;old.session=child.session_id;old.settled=settled;old.settlement=e
      s.children[id]=old
    end
  end
  table.sort(ids)
  -- A lost native record is unknown, never quietly removed from required work.
  local present={};for _,id in ipairs(ids) do present[id]=true end
  for id in pairs(s.children) do assert(present[id],'wave_native_child_missing:'..id) end
  s.active=active;s.childset=hash(ids)
  s.obligation='none'
  for _,child in pairs(s.children) do
    if not child.settled or not child.settlement or child.settlement.impact.verdict=='unknown' then s.obligation='held';break end
    if child.settlement.impact.verdict=='required' and child.covered~=child.fingerprint then s.obligation='owed' end
  end
  if s.inflight then
    local request=s.requests[#s.requests];s.obligation=request and request.state=='queued' and 'queued' or 'held'
  elseif s.needs then s.obligation='waiting_proven'
  elseif s.qualified then s.obligation='ready' end
  s.activity=active>0 and 'working' or 'idle'
end
local function observe(s)
  if not s.inflight then return end
  local r=s.requests[#s.requests]
  if not r or r.id~=s.inflight then return end
  local receipt=r.recovered_receipt or r.receipt
  if not receipt or not receipt.queued then return end
  local id=receipt.request_id
  if not id or id:find('[^%w%-]') then return end
  local root=dofile('lua/core/paths.lua').config()..'/sentinel'
  local dir=root..'/deploy-protocol/'..id
  local function file(name) local raw=host.read_file(dir..'/'..name);return decode(raw),raw end
  local intent,intent_raw=file('intent.json')
  if not intent_raw or host.sha256(intent_raw)~=receipt.intent_sha256 then s.blocker='wave_immutable_intent_changed_or_missing';return end
  local proof,raw=file('verification.json');local effect=file('effect.json');local binding=file('binding.json');local result=file('result.json')
  local active=decode(host.read_file(root..'/protocol-effect.json'))
  -- Read only native verifier output, never a caller-supplied success/exit flag.
  -- This records historical installation evidence, not a fresh verifier of our own.
  if not proof or not effect or not binding or not result or not active then s.blocker='native_installation_verification_missing';return end
  if proof.ok~=true or proof.suite~='verify-install' or proof.exit~=0 or proof.failed~=0 or proof.skipped~=0 or (proof.checks or 0)<1
      or proof.request_id~=id or proof.expected_sha~=r.source.sha or proof.tree~=r.source.tree
      or proof.owner~=r.scope.owner or proof.parent~=r.scope.parent
      or not same(binding.intent,intent) or binding.id~=id or binding.owner~=r.scope.owner or binding.parent~=r.scope.parent
      or effect.id~=id or effect.expected_sha~=r.source.sha or effect.tree~=r.source.tree
      or effect.owner~=r.scope.owner or effect.parent~=r.scope.parent
      or active.phase~='verified' or active.id~=id or result.ok~=true or result.request_id~=id or result.expected_sha~=r.source.sha then
    s.blocker='native_installation_verification_mismatch';return
  end
  local generation_a,generation_b={},{}
  for k,v in pairs(active) do if k~='phase' and k~='verified_at' and k~='retired_at' then generation_a[k]=v end end
  for k,v in pairs(effect) do if k~='phase' and k~='verified_at' and k~='retired_at' then generation_b[k]=v end end
  if not same(generation_a,generation_b) then s.blocker='native_effect_generation_mismatch';return end
  for _,k in ipairs({'node_sha256','sentinel_sha256','scripts_sha256','ui_sha256'}) do
    if type(proof[k])~='string' or #proof[k]~=64 or proof[k]:find('[^%x]') then s.blocker='native_artifact_identity_missing';return end
  end
  if not proof.raw_stdout or not proof.raw_stderr or proof.raw_stdout:find('[/\\]') or proof.raw_stderr:find('[/\\]')
      or not host.read_file(dir..'/'..proof.raw_stdout) or host.read_file(dir..'/'..proof.raw_stderr)==nil then
    s.blocker='native_original_verification_logs_missing';return
  end
  r.state='installed_verified';r.verification={path=dir..'/verification.json',sha256=host.sha256(raw),at=proof.at}
  for id,fingerprint in pairs(r.fingerprints or {}) do
    local child=s.children[id];if child and child.fingerprint==fingerprint then child.covered=fingerprint end
  end
  s.inflight=nil;s.blocker=nil;s.obligation='installed_verified'
  if s.generation then s.generation.closed=true end
end
-- CLOSURES NEVER REQUEST AN INSTALL (Fable 30/11, option D item 3). A wave whose children changed the install
-- records the source it needs; the artifact row deploys proven builds through deploy-proven, and this obligation
-- is satisfied when the installed commit CONTAINS that source (ancestry, so a later proven build counts too).
-- Until then the wave reads "landed, waiting for a proven build <sha>" and admissions stay open: nothing is
-- reserved, so nothing can be replayed or held.
local function installed_commit()
  local wave_deploy=dofile('lua/core/wave_deploy.lua')
  return wave_deploy.installed(dofile('lua/core/update.lua').install_dir())
end
function M.contains(main,needed,installed)
  if type(needed)~='string' or type(installed)~='string' or installed=='' then return false end
  -- Exit 1 is "not contained"; anything else unreadable is not contained either: the wave keeps waiting.
  local r=command_output.run('git -C '..q(main)..' merge-base --is-ancestor '..q(needed)..' '..q(installed),main,120)
  return r~=nil and r.code==0
end
local function satisfy(s,repo,installed)
  if not s.needs then return end
  if not installed then installed=installed_commit() end
  if not M.contains(repo.main,s.needs.source.sha,installed) then return end
  local need=s.needs
  for id,fingerprint in pairs(need.fingerprints or {}) do
    local child=s.children[id];if child and child.fingerprint==fingerprint then child.covered=fingerprint end
  end
  need.state='installed';need.installed=installed;need.satisfied_at=host.now()
  s.requests[#s.requests+1]=need;s.needs=nil;s.blocker=nil;s.obligation='installed_verified'
  if s.generation then s.generation.closed=true end
  return need
end
M.satisfy=satisfy
local function waiting_line(sha) return 'landed, waiting for a proven build '..tostring(sha):sub(1,12) end
M.waiting_line=waiting_line

function M.admission_guard(ctx)
  local scope=authority(ctx);if not scope then return end
  local repo=repository(ctx);if not repo then return end
  local s=load(ctx)
  if s.enabled and s.inflight then
    bound(s,scope,repo)
    observe(s) -- verification-only consumption before a new SELF admission; never replay
    save(ctx,s)
  end
  if s.enabled and s.inflight then return {error='wave_installation_obligation_held',effect='none',reservation=s.inflight} end
end
function M.admitted(id,ctx)
  -- Existing native admission notification only invalidates; it never queues.
  local s=load(ctx);if not s.enabled then return end
  local scope=authority(ctx);if not scope then return end
  local repo=repository(ctx);if not repo then return end
  local v=subagent().runtime('status',{owner_user=ctx.user_id,id=id})
  if not v or not relevant(v,ctx,repo) then return end
  memory.transaction(function()
    s=load(ctx)
    if not s.generation or s.generation.closed then generation(ctx,s,repo,id) end
    if not s.children[id] then
      -- Native admission reference survives a lost/corrupt runtime record. It is
      -- NOT an activity flag: refresh still derives working from native records,
      -- and a missing admitted id becomes an explicit unknown/held blocker.
      s.children[id]={session=v.session_id,state=v.state,settled=v.settled==true,
        admission={child=id,owner=scope.owner,parent=scope.parent,node=scope.node},fingerprint='admission:'..id}
      s.qualified=nil;s.revision=s.revision+1;save(ctx,s)
    end
  end)
end
local function clean_child(child,repo,scope)
  assert(child.settled and terminal[child.state] and child.state~='unknown','wave_child_active_or_unknown')
  local e=assert(child.settlement,'wave_settlement_missing');local f=e.impact
  assert(e.owner==scope.owner and e.parent==scope.parent and e.node==scope.node and f.owner==e.owner and f.session==e.session,'wave_settlement_scope_mismatch')
  assert(f and f.verdict~='unknown','wave_impact_unknown')
  assert(f.repository==repo.common,'wave_child_repository_mismatch')
  local w=memory.session_workspace(child.session)
  assert(w and w.worktree and git(w.worktree,'status --porcelain --untracked-files=all')=='','wave_child_dirty_or_unreadable')
  git(repo.main,'merge-base --is-ancestor '..git_fact(w.worktree,'rev-parse HEAD','child head')..' HEAD')
  git(repo.main,'merge-base --is-ancestor '..f.tip..' HEAD')
  return f
end
local function ready(s,repo)
  assert(s.active==0,'wave_required_child_active')
  local owed=false
  for _,child in pairs(s.children) do
    local f=clean_child(child,repo,s.scope)
    -- Publication is the ordinary direct-workflow acceptance fact. A child
    -- completion alone cannot supply it, nor can an evidence/ready string.
    child.publication={tip=f.tip,impact_digest=f.digest,main=git_fact(repo.main,'rev-parse HEAD','main head')}
    if f.verdict=='required' and child.covered~=child.fingerprint then owed=true end
  end
  return owed
end
local function binary_ready(s,repo,current,receipt)
  receipt=receipt or '@latest'
  assert(type(receipt)=='string' and receipt~='','wave_source_bound_build_receipt_required')
  local runtime=assert(decode(host.runtime_info()),'wave_runtime_identity_missing')
  assert(runtime.binary_path and runtime.binary_sha256,'wave_installed_binary_unmeasured')
  local command='node '..q(repo.main..'/scripts/codemode-build.mjs')..' qualify-wave '..q(repo.main)
    ..' --receipt '..q(receipt)..' --generation '..q(s.generation.id)..' --opened-at '..q(s.generation.opened_at)
    ..' --installed-binary '..q(runtime.binary_path)
  -- The verification answer is a JSON receipt that must be read whole: a clipped view would fail to
  -- decode and be reported as unreadable when it was only clipped.
  local result=assert(decode(command_output.complete(run_result(command,repo.main),'wave build verification receipt')),'wave_binary_verification_unreadable')
  assert(result.ok==true and result.source_commit==current.sha and result.source_tree==current.tree
    and result.generation==s.generation.id and result.binary_sha256~=runtime.binary_sha256,'wave_binary_identity_mismatch')
  return result
end
local function recheck_binary(s,repo,qualified)
  local actual=binary_ready(s,repo,qualified.source,qualified.binary.receipt)
  for _,field in ipairs({'receipt_sha256','binary_sha256','binary','generation','platform','arch'}) do
    assert(actual[field]==qualified.binary[field],'wave_qualified_binary_changed:'..field)
  end
end
-- The wave end is the one moment an install can be asked for: nothing of this wave is running or
-- queued. The decision itself lives in `lua/core/wave_deploy.lua`, which is also what a test drives
-- with a fake wave; here it is handed the facts this module already owns - the wave id, its activity
-- count, the install record, the canonical checkout a deploy builds from, and the sentinel's own
-- request box. A reading failure is an outcome with a line, never a crash that would replace the
-- closure's answer with nothing.
local function deployment(s,repo)
  local ok,outcome=pcall(function()
    return dofile('lua/core/wave_deploy.lua').ensure({
      wave=s.generation and s.generation.id or nil,
      active=s.active or 0,
      install=dofile('lua/core/update.lua').install_dir(),
      main=repo.main,
      requests=dofile('lua/core/paths.lua').config()..'/sentinel/requests',
      state=s.deploy,now=host.now(),
    })
  end)
  if not ok or type(outcome)~='table' then
    return {state='skipped',reason='install check failed',line='deploy: skipped (install check failed: '..tostring(outcome)..')'}
  end
  -- Persist the per-wave record so a second finalize of the same wave cannot write a second request.
  if outcome.record then s.deploy=outcome.record;outcome.record=nil end
  return outcome
end
function M.control(args,ctx)
  local scope,err=authority(ctx);if not scope then return {error=err,not_applicable=err=='wave_origin_not_applicable'} end
  local ok,result=pcall(function()
    local repo,why=repository(ctx)
    if not repo then return {ok=true,not_applicable=true,reason=why} end
    return memory.transaction(function()
      local s=load(ctx)
      if s.scope then bound(s,scope,repo) end
      if args.action=='enable' then
        assert(not s.inflight,'wave_admitted_obligation_held; observe/reconcile the original before re-enabling')
        assert(host.getenv('WASM_AGENT_COMPLETION_WAKE')~='0','wave_native_completion_disabled')
        assert(args.revision==s.revision,'wave_revision_conflict')
        if not s.enabled then generation(ctx,s,repo) end
        s.scope=scope;s.repository=repo;s.enabled=true;s.qualified=nil;s.revision=s.revision+1
      elseif args.action=='off' then
        assert(args.revision==s.revision,'wave_revision_conflict')
        s.enabled=false;s.qualified=nil;s.revision=s.revision+1
      elseif args.action~='status' and args.action~='accept' and args.action~='qualify' and args.action~='reconcile' then error('wave_action_invalid') end
      if s.repository then refresh(ctx,s);observe(s);pcall(satisfy,s,repo) end
      if args.action=='reconcile' then
        assert(type(args.evidence)=='string' and args.evidence:find('%S'),'wave_original_evidence_required')
        assert(args.revision==s.revision and s.inflight,'wave_reconciliation_binding_required')
        local r=s.requests[#s.requests];local id=args.request_id
        assert(type(id)=='string' and id~='' and not id:find('[^%w%-]'),'wave_request_id_invalid')
        if r.receipt and r.receipt.request_id then assert(r.receipt.request_id==id,'wave_request_immutable') end
        local dir=dofile('lua/core/paths.lua').config()..'/sentinel/deploy-protocol/'..id
        local raw=assert(host.read_file(dir..'/intent.json'),'wave_native_intent_missing');local intent=assert(decode(raw),'wave_native_intent_unreadable')
        assert(intent.id==id and intent.verb=='deploy' and intent.expected_sha==r.source.sha and intent.owner==r.scope.owner and intent.session==r.scope.parent
          and intent.reason=='accepted coordinator wave closure '..r.id..'; exact source '..r.source.sha,'wave_reconciliation_intent_mismatch')
        r.reconciliation={request_id=id,evidence=args.evidence,intent_sha256=host.sha256(raw)}
        -- Preserve the original lost/refused operation; recovery only observes an
        -- EXACT wave-tagged native request. It never writes the request queue.
        r.recovered_receipt={request_id=id,intent_sha256=host.sha256(raw),queued=true,observation_only=true}
        observe(s)
      end
      if args.action=='accept' or args.action=='qualify' then
        s.blocker=nil
        assert(s.enabled,'wave_disabled');assert(args.revision==s.revision,'wave_revision_conflict')
        assert(type(args.evidence)=='string' and args.evidence:find('%S'),'wave_original_evidence_required')
        local current=source(repo)
        assert(args.sha==current.sha and args.tree==current.tree,'wave_candidate_mismatch')
        if args.action=='accept' then
          local child=assert(s.children[args.child_id],'wave_child_not_owned');local f=clean_child(child,repo,s.scope)
          assert(args.tip==f.tip and args.digest==child.settlement.digest,'wave_acceptance_binding_mismatch')
          child.acceptance={fingerprint=child.fingerprint,sha=current.sha,tree=current.tree,evidence=args.evidence,review='coordinator judgement; self-review is not independent review',run=ctx.run_id}
          s.qualified=nil;s.revision=s.revision+1
        else
          assert(ready(s,repo),'wave_no_install_impact')
          local binary=binary_ready(s,repo,current,args.binary_receipt)
          s.qualified={source=current,binary=binary,revision=s.revision,childset=s.childset,evidence=args.evidence,run=ctx.run_id}
        end
      end
      save(ctx,s);return {ok=true,wave=s,source=(function() local ok,v=pcall(source,repo);return ok and v or {error=tostring(v)} end)()}
    end)
  end)
  return ok and result or {error=tostring(result),held=true}
end
-- Called at the coordinator's completed-candidate closure, after steering/audit.
-- Not provider telemetry and no promise of pre-stream timing. No extra inference.
function M.finalize(ctx)
  local scope=authority(ctx);if not scope then return end
  local s=load(ctx);if not s.enabled then return end
  local ok,result=pcall(function()
    local repo,why=repository(ctx);if not repo then return {not_applicable=true,reason=why} end
    bound(s,scope,repo)
    assert(not ctx.current or ctx.current(),'wave_coordinator_candidate_changed')
    local observation
    memory.transaction(function()
      s=load(ctx);bound(s,scope,repo)
      local previous=s.inflight
      local prepared,why=pcall(function()
        refresh(ctx,s);observe(s)
        local had_need=s.needs
        local satisfied=satisfy(s,repo)
        if satisfied then
          observation={installed_verified=true,source=satisfied.source,installed=satisfied.installed,notification='installed commit contains the needed source'}
          return
        end
        if previous and not s.inflight then
          local installed=s.requests[#s.requests]
          observation={installed_verified=true,source=installed.source,verification=installed.verification,notification='separate native return state'}
          return
        end
        if s.inflight then
          local request=s.requests[#s.requests]
          local waiting=request and request.state=='queued' and s.blocker=='native_installation_verification_missing'
          observation={held=true,state=request and request.state or 'held',reservation=s.inflight,
            awaiting_verification=waiting or nil,blocker=s.blocker,
            error=not waiting and (s.blocker or (request and request.receipt and request.receipt.error)) or nil}
          return -- Observe the original reservation; never requeue to render status.
        end
        if s.active>0 then
          -- Expected lifecycle waiting is not a failed readiness assertion. Keep
          -- observing native activity, but do not inspect/queue a candidate yet.
          observation={held=true,deferred=true,state='deferred',reason='active_workers'}
          return
        end
        local owed=ready(s,repo)
        if not owed then
          if s.generation then s.generation.closed=true end
          s.obligation='none'
          -- Nothing this wave changed needs an install of its own - but the install may still be
          -- behind `origin/main`, and the wave has just ended. That question is asked here, after
          -- `ready` has decided there is no reserved obligation to race with.
          observation={not_applicable=true,reason='no_own_install_impact',deploy=deployment(s,repo)}
          return
        end
        local current=source(repo)
        -- Record the need; never request. A later published source supersedes an earlier need (it contains it).
        local need={id=had_need and had_need.id or host.uuid(),state='waiting_proven',source=current,scope=scope,
          fingerprints={},at=had_need and had_need.at or host.now()}
        for id,child in pairs(s.children) do need.fingerprints[id]=child.fingerprint end
        s.needs=need;s.qualified=nil;s.obligation='waiting_proven'
        -- The install may already contain it (a proven build landed first): then it is satisfied now.
        local now_satisfied=satisfy(s,repo)
        if now_satisfied then
          observation={installed_verified=true,source=now_satisfied.source,installed=now_satisfied.installed,notification='installed commit contains the needed source'}
          return
        end
        observation={waiting_proven=true,state='waiting_proven',needs_source=current.sha,line=waiting_line(current.sha)}
      end)
      if not prepared then
        -- Persist observed invalidation/unknowns rather than rolling them back
        -- just because a read-only readiness check refused closure.
        if not s.inflight then s.qualified=nil end
        s.blocker=tostring(why);observation={held=true,error=tostring(why)}
      end
      save(ctx,s) -- BEFORE any queue call; crash here holds, never retries.
    end)
    -- Nothing below the journal: a closure records its need and returns. The old reserve-and-request path is
    -- gone (option D item 3); an inflight record from before still reads through observe/reconcile above.
    return observation
  end)
  if not ok then
    -- Persist blockers without deleting an admitted reservation or original receipt.
    memory.transaction(function() local current=load(ctx);current.blocker=tostring(result);save(ctx,current) end)
    return {held=true,error=tostring(result)}
  end
  return result
end

-- Reporting is separate from closure effects and assistant prose. Persist changed
-- observations BEFORE emitting a status: delivery is at-most-once, not a claim
-- that a disconnected operator saw it. Originals remain available after restart.
function M.report(ctx,ok,result)
  if not authority(ctx) then return end
  if ok and not result then return end
  local value=ok and result or {held=true,error=tostring(result)}
  return memory.transaction(function()
    local k='wave-autoflush-report:v1:'..ctx.session_id
    local raw=memory.meta_get(k)
    local journal=raw and assert(decode(raw),'wave_report_unreadable') or {schema=1,events={}}
    assert(journal.schema==1 and type(journal.events)=='table','wave_report_unsupported')
    local state=decode(memory.meta_get(key(ctx))) or {}
    local last=state.requests and state.requests[#state.requests]
    local phase=value.deferred and 'deferred' or value.installed_verified and 'installed_verified'
      or value.waiting_proven and 'waiting_proven'
      or value.error and 'held'
      or (value.queued or value.state=='queued') and 'queued'
      or value.not_applicable and 'not_applicable' or 'held'
    -- A repeated observation of a queued request is the same transition as its
    -- original receipt. Error identity excludes Lua source-line decoration only
    -- for deduplication; the original value below is never rewritten.
    local code=value.error and (tostring(value.error):match('(wave_[%w_]+)') or 'wave_closure_failed')
    -- The wave end's own answer about the install travels in the same notice as the closure state:
    -- `deploy: queued <short>` / `not needed` / `skipped (reason)`. It joins the deduplication
    -- identity too, so a changed answer is a new line and a repeated one stays quiet.
    local deploy=dofile('lua/core/wave_deploy.lua').line(value.deploy)
    local identity={generation=state.generation and state.generation.id,
      reservation=value.reservation or state.inflight or (last and last.id),phase=phase,
      error=code,detail=value.error and tostring(value.error):gsub('^.-:%d+: ',''),deploy=deploy}
    local digest=hash(identity)
    if journal.current==digest then return end
    journal.current=digest
    local event={id=host.uuid(),at=host.now(),run=ctx.run_id,identity=identity,result=value}
    journal.events[#journal.events+1]=event
    local text
    if phase=='held' then
      text='SELF installation held ('..(code or 'wave_request_held')..'); inspect wave_autoflush status and the native closure report.'
    elseif phase=='queued' then text='SELF installation queued; installation is not yet verified.'
    elseif phase=='waiting_proven' then text='SELF change '..value.line..'; the installed commit will contain it.'
    elseif phase=='installed_verified' then text=value.installed and ('SELF change installed: the installed commit '..tostring(value.installed):sub(1,12)..' contains it.') or 'SELF installation verified by the native installation proof.'
    -- A wave with no install impact of its own still has an install: the wave end is where the node
    -- asks about it, and that answer is the whole notice rather than nothing at all.
    elseif phase=='not_applicable' then text=deploy end
    if text and deploy and phase~='not_applicable' then text=text..' '..deploy end
    event.notice=text
    memory.meta_set(k,json.encode(journal))
    if text then return {id=event.id,text=text,phase=phase,result=value} end
  end)
end
return M
