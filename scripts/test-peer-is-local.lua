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
-- Hermetic: one process, a scratch home, no network. The peer half is the real wa_peer_dispatch; the caller's
-- transport is not exercised here (scripts/test-remote-call-shape.lua owns the wire shape).
local guard = dofile('scripts/lib/test-home-guard.lua')
local reason = guard.reason({ home = os.getenv('WASM_AGENT_HOME') or '',
  scratch = os.getenv('GATE_ROOT') or os.getenv('TMPDIR') or '' })
if reason then error('this test refuses to run (' .. reason .. ')') end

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
local function local_dispatch(name, args, raw)
  return tools.dispatch(memory, name, args, 'master', local_ctx, raw)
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
  local peer_ctx = { session_id = 'peer:' .. caller.node_id, user_id = 'master', peer_call = true }
  local function settled(ctx, op)
    local state
    for _ = 1, 20 do
      state = tools.dispatch(memory, 'operation', { action = 'await', id = op, wait_ms = 1000, output = true }, 'master', ctx)
      if type(state) == 'table' and state.settled == true then break end
    end
    return state
  end
  local done_local = type(mine) == 'table' and settled(local_ctx, mine.op) or nil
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
  for _, action in ipairs({ 'status', 'await' }) do
    -- Dispatch stamps owner/session onto args, so do not share the input table.
    local function args() return { action = action, id = stale, wait_ms = 0 } end
    local mine = local_dispatch('operation', args())
    local theirs = wa_peer_dispatch('operation', args(), caller, 'master')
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

print(string.format('peer is local: %d checks, %d failed', checks, failed))
if failed > 0 then error(failed .. ' check(s) failed', 0) end
