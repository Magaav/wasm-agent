-- factory-boring item 29 (operator APPROVED 14/12): `node_update` stays direct-call only, but inside a code-mode
-- script `tools.node_update(args)` no longer just refuses - it runs NOTHING and files ONE operator request in the
-- approval queue (lua/core/approve.lua), answering {state:'waiting_operator', request:<id>}. This row pins:
--   1. the script call files exactly one request and runs nothing (the direct dispatcher is never reached);
--   2. a repeat from the same session with the same args answers the same id and files nothing new;
--   3. the operator's approval (`/approve send <id>`) runs the ordinary direct call with exactly the filed args
--      (a stubbed dispatcher records them) and schedules ONE wake for the requesting session;
--   4. a denial (`/approve reject <id> <note>`) runs nothing and answers the session by name (operator_denied);
--   5. a guest role and a child (worker) session cannot file one - refused by name, nothing filed.
-- Hermetic: its own scratch home; no peer is asked and no real node_update runs (the dispatcher is stubbed).
local guard = dofile('scripts/lib/test-home-guard.lua')
local reason = guard.reason({ home = os.getenv('WASM_AGENT_HOME') or '',
  scratch = os.getenv('GATE_ROOT') or os.getenv('TMPDIR') or '' })
if reason then error('this test refuses to run (' .. reason .. ')') end

local json = dofile('lua/vendor/json.lua')
local memory = dofile('lua/core/memory.lua'); memory.setup()
dofile('lua/core/selfloop.lua').setup()
local tools = dofile('lua/core/tools.lua'); local policy = dofile('lua/core/codemode_policy.lua')
local approve = dofile('lua/core/approve.lua')
local sid = memory.start_session('', 'node update request', { user_id = 'master' })
local ctx = { session_id = sid, user_id = 'master' }; policy.pin(memory, 'master', ctx)
local checks = 0
local function check(ok, message) checks = checks + 1; if not ok then error(message, 2) end end
local function run(code, c, role) return tools.dispatch(memory, 'codemode', { code = code }, role or 'master', c or ctx) end
local function value_of(result)
  local ok, value = pcall(json.decode, tostring(result.value))
  return ok and value or nil
end
local function count() return #approve.requests() end
local function wakes(id)
  local raw = host.sql_query('SELECT session_id, prompt FROM self_wakes WHERE id=?',
    json.encode({ 'handle:operator-request:' .. id }))
  return type(raw) == 'string' and json.decode(raw) or raw
end
local function recorder() local io = { said = {} }; io.say = function(t) io.said[#io.said + 1] = tostring(t) end; return io end

-- 1. the script call files exactly one request and runs nothing
local ASK = "return await tools.node_update({node:'peer-nowhere', action:'request', reason:'row 29 first'})"
local first_run = run(ASK)
local first = value_of(first_run)
check(first_run.ok == true and type(first) == 'table', 'the script must run: ' .. json.encode(first_run):sub(1, 600))
check(first.state == 'waiting_operator' and tostring(first.request):match('^req%-'), 'answers waiting_operator + id: ' .. json.encode(first))
check(first.effect == 'none', 'the filing is no effect: ' .. json.encode(first))
check(count() == 1, 'exactly one request filed: ' .. count())
local row = approve.requests()[1]
check(row.session_id == sid and row.tool == 'node_update' and row.args.node == 'peer-nowhere'
  and row.args.reason == 'row 29 first', 'the request holds the exact args and the session: ' .. json.encode(row))

-- 2. a repeat is idempotent
local again = value_of(run(ASK))
check(again.request == first.request and again.state == 'waiting_operator' and again['repeat'] == true,
  'a repeat answers the same id: ' .. json.encode(again))
check(count() == 1, 'a repeat files nothing new: ' .. count())

-- 3. approval runs the direct call with exactly those args, and wakes the session once
local ran = {}
local stub = { dispatch = function(name, args, c)
  ran[#ran + 1] = { name = name, args = args, ctx = c }
  return { ok = true, record = 'rec-stub', node = args.node }
end }
local io = recorder()
local decided = approve.run('/approve send ' .. first.request, io, { request_opts = stub })
check(#ran == 1 and ran[1].name == 'node_update', 'approval ran the direct call once: ' .. json.encode(ran))
check(json.encode(ran[1].args) == json.encode(row.args), 'with exactly the filed args: ' .. json.encode(ran[1].args))
check(ran[1].ctx.session_id == sid and ran[1].ctx.role == 'master', 'as the requesting session: ' .. json.encode(ran[1].ctx))
check(type(decided) == 'table' and decided.state == 'approved' and decided.outcome.record == 'rec-stub', 'recorded: ' .. json.encode(decided))
local woken = wakes(first.request)
check(type(woken) == 'table' and #woken == 1 and woken[1].session_id == sid
  and tostring(woken[1].prompt):find('rec-stub', 1, true), 'one wake with the outcome: ' .. json.encode(woken))
local settled = value_of(run(ASK))
check(settled.request == first.request and settled.state == 'approved', 'a repeat after approval answers it: ' .. json.encode(settled))
check(#ran == 1 and count() == 1, 'and runs nothing again')
local twice = approve.decide_request(first.request, true, nil, stub)
check(twice.ok == false and twice.error == 'operator_request_settled' and #ran == 1, 'a second approval runs nothing: ' .. json.encode(twice))

-- 4. a denial answers the session by name
local second = value_of(run("return await tools.node_update({node:'peer-nowhere', reason:'row 29 second'})"))
check(second.state == 'waiting_operator' and second.request ~= first.request and count() == 2, 'new args, new request: ' .. json.encode(second))
local denied = approve.run('/approve reject ' .. second.request .. ' not today', recorder(), { request_opts = stub })
check(denied.state == 'denied' and #ran == 1, 'a denial runs nothing: ' .. json.encode(denied))
local dw = wakes(second.request)
check(type(dw) == 'table' and #dw == 1 and tostring(dw[1].prompt):find('operator_denied', 1, true)
  and tostring(dw[1].prompt):find(second.request, 1, true) and tostring(dw[1].prompt):find('not today', 1, true),
  'the session is woken with operator_denied, the id and the note: ' .. json.encode(dw))
local after = run("try { return await tools.node_update({node:'peer-nowhere', reason:'row 29 second'}) } catch (e) { return String(e && e.message || e) }")
check(tostring(after.value):find('operator_denied', 1, true) ~= nil, 'a repeat answers the denial by name: ' .. tostring(after.value):sub(1, 400))

-- 5. guest and child cannot file one
local guest = approve.file_request(ctx, 'guest', 'node_update', { node = 'peer-nowhere' })
check(guest.error == 'operator_request_not_allowed', 'a guest is refused: ' .. json.encode(guest))
local child_sid = memory.start_session('', 'child', { user_id = 'master' })
local child_ctx = { session_id = child_sid, user_id = 'master', subagent = { allowed = { 'read' } } }
local child = approve.file_request(child_ctx, 'master', 'node_update', { node = 'peer-nowhere' })
check(child.error == 'operator_request_not_allowed' and child.reason == 'a child session', 'a child is refused: ' .. json.encode(child))
local unknown = approve.file_request(ctx, 'master', 'integrate', {})
check(unknown.error == 'operator_request_not_requestable', 'only REQUESTABLE tools file: ' .. json.encode(unknown))
check(count() == 2, 'nothing filed by the refusals: ' .. count())
-- other direct-call-only tools still refuse inside a script, unchanged
local other = run("try { await tools.session_debug({}); return 'ran' } catch (e) { return String(e && e.message || e) }")
check(tostring(other.value):find('codemode_target_not_available', 1, true) ~= nil and count() == 2,
  'session_debug still refuses, filing nothing: ' .. tostring(other.value):sub(1, 300))

-- 6. the command line decides only as the operator: process lineage, not the environment (review 14/12)
local function tree(procs)
  return function(path)
    local pid, file = path:match('^/proc/([^/]+)/(%a+)$')
    local p = procs[pid]; if not p then return nil end
    if file == 'stat' then return pid .. ' (' .. p.base .. ') S ' .. p.ppid .. ' 1 1 ' .. p.tty .. ' 0' end
    return p.argv
  end
end
local noenv = function() return nil end
local operator = tree({ self = { base = 'wa', ppid = 50, tty = 34816 }, ['50'] = { base = 'bash', ppid = 40, tty = 34816, argv = 'bash\0' },
  ['40'] = { base = 'foot', ppid = 1, tty = 0, argv = '/usr/bin/foot\0' } })
check(approve.who_asks(operator, noenv) == nil, 'wa approve typed at the operator\'s own shell decides')
local session = tree({ self = { base = 'wa', ppid = 60, tty = 34816 }, ['60'] = { base = 'bash', ppid = 70, tty = 34816, argv = 'bash\0-c\0wa approve send req-x\0' },
  ['70'] = { base = 'wa-operations-supervisor', ppid = 80, tty = 0, argv = '/home/v/.local/bin/wa-operations-supervisor\0' },
  ['80'] = { base = 'wa', ppid = 50, tty = 34816, argv = '/home/v/.local/bin/wa\0' }, ['50'] = { base = 'bash', ppid = 1, tty = 34816, argv = 'bash\0' } })
check(tostring(approve.who_asks(session, noenv)):find('a wa process', 1, true), 'a session\'s shell (WA_SESSION_ID unset) is refused by lineage')
local detached = tree({ self = { base = 'wa', ppid = 1, tty = 0 } })
check(tostring(approve.who_asks(detached, noenv)):find('no terminal', 1, true), 'setsid (no terminal) is refused')
check(tostring(approve.who_asks(operator, function(n) return n == 'WASM_AGENT_IN_TURN' and '1' or nil end)):find('WASM_AGENT_IN_TURN', 1, true),
  'a turn marker refuses even on an operator-looking tree')
check(tostring(approve.who_asks(function() return nil end, noenv)):find('cannot be read', 1, true), 'unknown is refused')
approve.getenv = noenv
local io6 = recorder()
local cli = approve.act_request(io6.say, nil, 'send', 'req-000000000000', nil)
check(type(cli) == 'table' and cli.error == 'operator_request_not_operator', 'the CLI path asks who_asks first: ' .. json.encode(cli))

-- 7. a master's own top-level session is the operator's surface (lua/core/authority.lua): it decides a
-- request, including its own, without a human terminal; a guest or child session stays refused.
local author = dofile('lua/core/authority.lua')
check(author.session_is_top_level_master(sid), 'the master top-level session is recognised: ' .. tostring(sid))
local guest_sid = memory.start_session('', 'guest request', { user_id = 'guest' })
check(not author.session_is_top_level_master(guest_sid), 'a guest session is not the operator surface')
local function env_for(id)
  return function(name)
    if name == 'WA_OPERATION_SESSION' or name == 'WA_SESSION_ID' then return id end
    return nil
  end
end
approve.getenv = env_for(sid)
local master_io = recorder()
local settled_cli = approve.act_request(master_io.say, nil, 'send', first.request, nil)
check(type(settled_cli) == 'table' and settled_cli.error == 'operator_request_settled',
  'a master top-level session passes the CLI gate (settled request): ' .. json.encode(settled_cli))
local third = value_of(run("return await tools.node_update({node:'peer-nowhere', reason:'row 29 top-level self'})"))
check(third.state == 'waiting_operator' and third.request ~= first.request, 'files a waiting request: ' .. json.encode(third))
local self_ok = approve.decide_request(third.request, true, nil, stub)
check(self_ok.ok == true and self_ok.request.state == 'approved' and #ran == 2,
  'the master top-level session approves its own request: ' .. json.encode(self_ok))
approve.getenv = env_for(guest_sid)
local guest_cli = approve.act_request(recorder().say, nil, 'send', third.request, nil)
check(type(guest_cli) == 'table' and guest_cli.error == 'operator_request_not_operator',
  'a guest session is refused by the CLI gate: ' .. json.encode(guest_cli))
approve.getenv = function(name)
  if name == 'WASM_AGENT_PROVENANCE' then return 'child' end
  return env_for(sid)(name)
end
local child_cli = approve.act_request(recorder().say, nil, 'send', third.request, nil)
check(type(child_cli) == 'table' and child_cli.error == 'operator_request_not_operator',
  'a child session is refused even when the env names a master session: ' .. json.encode(child_cli))
approve.getenv = noenv

print('node update request ok (' .. checks .. ' checks)')
