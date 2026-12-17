-- A PEER CALL IS THE LOCAL CALL (mission peer-is-local; docs/missions/_queue/peer-is-local.md).
--
-- THE MECHANISM: one table of calls, run twice through the real code - once the way THIS node runs a script's
-- call (lua/core/codemode_pending.lua invoke, over tools.dispatch), once the way this node serves the SAME call
-- for a verified peer (lua/core/server.lua wa_peer_dispatch) - and the answers a script reads
-- (lua/core/bash_result.lua slim_for) must be the same bytes. Values that differ between ANY two runs of one
-- command (operation ids, clocks, output file paths, the owning session) are masked by name; every other key
-- and value is compared, and so is the set of keys. Every step of the mission adds its rows to CASES.
--
-- P1 (one dispatch) rows: bash fields, timeout units, an explicit cwd, the exit rule (a non-zero exit is the
-- command's answer, not a transport failure), stdin, the refusals of the field rules, and a long call that
-- answers the SAME {state:"pending", op} handle a local long call answers - then settles to the same result.
-- Plus the one cwd resolver: a peer call's project (the signed body's `project`, never args) maps on this node's
-- disk - the same path when it exists here (project_path), the operator's mapping (project_map), else the
-- node's own directory (node) - and an explicit cwd wins as given.
--
-- P2 (one handle) rows: `operation` is refused by name on both sides; a peer's long bash answers an op named by its
-- node ("<node>:op-..."), and wait/read/cancel on it answer what they answer on a local op - through the ONE handle
-- owner (lua/core/handle.lua) and the peer's handle route (wa_peer_handle), with the wire stood in for in process;
-- the route admits the handle actions only; and the MIGRATION (until P6): a peer older than P2 answers the handle
-- route with an unsigned bad_request, and the caller falls back to its old `operation` capability.
--
-- P3 (one spelling) rows: the same script table through the real code-mode loop as tools.X(...) and as
-- tools.at(<scratch peer>).X(...), equal except node; remote and peer_<node>__<tool> refused by name (section 8).
--
-- P4 (one deadline) and P5 (one rule set) rows, section 9: one verb per handle action; one slice schedule for a local
-- and a peer op; a peer start spends the call's own wait once; the relay deadline says the handle's way, with no
-- relay number; stdin reaches a real peer (its federation catalogue lists connectors only); no peer-only read fence
-- or batch; and the node-protocol actions travel as signed routes, with the MIGRATION both ways until P6.
--
-- Hermetic: one process, a scratch home, no network. The peer half is the real wa_peer_dispatch; the caller's
-- transport is not exercised here (scripts/test-remote-call-shape.lua owns the wire shape).
local guard = dofile('scripts/lib/test-home-guard.lua')
local reason = guard.reason({ home = os.getenv('WASM_AGENT_HOME') or '',
  scratch = os.getenv('GATE_ROOT') or os.getenv('TMPDIR') or '' })
if reason then error('this test refuses to run (' .. reason .. ')') end

-- ONE nodes.lua for the whole process (the pattern scripts/test-remote-edit.lua uses): the dispatcher's node arm and
-- the peer half read the same module, so section 8 stands in for the wire once, where both see it.
local original_dofile = dofile
local shared_nodes = original_dofile('lua/core/nodes.lua')
local shared_federation = original_dofile('lua/core/federation.lua')
dofile = function(path)
  if path == 'lua/core/nodes.lua' then return shared_nodes end
  if path == 'lua/core/federation.lua' then return shared_federation end
  return original_dofile(path)
end
local json = dofile('lua/vendor/json.lua')
local memory = dofile('lua/core/memory.lua'); memory.setup()
local tools = dofile('lua/core/tools.lua')
local pending = dofile('lua/core/codemode_pending.lua')
local bash_result = dofile('lua/core/bash_result.lua')
local paths = dofile('lua/core/paths.lua')
local project_map = dofile('lua/core/project_map.lua')
local nodes = dofile('lua/core/nodes.lua')
dofile('lua/core/server.lua')

local checks, failed = 0, 0
local function check(ok, label)
  checks = checks + 1
  if not ok then failed = failed + 1; print('FAIL ' .. label) end
end

-- What differs between two runs of the same command on the same node, by name. Nothing else is masked.
local VOLATILE = { operation_id = true, op = true, elapsed_ms = true, last_output_elapsed_ms = true,
  process_exit_elapsed_ms = true, timing = true, started_at = true, stdout_path = true, stderr_path = true,
  log_path = true, owner = true, owner_boot = true, owner_process_id = true, session = true, waited_s = true,
  next = true, remaining_ms = true, progress = true }

local function canonical(value)
  if type(value) ~= 'table' then return json.encode(value) end
  local keys = {}
  for key in pairs(value) do keys[#keys + 1] = key end
  local is_list = #keys == #value
  if is_list then
    local out = {}
    for index = 1, #value do out[index] = canonical(value[index]) end
    return '[' .. table.concat(out, ',') .. ']'
  end
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  local out = {}
  for _, key in ipairs(keys) do
    local shown = VOLATILE[key] and '"<v>"' or canonical(value[key])
    out[#out + 1] = json.encode(tostring(key)) .. ':' .. shown
  end
  return '{' .. table.concat(out, ',') .. '}'
end

local root = tostring(paths.data())
local here = root .. '/pil-dir'
assert(os.execute('mkdir -p ' .. string.format('%q', here)))

local caller = { node_id = 'pil-scratch-peer', role = 'master' }
local sid = memory.start_session('', 'peer is local', { user_id = 'master' })
local local_ctx = { session_id = sid, user_id = 'master' }
-- The code-mode loop's own closure (lua/core/tools.lua): the call's argument text is the context's.
local function local_dispatch(name, args, raw)
  local old = local_ctx.tool_arguments_json
  local_ctx.tool_arguments_json = raw
  local ok, value = pcall(tools.dispatch, memory, name, args, 'master', local_ctx)
  local_ctx.tool_arguments_json = old
  if not ok then error(value) end
  return value
end
local local_opts = { ctx = local_ctx, scope = host.sha256('pil-local:' .. sid), dispatch = local_dispatch }
local HOLD_S = math.floor(nodes.RELAY_PEER_BUDGET_MS / 1000)

-- The LOCAL call: a script's bash on this node, waiting what the peer may hold at most.
local function run_local(args)
  local params = {}
  for key, value in pairs(args) do if key ~= 'wait_s' then params[key] = value end end
  local wait_s = args.wait_s ~= nil and math.min(args.wait_s, HOLD_S) or HOLD_S
  local answer = pending.invoke(local_dispatch, local_opts, 'bash', params, json.encode(params), wait_s, nil)
  return bash_result.slim_for('bash', params, answer), answer
end
-- The PEER call: the same args, served for a verified peer.
local function run_peer(args, request)
  local copy = {}
  for key, value in pairs(args) do copy[key] = value end
  local answer = wa_peer_dispatch('bash', copy, caller, 'master', request)
  local params = {}
  for key, value in pairs(args) do if key ~= 'wait_s' then params[key] = value end end
  return bash_result.slim_for('bash', params, answer), answer
end

-- 1. THE TABLE. Each row is one call; the two answers must be the same bytes after the mask.
local CASES = {
  { name = 'fields', args = { command = 'printf ok' } },
  { name = 'stderr and stdout', args = { command = 'printf out; printf err >&2' } },
  { name = 'timeout units (seconds)', args = { command = 'sleep 5; printf never', timeout_seconds = 1 } },
  { name = 'explicit cwd', args = { command = 'pwd', cwd = here } },
  { name = 'exit rule', args = { command = 'printf partial; exit 3' } },
  { name = 'stdin', args = { command = 'cat', stdin = 'hello' } },
  { name = 'refusal: stdin must be text', args = { command = 'cat', stdin = 5 } },
  { name = 'refusal: timeout out of range', args = { command = 'printf x', timeout_seconds = 0 } },
  { name = 'refusal: no command', args = { command = '' } },
  { name = 'refusal: a cwd that is not there', args = { command = 'pwd', cwd = root .. '/no-such-dir' } },
}
for _, case in ipairs(CASES) do
  local mine, raw_local = run_local(case.args)
  local theirs, raw_peer = run_peer(case.args)
  local a, b = canonical(mine), canonical(theirs)
  check(a == b, case.name .. ': the peer answers what the local call answers\n  local ' .. a:sub(1, 700)
    .. '\n  peer  ' .. b:sub(1, 700))
  check(type(raw_peer) ~= 'table' or raw_peer.adopted == nil,
    case.name .. ': no adoption field - there is no second path to name')
end

-- 1b. THE SAME WORK: a peer call makes exactly the host.operation calls the local call makes - no reap, no
-- second status, no bookkeeping of its own (what scripts/test-remote-call-bound.lua bounded for the deleted
-- adoption path).
do
  local real_operation = host.operation
  local seen = {}
  host.operation = function(action, body) seen[#seen + 1] = tostring(action); return real_operation(action, body) end
  run_local({ command = 'printf count' })
  local mine = table.concat(seen, ',')
  seen = {}
  run_peer({ command = 'printf count' })
  local theirs = table.concat(seen, ',')
  host.operation = real_operation
  check(mine == theirs and mine ~= '', 'the same host.operation calls: local ' .. mine .. ' / peer ' .. theirs)
end

-- 2. A LONG CALL IS THE LOCAL HANDLE. Same wait on both sides; both answer {state:"pending", op}, with the same
-- keys, and the op settles to the same result through the operation the handle names.
do
  local args = { command = 'sleep 3; printf late', wait_s = 1 }
  local mine = select(2, run_local(args))
  local theirs = select(2, run_peer(args))
  check(type(mine) == 'table' and mine.state == 'pending' and type(mine.op) == 'string',
    'the local long call answers a handle: ' .. canonical(mine):sub(1, 300))
  check(type(theirs) == 'table' and theirs.state == 'pending' and type(theirs.op) == 'string',
    'the peer long call answers a handle: ' .. canonical(theirs):sub(1, 300))
  local function keys(value)
    local out = {}
    for key in pairs(type(value) == 'table' and value or {}) do out[#out + 1] = tostring(key) end
    table.sort(out)
    return table.concat(out, ',')
  end
  check(keys(mine) == keys(theirs), 'the two handles carry the same fields\n  local ' .. keys(mine)
    .. '\n  peer  ' .. keys(theirs))
  -- Settled through the operation the handle names, in the session that owns it on each side.
  local peer_ctx = { session_id = 'peer:' .. caller.node_id, user_id = 'master', peer_call = true, role = 'master' }
  local handle = pending.handle_owner
  local function settled(ctx, op)
    local state
    for _ = 1, 20 do
      state = handle.call(ctx, { action = 'wait', id = op, wait_ms = 1000, output = true })
      if type(state) == 'table' and state.settled == true then break end
    end
    return state
  end
  local done_local = type(mine) == 'table' and settled({ session_id = sid, user_id = 'master', role = 'master' }, mine.op) or nil
  local done_peer = type(theirs) == 'table' and settled(peer_ctx, theirs.op) or nil
  check(type(done_peer) == 'table' and done_peer.settled == true and done_peer.process_exit_code == 0,
    'the peer handle settles: ' .. canonical(done_peer):sub(1, 300))
  check(type(done_local) == 'table' and type(done_peer) == 'table'
    and done_local.process_exit_code == done_peer.process_exit_code
    and done_local.output_bytes == done_peer.output_bytes,
    'and to the same outcome as the local one')
  -- The timeout is the local call's own default, not a peer ceiling.
  check(type(done_local) == 'table' and type(done_peer) == 'table' and done_local.timeout_ms == done_peer.timeout_ms,
    'the same timeout on both sides: ' .. tostring(done_local and done_local.timeout_ms) .. ' vs '
      .. tostring(done_peer and done_peer.timeout_ms))
end

-- A never-issued, well-formed handle follows the same missing-record path as a pruned one.
-- This exercises the real runtime without changing retention or asking for node-wide scope.
do
  local stale = 'op-pil-missing-record'
  local function not_found(answer)
    return type(answer) == 'table' and type(answer.error) == 'string'
      and answer.error:find('operation_not_found', 1, true) ~= nil
  end
  for _, action in ipairs({ 'status', 'wait' }) do
    -- Dispatch stamps owner/session onto args, so do not share the input table.
    local function args() return { action = action, id = stale, wait_ms = 0 } end
    local mine = tools.supervise(memory, args(), 'master', local_ctx)
    local theirs = wa_peer_handle(args(), caller)
    local a, b = canonical(mine), canonical(theirs)
    local detail = '\n  local ' .. a:sub(1, 700) .. '\n  peer  ' .. b:sub(1, 700)
    check(not_found(mine) and not_found(theirs), action .. ': both name operation_not_found' .. detail)
    check(not_found(mine) and not_found(theirs) and mine.input == stale and theirs.input == stale,
      action .. ': the refusal quotes the handle' .. detail)
    check(a == b, action .. ': stale-handle answers agree' .. detail)
  end
end

-- 3. ONE CWD RESOLVER. The caller's project travels in the signed body (request.project), never in args.
do
  local function peer_pwd(request, args)
    local call = { command = 'pwd' }
    for key, value in pairs(args or {}) do call[key] = value end
    return wa_peer_dispatch('bash', call, caller, 'master', request)
  end
  local same = peer_pwd({ project = here })
  check(type(same) == 'table' and same.effective_cwd == here and same.cwd_source == 'project_path',
    'a project that exists here at the same path runs there: ' .. canonical(same):sub(1, 400))
  check(type(same) == 'table' and tostring(same.stdout or ''):gsub('%s+$', '') == here, 'and pwd says so')

  local caller_only = '/pil/only/on/the/caller'
  local mapped_to = root .. '/pil-mapped'
  assert(os.execute('mkdir -p ' .. string.format('%q', mapped_to)))
  assert(host.write_file(project_map.file(), json.encode({ [caller_only] = mapped_to })))
  local mapped = peer_pwd({ project = caller_only })
  check(type(mapped) == 'table' and mapped.effective_cwd == mapped_to and mapped.cwd_source == 'project_map',
    'a mapped project runs in this node\'s copy: ' .. canonical(mapped):sub(1, 400))

  local unknown = peer_pwd({ project = '/pil/nowhere/at/all' })
  check(type(unknown) == 'table' and unknown.cwd_source == 'node' and unknown.error == nil,
    'a project this node lacks runs in its own directory, said as node: ' .. canonical(unknown):sub(1, 400))
  check(type(unknown) == 'table' and unknown.cwd_note == nil and unknown.fix == nil,
    'and quietly - the caller named no cwd (Victor 15/12)')

  -- A mapping that points at a directory this node no longer has is still the directory it recorded: it is
  -- used, and the operation layer substitutes it and says so (one cwd_note writer, rust/wa-operation) -
  -- never refused as if the CALLER had named a missing directory.
  local retired = root .. '/pil-retired'
  assert(host.write_file(project_map.file(), json.encode({ [caller_only] = retired })))
  local gone = peer_pwd({ project = caller_only })
  check(type(gone) == 'table' and gone.error == nil and gone.cwd_source == 'project_map',
    'a mapping that points nowhere runs, said as project_map: ' .. canonical(gone):sub(1, 400))
  check(type(gone) == 'table' and type(gone.cwd_note) == 'string' and gone.cwd_note ~= '',
    'and the substitution is said by the operation layer: ' .. tostring(gone and gone.cwd_note))
  assert(host.write_file(project_map.file(), json.encode({ [caller_only] = mapped_to })))

  local explicit = peer_pwd({ project = here }, { cwd = mapped_to })
  check(type(explicit) == 'table' and explicit.effective_cwd == mapped_to and explicit.cwd_source == 'explicit',
    'an explicit cwd wins as given: ' .. canonical(explicit):sub(1, 400))

  -- MIGRATION until P6 (mission peer-is-local, decision 2): a caller older than P1 sends its project as args.cwd_project
  -- and its hold as args.budget_ms. This node takes both out of args (no undeclared-argument refusal for an old caller)
  -- and reads cwd_project as the project the signed body names today. P6 deletes the shim and this check with it.
  local in_args = wa_peer_dispatch('bash', { command = 'pwd', cwd_project = here, budget_ms = 35000, cwd_source = 'caller_session' },
    caller, 'master')
  check(type(in_args) == 'table' and in_args.error == nil and in_args.effective_cwd == here,
    'MIGRATION: an older caller\'s cwd_project/budget_ms/cwd_source are taken out of args and its project is honoured: '
      .. canonical(in_args):sub(1, 300))
end

-- 4. THE TRANSPORT ADDS NOTHING TO ARGS.
do
  local sent
  local real_request = nodes.request
  local real_find = nodes.find
  nodes.find = function() return { node_id = 'pil-target', name = 'pil-target', online = true } end
  local real_headers, real_mesh = nodes.signed_headers, nodes.mesh_enabled
  nodes.signed_headers = function() return { ['x-test'] = '1' } end
  nodes.mesh_enabled = function() return false end
  nodes.request = function(_node, _path, body) sent = json.decode(body); return { error = 'remote_unreachable' } end
  local args = { command = 'printf ok' }
  local answered = nodes.remote_call('pil-target', 'bash', args, { project = here })
  nodes.request, nodes.find, nodes.signed_headers, nodes.mesh_enabled = real_request, real_find, real_headers, real_mesh
  check(sent ~= nil, 'the stub transport was reached: ' .. canonical(answered):sub(1, 200))
  -- MIGRATION until P6: a bash still carries budget_ms so a peer older than P1 adopts a long command; it is the ONE
  -- word the transport adds, and a peer on this release takes it out before dispatch. Nothing else is added.
  local expected = { command = 'printf ok', budget_ms = nodes.RELAY_PEER_BUDGET_MS }
  check(type(sent) == 'table' and canonical(sent.args) == canonical(expected),
    'the signed body carries the args as written, plus (MIGRATION until P6) budget_ms for an older peer: '
      .. canonical(sent and sent.args):sub(1, 200))
  local read_sent
  nodes.request = function(_node, _path, body) read_sent = json.decode(body); return { error = 'remote_unreachable' } end
  nodes.find = function() return { node_id = 'pil-target', name = 'pil-target', online = true } end
  nodes.signed_headers = function() return { ['x-test'] = '1' } end
  nodes.mesh_enabled = function() return false end
  nodes.remote_call('pil-target', 'read', { path = 'x' }, {})
  nodes.request, nodes.find, nodes.signed_headers, nodes.mesh_enabled = real_request, real_find, real_headers, real_mesh
  check(type(read_sent) == 'table' and canonical(read_sent.args) == canonical({ path = 'x' }),
    'any other tool travels exactly as written: ' .. canonical(read_sent and read_sent.args):sub(1, 200))
  check(type(sent) == 'table' and sent.project == here, 'and the project beside them, not inside')
end

-- 5. P2 ONE HANDLE. `operation` is no tool: refused by name, locally and for a peer, with the one sentence.
do
  local retired = dofile('lua/core/retired.lua')
  local here_answer = tools.dispatch(memory, 'operation', { action = 'list' }, 'master', { session_id = sid, user_id = 'master' })
  check(type(here_answer) == 'table' and here_answer.error == retired.text('operation') and here_answer.effect == 'none',
    'operation is refused by name here: ' .. canonical(here_answer):sub(1, 300))
  local peer_answer = wa_peer_dispatch('operation', { action = 'list' }, caller, 'master')
  check(type(peer_answer) == 'table' and peer_answer.error == retired.text('operation'),
    'and for a peer, with the same sentence: ' .. canonical(peer_answer):sub(1, 300))
  local listed = false
  for _, item in ipairs(tools.catalog('master')) do if item['function'].name == 'operation' then listed = true end end
  check(not listed, 'and it is in no catalogue')
  -- The route serves the handle actions and nothing else: work starts with bash.
  local started = wa_peer_handle({ action = 'start', command = 'printf no' }, caller)
  check(type(started) == 'table' and started.error == 'handle_action_unknown', 'the handle route starts nothing: '
    .. canonical(started):sub(1, 200))
end

-- 6. A PEER HANDLE IS THE LOCAL HANDLE. The caller half is the real pending layer: the call goes out as bash with its
-- node (P3; stood in for by the peer's real wa_peer_dispatch plus the node arm's one step, qualify_answer), and every later
-- question goes through the real handle owner to the peer's real handle route (wa_peer_handle); only the wire is
-- in process. The same script runs against a local bash; the answers must match except `node` and the op ids.
do
  local handle = pending.handle_owner
  local real_peer = handle.peer
  local routed = {}
  handle.peer = function(node, args)
    routed[#routed + 1] = tostring(node) .. ' ' .. tostring(args.action) .. ' ' .. tostring(args.id)
    local answer = wa_peer_handle(args, caller)
    if type(answer) == 'table' then answer.node = node end
    return answer
  end
  local function stand_in(name, params, raw, node)
    if node == nil then return local_dispatch(name, params, raw) end
    local args = {}
    for key, value in pairs(params) do args[key] = value end
    local answer = wa_peer_dispatch(name, args, caller, 'master')
    if type(answer) == 'table' then answer.node = node end
    return handle.qualify_answer(answer, node)
  end
  local peer_opts = { ctx = { session_id = sid, user_id = 'master', role = 'master' },
    scope = host.sha256('pil-caller:' .. sid), dispatch = stand_in }
  local command = 'printf one; sleep 2; printf two'
  local mine = pending.invoke(local_dispatch, local_opts, 'bash', { command = command }, json.encode({ command = command }), 0, nil)
  -- wait_s:0 travels to the peer, which answers its handle at once (the peer honours the caller's wait, P1).
  local theirs = pending.invoke(stand_in, peer_opts, 'bash', { command = command }, json.encode({ command = command }), 0, nil,
    caller.node_id)
  check(type(mine) == 'table' and mine.state == 'pending', 'the local call is a handle: ' .. canonical(mine):sub(1, 200))
  check(type(theirs) == 'table' and theirs.state == 'pending' and type(theirs.op) == 'string'
    and theirs.op:find(caller.node_id .. ':op-', 1, true) == 1,
    'the peer op is named by its node: ' .. tostring(theirs and theirs.op))
  check(type(theirs) == 'table' and theirs.node == caller.node_id, 'and the handle says the node')
  local function strip(value)
    if type(value) ~= 'table' then return value end
    local out = {}
    for key, item in pairs(value) do if key ~= 'node' and key ~= 'tool' then out[key] = item end end
    return out
  end
  local done_mine = pending.wait(local_dispatch, local_opts, mine.op, { wait_s = 30 })
  local done_theirs = pending.wait(stand_in, peer_opts, theirs.op, { wait_s = 30 })
  check(type(done_theirs) == 'table' and tostring(done_theirs.stdout or '') == 'onetwo',
    'wait(op) on the peer handle answers the command: ' .. canonical(done_theirs):sub(1, 300))
  check(canonical(strip(bash_result.slim_for('bash', { command = command }, done_mine)))
      == canonical(strip(bash_result.slim_for('bash', { command = command }, done_theirs))),
    'and the same answer as the local wait, except node\n  local ' .. canonical(done_mine):sub(1, 500)
      .. '\n  peer  ' .. canonical(done_theirs):sub(1, 500))
  local page_mine = pending.read(local_dispatch, local_opts, mine.op, { offset = 3 })
  local page_theirs = pending.read(stand_in, peer_opts, theirs.op, { offset = 3 })
  check(type(page_theirs) == 'table' and page_theirs.error == nil
      and canonical(strip(page_mine)) == canonical(strip(page_theirs)),
    'read(op, {offset}) pages the peer op as it pages a local one\n  local ' .. canonical(page_mine):sub(1, 300)
      .. '\n  peer  ' .. canonical(page_theirs):sub(1, 300))
  -- cancel: a long command on each side, stopped by its handle.
  local long_mine = pending.invoke(local_dispatch, local_opts, 'bash', { command = 'sleep 60' }, '{"command":"sleep 60"}', 0, nil)
  local long_theirs = pending.invoke(stand_in, peer_opts, 'bash', { command = 'sleep 60' }, '{"command":"sleep 60"}', 0, nil,
    caller.node_id)
  local stop_mine = pending.cancel(local_dispatch, local_opts, long_mine.op)
  local stop_theirs = pending.cancel(stand_in, peer_opts, long_theirs.op)
  check(type(stop_theirs) == 'table' and stop_theirs.cancelled == true and stop_theirs.state == 'cancelled',
    'cancel(op) stops the peer op: ' .. canonical(stop_theirs):sub(1, 200))
  check(canonical(strip(stop_mine)) == canonical(strip(stop_theirs)), 'and answers what a local cancel answers\n  local '
    .. canonical(stop_mine):sub(1, 200) .. '\n  peer  ' .. canonical(stop_theirs):sub(1, 200))
  -- Every question went to the op's node, and on the wire the id is the peer's own (the node is the route's word).
  local plain = #routed > 0
  for _, line in ipairs(routed) do
    if not line:match('^' .. caller.node_id:gsub('%p', '%%%0') .. ' %a+ op%-[%d%-]+$') then plain = false end
  end
  check(plain, 'every question about the peer op went to its node through the handle route, by its own id: '
    .. table.concat(routed, ' | '):sub(1, 300))
  handle.peer = real_peer
end

-- A self-addressed bash keeps cwd provenance, guards, and session ownership.
do
  local owner = pending.handle_owner
  local saved_find, saved_remote = nodes.find, nodes.remote_call
  local me = nodes.identity().node_id
  local peer_id = string.rep('f', 32)
  local name = nodes.node_name()
  nodes.find = function(selector)
    if selector == me or selector == name then return { local_node = true, node_id = me, name = name } end
    if selector == peer_id then return { node_id = peer_id, name = name } end
  end
  local sent = 0
  nodes.remote_call = function(selector, tool)
    sent = sent + 1
    check(selector == peer_id and tool == 'bash', 'exact selector reaches the same-named peer')
    return { state = 'pending', op = 'op-1-2-3', node = name }
  end
  local where = {node = me}
  local own_ctx = {session_id = sid, user_id = 'master', role = 'master', parallel_start = true}
  local provenance = { cwd = here, source = 'explicit' }
  local invalid = tools.dispatch(memory, 'bash', {command='printf wrong'}, 'master', own_ctx, nil, nil, {})
  check(invalid.error == 'at_node_required' and invalid.effect == 'none', 'missing where.node never starts locally')
  local refused = tools.dispatch(memory, 'bash', {command='printf wrong', cwd=here..'/absent'}, 'master', own_ctx, nil, nil, where)
  check(refused.error ~= nil and refused.operation_id == nil, 'self-addressed invalid cwd is refused before start')
  local started = tools.dispatch(memory, 'bash', {command='pwd', cwd=here}, 'master', own_ctx, provenance, nil, where)
  local op = started.operation_id or started.op
  check(type(op) == 'string' and owner.parse(op) == nil, 'self-addressed operation has a plain handle: '..canonical(started))
  if op then
    local foreign = owner.call({session_id='pil-other',user_id='master',role='master'}, {action='status',id=op})
    check(foreign.error == 'operation_not_yours', 'foreign session does not own the self-addressed operation')
    local done = owner.call(own_ctx, {action='wait',id=op,wait_ms=2000})
    check(done.error == nil and done.effective_cwd == here, 'the owning session sees the same cwd: '..canonical(done))
  end
  check(sent == 0, 'self addressing did not send a peer call')
  local addressed = tools.dispatch(memory, 'bash', {command='printf peer'}, 'master', own_ctx, nil, nil, {node=peer_id})
  check(addressed.op == peer_id..':op-1-2-3', 'duplicate name does not erase the stable handle qualifier')
  local saved_peer = owner.peer
  owner.peer = function(selector, args)
    return { target = selector, plain = args.id }
  end
  for _, action in ipairs({'wait','read','cancel'}) do
    local result = owner.call(own_ctx, {action=action,id=addressed.op})
    check(result.target == peer_id and result.plain == 'op-1-2-3', action..' keeps the explicitly selected node')
  end
  local legacy = owner.call(own_ctx, {action='status',id='legacy-name:op-1-2-3'})
  check(legacy.target == 'legacy-name' and legacy.plain == 'op-1-2-3', 'legacy name-qualified handle still routes')
  owner.peer = saved_peer
  nodes.find, nodes.remote_call = saved_find, saved_remote
end

-- 7. MIGRATION until P6 (mission peer-is-local, decision 2): a peer older than P2 answers the handle route with an
-- unsigned bad_request (its door reads a body without a capability that way), and the caller asks again on the old
-- wire, the `operation` capability, with the same action and id. P6 deletes the fallback and this check with it.
do
  local bodies = {}
  local real_request, real_find, real_headers, real_mesh = nodes.request, nodes.find, nodes.signed_headers, nodes.mesh_enabled
  nodes.find = function() return { node_id = 'pil-old', name = 'pil-old', online = true } end
  nodes.signed_headers = function() return { ['X-WA-Ts'] = '1', ['X-WA-Sig'] = 'x' } end
  nodes.mesh_enabled = function() return false end
  nodes.request = function(_node, _path, body)
    bodies[#bodies + 1] = json.decode(body)
    if #bodies == 1 then return { status = 200, body = '{"error":"bad_request"}' } end
    return { error = 'remote_unreachable' }
  end
  nodes.handle_call('pil-old', { action = 'status', id = 'op-1-2-3', wait_ms = 0 })
  nodes.request, nodes.find, nodes.signed_headers, nodes.mesh_enabled = real_request, real_find, real_headers, real_mesh
  check(type(bodies[1]) == 'table' and bodies[1].route == 'handle' and bodies[1].capability == nil
      and type(bodies[1].handle) == 'table' and bodies[1].handle.id == 'op-1-2-3',
    'the handle route names the route and the op, and no capability: ' .. canonical(bodies[1]):sub(1, 200))
  check(type(bodies[2]) == 'table' and bodies[2].capability == 'operation' and type(bodies[2].args) == 'table'
      and bodies[2].args.action == 'status' and bodies[2].args.id == 'op-1-2-3',
    'MIGRATION: an older peer is asked again on its operation capability: ' .. canonical(bodies[2]):sub(1, 200))
  check(#bodies == 2, 'and only once: ' .. #bodies .. ' bodies')
  -- And the other direction: an older CALLER's `operation` capability is answered by the handle route (server.lua).
  local source = host.read_file('lua/core/server.lua') or ''
  check(source:find('elseif capability == "operation" then', 1, true) ~= nil
      and source:find('return wa_peer_handle(args, caller)', 1, true) ~= nil,
    'MIGRATION: an older caller\'s operation capability is served by the handle route')
end

-- 8. P3 ONE SPELLING. The same script table, run as tools.X(...) and as tools.at(<scratch peer>).X(...) through the
-- real code-mode loop (lua/core/codemode.lua settle_call, the harness's tools.at, the dispatcher's node arm): the
-- answers a script reads are the same bytes except `node` (and the volatile values masked above). Only the wire is
-- in process: nodes.remote_call carries the call to this process's real wa_peer_dispatch, and the handle owner's
-- peer route to its real wa_peer_handle.
do
  local policy = dofile('lua/core/codemode_policy.lua')
  local retired = dofile('lua/core/retired.lua')
  local PEER = caller.node_id
  local real = { find = nodes.find, remote_call = nodes.remote_call, operator_status = nodes.operator_status,
    mesh = nodes.mesh_enabled, peer = pending.handle_owner.peer }
  local sent = {}
  nodes.find = function(name)
    if name == PEER then return { node_id = PEER, name = PEER, online = true } end
    return real.find(name)
  end
  nodes.operator_status = function() return { operator_of_peer = true } end
  nodes.mesh_enabled = function() return false end
  nodes.remote_call = function(node, capability, args, options)
    sent[#sent + 1] = { node = node, capability = capability, args = args }
    return wa_peer_dispatch(capability, args, caller, 'master', options)
  end
  -- NO STAND-IN FOR THE PEER'S CATALOGUE (P4/P5, leftover d): the caller used to confirm `stdin`/`context` against the
  -- peer's kept FEDERATION catalogue, which lists connectors only (federation.exported), so a real peer's bash stdin was
  -- refused peer_field_unsupported before it left. This section stubbed that check to true and hid the bug; the check is
  -- deleted (the peer's own dispatch validates its own schema), and the stub with it - so `bash stdin` below is the row.
  pending.handle_owner.peer = function(node, args)
    local answer = wa_peer_handle(args, caller)
    if type(answer) == 'table' then answer.node = node end
    return answer
  end
  local sid3 = memory.start_session('', 'peer is local P3', { user_id = 'master' })
  local ctx3 = { session_id = sid3, user_id = 'master', role = 'master' }
  policy.pin(memory, 'master', ctx3)
  local function run(code) return tools.dispatch(memory, 'codemode', { code = code }, 'master', ctx3) end
  local function said(result)
    local item = type(result) == 'table' and result.items and result.items[1]
    local ok, value = pcall(json.decode, type(item) == 'table' and item.text or '')
    return ok and value or { unreadable = json.encode(result):sub(1, 600) }
  end
  local file = here .. '/pil-file.txt'
  assert(host.write_file(file, 'alpha\nbeta\n'))
  local function scrub(value)
    if type(value) == 'string' and value:sub(1, 1) == '{' then
      local ok, decoded = pcall(json.decode, value)
      if ok and type(decoded) == 'table' then return canonical(scrub(decoded)) end
    end
    if type(value) == 'string' then
      -- An op id inside a thrown error's text is as volatile as the op field itself; a peer's carries its node.
      local text = value:gsub(' on ' .. PEER:gsub('%p', '%%%0'), ''):gsub(PEER:gsub('%p', '%%%0') .. ':op%-', 'op-')
      return (text:gsub('op%-[%d%-]+', '<op>'))
    end
    if type(value) ~= 'table' then return value end
    local out = {}
    for key, item in pairs(value) do if key ~= 'node' then out[key] = scrub(item) end end
    return out
  end
  local SCRIPTS = {
    { name = 'bash fields', call = "T.bash({command: 'printf ok'})" },
    { name = 'bash stderr', call = "T.bash({command: 'printf out; printf err >&2'})" },
    { name = 'bash exit, nothrow', call = "T.bash({command: 'printf partial; exit 3', nothrow: true})" },
    { name = 'bash exit throws', call = "T.bash({command: 'printf half; exit 2'})" },
    { name = 'bash stdin', call = "T.bash({command: 'cat', stdin: 'hello'})" },
    { name = 'bash cwd', call = "T.bash({command: 'pwd', cwd: " .. json.encode(here) .. "})" },
    { name = 'bash timeout', call = "T.bash({command: 'sleep 5; printf never', timeout_seconds: 1})" },
    { name = 'bash refusal', call = "T.bash({command: ''})" },
    { name = 'bash undeclared field', call = "T.bash({command: 'printf x', no_such_field: 1})" },
    { name = 'read', call = "T.read({path: " .. json.encode(file) .. "})" },
    { name = 'grep', call = "T.grep({pattern: 'beta', path: " .. json.encode(here) .. "})" },
    { name = 'long call is a handle, wait settles it',
      body = "const h = await T.bash({command: 'sleep 2; printf late', wait_s: 0}); const done = await wait(h.op); return {state: h.state, op_named: typeof h.op, done};" },
  }
  for _, case in ipairs(SCRIPTS) do
    local function script(T)
      local body = case.body or ('return await (' .. case.call .. ');')
      body = body:gsub('T%.', T .. '.')
      return 'try { const value = await (async () => { ' .. body .. ' })(); text(JSON.stringify({value})); }'
        .. ' catch (e) { text(JSON.stringify({threw: String(e && e.message || e), code: e && e.code, stdout: e && e.stdout, stderr: e && e.stderr})); }'
    end
    local mine = said(run(script('tools')))
    local before = #sent
    local theirs = said(run(script('tools.at(' .. json.encode(PEER) .. ')')))
    local a, b = canonical(scrub(mine)), canonical(scrub(theirs))
    check(a == b, 'P3 ' .. case.name .. ': tools.at(peer) answers what tools answers, except node\n  local '
      .. a:sub(1, 700) .. '\n  peer  ' .. b:sub(1, 700))
    local travelled = #sent > before
    for index = before + 1, #sent do if sent[index].node ~= PEER then travelled = false end end
    check(travelled or (case.name == 'bash refusal') or (case.name == 'bash undeclared field'),
      'P3 ' .. case.name .. ': the peer call travelled to the peer (' .. (#sent - before) .. ' calls)')
  end
  -- A refusal of the call's own arguments is the local schema's, made HERE: nothing travels for it.
  do
    local before = #sent
    run("try { await tools.at(" .. json.encode(PEER) .. ").bash({command: 'printf x', no_such_field: 1}); } catch (e) {}")
    check(#sent == before, 'P3 an argument the tool does not declare is refused before anything is sent')
  end
  -- The node is no argument of the tool: what travels is the tool's own arguments, as written.
  do
    local before = #sent
    run("await tools.at(" .. json.encode(PEER) .. ").read({path: " .. json.encode(file) .. "});")
    local call = sent[before + 1]
    -- One transport word rides beside a read's own arguments: image_bytes, the peer-picture protocol
    -- (lua/core/remote_image.lua request) - a peer that does not know it answers as before. Named here so a
    -- second word cannot join it unseen; deleting it is the deadline/rule steps' (P4/P5) to decide.
    check(type(call) == 'table' and call.capability == 'read'
        and canonical(call.args) == canonical({ path = file, image_bytes = true }),
      'P3 the wire carries the tool and its own arguments (plus image_bytes for a read): ' .. canonical(call):sub(1, 300))
  end
  -- RETIRED BY NAME: remote and the federated spelling, from every reader.
  local direct = tools.dispatch(memory, 'remote', { node = PEER, capability = 'bash', command = 'printf no' }, 'master', ctx3)
  check(type(direct) == 'table' and direct.error == retired.text('remote') and direct.effect == 'none',
    'P3 remote is refused by name, pointing at tools.at: ' .. canonical(direct):sub(1, 300))
  local federated = tools.dispatch(memory, 'peer_work__mcp_x_search', {}, 'master', ctx3)
  check(type(federated) == 'table' and federated.error == retired.text('peer_work__mcp_x_search')
      and tostring(federated.error):find('tools.at("work").mcp_x_search', 1, true) ~= nil,
    'P3 a peer_<node>__<tool> name is refused by name, with the tools.at spelling: ' .. canonical(federated):sub(1, 300))
  local in_script = said(run("try { tools.remote({node: 'x', capability: 'bash', command: 'ls'}); text(JSON.stringify({ran: true})); } catch (e) { text(JSON.stringify({threw: String(e.message)})); }"))
  check(type(in_script) == 'table' and in_script.threw == retired.text('remote'),
    'P3 tools.remote in a script throws the retired sentence: ' .. canonical(in_script):sub(1, 300))
  local listed = {}
  for _, item in ipairs(tools.catalog('master')) do listed[item['function'].name] = true end
  check(not listed.remote, 'P3 remote is in no catalogue')
  local bad_node = said(run("try { tools.at(''); text(JSON.stringify({ran: true})); } catch (e) { text(JSON.stringify({threw: String(e.message)})); }"))
  check(type(bad_node) == 'table' and tostring(bad_node.threw):find('tools.at(node) takes a node name', 1, true) ~= nil,
    'P3 tools.at needs a node name: ' .. canonical(bad_node):sub(1, 200))
  nodes.find, nodes.remote_call, nodes.operator_status, nodes.mesh_enabled = real.find, real.remote_call, real.operator_status, real.mesh
  pending.handle_owner.peer = real.peer
end

-- 9. P4 ONE DEADLINE, P5 ONE RULE SET.
do
  local handle = pending.handle_owner
  local PEER = caller.node_id
  -- (a) One verb per handle action (law 18): `await` and `background` were the retired operation tool's words.
  local actions = {}
  for name in pairs(handle.ACTIONS) do actions[#actions + 1] = name end
  table.sort(actions)
  check(table.concat(actions, ',') == 'cancel,list,read,status,wait',
    'P4 a handle has one verb per action: ' .. table.concat(actions, ','))
  for _, word in ipairs({ 'await', 'background' }) do
    local answer = wa_peer_handle({ action = word, id = 'op-1-2-3' }, caller)
    check(type(answer) == 'table' and answer.error == 'handle_action_unknown' and answer.effect == 'none',
      'P4 the handle route refuses ' .. word .. ' by name: ' .. canonical(answer):sub(1, 200))
    local here_answer = handle.call({ session_id = sid, user_id = 'master', role = 'master' }, { action = word, id = 'op-1-2-3' })
    check(type(here_answer) == 'table' and here_answer.error == 'handle_action_unknown',
      'P4 and so does the handle owner here: ' .. canonical(here_answer):sub(1, 200))
  end
  -- MIGRATION until P6: a caller older than P2 still waits with `await` through its operation capability.
  local source = host.read_file('lua/core/server.lua') or ''
  check(source:find('if type(args) == "table" and args.action == "await" then', 1, true) ~= nil
      and source:find('copy.action = "wait"', 1, true) ~= nil,
    'MIGRATION: an older caller\'s operation await is served as the route\'s wait')
  -- A peer op is not re-niced from here: it is that node's process (handle.demote sends nothing).
  local demoted = handle.demote({ role = 'master' }, PEER .. ':op-1-2-3')
  check(type(demoted) == 'table' and demoted.error == 'handle_demote_on_its_node' and demoted.effect == 'none',
    'P4 a peer op is not demoted from the caller: ' .. canonical(demoted):sub(1, 200))

  -- (b) ONE PACE: the same slice schedule for an op of this node and an op on a peer, asked through the one owner.
  local real_call = handle.call
  local asked = { ['local'] = {}, peer = {} }
  handle.call = function(_ctx, args)
    local side = (tostring(args.id or ''):find(':', 1, true) or args.node) and 'peer' or 'local'
    if args.action == 'wait' then asked[side][#asked[side] + 1] = tostring(args.wait_ms) end
    return { state = 'running', operation_id = 'op-9-9-9', settled = false }
  end
  local real_monotonic = host.monotonic_ms
  local executor = pending.EXECUTORS['bash']
  executor.poll(local_dispatch, local_opts, { op = 'op-9-9-9', tool = 'bash' }, 7000)
  executor.poll(local_dispatch, local_opts, { op = 'pil-pace:op-9-9-9', tool = 'bash', node = 'pil-pace' }, 7000)
  handle.call = real_call
  check(table.concat(asked['local'], ',') == table.concat(asked.peer, ',') and #asked.peer > 0,
    'P4 a peer op is asked on the local op\'s slice schedule: local ' .. table.concat(asked['local'], ',')
      .. ' / peer ' .. table.concat(asked.peer, ','))
  check(table.concat(asked.peer, ',') == '1000,2000,4000',
    'P4 the schedule backs off (1 s, doubling, capped at ' .. tostring(pending.SLICE_MAX_MS) .. ' ms): '
      .. table.concat(asked.peer, ','))
  check(pending.PEER_SLICE_MS == nil, 'P4 there is no peer slice of its own')

  -- (c) ONE DEADLINE: a peer start that already waited on its node spends the call's wait once - what is left of it
  -- is polled here, never the whole wait again.
  local spent = 0
  handle.call = function(_ctx, args)
    if args.action == 'wait' then spent = spent + (tonumber(args.wait_ms) or 0) end
    return { state = 'running', operation_id = 'op-8-8-8', settled = false }
  end
  local function slow_peer(name, params, raw, node)
    local until_ms = host.monotonic_ms() + 1500
    while host.monotonic_ms() < until_ms do end
    return { state = 'pending', op = 'op-8-8-8', node = node }
  end
  local pace_opts = { ctx = { session_id = sid, user_id = 'master', role = 'master' },
    scope = host.sha256('pil-deadline:' .. sid), dispatch = slow_peer }
  local answer = pending.invoke(slow_peer, pace_opts, 'bash', { command = 'sleep 30' }, '{"command":"sleep 30"}', 2, nil, 'pil-pace')
  handle.call = real_call
  host.monotonic_ms = real_monotonic
  check(type(answer) == 'table' and answer.state == 'pending', 'P4 the slow peer start answers a handle: ' .. canonical(answer):sub(1, 200))
  check(spent <= 600, 'P4 a peer start that waited 1.5 s of a 2 s wait leaves at most the rest to poll (asked '
    .. spent .. ' ms)')

  -- (d) The relay deadline, the handle's way: no relay number, no adoption, the handle's own fix.
  local note = nodes.relay_deadline_note({ name = PEER }, 'relay_timeout')
  check(note:find('NOT KNOWN', 1, true) ~= nil and not note:find('%d') and note:find('ADOPTED', 1, true) == nil,
    'P4 the deadline note says not known and no relay number: ' .. note)
  check(nodes.handle_fix({ name = PEER }):find('tools.at("' .. PEER .. '").bash({command, wait_s:0})', 1, true) ~= nil,
    'P4 and its fix starts the work as a handle on that node')

  -- (e) Leftover d, the premise: this build's federation catalogue (what a peer answers for `catalog`) lists its
  -- connectors only - no bash, no grep - so a caller that confirmed bash's stdin against it refused every real peer.
  -- Section 8's `bash stdin` row is the fix's proof; this pins why the check was deleted rather than repaired.
  local exported = shared_federation.exported()
  local lists_bash = false
  for _, tool in ipairs(exported) do if tool.name == 'bash' or tool.name == 'grep' then lists_bash = true end end
  check(not lists_bash, 'P4 a peer\'s federation catalogue names no built-in tool (' .. #exported .. ' exported)')
  check(shared_federation.declares == nil, 'P4 and the field check that read it is gone')

  -- (f) P5: no peer-only read fence and no batch: a peer call meets the rules a local call meets.
  check(tools.REMOTE_READ == nil and tools.remote_read_refusal == nil, 'P5 no peer-only read set on the tools module')
  local batch = wa_peer_dispatch('batch', { calls = { { capability = 'read', path = '/x' } } }, caller, 'master')
  local batch_here = tools.dispatch(memory, 'batch', { calls = {} }, 'master', { session_id = sid, user_id = 'master' })
  check(type(batch) == 'table' and type(batch_here) == 'table' and batch.error ~= nil and batch.error == batch_here.error,
    'P5 a peer `batch` is the unknown tool it is here: ' .. canonical(batch):sub(1, 160) .. ' / ' .. canonical(batch_here):sub(1, 160))

  -- (g) P5: the node-protocol actions travel as signed routes, out of the tool namespace.
  local bodies = {}
  local real_request, real_find, real_headers, real_mesh = nodes.request, nodes.find, nodes.signed_headers, nodes.mesh_enabled
  nodes.find = function() return { node_id = 'pil-route', name = 'pil-route', online = true } end
  nodes.signed_headers = function() return { ['X-WA-Ts'] = '1', ['X-WA-Sig'] = 'x' } end
  nodes.mesh_enabled = function() return false end
  local old_peer = true
  local saved_attempt = nodes.mesh_attempt
  local mesh_routes = {}
  nodes.mesh_enabled = function() return true end
  nodes.mesh_attempt = function(_, route, _, body)
    mesh_routes[route] = json.decode(body).route
    return { refused = { error = 'mesh_denied' } }
  end
  nodes.request = function() return {error='unexpected_http'} end
  local h = nodes.handle_call('pil-route', {action='status', id='op-1-2-3'})
  local p = nodes.remote_call('pil-route', 'update', {action='status'})
  nodes.mesh_attempt = saved_attempt
  nodes.mesh_enabled = function() return false end
  check(mesh_routes.bash == 'handle' and h.error == 'mesh_denied', 'handle respects mesh refusal')
  check(mesh_routes.update == 'update' and p.error == 'mesh_denied', 'protocol respects mesh refusal')
  nodes.request = function(_node, _path, body)
    bodies[#bodies + 1] = json.decode(body)
    if old_peer and #bodies == 1 then return { status = 200, body = '{"error":"bad_request"}' } end
    return { error = 'remote_unreachable' }
  end
  nodes.remote_call('pil-route', 'update', { action = 'status', id = 'r-1' })
  local new_first = #bodies
  old_peer = false
  nodes.remote_call('pil-route', 'set_role', { role = 'worker' })
  nodes.request, nodes.find, nodes.signed_headers, nodes.mesh_enabled = real_request, real_find, real_headers, real_mesh
  local first = bodies[1]
  check(type(first) == 'table' and first.route == 'update' and first.capability == nil and type(first.args) == 'table'
      and first.args.id == 'r-1',
    'P5 update travels as a signed route, with no capability: ' .. canonical(first):sub(1, 200))
  check(new_first == 2 and type(bodies[2]) == 'table' and bodies[2].capability == 'update' and bodies[2].route == nil
      and bodies[2].args.id == 'r-1',
    'MIGRATION: a peer older than P5 is asked again on its capability, once: ' .. canonical(bodies[2]):sub(1, 200))
  check(#bodies == 3 and bodies[3].route == 'set_role' and bodies[3].capability == nil,
    'P5 and a peer that answers the route is asked once: ' .. #bodies .. ' bodies')
  local routes = {}
  for name in pairs(nodes.PROTOCOL_ROUTES) do routes[#routes + 1] = name end
  table.sort(routes)
  check(table.concat(routes, ',') == 'session_start,session_watch,set_role,stt,update',
    'P5 the five protocol routes: ' .. table.concat(routes, ','))
  for _, name in ipairs(routes) do
    local as_tool = tools.dispatch(memory, name, {}, 'master', { session_id = sid, user_id = 'master' })
    local said_error = type(as_tool) == 'table' and tostring(as_tool.error or '') or ''
    check((said_error == 'unknown_tool:' .. name or said_error == 'plugin_not_found:' .. name),
      'P5 ' .. name .. ' is no tool: ' .. canonical(as_tool):sub(1, 160))
  end
  -- The serving side: a route body is served by serve_protocol, and (MIGRATION until P6) an older caller's capability
  -- of the same name reaches the same owner. wa_node_call needs a signed request, so its two arms are read here.
  check(source:find('elseif route_protocol then ran, result = pcall(serve_protocol, route_protocol, request.args, caller)', 1, true) ~= nil
      and source:find('if route_protocol then return answer(serve_protocol(route_protocol, request.args, caller)) end', 1, true) ~= nil,
    'P5 a route body is served by serve_protocol, managed or not')
  check(source:find('if nodeslib.PROTOCOL_ROUTES[capability] then', 1, true) ~= nil
      and source:find('return serve_protocol(capability, args, caller)', 1, true) ~= nil,
    'MIGRATION: an older caller\'s protocol capability reaches the same owner')
  check(source:find('capability == "batch"', 1, true) == nil, 'P5 the peer batch capability is gone')
end

print(string.format('peer is local: %d checks, %d failed', checks, failed))
if failed > 0 then error(failed .. ' check(s) failed', 0) end
