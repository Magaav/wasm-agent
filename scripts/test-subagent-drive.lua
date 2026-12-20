-- CHILDREN ARE EASY TO DRIVE (docs/missions/factory-boring.md section F, and the three subagent bugs measured 14/12).
-- Model-free: the real control facade (lua/core/subagents.lua) over a mocked native runtime, with real session rows.
--
--   a. `reconcile` on a native child is handled by the router: it re-reads the child (runtime + session row) and never
--      answers unknown_subagent_action, the refusal it gave while the tool listed the action.
--  33. a replacement child is bound to its predecessor's worktree: `continue_from` (child or session id) or `worktree`
--      finds a SETTLED direct child, refuses a running one or a tree a live sibling holds, and the new session's
--      binding is the predecessor's tree (so its writes are not workspace_path_outside_binding).
--  36. (15/12) the subagent schema names `worktree` and what it may be, and the two refusals a child bound to the wrong
--      tree gets (workspace_path_outside_binding, workspace_managed) name `subagent start worktree=<path>` as the fix.
--  37. (15/12) `worktree=<path>` adopts a tree that is NOT the direct predecessor's when every session bound to it is
--      settled; a live holder is refused naming it, and a tree no session of the caller was bound to is refused
--      naming the rule.
--  38. (15/12) the explore profile names `graph` in its instructions exactly when `graph` is in its allowed_tools.
--   b. a cancelled or settled child never holds a slot: settled in the runtime, settled on its session row (even when
--      this runtime's map still reads it unsettled - a cancel that never took effect there), lost, or completed.
--   c. `list` answers this session's slots in the same call: each child's state and title, and used/limit/running.
--  35. the orchestration-worker brief says what a child may do - commit locally, hand off, no push, no build lock, how
--      to run one check - and it is the ONE brief: the child's system prompt carries no second, contradicting paragraph.
local original_dofile = dofile
local json = original_dofile('lua/vendor/json.lua')
local memory = original_dofile('lua/core/memory.lua')
memory.setup()
local checks = 0
local function check(ok, label) assert(ok, label); checks = checks + 1 end
local owner = 'drive-owner'
local parent = memory.start_session('', 'parent', { user_id = owner })
local ctx = { user_id = owner, role = 'master', session_id = parent, run_id = 'drive-run' }
local receipts = {}
local native = {}
host.subagent = function(action, raw)
  local args = json.decode(raw)
  native[#native + 1] = action
  if action == 'status' or action == 'result' then
    local found = receipts[args.id]
    return json.encode(found or { error = 'unknown_subagent' })
  end
  if action == 'list' then
    local items = {}
    for _, value in pairs(receipts) do items[#items + 1] = value end
    return json.encode({ subagents = items, count = #items })
  end
  if action == 'lookup_session' then return json.encode({ found = false }) end
  return json.encode({ error = 'unknown_subagent_action' })
end
-- 38 switches the graph feature per check; nil leaves lua/core/features.lua as it is.
local features_stub = nil
dofile = function(name)
  if name == 'lua/core/orchestrator.lua' then return { control = function() return false end, enabled = function() return false end } end
  if name == 'lua/core/completions.lua' then return { watch = function() end, status = function() return {} end } end
  if name == 'lua/core/features.lua' and features_stub ~= nil then
    return { on = function(feature) return feature == 'graph' and features_stub end }
  end
  return original_dofile(name)
end
local api = original_dofile('lua/core/subagents.lua')

-- a. reconcile ------------------------------------------------------------------------------------------------
receipts['native-a'] = { subagent_id = 'native-a', session_id = 'sess-native-a', profile = 'explore',
  parent_session_id = parent, state = 'completed', settled = true }
local reconciled = api.control({ action = 'reconcile', id = 'native-a' }, ctx)
check(reconciled.error == nil and reconciled.subagent_id == 'native-a' and reconciled.state == 'completed', 'a: reconcile re-reads a native child')
check(type(reconciled.reconciled) == 'string', 'a: and says what reconciling a native child did')
check(native[#native] == 'status', 'a: by reading it, never by forwarding the action to the runtime')
check(api.control({ action = 'reconcile' }, ctx).error == 'subagent_id_required', 'a: reconcile without an id is refused by name')
local unknown = api.control({ action = 'reconcile', id = 'nobody' }, ctx)
check(unknown.error ~= 'unknown_subagent_action', 'a: an unknown id is never unknown_subagent_action')

-- 33. continue_from ---------------------------------------------------------------------------------------------
local function sh(cmd)
  local ok, v = pcall(json.decode, host.exec(cmd, '', 60))
  return ok and type(v) == 'table' and v or { code = -1, stdout = '' }
end
local function x(s, p) return json.decode(host.sql_exec(s, json.encode(p or {}))) end
local tmp = (sh('mktemp -d').stdout or ''):gsub('%s+$', '')
check(tmp ~= '', '33: a scratch directory')
local tree = tmp .. '/tree'
check(sh('cd ' .. tmp .. ' && git init -q src && cd src && git -c user.email=t@t -c user.name=t commit -q --allow-empty -m base'
  .. ' && git worktree add -q -b change/pred ' .. tree).code == 0, '33: a predecessor worktree on its own branch')
local now = host.now()
local function child(id, state, worktree, extra)
  local sid = 'sess-' .. id
  x("INSERT INTO sessions(id,route_id,objective,parent_session_id,started_at,user_id,kind,child_id,profile,state,lease_until) "
    .. "VALUES(?,'subagent','subagent',?,?,?,'child',?,'orchestration-worker',?,?)", { sid, parent, now, owner, id, state, now + 600 })
  if worktree then
    memory.set_session_workspace(sid, { worktree = worktree, branch = 'change/pred', required = true, state = 'allocated',
      base_commit = '', source_path = tmp .. '/src', start_state = {} })
  end
  for k, v in pairs(extra or {}) do x('UPDATE sessions SET ' .. k .. '=? WHERE id=?', { v, sid }) end
  return sid
end
local pred = child('pred', 'completed', tree, { settled_at = now })
child('busy', 'running', tmp .. '/elsewhere')
local found = api.predecessor_of({ continue_from = 'pred' }, ctx)
check(type(found) == 'table' and found.id == pred, '33: continue_from finds the settled predecessor by child id')
check((api.predecessor_of({ continue_from = pred }, ctx) or {}).id == pred, '33: and by its child session id')
check((api.predecessor_of({ worktree = tree }, ctx) or {}).id == pred, '33: and by the worktree it was bound to')
local _, conflict = api.predecessor_of({ continue_from = 'pred', worktree = tmp .. '/wrong' }, ctx)
check(conflict and conflict.error == 'continue_from_worktree_mismatch' and conflict.not_started,
  'a named predecessor cannot silently override a different requested tree')
local _, missing = api.predecessor_of({ continue_from = 'nobody', worktree = tree }, ctx)
check(missing and missing.error == 'continue_from_unknown', 'a matching tree cannot override an unknown child')
check((api.predecessor_of({ continue_from = pred, worktree = tree .. '/' }, ctx) or {}).id == pred,
  'matching selectors still work with a trailing slash')
local _, unknown_pred = api.predecessor_of({ continue_from = 'nobody' }, ctx)
check(unknown_pred and unknown_pred.error == 'continue_from_unknown' and unknown_pred.not_started, '33: an unknown predecessor is refused by name')
local _, running = api.predecessor_of({ continue_from = 'busy' }, ctx)
check(running and running.error == 'continue_from_running', '33: a running predecessor is refused - two children never write one tree')
local foreign_ctx = { user_id = owner, role = 'master', session_id = memory.start_session('', 'other', { user_id = owner }) }
local _, foreign = api.predecessor_of({ continue_from = 'pred' }, foreign_ctx)
check(foreign and foreign.error == 'continue_from_unknown', '33: another session cannot continue this session\'s child')
child('sibling', 'running', tree)
local _, in_use = api.predecessor_of({ continue_from = 'pred' }, ctx)
check(in_use and in_use.error == 'continue_from_worktree_in_use', '33: a tree a live sibling holds is refused')
x("UPDATE sessions SET state='cancelled' WHERE child_id='sibling'")
local successor = memory.start_session('', 'subagent', { user_id = owner, parent_session_id = parent })
local bound, why = original_dofile('lua/core/workspaces.lua').inherit(memory, successor, pred)
check(bound and bound.worktree == tree and bound.state == 'allocated', '33: the successor is bound to the predecessor\'s tree (' .. tostring(why) .. ')')
check(bound.start_state.continued_from == pred and bound.branch == 'change/pred', '33: on its branch, and the binding says where it came from')
check(memory.session_workspace(successor).worktree == tree, '33: durably, on the successor\'s own session row')
local tools_mod = original_dofile('lua/core/tools.lua')
local wrote = tools_mod.dispatch(memory, 'write', { path = tree .. '/continued.txt', content = 'x' }, 'master',
  { session_id = successor, user_id = owner, role = 'master' })
check(type(wrote) == 'table' and wrote.error ~= 'workspace_path_outside_binding', '33: the successor writes in the tree (' .. tostring(wrote and wrote.error) .. ')')
check((sh('cat ' .. tree .. '/continued.txt').stdout or '') == 'x', '33: and the write landed there')
sh('mkdir -p ' .. tmp .. '/elsewhere')
local outside = tools_mod.dispatch(memory, 'write', { path = tree .. '/refused.txt', content = 'x' }, 'master',
  { session_id = 'sess-busy', user_id = owner, role = 'master' })
check(type(outside) == 'table' and outside.error == 'workspace_path_outside_binding', '33: the same write from a child bound elsewhere is refused (the guard is live here)')
local empty = memory.start_session('', 'subagent', { user_id = owner, parent_session_id = parent })
local none, none_why = original_dofile('lua/core/workspaces.lua').inherit(memory, empty, foreign_ctx.session_id)
check(none == nil and tostring(none_why):match('^continue_from_no_worktree'), '33: a predecessor with no tree is refused by name')

-- 36 / 37 / 38 (15/12): soft rows, so a base tree lists every one it fails instead of stopping at the first.
local soft = {}
local function row(ok, label) checks = checks + 1; if not ok then soft[#soft + 1] = label end end
local subagent_schema
for _, item in ipairs(tools_mod.shared or {}) do
  local fn = item['function'] or item
  if fn.name == 'subagent' then subagent_schema = fn end
end
local props = subagent_schema and ((subagent_schema.parameters or {}).properties) or {}
row((props.base_commit or {}).type == 'string', 'start declares the exact checkout pin')
local wt_desc = tostring((props.worktree or {}).description or '')
row(wt_desc:find('existing worktree', 1, true) and wt_desc:find('settled', 1, true) and wt_desc:find('live session', 1, true),
  '36: the worktree argument says what it binds and which trees it accepts (' .. wt_desc .. ')')
local refusal_mod = original_dofile('lua/core/refusal.lua')
for _, code in ipairs({ 'workspace_path_outside_binding', 'workspace_managed' }) do
  local built = refusal_mod.build(code, {}, { tool = 'write' })
  row(tostring(built.fix):find('subagent start worktree=<path>', 1, true), '36: ' .. code .. ' names the parent fix (' .. tostring(built.fix) .. ')')
end
local tree2 = tmp .. '/tree2'
check(sh('cd ' .. tmp .. '/src && git worktree add -q -b change/other ' .. tree2).code == 0, '37: a second worktree')
local other_sid = 'sess-other-child'
x("INSERT INTO sessions(id,route_id,objective,parent_session_id,started_at,user_id,kind,child_id,profile,state,lease_until,settled_at) "
  .. "VALUES(?,'subagent','subagent',?,?,?,'child','other-child','orchestration-worker','completed',?,?)",
  { other_sid, foreign_ctx.session_id, now, owner, now + 600, now })
local function bind(sid) memory.set_session_workspace(sid, { worktree = tree2, branch = 'change/other', required = true,
  state = 'allocated', base_commit = '', source_path = tmp .. '/src', start_state = {} }) end
bind(other_sid)
local adopted, adopt_why = api.predecessor_of({ worktree = tree2 }, ctx)
row(adopted and adopted.id == other_sid, '37: a settled tree that is not this session\'s child\'s is adopted (' .. tostring(adopt_why and adopt_why.error) .. ')')
row((api.predecessor_of({ worktree = tree2 .. '/' }, ctx) or {}).id == other_sid, '37: a trailing slash names the same tree')
local holder = memory.start_session('', 'holder', { user_id = owner })
bind(holder)
local _, held = api.predecessor_of({ worktree = tree2 }, ctx)
row(held and held.error == 'continue_from_worktree_in_use' and tostring(held.detail):find(holder, 1, true),
  '37: a live session bound to the tree is refused by name (' .. tostring(held and held.detail) .. ')')
memory.finish_session(holder)
local after = api.predecessor_of({ worktree = tree2 }, ctx)
row(after and after.worktree == tree2, '37: once that session ended, the tree is adopted')
local _, nobody = api.predecessor_of({ worktree = tmp .. '/nowhere' }, ctx)
row(nobody and nobody.error == 'continue_from_unknown' and tostring(nobody.detail):find('no session', 1, true),
  '37: a tree no session was bound to is refused naming the rule (' .. tostring(nobody and nobody.detail) .. ')')
if adopted then
  local succ2 = memory.start_session('', 'subagent', { user_id = owner, parent_session_id = parent })
  local b2 = original_dofile('lua/core/workspaces.lua').inherit(memory, succ2, adopted.id)
  row(b2 and b2.worktree == tree2 and b2.branch == 'change/other', '37: the new child is bound to the adopted tree')
end
for _, on in ipairs({ false, true }) do
  features_stub = on
  local ex = api.profiles().explore
  local holds = false
  for _, name in ipairs(ex.allowed_tools or {}) do if name == 'graph' then holds = true end end
  local _, mentions = tostring(ex.instructions):gsub('`graph`', '')
  row(holds == on and mentions == (on and 1 or 0), '38: graph ' .. tostring(on) .. ': allowed holds graph ' .. tostring(holds)
    .. ', instructions name it ' .. mentions .. ' time(s)')
  row((tostring(ex.description):find('graph', 1, true) ~= nil) == on, '38: graph ' .. tostring(on) .. ': the description agrees')
end
features_stub = nil
check(#soft == 0, 'failed rows: ' .. table.concat(soft, ' | '))
sh('rm -rf ' .. tmp)

-- b + c. slots ---------------------------------------------------------------------------------------------------
local parent_b = memory.start_session('', 'parent-b', { user_id = owner })
local ctx_b = { user_id = owner, role = 'master', session_id = parent_b, run_id = 'drive-run-b' }
local function row_b(id, state)
  x("INSERT INTO sessions(id,route_id,objective,parent_session_id,started_at,user_id,kind,child_id,profile,state,lease_until,title) "
    .. "VALUES(?,'subagent','subagent',?,?,?,'child',?,'explore',?,?,?)", { 'sess-' .. id, parent_b, now, owner, id, state, now + 600, 'slice ' .. id })
end
local function runtime_b(id, state, settled)
  receipts[id] = { subagent_id = id, session_id = 'sess-' .. id, profile = 'explore', parent_session_id = parent_b,
    state = state, settled = settled, title = 'slice ' .. id, created_at = now }
end
runtime_b('b-cancelled', 'cancelled', true); row_b('b-cancelled', 'cancelled')
runtime_b('b-stale', 'running', false); row_b('b-stale', 'cancelled')
row_b('b-lost', 'lost'); row_b('b-done', 'completed'); row_b('b-paused-cancelled', 'cancelled')
runtime_b('b-live', 'running', false); row_b('b-live', 'running')
local listed = api.control({ action = 'list' }, ctx_b)
check(type(listed.slots) == 'table', 'c: list carries the session\'s slots')
check(listed.slots.used == 1 and #listed.slots.running == 1 and listed.slots.running[1] == 'b-live',
  'b: only the running child holds a slot (used ' .. tostring(listed.slots.used) .. ': ' .. table.concat(listed.slots.running or {}, ',') .. ')')
check(listed.slots.limit == nil or (listed.slots.free == math.max(0, listed.slots.limit - 1)), 'c: used/limit/free agree')
local by_id = {}
for _, item in ipairs(listed.subagents or {}) do by_id[item.subagent_id] = item end
check(by_id['b-live'] and by_id['b-live'].state == 'running' and by_id['b-live'].title == 'slice b-live', 'c: each child with its state and slice title')
check(by_id['b-lost'] and by_id['b-lost'].state == 'lost', 'c: children only the session rows know are listed too')
local guard = api.slot_guard(ctx_b)
check(guard == nil or listed.slots.limit == 1, 'b: the guard admits the next start while a slot is free')

-- 35. the worker brief -------------------------------------------------------------------------------------------
local worker = api.profiles()['orchestration-worker']
local brief = tostring(worker and worker.instructions or '')
for _, phrase in ipairs({ 'Commit locally', 'hand off', 'do not push', 'No build lock', 'WA_SCRIPT=scripts/test-',
    'WA_FAST_ROWS=', 'cargo test --manifest-path rust/Cargo.toml -p' }) do
  check(brief:find(phrase, 1, true), '35: the brief says: ' .. phrase)
end
for _, stale in ipairs({ 'verify remote', 'push, read back', 'then use integrate to land' }) do
  check(not brief:find(stale, 1, true), '35: the brief no longer says: ' .. stale)
end
local agent = original_dofile('lua/core/agent.lua')
local prompt_ok, prompt = pcall(agent.subagent_system_prompt, { role = 'master', subagent = { id = 'orchestration-worker',
  instructions = brief, limits = {} } }, {})
check(prompt_ok and type(prompt) == 'string', '35: the worker system prompt renders (' .. tostring(prompt_ok or prompt) .. ')')
local _, count = prompt:gsub('Commit locally', '')
check(count == 1 and not prompt:find('land it with integrate', 1, true), '35: one brief in the child prompt, no second paragraph')

dofile = original_dofile
print(string.format('subagent drive ok (%d checks, 0 skipped)', checks))
