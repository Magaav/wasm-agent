-- R1 of the wake mission: NEWS IS NOT A WAKE (Fable 03/12, Victor 15/12). lua/core/session_inbox.lua.
--
-- The rows, each one a sentence of the rulings:
--   A. no spliced notice: two user rows reach the model as two paragraphs, never "...on that no[session update]";
--   B. the classifier knows loops and sequences of reads; anything unknown stays effectful;
--   C. a read-only call's settle is QUIET: no idle turn, and the next boundary carries it;
--   D. an effectful call's settle gets exactly ONE idle turn, and that turn's boundary carries it once;
--   E. a result read by wait(op) or results.get(op) is never delivered;
--   F. a kill between the gather and the persist loses nothing and repeats nothing;
--   G. the delivered words lead with tool/node/op/exit/elapsed, then the stdout tail, never cut below
--      handle_wake.PROMPT_BYTES, and carry none of the envelope's noise;
--   H. migration: a pending handle:<op> row becomes one inbox item, once.
-- Hermetic: its own scratch home, local commands only, no model, no peer.
local why_home = dofile('scripts/lib/scratch-home.lua').guard('test-wake-inbox.lua')
if why_home then print('REFUSED ' .. why_home); os.exit(2) end
local json = dofile('lua/vendor/json.lua')
local env = host.getenv
host.getenv = function(k) if k == 'WASM_AGENT_CODEMODE' then return 'native' end return env(k) end
local checks = 0
local function check(value, label) checks = checks + 1; if not value then error(label, 2) end end
local function rows(sql, params)
  local raw = host.sql_query(sql, json.encode(params or {}))
  return type(raw) == 'string' and json.decode(raw) or raw
end

-- A. THE SPLICE (measured 15/12). The Messages adapter folds consecutive user rows into one message, so the NOTE
-- row carries its own paragraph break (lua/core/prompt_cache.lua NOTE_BREAK) - the adapter, and so every stored
-- row's request bytes, are unchanged (law 1). The note text below is the head the real builder writes.
local adapter = dofile('lua/core/adapters/anthropic_messages.lua')
local pc = dofile('lua/core/prompt_cache.lua')
local note = pc.NOTE_BREAK .. pc.NOTE_PREFIX .. ' Automated node state, not a message from the reader and not a new task.'
check(pc.is_note(note), 'A: a note with its break is still read as a note')
local body = adapter.request({
  { role = 'system', content = 'sys' },
  { role = 'user', content = '[self-wake \194\183 a pending call settled]\n{"next":"check status on that node"}' },
  { role = 'user', content = note },
}, {}, { model = 'claude-x', max_tokens = 10 })
-- And a row stored BEFORE the break existed renders exactly as it did: the adapter adds nothing.
local old = adapter.request({
  { role = 'system', content = 'sys' },
  { role = 'user', content = 'a' },
  { role = 'user', content = '[session update] old note' },
}, {}, { model = 'claude-x', max_tokens = 10 })
local old_joined = ''
for _, block in ipairs(old.messages[#old.messages].content) do if block.type == 'text' then old_joined = old_joined .. block.text end end
check(old_joined == 'a[session update] old note', 'A: an old stored note keeps its request bytes (law 1): ' .. old_joined)
local user = body.messages[#body.messages]
local joined = ''
for _, block in ipairs(user.content) do if block.type == 'text' then joined = joined .. block.text end end
check(joined:find('node"}[session update]', 1, true) == nil,
  'A: the wake and the session-update note are not spliced into one run of text: ' .. joined:sub(1, 200))
check(joined:find('node"}\n\n[session update]', 1, true) ~= nil, 'A: the note starts its own paragraph: ' .. joined:sub(1, 200))
check(joined:find('check status on that node', 1, true) ~= nil, 'A: the wake prompt is whole')

-- B. THE CLASSIFIER, extended (Victor 15/12).
local mode = dofile('lua/core/orchestration_mode.lua')
for _, command in ipairs({ 'sleep 30', 'while true; do git status; sleep 5; done', 'for f in a b; do cat a; done',
  'git log -1; sleep 2; git status', 'until false; do ls; done' }) do
  check(mode.read_only_command(command) == true, 'B: a read: ' .. command)
end
for _, command in ipairs({ 'while true; do make; done', 'cargo build', 'sleep 1; mkdir -p d', 'for f in $(ls); do cat a; done',
  'while true; do echo x > f; done', 'for 1 in a; do ls; done' }) do
  check(mode.read_only_command(command) == false, 'B: effectful or unknown: ' .. command)
end

-- The fixture: a session, a dispatcher, a scope of handles.
local memory = dofile('lua/core/memory.lua'); memory.setup()
local tools = dofile('lua/core/tools.lua')
local pending = dofile('lua/core/codemode_pending.lua')
local selfloop = dofile('lua/core/selfloop.lua'); selfloop.setup()
local inbox = dofile('lua/core/session_inbox.lua'); inbox.setup()
local handle_wake = dofile('lua/core/handle_wake.lua')
local sid = memory.start_session('', 'wake inbox', { user_id = 'master' })
local owner = memory.session(sid).user_id
local ctx = { session_id = sid, user_id = owner, role = 'master' }
local function dispatch(name, params, raw) return tools.dispatch(memory, name, params, 'master', ctx, raw) end
local scope = 'wake-inbox-scope'
local opts = { ctx = ctx, scope = scope, session = sid, dispatch = dispatch }
local scratch = tostring(env('WA_TEST_ROOT') or '/tmp') .. '/wake-inbox-' .. host.uuid()
local function start(command)
  local answer = pending.invoke(dispatch, opts, 'bash', { command = command }, json.encode({ command = command }), 0)
  check(type(answer) == 'table' and answer.state == 'pending', 'a handle for: ' .. command .. ' ' .. json.encode(answer or {}):sub(1, 200))
  return tostring(answer.op)
end
local function item(op) return rows('SELECT * FROM session_inbox WHERE source=?', { op })[1] end
local function age_items() host.sql_exec('UPDATE session_inbox SET created_at=created_at-10', '[]') end
local function inbox_wakes() return rows("SELECT id, status FROM self_wakes WHERE session_id=? AND id LIKE 'inbox:%'", { sid }) end
local function settle_and_sweep(op)
  -- Observe only the operation: leave the handle unread and give the sweep one chance to publish it.
  local status = tools.supervise(memory, { action = 'status', id = op, wait_ms = 10000 }, 'master', ctx) or {}
  check(status.settled == true, 'expected settlement before sweep for ' .. op .. ': ' .. json.encode(status):sub(1, 300))
  handle_wake.sweep()
end

-- C. A READ-ONLY CALL IS QUIET.
local quiet_op = start('sleep 1; echo only looked')
settle_and_sweep(quiet_op)
local quiet = item(quiet_op)
check(quiet ~= nil and tonumber(quiet.quiet) == 1 and quiet.read_at == nil, 'C: a read-only settle is one QUIET unread item: ' .. json.encode(quiet or {}))
age_items()
local idle = inbox.idle()
check(idle.scheduled == 0 and #inbox_wakes() == 0, 'C: and starts no idle turn: ' .. json.encode(idle))
local carried = inbox.carry(sid, 'run-c')
check(carried.carried == 1 and tostring(carried.text):find('only looked', 1, true), 'C: the next boundary carries it: ' .. json.encode(carried):sub(1, 300))
local last = memory.session_messages(sid, { limit = 1 })[1]
check(last and last.phase == 'inbox' and tostring(last.content):find('only looked', 1, true), 'C: as its own transcript row')
check(tostring((item(quiet_op) or {}).read_by) == 'carried' and tostring(item(quiet_op).carried_run) == 'run-c', 'C: marked carried by that run')
check(pending.announce(scope) == nil, 'C: and the next script does not announce it again')

-- D. AN EFFECTFUL CALL GETS EXACTLY ONE TURN.
local loud_op = start('sleep 1; mkdir -p ' .. scratch .. '; echo built it')
settle_and_sweep(loud_op)
check(item(loud_op) and tonumber(item(loud_op).quiet) == 0, 'D: an effectful settle is a loud item')
age_items()
check(inbox.idle().scheduled == 1, 'D: the idle door schedules one turn')
inbox.idle(); handle_wake.sweep(); dofile('lua/core/handle_wake.lua').sweep()
check(#inbox_wakes() == 1, 'D: and only one, across ticks and a reload: ' .. json.encode(inbox_wakes()))
local claimed = selfloop.claim_due(sid, owner)
check(claimed and tostring(claimed.id):match('^inbox:'), 'D: the turn is claimable like any wake: ' .. json.encode(claimed or {}):sub(1, 200))
check(selfloop.close_spent(claimed) == false, 'D: it is not spent while its item is unread')
local turn = inbox.carry(sid, 'run-d')
check(turn.carried == 1 and tostring(turn.text):find('built it', 1, true), 'D: its boundary carries the result once')
check(inbox.carry(sid, 'run-d2').carried == 0, 'D: and a second boundary carries nothing')
selfloop.finish(claimed, true, 'delivered', { now = host.now() })
age_items()
check(inbox.idle().scheduled == 0, 'D: no second turn for a carried item')

-- E. A RESULT READ BY THE MODEL IS NEVER DELIVERED.
-- A second process can schedule its already-settled copy after wait returned.
local early = { session = sid, op = 'op-early-' .. host.uuid(), tool = 'bash' }
pending.read_mark(early, 'wait')
check(handle_wake.schedule(sid, scope, early), 'E: late sweep sees the consumed result')
check(item(early.op).read_by == 'wait' and inbox.waiting(sid) == 0, 'E: late sweep cannot restore a waiting badge')
local waited_op = start('sleep 1; mkdir -p ' .. scratch .. '/w; echo waited')
settle_and_sweep(waited_op)
check(item(waited_op) and item(waited_op).read_at == nil, 'E: the settle is an unread item first')
local entry = pending.wait(dispatch, opts, waited_op, { wait_s = 0 })
check(type(entry) == 'table' and entry.state == 'done', 'E: wait(op) reads it: ' .. json.encode(entry or {}):sub(1, 200))
check(item(waited_op).read_at ~= nil and tostring(item(waited_op).read_by) == 'wait', 'E: and closes the item: ' .. json.encode(item(waited_op)))
local got_op = start('sleep 1; mkdir -p ' .. scratch .. '/g; echo got')
settle_and_sweep(got_op)
local got = dofile('lua/core/codemode_results.lua').answer({ op = 'get', hash = got_op }, ctx, nil)
check(type(got) == 'table' and got.ok == true, 'E: results.get(op) reads it: ' .. json.encode(got or {}):sub(1, 200))
check(tostring(item(got_op).read_by) == 'results.get', 'E: and closes the item')
age_items()
check(inbox.idle().scheduled == 0 and inbox.carry(sid, 'run-e').carried == 0, 'E: so no turn and no boundary delivers either')

-- F. A KILL BETWEEN THE GATHER AND THE PERSIST.
local kill_op = start('sleep 1; mkdir -p ' .. scratch .. '/k; echo survives a kill')
settle_and_sweep(kill_op)
local before = memory.message_count(sid)
local died = pcall(inbox.carry, sid, 'run-killed', { before_commit = function() error('killed mid-delivery', 0) end })
check(died == false, 'F: the turn died between the gather and the persist')
check(item(kill_op).read_at == nil and memory.message_count(sid) == before, 'F: nothing was written and the item is still unread')
local after = inbox.carry(sid, 'run-f')
check(after.carried == 1 and tostring(after.text):find('survives a kill', 1, true), 'F: the next boundary carries it')
check(inbox.carry(sid, 'run-f2').carried == 0, 'F: exactly once')

-- G. THE WORDS.
local big = string.rep('x', 30000) .. 'THE VERDICT'
local text = dofile('lua/core/bash_result.lua').wake_view(
  { op = 'op-big', tool = 'bash', node = 'avell', state = 'done', command = 'make all\nsecond line', started_at = 100, settled_at = 142 },
  { stdout = big, code = 0, ok = true, node = 'avell', cwd_note = 'NOISE-CWD', env_withheld = { 'NOISE-ENV' }, timing = { total_ms = 1 } })
check(text:match('^bash \194\183 on avell \194\183 op op%-big \194\183 exit 0 \194\183 42s\n%$ make all\n'), 'G: it leads with tool/node/op/exit/elapsed and the command: ' .. text:sub(1, 160))
check(text:find('THE VERDICT', 1, true) and #text >= handle_wake.PROMPT_BYTES - 200 and #text <= handle_wake.PROMPT_BYTES + 200,
  'G: the stdout TAIL, bounded at PROMPT_BYTES and not cut below it: ' .. #text)
check(not text:find('NOISE', 1, true), 'G: no cwd_note/env_withheld/timing noise')

-- H. MIGRATION: a pending handle:<op> row from the deleted writer becomes one item, once.
host.sql_exec([[INSERT INTO self_wakes(id, owner, session_id, status, reason, prompt, due_at, on_topics, probe, probe_result,
  event_json, fired_at, created_at, updated_at, attempts, last_error, boot) VALUES (?,?,?,'pending','a pending call settled','old',?,
  '[]','','','',0,?,?,0,'','')]], json.encode({ 'handle:op-migrated', owner, sid, host.now(), host.now(), host.now() }))
rawset(_G, '__wa_session_inbox_ready', nil)
inbox.setup(); inbox.migrate()
check(#rows('SELECT id FROM session_inbox WHERE source=?', { 'op-migrated' }) == 1, 'H: one inbox item for the old row')
check(rows('SELECT status FROM self_wakes WHERE id=?', { 'handle:op-migrated' })[1].status == 'cancelled', 'H: and the old row is closed')
check(selfloop.schedule_settled == nil and handle_wake.timer_only == nil and handle_wake.prompt_for == nil,
  'H: the old handle wake writer is deleted, not kept beside the inbox')

print(json.encode({ ok = true, checks = checks }))
