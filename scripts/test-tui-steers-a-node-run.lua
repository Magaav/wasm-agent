-- A LINE TYPED WHILE THE NODE RUNS THE SESSION'S TURN STEERS THAT TURN (Victor 04/12: "TUI broke suddenly").
--
-- Measured 04/12 07:46-07:50 -03 on session ebc21add: the agent ended its turn with a wake, the wake fired 8 s
-- later and its turn ran ON THE NODE (run 516145b8), holding the session's one run claim. Two lines typed at the
-- terminal's prompt each started a local run and each was refused:
--   Error: run_failed: resource_refused - the session's run claim was held by another live run:
--   run_resource_refused: {"claim":{...,"run":"516145b8-..."},"error":"resource_busy","ok":false}
-- The reader was locked out of a session that was working. The durable inbox that run reads at its next round
-- already existed (`wa steer`, lua/core/steering.lua); the prompt did not use it.
--
-- What is pinned here:
--   * no run in flight                     -> nothing is steered, the line starts a turn as before;
--   * THIS process's own run               -> not steered from outside (its lines go through agent.steer);
--   * another process's live run           -> the line is a queued inbox row OF THAT RUN, text intact;
--   * another process's run, process gone  -> not steered: a note for a dead run would be words nobody reads;
--   * a settled run                        -> not steered;
--   * the refusal in the screenshot is recognised as a held claim, and another failure is not;
--   * the prompt asks BEFORE it starts a run, only for a reader, and keeps a refused line as the next turn.
--
-- Hermetic: a real ledger in the scratch home. No model, no network.
local json = dofile('lua/vendor/json.lua')
local memory = dofile('lua/core/memory.lua'); memory.setup()
local steering = dofile('lua/core/steering.lua')
local chat = dofile('lua/core/chat.lua')

local failed, checks = 0, 0
local function check(condition, label)
  checks = checks + 1
  if condition then return end
  failed = failed + 1
  print('FAIL ' .. label)
end
local function rows(sql, params)
  return json.decode(host.sql_query(sql, json.encode(params or {})))
end
local function inbox(sid)
  return rows('SELECT run_id,state,text FROM steering_inbox WHERE session_id=? ORDER BY ordinal', { sid })
end
local function new_session(name)
  return memory.start_session('', name, { user_id = 'master', node_id = '', title = name })
end
-- The run row as ANOTHER process wrote it: its boot, and that process's presence heartbeat beside it.
local function served_elsewhere(sid, run_id, boot, heartbeat_age)
  assert(steering.begin('master', sid, run_id))
  host.sql_exec('UPDATE steering_runs SET boot=? WHERE session_id=?', json.encode({ boot, sid }))
  if heartbeat_age then
    memory.presence_begin(sid, { role = 'node' })
    host.sql_exec('UPDATE session_presence SET boot=?, heartbeat_at=? WHERE session_id=?',
      json.encode({ boot, host.now() - heartbeat_age, sid }))
  end
end

check(type(chat.steer_live_run) == 'function', 'chat.lua has the door (steer_live_run)')
if type(chat.steer_live_run) ~= 'function' then
  print('tui steers a node run: FAILED before the first case - this tree starts a second run instead')
  os.exit(1)
end

-- ---- no run in flight: the line is a turn, as it always was ---------------------------------------
local idle = new_session('tui-steer-idle')
check(chat.steer_live_run(idle, 'master', 'hello') == nil, 'no run recorded: nothing is steered')
check(#inbox(idle) == 0, 'and nothing was queued')

-- ---- this process's own run: never steered from outside -------------------------------------------
local own = new_session('tui-steer-own')
assert(steering.begin('master', own, 'run-own'))
check(chat.steer_live_run(own, 'master', 'hello') == nil, 'a run with THIS boot is not a foreign run')
check(#inbox(own) == 0, 'and nothing was queued for it')

-- ---- the node's live run: the line becomes its note ------------------------------------------------
local node = new_session('tui-steer-node')
served_elsewhere(node, 'run-node-1', 'boot-of-the-node', 5)
local sent = chat.steer_live_run(node, 'master', 'what happend?! why turn broke?')
check(type(sent) == 'table' and sent.id ~= nil, 'a line typed during a node run is accepted')
check(sent and sent.run_id == 'run-node-1', 'for the run that is in flight: ' .. tostring(sent and sent.run_id))
local queued = inbox(node)
check(#queued == 1 and queued[1].state == 'queued', 'as ONE queued inbox row (' .. #queued .. ')')
check(queued[1] and queued[1].text == 'what happend?! why turn broke?', 'with the words intact')
check(queued[1] and queued[1].run_id == 'run-node-1', 'owned by that run')
local again = chat.steer_live_run(node, 'master', 'hello?! what is happening?')
check(type(again) == 'table' and again.id ~= sent.id, 'a second line is a second note, not a duplicate')
check(#inbox(node) == 2, 'two lines, two rows')
check(chat.steer_live_run(node, 'master', '   ') == nil and #inbox(node) == 2, 'a blank line queues nothing')
-- The run reads them: this is the consumer the node's turn calls at its round boundary.
local read = steering.consume('master', node, 'run-node-1')
check(type(read) == 'table' and #read == 2, 'the run consumes both at its next boundary (' .. tostring(read and #read) .. ')')

-- ---- the node's run whose process is gone: not steered --------------------------------------------
local dead = new_session('tui-steer-dead')
served_elsewhere(dead, 'run-dead', 'boot-that-died', nil)
check(chat.steer_live_run(dead, 'master', 'anyone?') == nil, 'no presence for that boot: nothing is steered')
check(#inbox(dead) == 0, 'and no note waits for a run nobody is serving')
-- LOOKING WRITES NOTHING: the ledger's own door (control -> recover) settles a run it judges dead; a reader
-- pressing Enter must not be able to do that to another process's run.
local function run_state(sid) return (rows('SELECT state FROM steering_runs WHERE session_id=?', { sid })[1] or {}).state end
check(run_state(dead) == 'active', 'asking did not settle that run (state ' .. tostring(run_state(dead)) .. ')')
local stale = new_session('tui-steer-stale')
served_elsewhere(stale, 'run-stale', 'boot-that-stalled', 100000)
check(chat.steer_live_run(stale, 'master', 'anyone?') == nil, 'a heartbeat far past the tolerance: nothing is steered')
check(run_state(stale) == 'active', 'and asking did not settle it either')
-- The presence row belongs to ANOTHER process than the one serving the run (a second terminal opened the session
-- after the run began, and agent.new overwrote the row): the run cannot be shown live, so it is not steered.
local taken = new_session('tui-steer-presence-taken')
served_elsewhere(taken, 'run-taken', 'boot-of-the-node', 5)
host.sql_exec('UPDATE session_presence SET boot=? WHERE session_id=?', json.encode({ 'boot-of-a-second-terminal', taken }))
check(chat.steer_live_run(taken, 'master', 'anyone?') == nil, 'presence of another boot than the run: nothing is steered')
check(run_state(taken) == 'active' and #inbox(taken) == 0, 'and nothing was written')

-- ---- a settled run: the line is a turn again -------------------------------------------------------
local done = new_session('tui-steer-done')
served_elsewhere(done, 'run-done', 'boot-of-the-node', 5)
assert(steering.finish('master', done, 'run-done', 'settled'))
check(chat.steer_live_run(done, 'master', 'next') == nil, 'a settled run takes no note')
check(#inbox(done) == 0, 'and nothing was queued after it settled')

-- ---- the refusal Victor saw is recognised, and only that ------------------------------------------
local seen = 'run_failed: resource_refused - the session\'s run claim was held by another live run: '
  .. 'run_resource_refused: {"claim":{"run":"516145b8"},"error":"resource_busy","ok":false}'
check(chat.claim_refused(seen) == true, 'the screenshot refusal is a held claim')
check(chat.claim_refused('provider_error: 529 overloaded') == false, 'a provider failure is not')
check(chat.claim_refused('run_cancelled') == false, 'a cancel is not')

-- ---- the prompt uses the door, in the right place --------------------------------------------------
-- The interactive loop needs a terminal, so its wiring is pinned in the source: the question is asked inside
-- turn(), before the run starts, only when a reader is present; and a refused start keeps the line.
local source = host.read_file('lua/core/chat.lua') or ''
local turn_at = source:find('local function turn(line, at)', 1, true)
local ask_at = source:find('M.steer_live_run(agent.session_id, USER, line', 1, true)
local run_at = source:find('pcall(agent.run, agent, line', 1, true)
check(turn_at and ask_at and run_at and turn_at < ask_at and ask_at < run_at,
  'turn() asks for a live node run before it starts its own')
local guard = ask_at and source:sub(math.max(1, ask_at - 80), ask_at) or ''
check(guard:find('if not scripted then', 1, true) ~= nil, 'only for a reader: a scripted run keeps its exit codes')
local keep_at = source:find('if not scripted and M.claim_refused(reply) then', 1, true)
check(keep_at and run_at and keep_at > run_at, 'a start refused for a held claim keeps the line as the next turn')

if failed > 0 then
  print(string.format('tui steers a node run: %d of %d checks FAILED', failed, checks))
  os.exit(1)
end
print(json.encode({ ok = true, checks = checks }))
