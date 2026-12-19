-- HANDOVER AND THE STATE VIEW (session-control A2, Victor 16/12).
--
-- A session that should take over another one's work had no way to do it: notes_read reads only the caller's own
-- notes, nothing moved a session's wakes or its op wake subscriptions, and the only read of another session was
-- its transcript (`session`). What this row pins, on the real ledger of a scratch home (no live model or node: the
-- node's stop door is replaced, so no live port is reached):
--   * session_handover({from, to}) parks `from`, copies its notes into `to` under "handed over from <from> at
--     <time>: <reason>" (from's notes archived and left as they are), moves its pending wakes, its open op
--     handles' wake subscription and its unread results to `to`, notes [Handed-over] in from and [Took-over] in
--     to, and answers the facts (run state, counts);
--   * after it only `to` is woken: the tick dispatches the moved wakes in `to`, and a wake `from` writes later is
--     held;
--   * it is refused when `to` has notes unless force (then to's notes are archived first), refused to a guest by
--     name, and refused for a session handing over to itself;
--   * session({view:"state"}) answers another session's notes, wakes, ops, hold and a next: line; a guest is
--     refused by name; `wa session status <id>` prints the same facts.
-- Fails on origin/main before A2: there is no session_handover, no state view, and no `wa session handover`.
if not host then error("this test runs under the node (WA_SCRIPT), not plain Lua") end
local home_guard = dofile("scripts/lib/test-home-guard.lua")
local guard_reason = home_guard.reason({ home = os.getenv("WASM_AGENT_HOME") or "",
  scratch = os.getenv("GATE_ROOT") or os.getenv("TMPDIR") or "" })
if guard_reason then error("this test writes a ledger: it refuses to run (" .. guard_reason .. ")") end
local http_calls = 0
host.http = function()
  http_calls = http_calls + 1
  error('unexpected HTTP in a hermetic row')
end
host.http_stream = host.http

-- Share the spy across dofile loads, including a fresh agent started by the code under test.
local load_file = dofile
local getenv = host.getenv
host.getenv = function(name)
  -- Keep real provider pinning in the control turn, but don't discover an inherited vault.
  if name == 'WASM_AGENT_VAULT_URL' or name == 'WASM_AGENT_OPENCODE_GO_VAULT_URL' then
    return nil
  end
  if name == 'WASM_AGENT_LLM_API_KEY' then return 'offline-fixture' end
  if name == 'WASM_AGENT_PROVIDER' then return 'opencode-go' end
  if name == 'WASM_AGENT_LLM_MODEL' then return 'deepseek-v4.1-flash' end
  return getenv(name)
end
local provider = load_file('lua/core/provider.lua')
local provider_calls = 0
local control_prompt = 'Reply to the offline handover control.'
local control_reply = 'Offline handover control reached the provider.'
local saw_control_prompt = false
provider.complete_with = function(_, messages)
  provider_calls = provider_calls + 1
  local last = messages[#messages]
  saw_control_prompt = last and last.role == 'user' and last.content == control_prompt
  return { content = control_reply, tool_calls = {} }
end
provider.complete = function(messages, ...)
  return provider.complete_with(nil, messages, ...)
end
local park = load_file('lua/core/session_park.lua')
park.stop_run = function() return { ok = false, status = 404, error = 'run_not_found' } end
dofile = function(path)
  if path == 'lua/core/provider.lua' then return provider end
  if path == 'lua/core/session_park.lua' then return park end
  return load_file(path)
end

local json = dofile('lua/vendor/json.lua')
local memory = dofile('lua/core/memory.lua'); memory.setup()
local selfloop = dofile('lua/core/selfloop.lua'); selfloop.setup()
local inbox = dofile('lua/core/session_inbox.lua'); inbox.setup()
local pending = dofile('lua/core/codemode_pending.lua')
local tools = dofile('lua/core/tools.lua')

local checks, failed = 0, 0
local function check(condition, label)
  checks = checks + 1
  if not condition then failed = failed + 1; print('FAIL ' .. label) end
end
local function rows(sql, params)
  local raw = host.sql_query(sql, json.encode(params or {}))
  if type(raw) == 'string' then return json.decode(raw) end
  return raw or {}
end
local function session(title) return memory.start_session('', title, { user_id = 'master', node_id = '', title = title }) end

-- ---- the fixture: `from` drives work ---------------------------------------------------------------
local from, to = session('handover-from'), session('handover-to')
selfloop.notes_write({ text = 'goal: land the lane\nnext: rerun the row' }, { session_id = from, user_id = 'master' })
local w1 = selfloop.schedule({ in_seconds = 30, reason = 'check the lane', prompt = 'rerun the row and read it' },
  { session_id = from, user_id = 'master' })
local w2 = selfloop.schedule({ in_seconds = 600, reason = 'later', prompt = 'second look' },
  { session_id = from, user_id = 'master' })
check(w1.ok and w2.ok, 'from has two pending wakes')
local now = host.now()
local scope = 'handover-scope-test'
check(pending.save(scope, { ops = { ['op-live'] = { op = 'op-live', tool = 'bash', state = 'running', session = from,
  started_at = now - 42 } } }), 'from has an open op handle')
inbox.add(from, 'result', 'op-done', { scope = scope })

-- ---- the state view, read by another session -----------------------------------------------------
local ctx_to = { session_id = to, user_id = 'master' }
local state = tools.dispatch(memory, 'session', { session_id = from, view = 'state' }, 'master', ctx_to)
check(type(state) == 'table' and state.view == 'state', 'session view=state answers: ' .. json.encode(state))
check(state.notes and state.notes.text:find('goal: land the lane', 1, true) and state.notes.updated_at,
  'it carries the notes and when they were written')
check(state.wakes and #state.wakes == 2 and state.wakes[1].id == w1.wake.id and state.wakes[1].prompt == 'rerun the row and read it',
  'its pending wakes, soonest first, with the prompt head: ' .. json.encode(state.wakes))
check(state.ops and #state.ops == 1 and state.ops[1].op == 'op-live' and state.ops[1].tool == 'bash'
  and state.ops[1].state == 'running', 'its pending ops: ' .. json.encode(state.ops))
check(state.hold == nil and state.inbox_unread == 1, 'no hold, one unread item')
check(tostring(state.next):find('driving work: session_handover to take it over', 1, true),
  'and the next: line says what to do: ' .. tostring(state.next))
check(state.messages == nil, 'no transcript in it')
local guest = tools.dispatch(memory, 'session', { session_id = from, view = 'state' }, 'guest', { session_id = to, user_id = 'master' })
check(type(guest) == 'table' and guest.error == 'session_state_requires_master', 'a guest is refused by name: ' .. json.encode(guest))
local status = park.status({ wanted = from })
local printed = table.concat(status.lines, '\n')
check(printed:find('wake ' .. w1.wake.id, 1, true) and printed:find('op op-live (bash, running', 1, true)
  and printed:find('next: has pending wakes', 1, true), 'wa session status prints the same facts: ' .. printed)

-- ---- refusals ----------------------------------------------------------------------------------------
local guest_handover = tools.dispatch(memory, 'session_handover', { from = from }, 'guest', ctx_to)
check(guest_handover.error == 'forbidden_for_role:guest', 'a guest cannot hand over, refused by name: ' .. json.encode(guest_handover))
local itself = park.tool('session_handover', { from = from }, { session_id = from, user_id = 'master' })
check(itself.error == 'handover_to_itself' and itself.ok == false, 'a session cannot take itself over')
local busy = session('handover-busy')
selfloop.notes_write({ text = 'my own plan' }, { session_id = busy, user_id = 'master' })
local refused = park.tool('session_handover', { from = from, to = busy }, { session_id = to, user_id = 'master' })
check(refused.error == 'handover_target_has_notes' and selfloop.hold(from) == nil,
  'a target with notes is refused, and nothing was parked: ' .. json.encode(refused))

-- ---- the handover ----------------------------------------------------------------------------------
local answer = tools.dispatch(memory, 'session_handover', { from = from, reason = 'the operator is away' }, 'master', ctx_to)
check(answer.ok and answer.from == from and answer.to == to and answer.by == to, 'to defaults to the caller: ' .. json.encode(answer))
check(answer.run == 'idle' and answer.wakes_moved == 2 and answer.ops_moved == 1 and answer.results_moved == 1,
  'it answers the run state and the counts moved: ' .. json.encode(answer))
local hold = selfloop.hold(from)
check(hold and hold.kind == 'park' and hold.by == to, 'from is parked, by the session taking over')
local to_notes = selfloop.notes_text(to)
check(to_notes:match('^handed over from ' .. from:gsub('%-', '%%-') .. ' at %d%d%d%d%-%d%d%-%d%d %d%d:%d%d: the operator is away\n')
  and to_notes:find('goal: land the lane\nnext: rerun the row', 1, true), 'to has from\'s notes under the handover line: ' .. to_notes)
check(selfloop.notes_text(from) == 'goal: land the lane\nnext: rerun the row', 'from\'s notes are untouched')
check(#rows('SELECT id FROM self_notes_archive WHERE session_id=?', { from }) >= 1, 'and archived')
check(#rows("SELECT id FROM self_wakes WHERE session_id=? AND status='pending'", { from }) == 0
  and #rows("SELECT id FROM self_wakes WHERE session_id=? AND status='pending'", { to }) == 2, 'the wakes moved')
local record = pending.open(scope).ops['op-live']
check(record and record.session == to and record.state == 'running', 'the op handle now wakes to; the work is untouched')
check(#rows('SELECT id FROM session_inbox WHERE session_id=? AND source=?', { to, 'op-done' }) == 1, 'the unread result moved')
local function labels(sid)
  local out = {}
  for _, row in ipairs(rows("SELECT label, body FROM session_inbox WHERE session_id=? AND kind='note' ORDER BY id", { sid })) do
    out[#out + 1] = row.label .. ':' .. row.body
  end
  return table.concat(out, ' | ')
end
check(labels(from) == 'Parked:handed over to ' .. to .. ': the operator is away | Handed-over:to ' .. to .. ': the operator is away',
  'from has its [Parked] and [Handed-over] notes: ' .. labels(from))
check(labels(to) == 'Took-over:from ' .. from .. ': the operator is away', 'to has its [Took-over] note: ' .. labels(to))

-- ---- only `to` is woken -----------------------------------------------------------------------------
local late = selfloop.schedule({ in_seconds = 1, reason = 'from wakes itself', prompt = 'x' }, { session_id = from, user_id = 'master' })
check(late.ok, 'from can still write a wake')
local woken = {}
local tick = selfloop.tick({ now = now + 4000, dispatch = function(row)
  woken[#woken + 1] = row.session_id; return { accepted = true, run_id = #woken } end })
check(#woken >= 1, 'the tick wakes something: ' .. json.encode(tick))
local only_to = true
for _, id in ipairs(woken) do if id ~= to then only_to = false end end
check(only_to, 'and only to: ' .. json.encode(woken))
check(#rows("SELECT id FROM self_wakes WHERE session_id=? AND status='pending'", { from }) == 1, 'from\'s own wake is held')

-- ---- force: a target with notes is taken, its notes archived first ----------------------------------
local second = session('handover-second')
selfloop.notes_write({ text = 'second plan' }, { session_id = second, user_id = 'master' })
local forced = park.tool('session_handover', { from = second, to = busy, force = true }, { session_id = to, user_id = 'master' })
check(forced.ok and forced.replaced_notes ~= nil, 'force takes it and archives the target\'s notes: ' .. json.encode(forced))
check(selfloop.notes_text(busy):find('second plan', 1, true) and #rows('SELECT id FROM self_notes_archive WHERE session_id=? AND text=?',
  { busy, 'my own plan' }) == 1, 'busy now holds second\'s notes; its own are in the archive')

-- ---- the CLI verb -----------------------------------------------------------------------------------
local third, fourth = session('handover-third'), session('handover-fourth')
local lines = {}
local real_print = print
print = function(line) lines[#lines + 1] = tostring(line) end
local code = park.cli('handover', { third, fourth, '--reason', 'cli' }, { user_id = 'master' })
print = real_print
check(code == 0 and lines[1] == 'handed over ' .. third .. ' to ' .. fourth .. ' (by ' .. lines[1]:match('%(by (.-)%)$') .. ')'
  and table.concat(lines, '\n'):find('run of ' .. third .. ': idle', 1, true), 'wa session handover <from> <to>: ' .. table.concat(lines, ' / '))

check(provider_calls == 0, 'handover fixture makes zero provider calls (saw ' .. provider_calls .. ')')

-- Exercise the same spy through a normal turn, not by calling the spy directly.
local before_control = provider_calls
local agent = dofile('lua/core/agent.lua')
local bot = agent.new(session('handover-positive-control'), function() end, 'master', 'master', '')
local reply = bot:run(control_prompt)
check(provider_calls == before_control + 1 and saw_control_prompt and reply == control_reply,
  'a normal turn sends the control prompt to the provider once and returns its offline reply')
check(http_calls == 0, 'neither handover nor the control attempts HTTP (saw ' .. http_calls .. ')')

print(string.format('ok session-handover: %d checks, %d failed', checks, failed))
if failed > 0 then error('session-handover failed') end
