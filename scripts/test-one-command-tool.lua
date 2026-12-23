-- ONE COMMAND TOOL (bash contract step 5, brief one-command-tool; Victor 29/11 + 30/11 + 15/12 "finish it all").
--
-- A model is given ONE command tool, bash, and ONE handle: bash({..., wait_s:0}) answers {state:"pending", op} at
-- once, and the op is resumed with wait(op), paged with read(op, {offset, limit, stream}), stopped with cancel(op)
-- and listed with pending() - on this node and on a peer, through the same calls. What this row pins, each part
-- measured red on the base (origin/main 7f4e0a067 + the wake-inbox merge 419efdb9) before it was written:
--   1. a 90 s command: ONE wait, ONE result, zero polls (the base answered state:"pending" after the 60 s default);
--   2. read(op) is `operation read` on the same op, page for page, and tools.read_op is the same call (the base
--      had no read global: ReferenceError);
--   3. the two-node table: the same calls on a scratch peer's handle answer the same as on a local one, except
--      node (the base had no read; wait and cancel already routed by the record);
--   4. one failure rule: wait(op) on a command that exited non-zero THROWS as the direct call does, an expected
--      no returns, nothrow on the start or on the wait returns (the base RETURNED the failure);
--   5. `operation` is no tool (mission peer-is-local P2 closed the 2027-01-31 window early, Victor 16/12): in no list
--      and no catalogue, refused by name by the dispatcher, and a script is told the handle spelling by describeTool;
--   6. hints name read(op), not operation {action="read"};
--   7. the blocking wait keeps its bounds: a stopped run ends it, an op that never moves ends it by name.
-- Hermetic: a scratch home, local commands, the peer is this process's own wa_peer_dispatch over a relay
-- stand-in (the two-node fixture of scripts/test-remote-pending.lua). No network, no model.
if not host then error('this test runs under the node (WA_SCRIPT), not plain Lua') end
local json = dofile('lua/vendor/json.lua')
local function refuse(why) print('REFUSED test-one-command-tool: ' .. why); os.exit(2) end
local why_home = dofile('scripts/lib/scratch-home.lua').guard('test-one-command-tool')
if why_home then refuse(why_home) end

local memory = dofile('lua/core/memory.lua'); memory.setup()
local tools = dofile('lua/core/tools.lua')
local policy = dofile('lua/core/codemode_policy.lua')
local pending = dofile('lua/core/codemode_pending.lua')
local retired = dofile('lua/core/retired.lua')
local bash_result = dofile('lua/core/bash_result.lua')
dofile('lua/core/server.lua')
local sid = memory.start_session('', 'one command tool', { user_id = 'master' })
local ctx = { session_id = sid, user_id = 'master', role = 'master' }
policy.pin(memory, 'master', ctx)
local checks, failed = 0, 0
local function check(ok, label)
  if ok then checks = checks + 1 else failed = failed + 1; print('FAIL ' .. label) end
end
local function has(text, needle) return type(text) == 'string' and text:find(needle, 1, true) ~= nil end
local function run(code) return tools.dispatch(memory, 'codemode', { code = code }, 'master', ctx) end
local function value_of(result)
  local item = type(result) == 'table' and result.items and result.items[1]
  local text = type(item) == 'table' and item.text or nil
  local ok, decoded = pcall(json.decode, text or '')
  if ok and type(decoded) == 'table' then return decoded end
  return { unreadable = json.encode(result):sub(1, 900) }
end
local ONLY = host.getenv('WA_ONE_COMMAND_ONLY') or ''
local function part(n) return ONLY == '' or ONLY:find(tostring(n), 1, true) ~= nil end
if ONLY ~= '' then
  local skipped = {}
  for n = 1, 7 do if not part(n) then skipped[#skipped + 1] = n end end
  if #skipped == 7 then refuse('WA_ONE_COMMAND_ONLY selected no parts (expected 1-7)') end
  if #skipped > 0 then print('SKIP parts ' .. table.concat(skipped, ',') .. ': WA_ONE_COMMAND_ONLY=' .. ONLY) end
end

-- 1. A 90 s COMMAND: one wait, one result, zero polls.
if part(1) then
  local started = os.time()
  local long = run('const h = await tools.bash({command:"sleep 90; echo done-after-90", wait_s:0});'
    .. ' const r = await wait(h.op);'
    .. ' text(JSON.stringify({handle: h.state, state: r.state, code: r.code, stdout: r.stdout}));')
  local got = value_of(long)
  local took = os.time() - started
  check(got.handle == 'pending', '1: bash({wait_s:0}) answers a handle at once: ' .. json.encode(got):sub(1, 300))
  check(got.state == 'done' and got.code == 0 and has(got.stdout, 'done-after-90'),
    '1: ONE wait answers the result, not a pending entry: ' .. json.encode(got):sub(1, 300))
  check(took >= 89, '1: and it really waited the 90 s: ' .. took .. ' s')
  local waits = 0
  for _, call in ipairs(long.calls or {}) do if call.name == 'wait' then waits = waits + 1 end end
  check(type(long.calls) == 'table' and #long.calls == 1, '1: one call in the script, the bash; the wait is a global, no poll loop: '
    .. json.encode(long.calls or {}):sub(1, 300))
end

-- 2. read(op) IS the supervisor's read, page for page; tools.read_op is the same call.
if part(2) then
  local parity = run('const h = await tools.bash({command:"seq 1 3000; seq 1 40 >&2", wait_s:0});'
    .. ' const op = h.op || h.operation_id; if (h.state === "pending") await wait(op);'
    .. ' const asks = [{}, {offset:100, limit:50}, {stream:"stderr"}, {stream:"stderr", offset:5, limit:7}, {offset:13000, limit:24576}];'
    .. ' const out = [];'
    .. ' for (const a of asks) {'
    .. '   const mine = await read(op, a);'
    .. '   const alias = await tools.read_op(op, a);'
    .. '   out.push({a, mine, alias});'
    .. ' }'
    .. ' let bad; try { await read(op, {offest: 3}); } catch (e) { bad = String(e && e.message || e); }'
    .. ' let badStream; try { await read(op, {stream: "both"}); } catch (e) { badStream = String(e && e.message || e); }'
    .. ' text(JSON.stringify({op, out, bad, badStream}));')
  local got = value_of(parity)
  check(type(got.out) == 'table' and #got.out == 5, '2: five pages were read: ' .. json.encode(got):sub(1, 400))
  for index, row in ipairs(got.out or {}) do
    -- The supervisor's own page for the same ask (lua/core/tools.lua supervise; the `operation` tool is retired).
    local ask = { action = 'read', id = got.op }
    for key, value in pairs(type(row.a) == 'table' and row.a or {}) do ask[key] = value end
    row.theirs = tools.supervise(memory, ask, 'master', ctx) or {}
    for _, key in ipairs(bash_result.PAGE_FIELDS) do
      check(json.encode(row.mine[key]) == json.encode(row.theirs[key]),
        '2.' .. index .. ': read(op) ' .. key .. ' is the supervisor read\'s: ' .. json.encode(row.mine[key]):sub(1, 80)
          .. ' vs ' .. json.encode(row.theirs[key]):sub(1, 80))
    end
    check(json.encode(row.mine) == json.encode(row.alias), '2.' .. index .. ': tools.read_op answers the same page')
    check(row.mine.op == got.op, '2.' .. index .. ': and names the handle it read')
    check(type(row.mine.content) == 'string', '2.' .. index .. ': with content')
  end
  check(has(got.bad, 'read_unknown_option') and has(got.bad, 'offest'), '2: an undeclared option is refused by name: ' .. tostring(got.bad))
  check(has(got.badStream, 'invalid_read_stream'), '2: a stream that is not stdout/stderr is refused by name: ' .. tostring(got.badStream))
  -- The structured refusal already knew the ceiling. An uncaught read lost it in the
  -- model-facing message and fix, sending the caller to a different tool's schema.
  local ceiling = bash_result.VIEW.stdout.page
  for _, name in ipairs({'read', 'tools.read_op'}) do
    local call = name .. '(' .. json.encode(got.op) .. ', {offset: 2, limit: '
    local bad = run('return await ' .. call .. (ceiling + 1) .. '})')
    check(bad.code == 'invalid_read_limit' and has(bad.message, tostring(ceiling)),
      '2: ' .. name .. ' names the limit in its error: ' .. tostring(bad.message))
    check(has(bad.fix, tostring(ceiling)) and has(bad.fix, 'next_offset'),
      '2: ' .. name .. ' tells the caller how to page: ' .. tostring(bad.fix))
    local page = value_of(run('text(JSON.stringify(await ' .. call .. ceiling .. '})))'))
    check(page.offset == 2 and page.op == got.op and page.content and page.content:sub(1, 1) == '2',
      '2: ' .. name .. ' resumes the same output at the same cursor with the advertised maximum')
  end
end

-- 3. PEERS ARE THE SAME CALL: the same table of calls on a local handle and on a scratch peer's.
if part(3) then
  local peer_caller = { node_id = 'oct-scratch-peer', role = 'master' }
  local peer_ctx = { session_id = 'peer:oct-scratch-peer', user_id = 'master' }
  local function locally(name, params, raw) return tools.dispatch(memory, name, params, 'master', ctx, raw) end
  -- P3 (mission peer-is-local): a peer's bash is bash with its node - the dispatch closure's fourth argument.
  local function relay(name, params, raw, node)
    if node == nil then return locally(name, params, raw) end
    if name == 'bash' then
      -- wait_s = 1 stands for the transport's hold, so the peer answers a handle as a 0 s local wait does. The answer
      -- enters this node the way the remote arm lets it in: its op named by the node (lua/core/handle.lua).
      local answer = wa_peer_dispatch('bash', { command = params.command, wait_s = 1 }, peer_caller, 'master')
      if type(answer) == 'table' then answer.node = node end
      return pending.handle_owner.qualify_answer(answer, node)
    end
    return { error = 'relay_stand_in_unsupported' }
  end
  -- Every later question about a peer op goes through the handle owner to the peer's handle route; the wire between
  -- them is this process (the route itself, wa_peer_handle, is the real one).
  pending.handle_owner.peer = function(node, args)
    local answer = wa_peer_handle(args, peer_caller)
    if type(answer) == 'table' then answer.node = node end
    return answer
  end
  local command = "printf 'alpha\\nbeta\\n'; echo warn >&2; sleep 3; echo omega"
  -- Start both sides before collecting either. Keep the real sleeps and the peer's one-second hold:
  -- the early read still belongs to each launch, while all four commands can run concurrently.
  local function start_table(dispatch, tool, params, scope, node)
    local opts = { scope = scope, ctx = ctx }
    local h = pending.invoke(dispatch, opts, tool, params, json.encode(params), 0, nil, node)
    -- The command prints 'alpha\n' first and then sleeps 3 s. A read issued the instant the handle exists can land
    -- before the process has printed anything (seen under load: "" locally, "alpha\n" through the relay, whose
    -- hop is slower), so both sides read once the first 6 bytes exist - bounded, still well inside the sleep.
    local early
    for _ = 1, 40 do
      early = pending.read(dispatch, opts, h.op, { offset = 0, limit = 6 })
      if type(early) == 'table' and tonumber(early.next_offset or 0) >= 6 then break end
      if host.sleep then host.sleep(50) end
    end
    local copy = {} for k, v in pairs(params) do copy[k] = v end
    copy.command = 'echo out; echo bad >&2; sleep 2; exit 3'
    local failing = pending.invoke(dispatch, opts, tool, copy, '{}', 0, nil, node)
    return function()
      local done = pending.wait(dispatch, opts, h.op)
      local page = pending.read(dispatch, opts, h.op, { offset = 6, limit = 5 })
      local err = pending.read(dispatch, opts, h.op, { stream = 'stderr' })
      local again = pending.cancel(dispatch, opts, h.op)
      local failed_entry = pending.wait(dispatch, opts, failing.op)
      local thrown = pending.thrown(opts, failed_entry)
      return { handle = h, early = early, done = done, page = page, err = err, again = again, thrown = thrown }
    end
  end
  local collect_here = start_table(locally, 'bash', { command = command }, 'oct-local-scope')
  local collect_there = start_table(relay, 'bash', { command = command }, 'oct-peer-scope', 'oct-scratch-peer')
  local here, there = collect_here(), collect_there()
  check(here.handle.state == 'pending' and there.handle.state == 'pending',
    '3: both calls answer a handle: ' .. json.encode({ here.handle.state, there.handle.state }))
  check(there.handle.node ~= nil, '3: the peer handle names its node')
  local function same(label, a, b, keys)
    for _, key in ipairs(keys) do
      check(json.encode(a[key]) == json.encode(b[key]), '3: ' .. label .. '.' .. key .. ' is the same local and on the peer: '
        .. json.encode(a[key]):sub(1, 100) .. ' vs ' .. json.encode(b[key]):sub(1, 100))
    end
  end
  if host.getenv('WA_OCT_DEBUG') == '1' then print('DEBUG peer early: ' .. json.encode(there.early):sub(1, 500)) end
  same('read(op) while it runs', here.early, there.early, { 'stream', 'offset', 'next_offset', 'content', 'text_lossy' })
  same('wait(op)', here.done, there.done, { 'state', 'code', 'ok', 'stdout', 'stderr', 'settled' })
  same('read(op) after', here.page, there.page, { 'stream', 'offset', 'next_offset', 'content', 'available_bytes', 'text_lossy' })
  same('read(op, stderr)', here.err, there.err, { 'stream', 'offset', 'next_offset', 'content', 'available_bytes' })
  same('cancel(op) on a settled op', here.again, there.again, { 'cancelled', 'error' })
  check(has(here.done.stdout, 'omega') and here.done.state == 'done', '3: wait(op) answered the whole result: ' .. json.encode(here.done):sub(1, 200))
  check(there.page.node == there.handle.node and here.page.node == nil, '3: the peer page names its node, the local one does not')
  check(type(here.thrown) == 'table' and here.thrown.code == 3 and has(here.thrown.stderr, 'bad'),
    '3: the failure rule throws for a local handle: ' .. json.encode(here.thrown or {}):sub(1, 200))
  check(type(there.thrown) == 'table' and there.thrown.code == 3 and has(there.thrown.message, 'exited 3 on'),
    '3: and for a peer handle, naming the node: ' .. json.encode(there.thrown or {}):sub(1, 300))
end

-- 4. ONE FAILURE RULE through a script.
if part(4) then
  local function probe(code)
    local got = value_of(run('try { ' .. code .. ' } catch (e) { text(JSON.stringify({threw:true, code:e.code, stdout:e.stdout, stderr:e.stderr,'
      .. ' command:e.command, message:String(e && e.message || e)})); }'))
    return got
  end
  local thrown = probe('const h = await tools.bash({command:"echo out; echo err >&2; sleep 1; exit 3", wait_s:0}); const r = await wait(h.op); text(JSON.stringify({returned:true, code:r.code}));')
  check(thrown.threw == true and thrown.code == 3 and has(thrown.stdout, 'out') and has(thrown.stderr, 'err') and has(thrown.command, 'exit 3'),
    '4: wait(op) on a failed command throws code, stdout, stderr, command: ' .. json.encode(thrown):sub(1, 400))
  check(has(thrown.message, 'exited 3'), '4: with the direct call\'s message: ' .. tostring(thrown.message):sub(1, 200))
  local direct = probe('const r = await tools.bash({command:"echo out; echo err >&2; exit 3"}); text(JSON.stringify({returned:true}));')
  check(direct.threw == true and direct.code == 3, '4: (the direct call throws the same)')
  local no = probe('const h = await tools.bash({command:"sleep 1; grep zzz /dev/null", wait_s:0}); const r = await wait(h.op); text(JSON.stringify({returned:true, code:r.code}));')
  check(no.returned == true and no.code == 1, '4: an expected no returns code 1: ' .. json.encode(no):sub(1, 200))
  local quiet = probe('const h = await tools.bash({command:"sleep 1; exit 4", wait_s:0, nothrow:true}); const r = await wait(h.op); text(JSON.stringify({returned:true, code:r.code}));')
  check(quiet.returned == true and quiet.code == 4, '4: nothrow on the start returns: ' .. json.encode(quiet):sub(1, 200))
  local quiet2 = probe('const h = await tools.bash({command:"sleep 1; exit 5", wait_s:0}); const r = await wait(h.op, {nothrow:true}); text(JSON.stringify({returned:true, code:r.code}));')
  check(quiet2.returned == true and quiet2.code == 5, '4: nothrow on the wait returns: ' .. json.encode(quiet2):sub(1, 200))
  local batch = probe('const a = await tools.bash({command:"sleep 1; echo ok", wait_s:0}); const b = await tools.bash({command:"sleep 1; exit 6", wait_s:0}); await wait([a.op, b.op]); text(JSON.stringify({returned:true}));')
  check(batch.threw == true and batch.code == 6, '4: a list wait throws its failed command, as Promise.all of direct calls does: ' .. json.encode(batch):sub(1, 200))
  local fine = probe('const h = await tools.bash({command:"sleep 1; echo fine", wait_s:0}); const r = await wait(h.op); text(JSON.stringify({returned:true, code:r.code, stdout:r.stdout}));')
  check(fine.returned == true and fine.code == 0, '4: exit 0 returns: ' .. json.encode(fine):sub(1, 200))
  -- A fast command can settle inline with operation_id and no op; do not test wait(undefined).
  local bad = probe('const h = await tools.bash({command:"true", wait_s:0}); await wait(h.op||h.operation_id, {nothrow:"yes"}); text(JSON.stringify({returned:true}));')
  check(bad.threw == true and has(bad.message, 'invalid_nothrow'), '4: a nothrow that is not a boolean is refused by name: ' .. json.encode(bad):sub(1, 200))
  local unknown = probe('const h = await tools.bash({command:"true", wait_s:0}); await wait(h.op||h.operation_id, {timeout:3}); text(JSON.stringify({returned:true}));')
  check(unknown.threw == true and has(unknown.message, 'wait_unknown_option'), '4: an undeclared wait option is refused by name: ' .. json.encode(unknown):sub(1, 200))
end

-- 5. THE MODEL SURFACE: `operation` is no tool anywhere, and every reader of the name is told the handle spelling.
if part(5) then
  local listed = {}
  for _, item in ipairs(tools.all('master', ctx, memory)) do listed[item['function'].name] = true end
  local catalogued = {}
  for _, item in ipairs(tools.catalog('master')) do catalogued[item['function'].name] = true end
  check(not listed.operation, '5: the model\'s tool list (tools.all) has no operation')
  check(not catalogued.operation, '5: nor the node\'s catalogue')
  local direct = tools.dispatch(memory, 'operation', { action = 'list' }, 'master', ctx)
  check(type(direct) == 'table' and direct.error == retired.text('operation') and direct.effect == 'none',
    '5: the dispatcher refuses it by name: ' .. json.encode(direct):sub(1, 200))
  check(has(retired.text('operation'), 'wait(op)') and has(retired.text('operation'), 'read(op')
    and has(retired.text('operation'), 'bash({command, wait_s:0})') and not has(retired.text('operation'), '\n'),
    '5: with one line that names the handle spelling: ' .. tostring(retired.text('operation')))
  local seen = value_of(run('const all = await searchTools("*", {limit:200}); const hit = await searchTools("operation");'
    .. ' let threw = false; try { await tools.operation({action:"list"}); } catch (e) { threw = String(e && e.message || e); }'
    .. ' const d = await describeTool("operation");'
    .. ' text(JSON.stringify({listed: all.map(t => t.name), hits: hit.map(t => t.name), threw: threw, described: JSON.stringify(d)}));'))
  local in_listing = false
  for _, name in ipairs(seen.listed or {}) do if name == 'operation' then in_listing = true end end
  check(type(seen.listed) == 'table' and #seen.listed > 5 and not in_listing, '5: searchTools("*") lists no operation: ' .. json.encode(seen):sub(1, 300))
  check(has(seen.threw, 'retired: operation'), '5: a script that still calls it is not run: ' .. tostring(seen.threw))
  check(has(seen.described, 'retired: operation'), '5: and describeTool answers the one line: ' .. tostring(seen.described):sub(1, 300))
  local described = value_of(run('const e = await searchTools("select:read_op"); const g = await searchTools("read"); text(JSON.stringify({e: e[0], names: g.map(x => x.name), globals: g.filter(x => x.global).length}));'))
  check(type(described.e) == 'table' and has(described.e.description, 'read(op, {offset, limit, stream})'), '5: read_op describes the read global: ' .. json.encode(described):sub(1, 300))
  check(described.globals == 0, '5: a search for "read" carries no global entry under the file tool\'s name: ' .. json.encode(described.names or described):sub(1, 200))
  local file = value_of(run('const e = await searchTools("select:read"); text(JSON.stringify({name: e[0].name, path: !!(e[0].parameters && e[0].parameters.properties && e[0].parameters.properties.path)}));'))
  check(file.name == 'read' and file.path == true, '5: and select:read is still the file tool: ' .. json.encode(file):sub(1, 200))
end

-- 6. HINTS NAME read(op).
if part(6) then
  local hint = bash_result.hint_for({ operation_id = 'op-1', stdout = string.rep('x', 10) .. '\n[5 bytes elided by the host: this view keeps the first 8 and last 2 of 15 bytes, and the whole stream is in the operation\'s output file]\nxx',
    stdout_truncated = true, stdout_elided_bytes = 5 })
  check(has(hint, 'read("op-1", {stream:"stdout", offset:8})') and not has(hint, 'operation {'), '6: the cut names read(op): ' .. tostring(hint))
  local peer = bash_result.hint_for({ operation_id = 'op-2', node = 'some-peer', stdout = 'abc', stdout_truncated = true, stdout_elided_bytes = 9 })
  check(has(peer, 'node:"some-peer"'), '6: and on a peer\'s answer, the node it lives on: ' .. tostring(peer))
  local raw = host.exec("grep -rn 'operation {action=\"read\"' lua/core 2>/dev/null | grep -v '^[^:]*:[0-9]*: *--' | head -5; echo END", '', 20)
  local tree = type(raw) == 'string' and (function() local ok, v = pcall(json.decode, raw) return ok and v or { stdout = raw } end)() or raw
  local said = type(tree) == 'table' and tostring(tree.stdout or tree.output or '') or tostring(tree)
  check(said:gsub('%s+', '') == 'END', '6: no model-facing string in lua/core spells operation {action="read"}: ' .. said:sub(1, 300))
end

-- 7. THE BLOCKING WAIT KEEPS ITS BOUNDS.
if part(7) then
  local function locally(name, params, raw) return tools.dispatch(memory, name, params, 'master', ctx, raw) end
  local opts = { scope = 'oct-bounds', ctx = ctx }
  local quiet = pending.invoke(locally, opts, 'bash', { command = 'sleep 60' }, '{}', 0)
  -- The quiet clock starts after the first pass and is checked only between passes. Scale both
  -- on this fixture's copy: 100 ms passes, 200 ms of real silence, not two 5 s passes.
  local real_getenv, real_pass = host.getenv, pending.BLOCK_PASS_MS
  pending.BLOCK_PASS_MS = 100
  host.getenv = function(key)
    if key == 'WASM_AGENT_CODEMODE_WAIT_FULL_MS' then return '10' end
    if key == 'WASM_AGENT_CODEMODE_WAIT_ANSWERS' then return '2' end
    return real_getenv(key)
  end
  local t0 = os.time()
  local ok, err = pcall(pending.wait, locally, opts, quiet.op)
  host.getenv, pending.BLOCK_PASS_MS = real_getenv, real_pass
  check(not ok and has(tostring(err), pending.WAIT_BOUND_CODE), '7: an op that never moves ends the blocking wait by name: ' .. tostring(err):sub(1, 200))
  check(os.time() - t0 < 30, '7: at the quiet bound, not at the op\'s end: ' .. (os.time() - t0) .. ' s')
  local real_cancel = host.run_cancelled
  host.run_cancelled = function() return json.encode({ cancelled = true }) end
  local t1 = os.time()
  local stopped = pending.wait(locally, opts, quiet.op)
  host.run_cancelled = real_cancel
  check(type(stopped) == 'table' and stopped.state == 'pending' and os.time() - t1 < 10, '7: a stopped run ends the blocking wait at once: ' .. json.encode(stopped):sub(1, 200))
  local poll = pending.wait(locally, opts, quiet.op, { wait_s = 0 })
  check(type(poll) == 'table' and poll.state == 'pending', '7: wait_s:0 is still a poll')
  pending.cancel(locally, opts, quiet.op)
end

print(('one command tool: %d check(s), %d failed'):format(checks, failed))
if failed > 0 then os.exit(1) end
