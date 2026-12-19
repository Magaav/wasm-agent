-- A COMMAND THAT SETTLES THROUGH wait(op) ANSWERS THE SAME SLIM SHAPE AS A DIRECT CALL
-- (mission slim-settled-handle, 23/11). docs/CODEMODE.md has promised "the same shape a direct call
-- answers" since 21/11; for a command it was not true.
--
-- Measured on this branch's base, ONE real run block (`tools.dispatch(memory,'codemode',...)`, the door
-- the model's `run` tool reaches): `echo hi` called directly answers 12 fields / 261 bytes; the same
-- command made long enough to become a handle and then settled by `await wait(h.op)` answers 46 fields /
-- 1,624 bytes - the WHOLE operation record, which is what the handle POINTS AT and not what the call
-- answers. What this row pins:
--   1. the settled entry carries nothing outside the command allow-list, and keeps the handle's own
--      facts beside it (op, tool, state);
--   2. a handle that is still PENDING is untouched - it keeps stdout_path, log_path, progress, next;
--   3. every dropped field is still one handle away: `operation {action:"status"}` answers the record;
--   4. a local answer names the NODE it ran on (measured: 12 bytes on a 261-byte direct answer), and the
--      node a settled entry names is the same string;
--   5. the command-derived note (`rg -rn` is ripgrep's --replace) survives the handle, because the command
--      text travels with it;
--   6. the row an un-waited handle is announced with (pending_settled) is the same shape;
--   7. showCall - the view the operator reads in chat - keeps carrying what it always carried.
-- Hermetic: its own scratch home (the guard refuses the real one), local commands only, no peer, no
-- model, no network.
if not host then error('this test runs under the node (WA_SCRIPT), not plain Lua') end
local json = dofile('lua/vendor/json.lua')

local function refuse(why) print('REFUSED test-slim-settled-handle: ' .. why); os.exit(2) end
local why_home = dofile('scripts/lib/scratch-home.lua').guard('test-slim-settled-handle')
if why_home then refuse(why_home) end

local memory = dofile('lua/core/memory.lua'); memory.setup()
local tools = dofile('lua/core/tools.lua')
local nodes = dofile('lua/core/nodes.lua')
local bash_result = dofile('lua/core/bash_result.lua')
local checks = 0
local function check(value, label) assert(value, label); checks = checks + 1 end

local function keys(value)
  local list = {}
  for key in pairs(type(value) == 'table' and value or {}) do list[#list + 1] = key end
  table.sort(list)
  return list
end
-- The handle's own facts, which a settled entry carries BESIDE the command's fields (M.flat_entry).
local HANDLE = { op = true, tool = true, state = true, state_name = true, reason = true,
  result_sha256 = true, result_error = true, value = true,
  -- THE ANNOUNCED ROW NAMES ITS OWN COMMAND (mission remote-waiting-costs-no-turns, items 2+3, Fable 03/12): a result
  -- read in a LATER script carries the command it answers, when that command started, and that it is an earlier
  -- command's result (lua/core/codemode_pending.lua M.announce), so it is never an unlabelled answer to the next script.
  command = true, started_at = true, earlier_command = true }
local function outside(value) -- keys neither the command allow-list nor the handle names, sorted
  local list = {}
  for key in pairs(type(value) == 'table' and value or {}) do
    if not bash_result.KEEP[key] and not HANDLE[key] then list[#list + 1] = key end
  end
  table.sort(list)
  return list
end

local sid = memory.start_session('', 'slim settled handle', { user_id = 'master' })
local ctx = { session_id = sid, user_id = 'master', role = 'master' }
local function dispatch(name, params, raw) return tools.dispatch(memory, name, params, 'master', ctx, raw) end
-- ONE REAL RUN BLOCK: the route a model's script takes, and the value the script itself received.
local function script(code)
  local result = tools.dispatch(memory, 'codemode', { code = code }, 'master', ctx)
  check(type(result) == 'table' and result.ok == true,
    'the run block ran: ' .. tostring(type(result) == 'table' and (result.error or json.encode(result)) or result):sub(1, 600))
  local item = result.items and result.items[1]
  check(type(item) == 'table' and type(item.text) == 'string', 'the run block answered text')
  local ok, decoded = pcall(json.decode, item.text)
  check(ok and type(decoded) == 'table', 'the run block answered JSON: ' .. tostring(item.text):sub(1, 300))
  return decoded, result
end
local here = tostring(nodes.node_name() or '')
check(here ~= '', 'this node resolves to a name, so the node field can be held against it')

-- 1. The direct call: the allow-list, and the command's own answer.
local direct = dispatch('bash', { command = 'echo hi' })
check(#outside(direct) == 0, 'a direct command answers nothing outside the allow-list: '
  .. table.concat(outside(direct), ','))
check(direct.stdout == 'hi\n' and direct.code == 0 and direct.ok == true, 'and it is the command output')

-- 2. A command that settles inside its wait, in a script: the same allow-list.
local inline = script('text(JSON.stringify(await tools.bash({command:"echo hi"})));')
check(#outside(inline) == 0, 'the script answer is inside the allow-list too: '
  .. table.concat(outside(inline), ','))
check(inline.stdout == 'hi\n' and inline.code == 0 and inline.ok == true, 'with the same output and code')

-- 3. A handle that is STILL PENDING is untouched: none of this is a door into the pending shape.
local pending = script('const h = await tools.bash({command:"sleep 3; echo done", wait_s:0});'
  .. ' text(JSON.stringify(h));')
check(pending.state == 'pending' and type(pending.op) == 'string' and pending.op ~= '',
  'a slow command answers a handle: ' .. json.encode(pending):sub(1, 240))
for _, key in ipairs({ 'stdout_path', 'stderr_path', 'log_path', 'progress', 'next', 'waited_s', 'tool' }) do
  check(pending[key] ~= nil, 'a pending handle keeps a field the allow-list would have dropped: ' .. key)
end
check(pending.tool == 'bash', 'and the tool it belongs to: ' .. tostring(pending.tool))
local kept_pending = #keys(pending)
check(kept_pending >= 10, 'the pending answer is the whole handle, not a slimmed one: '
  .. kept_pending .. ' fields')

-- 4. THE POINT: the same command, settled by wait(op), answers the CALL and not the record.
local settled = script('const h = await tools.bash({command:"sleep 3; echo done", wait_s:0});'
  .. ' const r = await wait(h.op, {wait_s:60}); text(JSON.stringify(r));')
check(#outside(settled) == 0, 'the settled entry carries nothing outside the allow-list: '
  .. table.concat(outside(settled), ','))
local settled_bytes = #json.encode(settled)
check(settled_bytes < 812, 'and it is at least half the size of the 1,624 bytes this answered on the base: '
  .. settled_bytes .. ' bytes in ' .. #keys(settled) .. ' fields')
check(#keys(settled) <= 25, 'which is a caller\'s fields, not a record\'s (' .. #keys(settled) .. ')')
check(settled.state == 'done', 'the entry says it is done: ' .. tostring(settled.state))
check(type(settled.op) == 'string' and settled.op ~= '', 'and which handle it is: ' .. tostring(settled.op))
check(settled.tool == 'bash', 'and which tool answered: ' .. tostring(settled.tool))
-- WHERE IT RAN IS NOT A RECORD DETAIL ANY MORE (mission remote-bash-runs-in-the-project, point C of the bash
-- contract): on a peer call the directory is on another machine, so a settled entry that dropped it left the
-- caller with an exit code and no idea which tree it came from.
check(type(settled.effective_cwd) == 'string' and type(settled.cwd_source) == 'string',
  'and where it ran: ' .. tostring(settled.effective_cwd) .. ' (' .. tostring(settled.cwd_source) .. ')')
check(settled.stdout == 'done\n' and settled.code == 0 and settled.ok == true,
  'the command output arrives: ' .. json.encode(settled):sub(1, 240))
for _, key in ipairs({ 'timing', 'owner_boot', 'owner', 'session', 'containment',
    'cpu_priority', 'stdout_path', 'stderr_path', 'process_exit_code', 'output_streams_closed',
    'state_name', 'last_output_elapsed_ms' }) do
  check(settled[key] == nil, 'a record field reached the script: ' .. key)
end
check(type(settled.operation_id) == 'string' and settled.operation_id ~= '',
  'and the pointer to the rest is still in it')

-- 4b. The node a LOCAL answer names (item 3 of the mission, measured rather than assumed: 12 bytes on a
--     261-byte direct answer here, 15 on a node called \`avell\`). Held after the shape, because the shape
--     is what this mission is about; the node is the field that stops "where did this run" from being
--     answered by an absent key.
check(direct.node == here, 'a local answer names the node it ran on: ' .. tostring(direct.node)
  .. ' (this node is ' .. here .. ')')
check(inline.node == here, 'a script answer names it too: ' .. tostring(inline.node))
check(settled.node == here, 'and so does a settled local answer: ' .. tostring(settled.node))
check(direct.stdin == nil and direct.timing == nil, 'and nothing else was added to it')

-- 5. Nothing was dropped: the operation record still answers every field the answer stopped carrying.
-- Since peer-is-local P2 the operation tool is retired: the full record is the node's own, read through the supervisor
-- (lua/core/tools.lua M.supervise, the internal owner the node's callers use), never by a model.
local started = script('const h = await tools.bash({command:"sleep 1; echo later", wait_s:0});'
  .. ' await wait(h.op, {wait_s:60}); text(JSON.stringify({op: h.op}));')
local record = tools.supervise(memory, { action = 'status', id = started.op, wait_ms = 0 }, 'master', ctx) or {}
for _, key in ipairs({ 'timing', 'owner_boot', 'effective_cwd', 'stdout_path', 'stderr_path',
    'containment', 'cpu_priority', 'session' }) do
  check(record[key] ~= nil, 'the record still answers a field the entry stopped carrying: ' .. key)
end
check(type(record.timing) == 'table' and type(record.timing.total_ms) == 'number',
  'the phase breakdown is on the record, where a reader asks for it')
check(#outside(record) > 15, 'and the record is untouched by the allow-list: ' .. #keys(record) .. ' fields')

-- 6. A handle nobody waited for settles, and the row that announces it is the same shape.
local orphan = script('const h = await tools.bash({command:"sleep 1; echo nobody watched", wait_s:0});'
  .. ' text(JSON.stringify(h));')
-- Observe only the underlying operation; leave the handle unread for the very next script.
local status = tools.supervise(memory, { action = 'status', id = orphan.op, wait_ms = 2600 }, 'master', ctx) or {}
check(status.settled == true, 'the un-waited operation settled before announcement: ' .. json.encode(status):sub(1, 300))
local announced = select(2, script('text(JSON.stringify({ok:true}));'))
local rows = type(announced) == 'table' and type(announced.pending_settled) == 'table'
  and announced.pending_settled or {}
local row
for _, entry in ipairs(rows) do if type(entry) == 'table' and entry.op == orphan.op then row = entry end end
check(row ~= nil, 'the un-waited handle is announced next time: ' .. json.encode(rows):sub(1, 300))
check(#outside(row) == 0, 'the announced row is the same allow-listed shape: '
  .. table.concat(outside(row), ','))
check(row.state == 'done' and row.stdout == 'nobody watched\n' and row.code == 0 and row.ok == true,
  'and it is the answer itself: ' .. json.encode(row):sub(1, 300))
-- Where it ran is the one launch fact an announced row keeps as well (mission
-- remote-bash-runs-in-the-project, point C): clocks and ownership stay on the record.
check(row.timing == nil and row.owner == nil and type(row.effective_cwd) == 'string',
  'not the record behind it, but where it ran: ' .. tostring(row.effective_cwd))
check(type(row.result_sha256) == 'string', 'with its retained hash for results.get()')

-- 7. The note built from the COMMAND survives the handle (parity with the direct path): the command text
--    travels with the handle, so a resumed call says what a direct one says.
local TREE = host.getenv('WASM_AGENT_LUA_ROOT') or '.'
local replaced = script('const h = await tools.bash({command:"rg -rn run_tool_schema ' .. TREE
  .. '/lua/core/raw_code.lua", wait_s:0}); const r = await wait(h.op, {wait_s:60}); text(JSON.stringify(r));')
check(#outside(replaced) == 0, 'a settled answer with a note is still inside the allow-list: '
  .. table.concat(outside(replaced), ','))
check(tostring(replaced.note):find('--replace', 1, true) ~= nil,
  'the rg --replace note arrives on a RESUMED call too: ' .. tostring(replaced.note))
check(type(replaced.stdout) == 'string' and #replaced.stdout > 0, 'and the output is still delivered')

-- 8. showCall - the view the operator reads in chat - keeps the shape of the call it shows. A `wait` call
--    is NOT an admitted call (only tools are), so showCall never shows a settled wait entry: it shows the
--    CALL, whose evidence is the answer section 1-2 just held to the allow-list. showCall only MARKS a
--    call; the view is materialised when the script ends (lua/core/codemode_view.lua, M.finish).
local marked = tools.dispatch(memory, 'codemode', { code =
  'const a = await tools.bash({command:"echo shown"}); await showCall({version:1, call:1}); return {ok:true};' },
  'master', ctx)
check(type(marked) == 'table' and marked.ok == true,
  'the showCall script ran: ' .. tostring(type(marked) == 'table' and (marked.error or marked.status) or marked))
local shown = type(marked.shown) == 'table' and marked.shown[1] or nil
check(type(shown) == 'table' and type(shown.result) == 'table',
  'showCall materialised the command call: ' .. json.encode(type(marked) == 'table' and marked.shown or {}):sub(1, 300))
local shown_text = json.encode(shown.result)
check(shown_text:find('timing', 1, true) == nil,
  'the view of a command call carries no operation timing: ' .. shown_text:sub(1, 300))
-- The view keeps where the command ran, for the same reason the answer does (mission
-- remote-bash-runs-in-the-project, point C); the clocks and the record's bookkeeping stay out.
check(shown_text:find('effective_cwd', 1, true) ~= nil, 'and it says where the command ran: ' .. shown_text:sub(1, 300))
check(shown_text:find('shown', 1, true) ~= nil, 'and it is the command\'s own answer: ' .. shown_text:sub(1, 300))

-- 9. The fields that say WHY a call never ran, and whether it settled, stay: the mission's own narrowed
--    run caught these missing (scripts/test-codemode-queue-timeout.lua read queue_state, queue_waited_ms
--    and settled off a settled entry and lost them - the allow-list dropped them for BOTH producers).
--    Pinned on a unit answer so a later edit to the list cannot quietly take them away again.
local never_ran = { stdout = '', stderr = '', code = -1, ok = false, settled = true,
  queue_state = 'timed_out', queue_waited_ms = 4200, blocked_on = { kind = 'file_lock' },
  blocked_note = 'waiting on a file lock', operation_id = 'op-never-ran' }
local slim_never = bash_result.slim_for('bash', {}, never_ran)
for _, key in ipairs({ 'queue_state', 'queue_waited_ms', 'blocked_on', 'blocked_note', 'settled', 'ok', 'code' }) do
  check(slim_never[key] ~= nil, 'the answer keeps the field that says why it never ran: ' .. key)
end
check(slim_never.queue_state == 'timed_out' and slim_never.settled == true
  and slim_never.queue_waited_ms == 4200, 'with its values intact: ' .. json.encode(slim_never):sub(1, 240))

print(json.encode({ ok = true, checks = checks, settled_bytes = settled_bytes,
  settled_fields = #keys(settled), pending_fields = kept_pending, node = here }))
