-- SESSION-CONTROL B: a top-level session reads, messages and steers ANY child; \`adopt\` moves ownership (Victor 16/12:
-- "a top-level session should have complete control of any subagent from other sessions ... it can get other sessions'
-- subagent and own it as its new parent so their reports move to it, and a note is left in the old session").
--
-- What this row proves, in the order the brief lists it:
--   (1) B reads and messages A's RUNNING child: the message is queued as a steer for its next boundary, A gets ONE note,
--       no turn and no completion is started in A;
--   (2) B's own child is refused on A's child (a subagent keeps its descendants-only scope);
--   (3) B cancelling A's child is refused, and the refusal names adopt; A still cancels its own;
--   (4) a free-access reader never claims the parent's delivery;
--   (5) B adopts: the row, the spec and the runtime name B, the grandchild moved with it, A has the [Adopted] note and B
--       its own, the completion that was watching for A is delivered to B only;
--   (6) A's open await on a child that is adopted answers state=adopted (by B), also when another process adopted it;
--   (7) racing adopters: exactly one wins, the other is told the owner; adopting your own child is a no-op;
--   (8) a top-level session id through action=session answers kind=session;
--   (9) \`wa subagent adopt\` is the same owner function.
--
-- The native runtime is FAKED (host.subagent) with the scope rule rust/wa-capabilities/src/subagents.rs \`reach\` has:
-- \`scope:"node"\` reaches every child of the user, anything else only the caller's own tree. The Rust half is proved by
-- that crate's own tests (a_top_level_session_reaches_any_child..., adoption_moves_the_subtree...). The session rows,
-- the steering inbox and the completion outbox are the real ones. session_inbox.note (A1, branch change/session-note)
-- is replaced by a recorder, so the row proves who is noted with what, with or without A1 on the tree.
-- FAILS ON THE BASE: there is no \`scope\` in any call, so step (1) reads forbidden_subagent, and there is no \`adopt\`.
local original_dofile = dofile
local json = original_dofile('lua/vendor/json.lua')
local memory = original_dofile('lua/core/memory.lua'); memory.setup()
local checks = 0
local function check(ok, label) if not ok then error('FAIL: ' .. label, 2) end checks = checks + 1 end
local function show(value) return json.encode(value == nil and 'nil' or value):sub(1, 500) end
local function sql(statement, params) return json.decode(host.sql_query(statement, json.encode(params or {}))) end

local owner = 'master'
local A = memory.start_session('', 'chat', { user_id = owner, title = 'session A' })
local B = memory.start_session('', 'chat', { user_id = owner, title = 'session B' })
local B2 = memory.start_session('', 'chat', { user_id = owner, title = 'session B2' })
local ctxA = { user_id = owner, role = 'master', session_id = A, run_id = 'run-a' }
local ctxB = { user_id = owner, role = 'master', session_id = B, run_id = 'run-b' }
local ctxB2 = { user_id = owner, role = 'master', session_id = B2, run_id = 'run-b2' }

-- A child's session row, as the runtime writes it (session_row.rs): kind=child, its child id, its state, a live lease.
local function child_row(id, parent, state, profile)
  local sid = memory.start_session('', 'subagent', { user_id = owner, parent_session_id = parent, title = id })
  host.sql_exec("UPDATE sessions SET kind='child', child_id=?, state=?, profile=?, lease_until=?, host_pid=0, host_boot='' WHERE id=?",
    json.encode({ id, state or 'running', profile or 'explore', (tonumber(host.now()) or 0) + 3600, sid }))
  return sid
end

-- THE FAKE RUNTIME: the task map, the reach rule and a record root (a turn another process holds is found by its record).
local RECORDS = '/tmp/wa-subagent-control-' .. host.uuid()
local tasks, calls, continues = {}, {}, 0
local function task(id, parent, state, profile, in_runtime)
  local sid = child_row(id, parent, state, profile)
  if in_runtime ~= false then
    tasks[id] = { subagent_id = id, task_id = id, session_id = sid, parent_session_id = parent, owner_user = owner,
      profile = profile or 'explore', state = state or 'running', settled = (state == 'completed') }
  end
  return sid
end
local function in_tree(t, who, session)
  if t.owner_user ~= who then return false end
  if session == '' then return true end
  local cursor = t.parent_session_id
  for _ = 1, 16 do
    if cursor == nil or cursor == '' then return false end
    if cursor == session then return true end
    local up
    for _, other in pairs(tasks) do if other.session_id == cursor then up = other end end
    if not up then return false end
    cursor = up.parent_session_id
  end
  return false
end
local function reach(args) if args.scope == 'node' then return '' end return tostring(args.session or '') end
local function copy(t) local out = {} for k, v in pairs(t) do out[k] = v end return out end
host.subagent = function(action, raw)
  local args = json.decode(raw or '{}') or {}
  calls[#calls + 1] = { action = action, args = args }
  if action == 'capacity' then return json.encode({ pid = 0, boot = '', root = RECORDS }) end
  if action == 'alive' then return json.encode({ pid = args.pid, alive = true }) end
  if action == 'lookup_session' then return json.encode({ found = false }) end
  if action == 'list' then
    local out = {}
    for _, t in pairs(tasks) do if in_tree(t, args.owner_user, reach(args)) then out[#out + 1] = copy(t) end end
    return json.encode({ subagents = out, count = #out })
  end
  local t = tasks[tostring(args.id or '')]
  if action == 'reparent' then
    if not t then return json.encode({ error = 'unknown_subagent' }) end
    local moved = {}
    for id, other in pairs(tasks) do
      if other.session_id == t.session_id then other.parent_session_id = args.parent_session_id; moved[#moved + 1] = id end
    end
    return json.encode({ reparented = moved, record_errors = {} })
  end
  if not t then return json.encode({ error = 'unknown_subagent' }) end
  if not in_tree(t, args.owner_user, reach(args)) then return json.encode({ error = 'forbidden_subagent' }) end
  if action == 'cancel' then t.cancel_requested = args.session; return json.encode(copy(t)) end
  if action == 'continue' then
    -- A continuation is a task of the SAME session, chained after the last one (subagents.rs continue_session).
    continues = continues + 1
    local next = { subagent_id = 'cont-' .. continues, task_id = 'cont-' .. continues, session_id = t.session_id,
      parent_session_id = t.parent_session_id, owner_user = owner, profile = t.profile, state = 'accepted', settled = false }
    tasks[next.subagent_id] = next
    return json.encode(copy(next))
  end
  return json.encode(copy(t))
end
local function called(action, field, value)
  local n = 0
  for _, c in ipairs(calls) do if c.action == action and (field == nil or c.args[field] == value) then n = n + 1 end end
  return n
end

-- THE NOTE RECORDER (A1's session_inbox.note) and the fakes the facade does not need here.
local notes = {}
dofile = function(name)
  if name == 'lua/core/orchestrator.lua' then return { control = function() return false end, enabled = function() return false end } end
  local module = original_dofile(name)
  if name == 'lua/core/session_inbox.lua' and type(module) == 'table' then
    module.note = function(session_id, text, opts)
      notes[#notes + 1] = { session = session_id, text = text, by = opts and opts.by, label = opts and opts.label }
      return { ok = true, id = #notes }
    end
  end
  return module
end
local api = original_dofile('lua/core/subagents.lua')
local function notes_for(session, label)
  local out = {}
  for _, n in ipairs(notes) do if n.session == session and (label == nil or n.label == label) then out[#out + 1] = n end end
  return out
end
check(dofile('lua/core/nodes.lua').is_master(), 'precondition: the scratch node is a master node')

-- ============================================================ (1) B READS AND MESSAGES A'S RUNNING CHILD
local C_SID = task('child-c', A, 'running', 'explore')
local G_SID = task('child-g', C_SID, 'running', 'explore')       -- A's grandchild, C's own child
original_dofile('lua/core/child_state.lua').set_spec(C_SID, { parent_session_id = A, prompt = 'the task' })
original_dofile('lua/core/steering.lua').begin(owner, C_SID, 'c-run')
local status = api.control({ action = 'status', id = 'child-c' }, ctxB)
check(status.subagent_id == 'child-c' and status.parent_session_id == A, 'B reads A\'s child: ' .. show(status))
check(called('status', 'scope', 'node') >= 1, 'the runtime was asked with node scope')
local page = api.control({ action = 'session', id = 'child-c', limit = 2 }, ctxB)
check(type(page) == 'table' and page.error == nil and page.session_id == C_SID, 'B reads its doings: ' .. show(page))
local listed = api.control({ action = 'list' }, ctxB)
local in_list = {}
for _, item in ipairs(listed.subagents or {}) do in_list[item.subagent_id] = item.parent_session_id end
check(in_list['child-c'] == A and in_list['child-g'] == C_SID, 'B\'s list shows every session\'s children, parent named: ' .. show(in_list))
local before_completions = #sql('SELECT * FROM child_completions WHERE parent_session=?', { A })
local enqueued = 0
host.enqueue_completion = function() enqueued = enqueued + 1; return json.encode({ accepted = true, run_id = 'x' }) end
local sent = api.control({ action = 'message', id = 'child-c', text = 'also cover the cancel path', idempotency_key = 'b-msg-1' }, ctxB)
check(sent.error == nil and sent.state == 'queued' and sent.queued_as == 'steer', 'a message to a running child is queued as a steer: ' .. show(sent))
check(continues == 0, 'and no next turn was queued behind a run B does not own')
local steered = sql('SELECT * FROM steering_inbox WHERE session_id=? AND request_key=?', { C_SID, 'b-msg-1' })[1]
check(steered and steered.attribution == B and steered.state == 'queued', 'the steering row is durable and names B: ' .. show(steered))
check(#notes_for(A, 'Child') == 1 and notes_for(A, 'Child')[1].text == 'session ' .. B .. ' messaged your child child-c'
  and notes_for(A, 'Child')[1].by == B, 'A got ONE note: ' .. show(notes))
local again = api.control({ action = 'message', id = 'child-c', text = 'also cover the cancel path', idempotency_key = 'b-msg-1' }, ctxB)
check(again.deduplicated == true and #notes_for(A, 'Child') == 1, 'the same key twice is one steer and one note: ' .. show(again))
local steer = api.control({ action = 'steer', id = 'child-c', text = 'and the race', idempotency_key = 'b-steer-1' }, ctxB)
check(steer.error == nil and steer.state == 'queued', 'B steers without the steer grant: ' .. show(steer))
check(#notes_for(A, 'Child') == 2 and notes_for(A, 'Child')[2].text:find('steered your child child-c', 1, true),
  'and A is told: ' .. show(notes))
check(#sql('SELECT * FROM child_completions WHERE parent_session=?', { A }) == before_completions and enqueued == 0,
  'no turn and no completion were started in A')
-- A's own message to its own running explore child keeps today's continuation (and leaves itself no note).
local own = api.control({ action = 'message', id = 'child-c', text = 'next', idempotency_key = 'a-msg-1' }, ctxA)
check(own.subagent_id == 'cont-1' and #notes_for(A, 'Child') == 2, 'the parent still queues a next turn: ' .. show(own))

-- ============================================================ (2) B'S CHILD IS REFUSED ON A'S CHILD
local BC_SID = task('child-bc', B, 'running', 'explore')
local before = #calls
for _, may_spawn in ipairs({ false, true }) do
  local child_ctx = { user_id = owner, role = 'master', session_id = BC_SID, subagent = { depth = 1, may_spawn = may_spawn } }
  for _, action in ipairs({ 'status', 'message', 'steer', 'adopt', 'list' }) do
    local refused = api.control({ action = action, id = 'child-c', text = 'x', idempotency_key = 'k' }, child_ctx)
    check(refused.error == 'subagent_recursion_forbidden', 'a subagent keeps its scope (' .. action .. '): ' .. show(refused))
  end
end
check(#calls == before, 'and the runtime was never asked on its behalf')

-- ============================================================ (3) CANCEL STAYS WITH THE PARENT
local cancel = api.control({ action = 'cancel', id = 'child-c' }, ctxB)
check(cancel.error == 'cancel_requires_adopt' and cancel.note:find('adopt', 1, true) and tasks['child-c'].cancel_requested == nil,
  'B cancelling A\'s child is refused and names adopt: ' .. show(cancel))
local E_SID = task('child-e', A, 'running', 'explore')
local cancelled = api.control({ action = 'cancel', id = 'child-e' }, ctxA)
check(cancelled.error == nil and tasks['child-e'].cancel_requested == A, 'A still cancels its own child: ' .. show(cancelled))

-- ============================================================ (4) A FREE-ACCESS READER NEVER CLAIMS THE DELIVERY
local F_SID = task('child-f', A, 'completed', 'explore')
host.sql_exec("UPDATE sessions SET result=?, settled_at=? WHERE id=?", json.encode({ json.encode({ reply = 'done' }), host.now(), F_SID }))
local read = api.control({ action = 'result', id = 'child-f' }, ctxB)
check(read.subagent_id == 'child-f', 'B reads the result: ' .. show(read))
check(sql('SELECT delivered_at FROM sessions WHERE id=?', { F_SID })[1].delivered_at == nil, 'and the delivery is still A\'s')
api.control({ action = 'result', id = 'child-f' }, ctxA)
check(sql('SELECT delivered_via FROM sessions WHERE id=?', { F_SID })[1].delivered_via == 'result', 'the parent claims it')

-- ============================================================ (5) B ADOPTS A'S CHILD
dofile('lua/core/completions.lua').watch('child-c', ctxA)
check(sql("SELECT parent_session FROM child_completions WHERE target_id='child-c'")[1].parent_session == A, 'A watches its child')
check(api.control({ action = 'adopt', id = 'child-c' }, ctxB).error == 'idempotency_key_required', 'adopt is keyed')
check(api.control({ action = 'adopt', id = 'child-c', idempotency_key = 'k' }, { user_id = owner, role = 'master', session_id = '' }).error
  == 'adopt_requires_top_level_session', 'only a top-level session adopts')
local adopted = api.control({ action = 'adopt', id = 'child-c', reason = 'taking over the review', idempotency_key = 'adopt-c' }, ctxB)
check(adopted.adopted == true and adopted.from == A and adopted.parent_session_id == B, 'B adopts: ' .. show(adopted))
local crow = original_dofile('lua/core/child_state.lua').row_by_session(C_SID)
check(crow.parent_session_id == B, 'the session row names B')
check(json.decode(crow.child_spec).parent_session_id == B, 'and the durable spec the turn runs from')
check(tasks['child-c'].parent_session_id == B and called('reparent', 'parent_session_id', B) == 1, 'and the runtime')
local cs = original_dofile('lua/core/child_state.lua')
local grow = cs.row('child-g')
check(cs.in_tree(grow, owner, B) and not cs.in_tree(grow, owner, A), 'the grandchild moved with it')
check(cs.in_tree(crow, owner, B) and not cs.in_tree(crow, owner, A), 'and the child left A\'s tree')
check(#notes_for(A, 'Adopted') == 1 and notes_for(A, 'Adopted')[1].text == 'child child-c by ' .. B .. ': taking over the review',
  'A has the [Adopted] note: ' .. show(notes_for(A, 'Adopted')))
check(#notes_for(B, 'Adopted') == 1 and notes_for(B, 'Adopted')[1].text == 'child child-c from ' .. A, 'B has its own: ' .. show(notes))
check(sql("SELECT parent_session FROM child_completions WHERE target_id='child-c'")[1].parent_session == B
  and sql("SELECT parent_session FROM child_completions WHERE target_id='cont-1'")[1].parent_session == B
  and adopted.completions_repointed == 2, 'the watches of the child and of its queued next turn now name B: ' .. show(adopted))
local repeat_adopt = api.control({ action = 'adopt', id = 'child-c', reason = 'again', idempotency_key = 'adopt-c' }, ctxB)
check(repeat_adopt.deduplicated == true and #notes_for(A, 'Adopted') == 1, 'the same key answers the first receipt: ' .. show(repeat_adopt))
check(api.control({ action = 'adopt', id = 'child-e', idempotency_key = 'adopt-c' }, ctxB).error == 'idempotency_conflict',
  'and a different child under it is refused')
local now_cancel = api.control({ action = 'cancel', id = 'child-c' }, ctxB)
check(now_cancel.error == nil and tasks['child-c'].cancel_requested == B, 'the new parent may cancel it: ' .. show(now_cancel))
check(api.control({ action = 'cancel', id = 'child-c' }, ctxA).error == 'cancel_requires_adopt', 'the old one may not')
-- THE REPORT REACHES B ONLY: the child settles and the real outbox delivers it.
cs.settle(C_SID, 'completed', { reply = 'reviewed' })
tasks['child-c'].state, tasks['child-c'].settled = 'completed', true
local woken = {}
host.enqueue_completion = function(raw)
  local wake = json.decode(raw); woken[#woken + 1] = wake.session_id
  return json.encode({ accepted = true, run_id = 'wake-' .. #woken })
end
local loading = dofile
dofile = function(name)
  if name == 'lua/core/users.lua' then return { find = function() return { role = 'master' } end, is_master = function(r) return r == 'master' end } end
  if name == 'lua/core/nodes.lua' then return { is_master = function() return true end } end
  return loading(name)
end
local outbox = original_dofile('lua/core/completions.lua')
dofile = loading
local outbox_api = { control = function(args) return { subagent_id = args.id, state = 'completed', settled = true,
  session_id = C_SID, profile = 'explore', result = { reply = 'reviewed' } } end }
outbox.tick(outbox_api); outbox.tick(outbox_api)
check(#woken == 2 and woken[1] == B and woken[2] == B, 'every report reached B, none reached A: ' .. show(woken))

-- ============================================================ (6) A'S OPEN AWAIT ANSWERS adopted
local D_SID = task('child-d', A, 'running', 'explore', false)  -- executed by another process: the row only
-- ... with a next turn that process queued, watched for A: only its durable record names its session.
host.write_file(RECORDS .. '/cont-d/record.json', json.encode({ id = 'cont-d', session_id = D_SID, parent_session_id = A }))
dofile('lua/core/completions.lua').watch('cont-d', ctxA)
local slept = 0
local real_sleep = host.sleep
host.sleep = function()
  slept = slept + 1
  if slept == 1 then
    local taken = api.control({ action = 'adopt', id = 'child-d', reason = 'mid-wait', idempotency_key = 'adopt-d' }, ctxB)
    check(taken.adopted == true and taken.runtime ~= nil, 'B adopts a child another process executes: ' .. show(taken))
    check(taken.completions_repointed == 1 and sql("SELECT parent_session FROM child_completions WHERE target_id='cont-d'")[1].parent_session == B,
      'and the turn that process queued now reports to B: ' .. show(taken))
  end
end
local waited = api.control({ action = 'await', id = 'child-d', wait_ms = 20000 }, ctxA)
host.sleep = real_sleep
check(waited.state == 'adopted' and waited.by == B and slept == 1, 'A\'s open await answers adopted, at once: ' .. show(waited))
check(sql('SELECT delivered_at FROM sessions WHERE id=?', { D_SID })[1].delivered_at == nil, 'and nothing was claimed or replayed')
-- AN ADOPTION ANOTHER PROCESS MADE (`wa subagent adopt` in the CLI while `wa serve` runs the child): this runtime still
-- names A. The row is the owner of the answer, so the wait answers adopted and the runtime follows the row.
local X_SID = task('child-x', A, 'running', 'explore')
check(cs.reparent(X_SID, A, B), 'the other process moved the row')
local stale = api.control({ action = 'await', id = 'child-x', wait_ms = 10 }, ctxA)
check(stale.state == 'adopted' and stale.by == B and stale.result == nil, 'a stale runtime still answers adopted: ' .. show(stale))
check(tasks['child-x'].parent_session_id == B, 'and this runtime now names B')

-- ============================================================ (7) RACING ADOPTERS, AND YOUR OWN CHILD
local R_SID = task('child-r', A, 'running', 'explore')
local own_child = api.control({ action = 'adopt', id = 'child-r', idempotency_key = 'own' }, ctxA)
check(own_child.noop == true and own_child.adopted == false, 'adopting your own child is a no-op that says so: ' .. show(own_child))
local real_exec = host.sql_exec
local raced = nil
host.sql_exec = function(statement, params)
  if raced == nil and tostring(statement):find('^UPDATE sessions SET parent_session_id=') then
    -- B2's compare-and-set is about to run; B's adoption lands first, between B2's read and its write.
    raced = false
    host.sql_exec = real_exec
    raced = api.control({ action = 'adopt', id = 'child-r', idempotency_key = 'race-b' }, ctxB)
    host.sql_exec = function(s, p) return real_exec(s, p) end
  end
  return real_exec(statement, params)
end
local second = api.control({ action = 'adopt', id = 'child-r', idempotency_key = 'race-b2' }, ctxB2)
host.sql_exec = real_exec
check(type(raced) == 'table' and raced.adopted == true, 'the first adopter wins: ' .. show(raced))
check(second.error == 'subagent_adopted_by_another' and second.owner == B, 'the second is told the owner: ' .. show(second))
check(cs.row('child-r').parent_session_id == B and tasks['child-r'].parent_session_id == B, 'exactly one parent')
check(#notes_for(B2, 'Adopted') == 0, 'and the loser left no note')

-- ============================================================ (8) A TOP-LEVEL SESSION ID THROUGH action=session
local session_page = api.control({ action = 'session', id = A, limit = 2 }, ctxB)
check(session_page.kind == 'session' and session_page.session_id == A and session_page.error == nil,
  'a session id is read by the session reader: ' .. show(session_page))
check(api.control({ action = 'session', id = 'no-such-thing' }, ctxB).error == 'unknown_subagent', 'an unknown id is still unknown')

-- ============================================================ (9) THE CLI IS THE SAME OWNER
local S_SID = task('child-s', A, 'running', 'explore')
local door = dofile('lua/core/subagent.lua')
check(door.cli({ 'adopt', 'child-s', '--session', B2, '--reason', 'from a shell' }) == 0, 'wa subagent adopt answers 0')
check(cs.row('child-s').parent_session_id == B2, 'and moved the child')
check(door.cli({ 'adopt', 'child-s', '--session', B2 }) == 0, 'a retried command answers the first receipt')
check(door.cli({ 'adopt' }) == 2, 'a command with no id prints its usage')

dofile = original_dofile
host.exec("rm -rf '" .. RECORDS .. "'", '', 10)
print(string.format('subagent control ok (%d checks; native runtime faked, real rows, outbox and steering)', checks))
