-- Per-session git worktrees for conversations that are independently writable.
-- The allocator records intent before invoking git and never maps a required-but-unbound
-- session back to the node cwd. Shell remains an operator-authorized capability, not a sandbox.
local json = dofile("lua/vendor/json.lua")
local paths = dofile("lua/core/paths.lua")
local platform = dofile("lua/core/platform.lua")
local resources = dofile("lua/core/resources.lua")
local command_output = dofile("lua/core/command_output.lua")
-- Loaded at module load, never lazily: a row that swaps host for a stub after loading this module would
-- otherwise resolve the dofile through the stub (lua_root_unreadable, factory-boring item 25).
local exec_stdout = dofile("lua/core/exec_stdout.lua")
local M = {}

local function quote(value)
  value = tostring(value or "")
  local shell = tostring(platform.shell_name() or ""):lower()
  if shell:find("cmd", 1, true) then
    if value:find('[&|<>^%%!"\r\n]') then return nil, "workspace_path_unsafe_for_cmd" end
    return '"' .. value:gsub("/", "\\") .. '"'
  elseif shell:find("powershell", 1, true) then
    return "'" .. value:gsub("'", "''") .. "'"
  end
  return "'" .. value:gsub("'", "'\\''") .. "'"
end

local function run(command, cwd)
  local ok, raw = pcall(host.exec, command, cwd or "", 120)
  if not ok then return nil, "workspace_exec_failed: " .. tostring(raw) end
  local decoded_ok, result = pcall(json.decode, raw)
  if not decoded_ok or type(result) ~= "table" then return nil, "workspace_exec_invalid_result" end
  -- A command that exited non-zero is a failure, and the first return value says so. It used to
  -- return the result table either way, which made every `if not x` below unreachable and let a
  -- failed `git worktree add` be followed by reads answering with empty stdout - measured: a
  -- destination where the branch already existed reported `workspace_binding_branch_mismatch`
  -- instead of git's own `a branch named ... already exists`, the same refusal described wrongly.
  if tonumber(result.code) ~= 0 then
    local detail = tostring(result.stderr or result.error or result.stdout or "git command failed")
    return nil, "workspace_git_failed: " .. detail:sub(1, 1000)
  end
  return result
end

local function trimmed(value)
  return tostring(value or ""):gsub("^%s+", ""):gsub("%s+$", "")
end

-- `git worktree list --porcelain` is a whole-repository listing (26 KB, 145 worktrees on this
-- repository) while the exec view is bounded, so a preview can be missing a registration the
-- repository really has. Absence must be decided from the complete output, never from a clipped
-- one; `complete` reads the retained original and refuses by name when it cannot.
local function complete_listing(result, what)
  local ok, text = pcall(command_output.complete, result, what)
  if not ok then return nil, tostring(text) end
  return text
end

-- The one command that establishes wave authority for a shared repository (item 4, 18/11). The refusal
-- used to be six words (`wave_registration_required`) with no way out, so the only exit was moving the
-- queue file by hand.
M.WAVE_REGISTER_COMMAND = 'node scripts/wave-entry.mjs register <repo> <wave-config.json> <attestation.json>'

-- The principal this node belongs to: `users.json`'s `default_user` (`master` out of the box), the account
-- a local-first node serves its operator with (`lua/core/users.lua`). Read when asked, never assumed, and nil
-- when it cannot be read - a caller that cannot name the owner must not admit anyone.
local function node_owner()
  local loadable, users = pcall(dofile, 'lua/core/users.lua')
  if not loadable or type(users) ~= 'table' or type(users.default_user) ~= 'function' then return nil end
  local resolved, user = pcall(users.default_user)
  if not resolved or type(user) ~= 'table' then return nil end
  local id = tostring(user.id or '')
  return id ~= '' and id or nil
end

-- Whether this session is THIS node's operator conversation (`wa chat` by the operator, or a session it
-- started directly), which may work where the node has no wave authority at all. Each clause is a fact about
-- who is asking, and two of them were missing (18/11 review):
--   - `objective` names the starter. It was read as `~= 'subagent'`, which admits every OTHER value too -
--     including `remote`, the objective `lua/core/session_watch.lua` gives a session another node started.
--     That session is the other node's operator asking over the mesh, and it skipped wave admission on this
--     node's shared repository. The first fix then demanded an EMPTY objective, and that refused the node's own
--     conversation: every real operator session is created with objective "chat" (`chat.lua` for a bare
--     `wa chat`, `commands.new_session` for `/new`, `agent.lua` for `--session` start-if-missing,
--     `memory.ensure_session`'s title, `subagents.lua` for a parent thread), so the exception could not be
--     reached by any code - only by the review's own hand-built `objective = ''` session. It is "chat" (or the
--     empty objective of a hand-started session) that is this node's own conversation, and nothing else.
--   - the principal was never checked at all, so a root session of ANY account (a guest, or a principal
--     another node sent) was the operator as far as this rule could tell. It is the node's owner - the same
--     rule `memory.ensure_session` already applies from the other side, when it refuses to adopt a `remote`
--     thread just because it is the newest open one.
local function operator_session(session)
  if not session then return false end
  if tostring(session.parent_session_id or '') ~= '' or tostring(session.fork_parent_id or '') ~= '' then return false end
  local objective = tostring(session.objective or '')
  if objective ~= '' and objective ~= 'chat' then return false end
  local owner = node_owner()
  if not owner then return false end
  return tostring(session.user_id or '') == owner
end

-- One admission refusal as a value: what happened, whether this session proceeds anyway, and the sentence a
-- reader acts on. A node with NO registration is not the same fact as a wave that refuses: the operator's own
-- session on such a node keeps working (said out loud, and recorded on its binding), while a child still
-- refuses because it is part of a shared wave that has no owner.
--
-- "Works in place" was the wording here, and it was false at both call sites: the session gets its own linked
-- worktree (or already has one), never the source checkout. What is missing is the wave REGISTRATION, not the
-- worktree, so the sentence says that and the binding records `absent_operator_unregistered`.
function M.wave_admission_outcome(reason, options)
  options = options or {}
  local text = tostring(reason or '')
  local absent = text:find('wave_registration_required', 1, true) ~= nil
  if absent and options.operator_session then
    return { ok = true, unregistered = true,
      note = 'no wave authority on this node (' .. text .. '): this top-level operator session proceeds'
        .. ' unregistered - it still works in its own linked worktree, never in the source checkout;'
        .. ' register the repository with ' .. M.WAVE_REGISTER_COMMAND .. ' to give its waves an owner' }
  end
  local message = 'workspace_wave_admission_refused:' .. text
  if absent then
    message = message .. ' - the shared wave store exists without a registration for this repository;'
      .. ' establish it with: ' .. M.WAVE_REGISTER_COMMAND
  end
  return { ok = false, code = 'workspace_wave_admission_refused', message = message }
end

local function wave_admission(root,phase)
  local lua_root=host.getenv('WASM_AGENT_LUA_ROOT')
  local entry=(lua_root and lua_root~='') and (lua_root..'/scripts/wave-entry.mjs') or (dofile('lua/core/update.lua').install_dir()..'/scripts/wave-entry.mjs')
  local ok,raw=pcall(host.exec,'node '..assert(quote(entry))..' check '..assert(quote(root))..' '..phase,root,120)
  if not ok then return false,'wave entrypoint unavailable: '..tostring(raw) end
  local envelope_ok,envelope=pcall(json.decode,raw)
  if not envelope_ok or type(envelope)~='table' then return false,'wave entrypoint unreadable' end
  -- The entrypoint encodes a refusal as JSON with an actionable reason even when it exits
  -- non-zero, so decode its verdict rather than collapsing it into 'unavailable'.
  local decoded_ok,decoded=pcall(json.decode,exec_stdout.full(envelope) or '')
  if not decoded_ok or type(decoded)~='table' then return false,'wave entrypoint wrote no verdict: '..tostring(envelope.stderr or ''):sub(1,200) end
  return decoded.ok==true,decoded.reason or decoded.mode or ('wave admission refused (exit '..tostring(envelope.code)..')')
end

local function mark(memory, id, current, state, error)
  current = current or {}
  current.required = true
  current.state = state
  current.error = error or ""
  return memory.set_session_workspace(id, current)
end

local function verify_binding(memory, id, workspace)
  local destination, quote_error = quote(workspace.worktree)
  if not destination then return nil, quote_error end
  local result, err = run("git -C " .. destination .. " rev-parse --show-toplevel", "")
  if not result then return nil, "workspace_binding_unavailable: " .. tostring(err) end
  local root = trimmed(result.stdout):gsub("\\", "/"):gsub("/$", "")
  local branch_result = run("git -C " .. destination .. " rev-parse --abbrev-ref HEAD", "")
  if not branch_result then return nil, "workspace_binding_branch_unavailable" end
  local branch = trimmed(branch_result.stdout)
  if branch ~= workspace.workspace_branch and workspace.workspace_branch ~= "" then
    return nil, "workspace_binding_branch_mismatch"
  end
  local saved = workspace.worktree:gsub("\\", "/"):gsub("/$", "")
  if platform.os() == "windows" then root, saved = root:lower(), saved:lower() end
  if root ~= saved then return nil, "workspace_binding_root_mismatch" end
  return { worktree = workspace.worktree, branch = branch, state = "allocated" }
end

local function directory_exists(path)
  if not host.list_dir then return nil end
  local ok, raw = pcall(host.list_dir, path)
  if not ok or type(raw) ~= "string" then return nil end
  local decoded_ok, listing = pcall(json.decode, raw)
  if not decoded_ok or type(listing) ~= "table" then return nil end
  return listing.error == nil
end

local function reconcile(memory, id, workspace)
  local verified, err = verify_binding(memory, id, workspace)
  if verified then
    workspace.worktree = verified.worktree
    workspace.branch = verified.branch
    workspace.required = true
    workspace.state = "allocated"
    workspace.error = ""
    return memory.set_session_workspace(id, workspace)
  end
  if directory_exists(workspace.worktree) then
    err = "workspace_allocation_uncertain: destination exists but is not the recorded worktree"
  else
    err = "workspace_allocation_uncertain: allocation was in progress at the last shutdown; inspect git worktree state before retry"
  end
  mark(memory, id, workspace, "unknown", err)
  return nil, err
end

-- Which checkout a new workspace may fork from, by reading only.
--
-- A placed child arrives at a node that has never seen its parent: the coordinator's session, and the
-- path that session recorded (`C:/Users/.../wasm_the_first`), belong to another machine and mean
-- nothing here. The only source this node can honestly use is the tree its own node runs from -
-- which is also what a local child gets. Two things are therefore never a source: a path recorded by
-- a session of *another* node (one path on two machines is two different repositories, so even a path
-- that exists here means something else), and a path that names nothing on this machine. An empty
-- source, or an incoming path that is gone, falls through to this node's own checkout instead of
-- refusing a child that could still run; a path that IS here and is not a checkout is refused
-- visibly, because that is the caller's to fix and not ours to silently replace.
--
-- Reading only, so the same rule runs as a preflight *before* the child's session row exists: a
-- destination that refuses must not be left holding a session shell it will only retire.
local function inspect_tree(path)
  local result, err = run("git rev-parse --show-toplevel", path)
  if not result then return nil, "workspace_source_not_git: " .. tostring(err) end
  local root = trimmed(result.stdout)
  if root == "" then return nil, "workspace_source_root_missing" end
  local head_result, head_error = run("git rev-parse HEAD", path)
  local branch_result, branch_error = run("git rev-parse --abbrev-ref HEAD", path)
  local status_result, status_error = run("git status --porcelain --untracked-files=all", path)
  if not head_result or not branch_result or not status_result then
    return nil, "workspace_source_inspection_failed: " .. tostring(head_error or branch_error or status_error)
  end
  return {
    path = path, root = root, head = trimmed(head_result.stdout),
    branch = trimmed(branch_result.stdout), status = tostring(status_result.stdout or ""),
  }
end

local update_module = nil
local function own_update()
  if not update_module then update_module = dofile("lua/core/update.lua") end
  return update_module
end

-- `runtime-worktree.txt` written at install time, else the working directory when that really is a
-- checkout - the same resolver `/update` and `deploy.sh` use, so "the tree this node runs from"
-- cannot mean two different things on one machine.
local function own_tree()
  local ok, update = pcall(own_update)
  if not ok or type(update) ~= "table" or type(update.runtime_tree) ~= "function" then return nil, nil, "" end
  local install = update.install_dir()
  local tree, source = update.runtime_tree(install)
  return tree, source, install
end

-- The provenance is recorded, not implied: `origin` says which tree was used, `requested` repeats
-- what the incoming session named, and `fallback` is the reason it was not used (empty when it was).
local function inspect_source(memory, user_id, node_id, source_session_id)
  source_session_id = tostring(source_session_id or "")
  local source = source_session_id ~= "" and memory.session(source_session_id) or nil
  -- Another account's session is never a source, whatever its path says.
  if source and tostring(source.user_id or "") ~= tostring(user_id or "") then
    return nil, "workspace_owner_mismatch"
  end
  local usable = source ~= nil and tostring(source.node_id or "") == tostring(node_id or "")
  local requested, why_not = "", ""
  if source ~= nil then requested = tostring(memory.session_worktree(source_session_id) or "") end
  if source == nil then
    why_not = "workspace_source_session_not_found: session " .. source_session_id ..
      " is not on this node (a placed child's parent session lives on the node that dispatched it)"
  elseif not usable then
    why_not = "workspace_source_foreign_node: session " .. source_session_id .. " belongs to node " ..
      tostring(source.node_id or "") .. ", not " .. tostring(node_id or "")
  else
    local source_workspace = memory.session_workspace(source_session_id)
    if source_workspace and source_workspace.required
        and (source_workspace.state ~= "allocated" or tostring(source_workspace.worktree or "") == "") then
      return nil, "workspace_source_unavailable: source session requires an allocated isolated workspace"
    end
  end
  -- Read whether or not it will be used: what the incoming session named is provenance a reader
  -- needs (`C:/Users/.../wasm_the_first` is the whole reason this path exists), while *using* it is
  -- reserved for a session of this node.
  if requested == "" and usable and why_not == "" then
    why_not = "workspace_source_empty: session " .. source_session_id .. " names no checkout"
  end
  if usable and requested ~= "" then
    local inspected, tree_error = inspect_tree(requested)
    if inspected then
      inspected.requested, inspected.origin, inspected.fallback = requested, "source-session", ""
      return inspected
    end
    if directory_exists(requested) == false then
      why_not = "workspace_source_path_missing: " .. requested .. " does not exist on this machine"
    else
      -- It is here and it is not a checkout, or we cannot tell that it is gone: say so rather than
      -- quietly forking somewhere else.
      return nil, tree_error
    end
  end
  local tree, tree_source, install = own_tree()
  if tree then
    local inspected, own_error = inspect_tree(tree)
    if inspected then
      inspected.requested, inspected.origin, inspected.fallback = requested, tostring(tree_source or ""), why_not
      return inspected
    end
    return nil, "workspace_destination_source_missing: " .. tostring(tree_source or "runtime-worktree.txt") ..
      " names " .. tostring(tree) .. ", which is not a usable checkout (" .. tostring(own_error) ..
      "); the incoming source was unusable: " .. (why_not ~= "" and why_not or "workspace_source_empty")
  end
  return nil, "workspace_destination_source_missing: this node has no checkout of its own to fork from: " ..
    "runtime-worktree.txt is absent from " .. tostring(install) .. " and the working directory " ..
    tostring(platform.cwd()) .. " is not a checkout; the incoming source was unusable: " ..
    (why_not ~= "" and why_not or "workspace_source_empty")
end

-- Both the prompt (sessions row) and status (session_workspace) already hold this row.
-- Only an allocated managed workspace has these two writable roots.
function M.checkout(row, session_id)
  if not row or row.workspace_required ~= 1 or row.workspace_state ~= 'allocated'
      or not row.worktree or row.worktree == '' then return nil end
  -- An inherited tree may have moved since its fork. Keep the original base for release safety.
  local start = row.start_state
  if not start then
    local ok, decoded = pcall(json.decode, row.workspace_start_state or '{}')
    if ok then start = decoded end
  end
  local base = (type(start) == 'table' and start.continued_head) or row.workspace_base_commit or ''
  return {worktree = row.worktree, base_commit = base ~= '' and base or 'unknown', scratch = M.scratch_root(session_id or row.id)}
end

-- One line: what this session's tools are bound to, and what to do next. Written for both readers at
-- once - the operator and the model - because `status` used to return a structure whose every field was
-- empty for a session that needs no worktree, and a model called it three times in a row (18/11).
function M.status_line(memory, session_id, workspace)
  workspace = workspace or memory.session_workspace(session_id)
  local bound = tostring(workspace and workspace.worktree or '')
  local state = tostring(workspace and workspace.state or '')
  local reason = tostring(workspace and workspace.error or '')
  if workspace and workspace.required == true then
    local checkout = M.checkout(workspace, session_id)
    if checkout then
      return string.format('workspace allocated: %s on branch %s (base %s); scratch %s; nothing to bind - work there',
        checkout.worktree, workspace.branch, checkout.base_commit, checkout.scratch), checkout.scratch
    elseif state == 'pending' or state == 'allocating' or state == 'unknown' then
      return string.format('workspace %s%s; next: session_worktree action=recover finishes the allocation',
        state, reason ~= '' and (': ' .. reason) or '')
    elseif state == 'failed' then
      return string.format('workspace failed: %s; next: fix that cause, then session_worktree action=allocate',
        reason ~= '' and reason or 'no reason recorded')
    end
    return string.format('workspace %s%s; next: session_worktree action=recover', state,
      reason ~= '' and (': ' .. reason) or '')
  end
  if bound ~= '' then
    return string.format('bound to %s (not a managed workspace); next: work there, or session_worktree action=clear',
      bound)
  end
  return "no workspace required: this session's tools run in the node's own directory; nothing to bind, keep working"
end

-- The same decision `ensure` makes, taken before this node creates the child's session.
function M.preflight_source(memory, source_session_id, user_id, node_id, base)
  local source, err = inspect_source(memory, user_id, node_id, source_session_id)
  if source and base and source.head ~= base then
    return nil, 'workspace_base_mismatch: requested ' .. base .. ', source HEAD is ' .. source.head
  end
  return source, err
end

-- A reused shell can have the right fork base but a different HEAD. Check the actual checkout,
-- not its allocation record. A continuation without a pin may have progressed since the fork.
function M.check_child_head(workspace, base)
  local tree, err = quote(workspace.worktree)
  if not tree then return nil, err end
  local result, why = run('git -C ' .. tree .. ' rev-parse --verify HEAD', '')
  if not result then return nil, 'workspace_binding_unavailable: ' .. tostring(why) end
  local head = trimmed(result.stdout)
  if base and head ~= base then
    return nil, 'workspace_base_mismatch: requested ' .. base .. ', checkout HEAD is ' .. head
  end
  return head
end

-- A refusal sentence and its code are one string: everything before the first colon names what
-- happened, and that code is what a caller branches on - the coordinator's spill rule has to tell
-- "this destination cannot allocate at all" from "the source is dirty and a retry here will work".
function M.refusal_code(detail, fallback)
  local code = tostring(detail or ""):match("^([%w_]+)")
  if not code or code == "" then return fallback or "workspace_allocation_failed" end
  return code
end

-- Allocate one linked worktree from the source session's exact clean HEAD. Uncommitted
-- state is recorded and refused (not copied, stashed, or silently ignored). If a process
-- dies during git worktree add, the persisted 'allocating' record is reconciled, never
-- blindly replayed. source_session_id must be owned by the same principal; its checkout is
-- only used when that session is a session of this node (see inspect_source).
function M.ensure(memory, session_id, source_session_id, options)
  local session = memory.session(session_id)
  if not session then return nil, "workspace_session_not_found" end
  -- Explicit task-owned mode uses ordinary integration, not historical wave factory admission.
  -- The exception is derived from the trusted parent mode/profile, never caller arguments.
  local parent=source_session_id and memory.session(source_session_id)
  local direct_owner=options and options.orchestration_owner==true and parent
    and session.parent_session_id==source_session_id and session.user_id==parent.user_id
    and session.objective=='subagent'
    and dofile('lua/core/orchestration_mode.lua').read(source_session_id).enabled
  local current=memory.session_workspace(session_id)
  local root_recovery=options and options.root_recovery==true
  local is_root=tostring(session.parent_session_id or '')=='' and tostring(session.fork_parent_id or '')==''
  if root_recovery and (not is_root or source_session_id~=session_id) then
    return nil,'workspace_root_recovery_forbidden: explicit recovery is only for the owned root session'
  end
  local root_source=nil
  if is_root and source_session_id==session_id and current
      and (current.state=='unbound' or current.state=='pending' or current.state=='failed') then
    if not root_recovery then
      return nil,'workspace_root_recovery_required: the session owner must explicitly allocate or recover from the node runtime source'
    end
    if tostring(current.worktree or '')~='' then
      return nil,'workspace_root_recovery_existing_binding: inspect the recorded worktree; it is never replaced by a runtime fallback'
    end
    -- Resolve a trusted source before making a legacy root required. Otherwise
    -- its own source check would refuse the binding it is trying to create.
    local problem
    root_source,problem=inspect_source(memory,session.user_id,session.node_id,'')
    if not root_source then return nil,problem end
    if tostring(root_source.status or '')~='' then
      return nil,'workspace_source_dirty: root allocation refused before requiring an unbound session'
    end
    root_source.fallback='explicit owned root bootstrap'
    local saved=memory.transaction(function()
      local latest=memory.session_workspace(session_id)
      if not latest or latest.state~=current.state or latest.worktree~=current.worktree
          or latest.source_path~=current.source_path or latest.base_commit~=current.base_commit then
        return {error='workspace_root_recovery_changed: binding changed during source inspection; reconcile before retry'}
      end
      latest.source_path=root_source.path
      latest.base_commit=root_source.head
      latest.required,latest.state=true,'pending'
      latest.start_state={source_root=root_source.root,source_path=root_source.path,
        source_origin=root_source.origin,source_requested='',source_fallback=root_source.fallback,
        base_commit=root_source.head,source_dirty=false,uncommitted_policy='refuse',inspected_at=host.now()}
      return {workspace=memory.set_session_workspace(session_id,latest)}
    end)
    if saved.error then return nil,saved.error end
  end
  local workspace = memory.require_session_workspace(session_id)
  if not workspace then return nil, "workspace_requirement_failed" end
  if workspace.state=="released" or workspace.state=="releasing" or workspace.state=="release_unknown" or workspace.state=="parked" or workspace.state=="parking" or workspace.state=="park_unknown" then
    return nil,"workspace_released_or_release_unresolved"
  end
  if workspace.state == "allocated" then
    local admitted,why=true,nil
    if not direct_owner then admitted,why=wave_admission(workspace.start_state.source_root,'produce') end
    if not admitted then
      local verdict=M.wave_admission_outcome(why,{operator_session=operator_session(session)})
      if not verdict.ok then return nil,verdict.message end
      -- Admitted without the shared wave, and recorded on the binding: a session working unregistered is a
      -- fact the next reader has to be able to see.
      workspace.start_state=workspace.start_state or {}
      workspace.start_state.wave_admission='absent_operator_unregistered'
      pcall(memory.journal,'wave_admission',session_id,{unregistered=true,reason=tostring(why)})
    end
    local valid, err = verify_binding(memory, session_id, workspace)
    if valid then return workspace end
    mark(memory, session_id, workspace, "failed", err)
    return nil, err
  end
  if workspace.state == "allocating" or workspace.state == "unknown" then
    return reconcile(memory, session_id, workspace)
  end

  -- From here on every refusal is recorded on the child's own workspace record: a required
  -- workspace that stays `pending` while the reason sits in a return value nobody persisted is
  -- exactly the state a retrying dispatcher reads as "not finished yet".
  local inspected, inspection_error = root_source,nil
  if not inspected then inspected,inspection_error=inspect_source(memory, session.user_id, session.node_id, source_session_id) end
  if not inspected then
    mark(memory, session_id, workspace, "failed", inspection_error)
    return nil, inspection_error
  end
  local root = inspected.root
  -- New allocations participate in the same shared-repository wave admission
  -- used by producer/merge public entrypoints. No arbitrary alternate store.
  local admitted,admission_why=true,nil
  if not direct_owner then admitted,admission_why=wave_admission(root,'allocate') end
  local absent_admission=false
  if not admitted then
    local verdict=M.wave_admission_outcome(admission_why,{operator_session=operator_session(session)})
    if not verdict.ok then mark(memory,session_id,workspace,'failed',verdict.message) return nil,verdict.message end
    -- Recorded below, on `start_state` itself. This assignment used to sit HERE, before `local start_state`
    -- existed, so a top-level operator session on a node with no registration made `ensure` die with
    -- `attempt to index a nil value (global 'start_state')`; and the table built a few lines later would
    -- have dropped the fact anyway.
    absent_admission=true
  end
  local dirty = tostring(inspected.status or "")
  local start_state = {
    executor=json.decode(host.operation('identity','{}')),
    source_root = root, source_path = inspected.path,
    -- Where the tree actually came from, and why anything else was left alone.
    source_origin = inspected.origin, source_requested = inspected.requested,
    source_fallback = inspected.fallback,
    source_branch = inspected.branch, base_commit = inspected.head,
    source_status = dirty:sub(1, 16000), source_status_truncated = #dirty > 16000,
    source_dirty = dirty ~= "", uncommitted_policy = "refuse",
    inspected_at = host.now(),
  }
  if absent_admission then start_state.wave_admission='absent_operator_unregistered' end
  workspace.source_path = inspected.path
  workspace.base_commit = start_state.base_commit
  workspace.start_state = start_state
  if dirty ~= "" then
    local why = "workspace_source_dirty: commit or clean the source checkout before allocating; uncommitted changes are not copied"
    mark(memory, session_id, workspace, "failed", why)
    return nil, why, { start_state = start_state }
  end

  local clean_id = tostring(session_id):gsub("[^%w-]", "")
  local branch = "change/wa-session-" .. clean_id
  local destination = paths.data() .. "/wa-worktree-" .. clean_id
  local q_destination, quote_error = quote(destination)
  local q_branch = quote(branch)
  local q_head = quote(start_state.base_commit)
  if not q_destination or not q_branch or not q_head then
    local why = quote_error or "workspace_argument_unsafe"
    mark(memory, session_id, workspace, "failed", why)
    return nil, why
  end
  if directory_exists(destination) then
    local why = "workspace_destination_exists: refusing to reuse an unverified directory"
    workspace.worktree, workspace.branch = destination, branch
    mark(memory, session_id, workspace, "failed", why)
    return nil, why
  end
  workspace.worktree = destination
  workspace.branch = branch
  workspace.state = "allocating"
  workspace.error = ""
  memory.set_session_workspace(session_id, workspace)

  local added, add_error = run("git worktree add -b " .. q_branch .. " " .. q_destination .. " " .. q_head, root)
  if not added then
    -- git may report failure after registering the worktree. Inspect first; a lost receipt
    -- is reconciled from git's own registry and is never an excuse for a duplicate branch.
    workspace = memory.session_workspace(session_id) or workspace
    local recovered, recover_error = reconcile(memory, session_id, workspace)
    if recovered then return recovered end
    return nil, "workspace_allocation_failed: " .. tostring(add_error) .. "; " .. tostring(recover_error)
  end
  workspace = memory.session_workspace(session_id) or workspace
  local verified, verify_error = verify_binding(memory, session_id, workspace)
  if not verified then
    mark(memory, session_id, workspace, "failed", "workspace_verification_failed: " .. tostring(verify_error))
    return nil, "workspace_verification_failed: " .. tostring(verify_error)
  end
  workspace.state = "allocated"
  workspace.error = ""
  return memory.set_session_workspace(session_id, workspace)
end
-- A REPLACEMENT CHILD IS BOUND TO ITS PREDECESSOR'S WORKTREE (factory-boring item 33: four continuation children on
-- 14/12 could not edit the tree their predecessor left - workspace_path_outside_binding). The caller (subagents.start)
-- has already proved the predecessor is a settled child of the same parent and that no live sibling holds the tree;
-- this only copies a binding that still verifies, and records where it came from. Nothing is allocated or moved.
function M.inherit(memory, session_id, predecessor_session_id, base, expected_tree)
  local from = memory.session_workspace(predecessor_session_id)
  if not from or from.state ~= 'allocated' or tostring(from.worktree or '') == '' then
    return nil, 'continue_from_no_worktree: the predecessor holds no allocated worktree to continue in'
  end
  if expected_tree and from.worktree ~= expected_tree then
    return nil, 'continue_from_worktree_mismatch: the predecessor binding changed during admission'
  end
  local verified, err = verify_binding(memory, predecessor_session_id, from)
  if not verified then return nil, 'continue_from_worktree_invalid: ' .. tostring(err) end
  local start_state = type(from.start_state) == 'table' and from.start_state or {}
  local head, why = M.check_child_head(from, base)
  if not head then return nil, why end
  start_state.continued_from, start_state.continued_head = predecessor_session_id, head
  return memory.set_session_workspace(session_id, { worktree = from.worktree, branch = verified.branch, required = true,
    state = 'allocated', base_commit = from.base_commit, source_path = from.source_path, start_state = start_state, error = '' })
end
-- Read-only ownership/action hint for a failed root, including legacy broken
-- records. It does not silently allocate or redirect any execution context.
function M.recovery_hint(memory,session_id)
  local session,workspace=memory.session(session_id),memory.session_workspace(session_id)
  if session and workspace and workspace.required
      and (workspace.state=='unbound' or workspace.state=='pending' or workspace.state=='failed')
      and tostring(workspace.worktree or '')==''
      and tostring(session.parent_session_id or '')=='' and tostring(session.fork_parent_id or '')=='' then
    return {actor='session owner (master)',action='recover',session_id=session_id,
      source='node-owned runtime checkout, inspected read-only',detail=workspace.error,
      effect='allocate an isolated worktree; never write through an unavailable binding'}
  end
  return nil
end

-- Evidence staging is session-owned, not a general temp-directory grant.
function M.scratch_root(session_id)
  local id = tostring(session_id or '')
  if id == '' then return nil end
  -- Hex encoding is injective: punctuation must not collapse distinct sessions.
  local encoded = id:gsub('.', function(c) return string.format('%02x', c:byte()) end)
  return paths.data() .. '/session-scratch/' .. encoded
end

function M.requires_write_tools(allowed)
  for _, name in ipairs(allowed or {}) do
    if name == "write" or name == "edit" or name == "bash" or name == "shell"
        or name == "client" or name == "spell_run" then return true end
  end
  return false
end

-- The artifact half of a settlement review: which checkout a finished session worked in, what
-- branch it is on, whether that branch is pushed, how its HEAD stands against `origin/main`, and
-- how many files are modified or untracked. Read-only: it runs git and writes nothing, takes no
-- claim and touches no live node, so it can be assembled the moment a child settles.
--
-- Every value is *measured* or named absent. A probe that could not be read leaves its key out of
-- the table and records itself in `unmeasured` with a reason code, because a zero here would read
-- as "clean and pushed" for a checkout nobody could read - the one mistake this block exists to
-- prevent. `managed=false` is the honest answer for a session that owns no worktree (nothing was
-- changed in a checkout of ours), not "dirty=0".
function M.review_facts(memory, session_id)
  if not memory or session_id == nil or session_id == "" then return nil, "session_required" end
  local workspace = memory.session_workspace(session_id)
  if not workspace then return nil, "workspace_record_unavailable" end
  if tostring(workspace.worktree or "") == "" then
    return { managed = false, state = tostring(workspace.state or "unbound") }
  end
  local destination, quote_error = quote(workspace.worktree)
  if not destination then return nil, quote_error end
  local facts = { managed = true, state = tostring(workspace.state or ""),
    worktree = workspace.worktree, recorded_branch = tostring(workspace.branch or "") }
  local unmeasured = {}
  local function absent(key, reason)
    unmeasured[#unmeasured + 1] = key .. ":" .. tostring(reason)
  end
  local function exec_git(args)
    local result = run("git -C " .. destination .. " " .. args, "")
    if not result then return false, nil end
    return tonumber(result.code) == 0, trimmed(result.stdout)
  end
  -- `--verify --quiet` exits non-zero for an absent ref, which is an answer, not a failure: the
  -- caller reads the boolean and decides. Anything else that fails is named in `unmeasured`.
  local function probe(key, args)
    local ok, value = exec_git(args)
    if not ok or value == "" then absent(key, "not_reported_by_git"); return nil end
    facts[key] = value
    return value
  end

  local branch = probe("branch", "rev-parse --abbrev-ref HEAD")
  probe("head", "rev-parse HEAD")
  -- Both counts are taken against `origin/main` as the branch was fetched, and a repository
  -- without that ref (no remote, never fetched) says so instead of reporting a confident 0.
  if probe("origin_main", "rev-parse --verify --quiet refs/remotes/origin/main") then
    local ok, ahead = exec_git("rev-list --count origin/main..HEAD")
    if ok and ahead ~= "" then facts.ahead = tonumber(ahead) else absent("ahead", "not_reported_by_git") end
    local behind_ok, behind = exec_git("rev-list --count HEAD..origin/main")
    if behind_ok and behind ~= "" then facts.behind = tonumber(behind) else absent("behind", "not_reported_by_git") end
  end
  -- What the commits SAY. `ahead: 2` cannot tell a coordinator whether to adopt finished work or
  -- respawn a half-done draft, and the difference is a whole child: a worker killed after it
  -- committed (provider cut, disk full) leaves work that only needs verification. Bounded to three
  -- subjects so the packet stays readable.
  local subject_ok, head_subject = exec_git("log -1 --format=%s")
  if subject_ok and head_subject ~= "" then facts.head_subject = head_subject:sub(1, 160)
  else absent("head_subject", "not_reported_by_git") end
  if tonumber(facts.ahead) and tonumber(facts.ahead) > 0 then
    local list_ok, list = exec_git("log --format=%s origin/main..HEAD")
    if list_ok and list ~= "" then
      local subjects = {}
      for line in list:gmatch("[^\r\n]+") do
        if #subjects >= 3 then break end
        subjects[#subjects + 1] = line:sub(1, 160)
      end
      facts.ahead_subjects = subjects
    else
      absent("ahead_subjects", "not_reported_by_git")
    end
  end
  -- "Pushed" is the question a coordinator actually asks: is the ref this branch would push to
  -- present on the remote, and does it already contain HEAD? An absent remote ref is a definite
  -- `false` (the branch has never been published), not an unmeasured value.
  if branch and branch ~= "HEAD" then
    local ref, ref_error = quote("refs/remotes/origin/" .. branch)
    if not ref then
      absent("pushed", ref_error)
    else
      local exists = exec_git("rev-parse --verify --quiet " .. ref)
      if exists then
        local contained = exec_git("merge-base --is-ancestor HEAD " .. ref)
        if contained then facts.pushed = true
        else absent("pushed", "remote_containment_unreadable") end
      else
        facts.pushed = false
        facts.pushed_remote = "origin/" .. branch .. " absent"
      end
    end
  else
    absent("pushed", branch and "detached_head" or "branch_unknown")
  end
  -- One `status` read gives both counts, because the two are one measurement of the tree. The
  -- COUNTS are not clip-insensitive (a bounded view can hide lines), so a clipped listing is
  -- reported as unmeasured instead of as a smaller number.
  local status_result = run("git -C " .. destination .. " status --porcelain --untracked-files=all", "")
  if status_result and command_output.truncated(status_result) then
    absent("dirty", "listing_clipped_by_host_view")
    absent("untracked", "listing_clipped_by_host_view")
  elseif status_result and tonumber(status_result.code) == 0 then
    local dirty, untracked = 0, 0
    for line in tostring(status_result.stdout or ""):gmatch("[^\r\n]+") do
      if line:sub(1, 2) == "??" then untracked = untracked + 1 else dirty = dirty + 1 end
    end
    facts.dirty, facts.untracked = dirty, untracked
  else
    absent("dirty", "not_reported_by_git")
    absent("untracked", "not_reported_by_git")
  end
  if #unmeasured > 0 then facts.unmeasured = unmeasured end
  return facts
end

local function normalized(path)
  local value=tostring(path or ''):gsub('\\','/'):gsub('/$','')
  if platform.os()=='windows' then value=value:lower() end
  return value
end

-- Release is explicit, fenced against participating runs, and never forced.
-- The branch and transcript survive. Unknown process effects block cleanup.
function M.release(memory,id,user_id,expected_head)
  local session=memory.session(id)
  if not session then return nil,'unknown_session' end
  if session.user_id~=user_id then return nil,'forbidden' end
  local workspace=memory.session_workspace(id)
  if not workspace or not workspace.required then return nil,'workspace_not_managed' end
  if workspace.state=='released' then return workspace end
  if workspace.start_state.quarantined_retirement then return nil,'quarantine_park_preserved_no_removal' end
  if not host.canonical_path then return nil,'workspace_canonical_path_unavailable' end
  local ctx={user_id=user_id,session_id=id..':release',run_id=host.uuid()}
  local claimed=resources.claim(ctx,{'session:'..id})
  if not claimed.ok then return nil,claimed.error,claimed end
  local function release_body()
    local clean_id=tostring(id):gsub('[^%w-]','')
    local expected=paths.data()..'/wa-worktree-'..clean_id
    local branch_name=workspace.branch~='' and workspace.branch or workspace.start_state.parked_branch
    if clean_id=='' or normalized(workspace.worktree)~=normalized(expected)
        or branch_name~='change/wa-session-'..clean_id then
      return nil,'workspace_release_binding_mismatch'
    end
    local source=workspace.start_state.source_root
    if not source or source=='' then return nil,'workspace_release_source_missing' end
    local listing,list_error=run('git worktree list --porcelain',source)
    if not listing or listing.code~=0 then return nil,'workspace_release_registry_unavailable: '..tostring(list_error) end
    local listing_text,list_why=complete_listing(listing,'git worktree list --porcelain')
    if not listing_text then
      if tostring(list_why):find(command_output.TRUNCATED,1,true) then return nil,command_output.TRUNCATED..': the release registry listing could not be read whole' end
      return nil,'workspace_release_registry_unavailable: '..tostring(list_why)
    end
    local registered=false
    for path in listing_text:gmatch('worktree ([^\r\n]+)') do
      if normalized(path)==normalized(expected) then registered=true end
    end
    local canonical=host.canonical_path(expected)
    if not canonical and not registered and (workspace.state=='releasing' or workspace.state=='release_unknown') then
      -- Do not settle missing-tree effects before the operation/ref fences below.
      -- The explicit reconciliation path reacquires this session after our fence
      -- is released and verifies filesystem/registry absence and exact ancestry.
      return nil,'workspace_release_missing_requires_reconciliation'
    end
    local root=host.canonical_path(paths.data())
    if not canonical or not root or normalized(canonical)~=normalized(root..'/wa-worktree-'..clean_id) or not registered then
      return nil,'workspace_release_path_unverified'
    end
    if workspace.state=='parked' then
      local detached=json.decode(host.exec('git symbolic-ref --quiet HEAD',expected,120))
      if tonumber(detached.code)~=1 then return nil,'workspace_park_not_detached_or_unverifiable' end
      expected_head=expected_head or (workspace.start_state.park_reconciliation or {}).head
      if not expected_head then return nil,'workspace_park_head_unverifiable' end
    else
      local verified,why=verify_binding(memory,id,workspace)
      if not verified then return nil,why end
    end
    -- What a release keeps and what it reclaims (item 17, operator 14/12). IGNORED files are build
    -- output and caches by the repository's own declaration (.gitignore: target/, .cargo-target/,
    -- .target*/, .scratch*/): `git worktree remove` below takes them with the tree, which is how a
    -- child's GBs of build output stop filling the shared disk. Untracked NON-ignored files are
    -- evidence nobody committed, and a tracked edit is unfinished work: both are kept, and the release
    -- refuses naming them. So the listing deliberately omits --ignored, and is read whole or refused.
    local status,status_error=run('git status --porcelain --untracked-files=all',expected)
    if not status then return nil,'workspace_release_status_failed: '..tostring(status_error) end
    local status_text,status_why=complete_listing(status,'git status --porcelain')
    if not status_text then return nil,'workspace_release_status_failed: '..tostring(status_why) end
    local dirty,untracked={},{}
    for line in status_text:gmatch('[^\r\n]+') do
      if not command_output.is_elision(line) then
        local list=line:sub(1,2)=='??' and untracked or dirty
        list[#list+1]=line:sub(4)
      end
    end
    local function named(reason,list)
      local shown={}
      for index=1,math.min(#list,10) do shown[index]=list[index] end
      return reason..': '..table.concat(shown,', ')..(#list>10 and string.format(' (+%d more)',#list-10) or '')
    end
    if #dirty>0 then return nil,named('workspace_release_dirty_files',dirty) end
    if #untracked>0 then return nil,named('workspace_release_untracked_evidence',untracked) end
    local head,head_error=run('git rev-parse HEAD',expected)
    if not head or head.code~=0 then return nil,'workspace_release_head_failed: '..tostring(head_error) end
    if expected_head and trimmed(head.stdout)~=expected_head then return nil,'workspace_release_expected_head_moved' end
    if trimmed(head.stdout)~=workspace.base_commit then
      local merged=run('git merge-base --is-ancestor HEAD refs/remotes/origin/main',expected)
      if not merged or merged.code~=0 then return nil,'workspace_release_unmerged_commits' end
    end
    -- The supervisor indexes admission before spawn and settlement afterwards.
    -- Only unresolved operations relevant to the actual canonical cwd are read;
    -- unknown legacy attribution remains a blocker, never a cleanup exemption.
    if not host.operation then return nil,'workspace_release_operations_unavailable' end
    -- Asked AS THE SESSION whose tree this is (session isolation, item 8 round 2): a query that names no
    -- session is answered conservatively about the whole node, which cannot decide about this path.
    local lookup_ok,raw=pcall(host.operation,'relevant',json.encode({cwd=canonical,limit=1,session=id}))
    local decoded_ok,operations=pcall(json.decode,raw or '')
    if not lookup_ok or not decoded_ok or type(operations)~='table' or operations.ok~=true then
      return nil,'workspace_release_operations_unavailable:'..tostring(type(operations)=='table' and operations.error or raw)
    end
    if type(operations.operations)~='table' then return nil,'workspace_release_operations_unavailable' end
    if #operations.operations>0 then
      return nil,'workspace_release_operation_unresolved:'..tostring(operations.operations[1].operation_id)
    end
    if operations.truncated then return nil,'workspace_release_operations_incomplete' end
    workspace.start_state.release_head=trimmed(head.stdout)
    workspace.state,workspace.error='releasing',''
    memory.set_session_workspace(id,workspace)
    local removed,remove_error=run('git worktree remove '..assert(quote(expected)),source)
    if not removed or removed.code~=0 then
      workspace.state,workspace.error='release_unknown',tostring(remove_error)
      memory.set_session_workspace(id,workspace)
      return nil,'workspace_release_failed: '..tostring(remove_error)
    end
    -- A released worktree takes its build output with it (docs/ONEROOT.md): the island under the
    -- node's one build root is named after the tree path, so a tree that no longer exists would leave a
    -- directory nothing can reuse and nothing would delete - the shape 73 folders (~196 GB) had on
    -- wa-desktop on 13/11. Best effort and reported, never a reason to fail a release.
    if type(host)=='table' and host.disk~=nil then
      local freed_ok,freed=pcall(host.disk,'forget',json.encode({path=expected}))
      if freed_ok and type(freed)=='string' then
        local decoded=freed:match('"freed_bytes":%s*(%d+)')
        if decoded and tonumber(decoded)>0 then
          print(string.format('workspace release: freed %s of build output for %s',decoded,expected))
        end
      end
    end
    workspace.state,workspace.error='released',''
    return memory.set_session_workspace(id,workspace)
  end
  local ok,result,why,detail=pcall(release_body)
  local released=resources.finish(ctx)
  if not released.ok then return nil,'workspace_release_claim_failed',released end
  if not ok then return nil,'workspace_release_exception: '..tostring(result) end
  if why=='workspace_release_missing_requires_reconciliation' then
    return M.reconcile_release(memory,id,user_id,'Release receipt recovery: filesystem and Git registration were absent; rechecking all fences')
  end
  return result,why,detail
end

-- A missing directory is an observation, not proof that its operation effects
-- or branch were settled. This explicit path reconciles a lost removal receipt
-- only after the same session fence, operation index and ancestry proof pass.
function M.reconcile_release(memory,id,user_id,evidence)
  if type(evidence)~='string' or evidence:match('^%s*$') then return nil,'workspace_reconcile_evidence_required' end
  local session=memory.session(id)
  if not session then return nil,'unknown_session' end
  if session.user_id~=user_id then return nil,'forbidden' end
  local workspace=memory.session_workspace(id)
  if not workspace or not workspace.required then return nil,'workspace_not_managed' end
  if workspace.state=='released' then return workspace end
  if workspace.start_state.quarantined_retirement then return nil,'quarantine_park_preserved_no_removal' end
  local clean_id=tostring(id):gsub('[^%w-]','')
  local expected=paths.data()..'/wa-worktree-'..clean_id
  local branch_name=workspace.branch~='' and workspace.branch or workspace.start_state.parked_branch
  if clean_id=='' or normalized(workspace.worktree)~=normalized(expected) or branch_name~='change/wa-session-'..clean_id then
    return nil,'workspace_release_binding_mismatch'
  end
  local ctx={user_id=user_id,session_id=id..':reconcile-release',run_id=host.uuid()}
  local claimed=resources.claim(ctx,{'session:'..id})
  if not claimed.ok then return nil,claimed.error,claimed end
  local function body()
    if not host.canonical_path or host.canonical_path(expected) then return nil,'workspace_reconcile_tree_present_or_unverifiable' end
    local parent=json.decode(host.list_dir(paths.data()))
    if type(parent)~='table' or parent.error or type(parent.entries)~='table' then return nil,'workspace_reconcile_parent_unverifiable' end
    for _,entry in ipairs(parent.entries) do
      if entry.name=='wa-worktree-'..clean_id then return nil,'workspace_reconcile_tree_present_or_unverifiable' end
    end
    local source=workspace.start_state.source_root
    if not source or source=='' then return nil,'workspace_release_source_missing' end
    local listing,why=run('git worktree list --porcelain',source)
    if not listing then return nil,'workspace_release_registry_unavailable:'..tostring(why) end
    -- Reconciliation decides that a registration is GONE. A clipped listing would answer that
    -- wrongly and release a tree git still knows, so the whole listing is read or the answer is
    -- refused by name.
    local listing_text,list_why=complete_listing(listing,'git worktree list --porcelain')
    if not listing_text then
      if tostring(list_why):find(command_output.TRUNCATED,1,true) then return nil,command_output.TRUNCATED..': the release registry listing could not be read whole' end
      return nil,'workspace_release_registry_unavailable:'..tostring(list_why)
    end
    for path in listing_text:gmatch('worktree ([^\r\n]+)') do
      if normalized(path)==normalized(expected) then return nil,'workspace_reconcile_still_registered' end
    end
    local branch=run('git show-ref --verify --hash '..assert(quote('refs/heads/'..branch_name)),source)
    if branch then
      local merged=run('git merge-base --is-ancestor '..assert(quote(trimmed(branch.stdout)))..' refs/remotes/origin/main',source)
      if not merged then return nil,'workspace_release_unmerged_commits' end
    else
      -- Only Git's exact missing-ref exit code is absence; storage/ref failures
      -- must not be mistaken for a branch that has safely disappeared.
      local probe=host.exec('git show-ref --verify --quiet '..assert(quote('refs/heads/'..branch_name)),source,120)
      local state=json.decode(probe)
      if tonumber(state.code)~=1 then return nil,'workspace_reconcile_ref_unverifiable' end
      local pinned=workspace.start_state.release_head or (workspace.start_state.park_reconciliation or {}).head
      if not pinned then return nil,'workspace_reconcile_missing_ref_without_pinned_tip' end
      if not run('git merge-base --is-ancestor '..assert(quote(pinned))..' refs/remotes/origin/main',source) then return nil,'workspace_release_unmerged_commits' end
    end
    -- THE FENCE ASKS AS THE SESSION IT IS PROTECTING. A sessionless caller is not node-wide (item 7 round
    -- 2), so a query that names no session is answered with the conservative "every empty-cwd row is
    -- relevant" rule and with nothing that says whose work it is; naming the session is what makes this a
    -- real fence for this tree rather than a guess about the whole node.
    local lookup=json.decode(host.operation('relevant',json.encode({cwd=expected,limit=1,session=id})))
    if type(lookup)~='table' or lookup.ok~=true or type(lookup.operations)~='table' then return nil,'workspace_release_operations_unavailable' end
    if #lookup.operations>0 then return nil,'workspace_release_operation_unresolved:'..tostring(lookup.operations[1].operation_id) end
    if lookup.truncated then return nil,'workspace_release_operations_incomplete' end
    workspace.state,workspace.error='released',''
    workspace.start_state.release_reconciliation={evidence=evidence,at=host.now(),executor=host.runtime_info and host.runtime_info() or {}}
    return memory.set_session_workspace(id,workspace)
  end
  local ok,result,why=pcall(body)
  local finished=resources.finish(ctx)
  if not finished.ok then return nil,'workspace_release_claim_failed',finished end
  if not ok then return nil,'workspace_release_exception:'..tostring(result) end
  return result,why
end

function M.reconcile_park(memory,id,user_id,expected_head,evidence,perform_detach)
  if type(evidence)~='string' or evidence:match('^%s*$') or type(expected_head)~='string' or not expected_head:match('^%x+$') then
    return nil,'workspace_park_exact_head_and_evidence_required'
  end
  local session=memory.session(id)
  if not session then return nil,'unknown_session' end
  if session.user_id~=user_id then return nil,'forbidden' end
  local workspace=memory.session_workspace(id)
  if not workspace or not workspace.required then return nil,'workspace_not_managed' end
  local clean_id=tostring(id):gsub('[^%w-]','')
  local expected=paths.data()..'/wa-worktree-'..clean_id
  if clean_id=='' or normalized(workspace.worktree)~=normalized(expected) then return nil,'workspace_release_binding_mismatch' end
  if workspace.state~='parked' and workspace.branch~='change/wa-session-'..clean_id then return nil,'workspace_release_binding_mismatch' end
  local ctx={user_id=user_id,session_id=id..':reconcile-park',run_id=host.uuid()}
  local claimed=resources.claim(ctx,{'session:'..id})
  if not claimed.ok then return nil,claimed.error,claimed end
  local function body()
    local canonical=host.canonical_path and host.canonical_path(expected)
    local root=host.canonical_path and host.canonical_path(paths.data())
    if not canonical or not root or normalized(canonical)~=normalized(root..'/wa-worktree-'..clean_id) then return nil,'workspace_release_path_unverified' end
    local status=run('git status --porcelain --untracked-files=all --ignored',expected)
    if not status or tostring(status.stdout or '')~='' then return nil,'workspace_release_dirty_or_ignored_files' end
    local head=run('git rev-parse HEAD',expected)
    if not head or trimmed(head.stdout)~=expected_head then return nil,'workspace_park_head_moved' end
    if perform_detach then
      local valid,why=verify_binding(memory,id,workspace)
      if not valid then return nil,why end
      if not run('git merge-base --is-ancestor '..assert(quote(expected_head))..' refs/remotes/origin/main',expected) then return nil,'workspace_release_unmerged_commits' end
      local active=json.decode(host.operation('relevant',json.encode({cwd=canonical,limit=1,session=id})))
      if type(active)~='table' or active.ok~=true or type(active.operations)~='table' or active.truncated then return nil,'workspace_release_operations_unavailable' end
      if #active.operations>0 then return nil,'workspace_release_operation_unresolved:'..tostring(active.operations[1].operation_id) end
      workspace.state='parking';memory.set_session_workspace(id,workspace)
      if not run('git switch --detach '..assert(quote(expected_head)),expected) then
        workspace.state,workspace.error='park_unknown','detach outcome requires reconciliation';memory.set_session_workspace(id,workspace)
        resources.uncertain(ctx)
        return nil,'workspace_park_effect_unknown'
      end
    end
    local detached=json.decode(host.exec('git symbolic-ref --quiet HEAD',expected,120))
    if tonumber(detached.code)~=1 then return nil,'workspace_park_not_detached_or_unverifiable' end
    head=run('git rev-parse HEAD',expected)
    if not head or trimmed(head.stdout)~=expected_head then return nil,'workspace_park_head_moved' end
    local merged=run('git merge-base --is-ancestor '..assert(quote(expected_head))..' refs/remotes/origin/main',expected)
    if not merged then return nil,'workspace_release_unmerged_commits' end
    local lookup=json.decode(host.operation('relevant',json.encode({cwd=canonical,limit=1,session=id})))
    if type(lookup)~='table' or lookup.ok~=true or type(lookup.operations)~='table' then return nil,'workspace_release_operations_unavailable' end
    if #lookup.operations>0 then return nil,'workspace_release_operation_unresolved:'..tostring(lookup.operations[1].operation_id) end
    if lookup.truncated then return nil,'workspace_release_operations_incomplete' end
    workspace.start_state.parked_branch=workspace.start_state.parked_branch or workspace.branch
    workspace.start_state.park_reconciliation={evidence=evidence,head=expected_head,at=host.now(),executor=host.runtime_info and host.runtime_info() or {}}
    workspace.state,workspace.branch,workspace.error='parked','',''
    return memory.set_session_workspace(id,workspace)
  end
  local ok,result,why=pcall(body)
  local finished=resources.finish(ctx)
  if not finished.ok then return nil,'workspace_release_claim_failed',finished end
  if not ok then return nil,'workspace_release_exception:'..tostring(result) end
  return result,why
end

-- Operator risk-accepted parking, with original binding retained. No ref deletion.
function M.quarantine_park(memory,id,principal,authorization_sha256)
  if host.getenv('WA_QUARANTINE_EXECUTOR')~='1' or host.getenv('WASM_AGENT_IN_TURN')=='1' then return nil,'quarantine_requires_explicit_external_executor' end
  local session=memory.session(id);if not session or session.user_id~=principal then return nil,'quarantine_session_owner_mismatch' end
  local workspace=memory.session_workspace(id);if not workspace or not workspace.required then return nil,'workspace_not_managed' end
  if workspace.state=='parked' and workspace.start_state.quarantined_retirement then
    local prior=workspace.start_state.quarantined_retirement
    local check=json.decode(host.resource('quarantine_validate',json.encode({kind='workspace',id=id,expected=prior.original,authorization_sha256=authorization_sha256})))
    if check.error or prior.authorization_sha256~=authorization_sha256 then return nil,'quarantine_park_archive_moved' end
    local head=run('git rev-parse HEAD',workspace.worktree);local branch=run('git rev-parse --abbrev-ref HEAD',workspace.worktree)
    if not head or trimmed(head.stdout)~=prior.head or not branch or trimmed(branch.stdout)~='HEAD' then return nil,'quarantine_park_postcondition_moved' end
    return workspace
  end
  if workspace.state~='allocated' then return nil,'quarantine_binding_transition_requires_inspection' end
  local clean=id:gsub('[^%w-]','');local expected_path=paths.data()..'/wa-worktree-'..clean
  if normalized(workspace.worktree)~=normalized(expected_path) then return nil,'quarantine_workspace_path_mismatch' end
  local expected={session_id=id,principal=principal,worktree=workspace.worktree,branch=workspace.branch,
    base_commit=workspace.base_commit,source_path=workspace.source_path,start_state_json=workspace.workspace_start_state,state=workspace.state}
  local proof=json.decode(host.resource('quarantine_validate',json.encode({kind='workspace',id=id,expected=expected,authorization_sha256=authorization_sha256})))
  if proof.error or proof.original_outcome~='unknown' then return nil,proof.error or 'quarantine_archive_invalid' end
  local item=proof.item
  local ctx={user_id=principal,session_id=id..':quarantine-park',run_id=host.uuid()}
  local claimed=resources.claim(ctx,{'session:'..id});if not claimed.ok then return nil,claimed.error end
  local function body()
    local canonical=host.canonical_path(expected_path);local root=host.canonical_path(paths.data())
    if not canonical or not root or normalized(canonical)~=normalized(root..'/wa-worktree-'..clean) then return nil,'quarantine_path_unverified' end
    local common=run('git rev-parse --path-format=absolute --git-common-dir',expected_path)
    if not common or normalized(trimmed(common.stdout))~=normalized(item.git_common_dir) then return nil,'quarantine_git_registry_mismatch' end
    local status=run('git status --porcelain --untracked-files=all --ignored',expected_path)
    if not status or trimmed(status.stdout)~='' then return nil,'workspace_release_dirty_or_ignored_files' end
    local head=run('git rev-parse HEAD',expected_path);local branch=run('git rev-parse --abbrev-ref HEAD',expected_path)
    if not head or trimmed(head.stdout)~=item.head or not branch or trimmed(branch.stdout)~=item.actual_branch then return nil,'quarantine_tip_or_branch_moved' end
    if not run('git merge-base --is-ancestor '..assert(quote(item.head))..' refs/remotes/origin/main',expected_path) then return nil,'workspace_release_unmerged_commits' end
    local lookup=json.decode(host.operation('relevant',json.encode({cwd=canonical,limit=1,session=id})))
    if lookup.ok~=true or type(lookup.operations)~='table' or #lookup.operations>0 or lookup.truncated then return nil,'quarantine_operation_fence_unresolved' end
    -- Preserve all original binding bytes and authorized branch/source differences.
    local latest=memory.session_workspace(id)
    if json.encode(latest.start_state)~=json.encode(workspace.start_state) or latest.branch~=workspace.branch or latest.state~=workspace.state then return nil,'quarantine_binding_moved' end
    workspace.start_state.quarantined_retirement={original=json.decode(json.encode(expected)),authorization_sha256=authorization_sha256,
      archive_manifest=proof.archive_manifest,archive_sha256=proof.archive_sha256,head=item.head,actual_branch=item.actual_branch,
      git_common_dir=item.git_common_dir,risk_accepted=true,original_outcome='unknown',never_replay=true,at=host.now()}
    workspace.state='parking';memory.set_session_workspace(id,workspace)
    if item.actual_branch~='HEAD' and not run('git switch --detach '..assert(quote(item.head)),expected_path) then
      workspace.state,workspace.error='park_unknown','quarantined detach requires inspection';memory.set_session_workspace(id,workspace);resources.uncertain(ctx);return nil,'quarantine_detach_unknown'
    end
    local detached=json.decode(host.exec('git symbolic-ref --quiet HEAD',expected_path,120))
    if tonumber(detached.code)~=1 then return nil,'quarantine_detached_postcondition_failed' end
    workspace.start_state.parked_branch=workspace.branch
    workspace.start_state.park_reconciliation={head=item.head,evidence='operator risk-accepted quarantined retirement; original outcomes unknown',at=host.now()}
    workspace.state,workspace.branch,workspace.error='parked','',''
    return memory.set_session_workspace(id,workspace)
  end
  local ok,result,why=pcall(body);local finished=resources.finish(ctx)
  if not finished.ok then return nil,finished.error end
  if not ok then return nil,tostring(result) end
  return result,why
end
return M
