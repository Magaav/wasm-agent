-- A PARK STOPS NOW, LIKE ESC (session-control A2, Victor 16/12).
--
-- Before this, `wa session park` held the session's wakes and nothing else: a run in flight kept going (the file
-- header said so), the reason was a slug in the hold row only, nothing entered the transcript, and the owner the
-- hold recorded was the user, not who parked it. A user message did NOT lift it (only `wa session release` did).
--
-- What this row pins, on the real ledger of a scratch home with the provider replaced (no model, no network, no
-- node - the node's stop door is replaced too, so no live port is ever reached):
--   * a park that lands DURING a run ends that run as `run_cancelled` - the same unwind as Esc - with NO model
--     call after it; the hold stays a park (the run's own interrupt hold does not replace it);
--   * the park leaves a quiet [Parked] note with the reason, by the parking ENTITY, and records that entity on
--     the hold; the answer says what the stop observed (cancelled / idle);
--   * the session's own wakes stay held: the node's tick dispatches none, the re-arm keeper holds back, and an
--     automated turn without a wake marker (a child's completion notice: lift_park=false) does not lift it;
--   * a USER message lifts the park, and that turn carries the [Parked] note in its context.
-- Fails on origin/main before A2: the run makes its second model call, and no [Parked] note exists.
if not host then error("this test runs under the node (WA_SCRIPT), not plain Lua") end
local home_guard = dofile("scripts/lib/test-home-guard.lua")
local guard_reason = home_guard.reason({ home = os.getenv("WASM_AGENT_HOME") or "",
  scratch = os.getenv("GATE_ROOT") or os.getenv("TMPDIR") or "" })
if guard_reason then error("this test writes a ledger: it refuses to run (" .. guard_reason .. ")") end

local native_getenv = host.getenv
local overrides = { WASM_AGENT_LLM_API_KEY = 'test-only', WASM_AGENT_PROVIDER = 'opencode-go',
  WASM_AGENT_LLM_MODEL = 'deepseek-v4.1-flash', WASM_AGENT_PI_MODELS_STORE = 'missing-park-store',
  WASM_AGENT_CONTEXT_BUDGET = '0' }
host.getenv = function(key)
  if overrides[key] ~= nil then return overrides[key] end
  return native_getenv(key)
end
host.http = function() error('unexpected HTTP in a hermetic row') end
host.http_stream = host.http
host.run_cancelled = function() return '{"cancelled":false,"run_cancel":false,"subagent_cancel":false}' end

local json = dofile('lua/vendor/json.lua')
local memory = dofile('lua/core/memory.lua'); memory.setup()
local selfloop = dofile('lua/core/selfloop.lua'); selfloop.setup()
local park = dofile('lua/core/session_park.lua')
local stop_calls = {}
local stop_answer = { ok = false, error = 'cancel_unreachable' }
park.stop_run = function(session_id) stop_calls[#stop_calls + 1] = session_id; return stop_answer end
local original_dofile = dofile
local provider = dofile('lua/core/provider.lua')
dofile = function(path) if path == 'lua/core/provider.lua' then return provider end return original_dofile(path) end
local agentlib = original_dofile('lua/core/agent.lua')
dofile = original_dofile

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
local function notes_of(sid) return rows("SELECT * FROM session_inbox WHERE session_id=? AND kind='note' ORDER BY id", { sid }) end
local usage = { prompt_tokens = 10, completion_tokens = 10, total_tokens = 20 }

-- ---- 1. a park during a run stops it: run_cancelled, no model call after it -----------------------
local sid = memory.start_session('', 'park-stop', { user_id = 'master', node_id = '', title = 'park-stop' })
local bot = agentlib.new(sid, function() end, 'master', 'master', '')
local calls, parked = 0, nil
provider.complete_with = function()
  calls = calls + 1
  if calls == 1 then
    -- Another process parks the session while this provider call is in flight.
    stop_answer = { ok = true, cancel_requested = true, run_id = 7, state = 'running' }
    parked = park.park({ session_id = sid, reason = 'operator stop: lane red', by = 'cli:operator@test-node' })
    return { content = '', tool_calls = { { id = 'call-1', type = 'function',
      ['function'] = { name = 'notes_read', arguments = '{}' } } }, usage = usage }
  end
  return { content = 'kept going after the park', tool_calls = {}, usage = usage }
end
local ok, problem = pcall(bot.run, bot, 'do the long thing')
check(parked and parked.ok and parked.parked, 'the park itself succeeded: ' .. json.encode(parked or {}))
check(parked and parked.run == 'cancelled', 'the park says the node accepted the stop: ' .. tostring(parked and parked.run))
check(stop_calls[1] == sid, 'the stop went through the node door for THIS session: ' .. json.encode(stop_calls))
check(not ok, 'the run did not answer after the park: ' .. tostring(problem))
check(tostring(problem):find('run_cancelled', 1, true) ~= nil, 'it ended run_cancelled, like Esc: ' .. tostring(problem))
check(calls == 1, 'NO model call after the park (provider asked ' .. tostring(calls) .. ' times)')
local hold = selfloop.hold(sid)
check(hold and hold.kind == 'park', 'the hold is still a park, not the interrupt pause: ' .. json.encode(hold or {}))
check(hold and hold.by == 'cli:operator@test-node', 'the hold records the parking entity: ' .. json.encode(hold or {}))
local stored = notes_of(sid)
check(#stored == 1 and stored[1].label == 'Parked' and stored[1].body == 'operator stop: lane red'
  and stored[1].author == 'cli:operator@test-node' and stored[1].quiet == 1 and stored[1].read_at == nil,
  'a quiet [Parked] note with the reason, by the entity: ' .. json.encode(stored))

-- ---- 2. the session's own wakes stay held ------------------------------------------------------------
local wake = selfloop.schedule({ in_seconds = 1, reason = 'my own loop', prompt = 'check the lane' },
  { session_id = sid, user_id = 'master' })
check(wake.ok and wake.wake and wake.wake.id, 'the session can still write a wake: ' .. json.encode(wake))
local dispatched = 0
local tick = selfloop.tick({ now = host.now() + 120, dispatch = function() dispatched = dispatched + 1; return { accepted = true } end })
check(dispatched == 0 and (tonumber(tick.dispatched) or 0) == 0, 'the node tick dispatches none of its wakes: ' .. json.encode(tick))
selfloop.on_user_message(sid, { lift_park = false })
check(selfloop.hold(sid) and selfloop.hold(sid).kind == 'park', 'an automated turn (lift_park=false) does not lift it')
check(selfloop.resume(sid).resumed == false, 'a resume that does not say it lifts lifts nothing')

-- ---- 3. a user message lifts it, and its turn carries the [Parked] note ------------------------------
local seen = nil
provider.complete_with = function(_, messages)
  seen = json.encode(messages)
  return { content = 'back', tool_calls = {}, usage = usage }
end
local bot2 = agentlib.new(sid, function() end, 'master', 'master', '')
local ok2, reply = pcall(bot2.run, bot2, 'carry on')
check(ok2 and reply == 'back', 'the user turn runs: ' .. tostring(reply))
check(selfloop.hold(sid) == nil, 'and the park is lifted by the user message: ' .. json.encode(selfloop.hold(sid) or {}))
check(seen and seen:find('[Parked] operator stop: lane red', 1, true) ~= nil,
  'the turn carries the [Parked] note in its context')
check(#rows("SELECT id FROM session_inbox WHERE session_id=? AND read_at IS NULL", { sid }) == 0, 'carried once')

-- ---- 4. a park with nothing running answers idle, and a second park keeps the first note ---------------
local idle_sid = memory.start_session('', 'park-idle', { user_id = 'master', node_id = '', title = 'park-idle' })
stop_answer = { ok = false, status = 404, error = 'run_not_found' }
local idle = park.park({ session_id = idle_sid, by = 'factory' })
check(idle.ok and idle.run == 'idle', 'no run on the node and no process in the session: idle: ' .. tostring(idle.run))
check(table.concat(idle.lines, '\n'):find('run: idle', 1, true) ~= nil, 'the verb prints it')
local idle_notes = notes_of(idle_sid)
check(#idle_notes == 1 and idle_notes[1].body == 'no reason given', 'no reason: the note says so: ' .. json.encode(idle_notes))
local again = park.park({ session_id = idle_sid, reason = 'twice', by = 'factory' })
check(again.already == true and #notes_of(idle_sid) == 1, 'a second park adds no second note')

-- ---- 5. the calling session parking ITSELF is cancelled by construction -------------------------------
local self_sid = memory.start_session('', 'park-self', { user_id = 'master', node_id = '', title = 'park-self' })
stop_calls = {}
local own = park.tool('session_park', { id = self_sid, reason = 'enough' }, { session_id = self_sid, user_id = 'master' })
check(own.ok and own.run == 'cancelled' and own.by == self_sid and own.lines == nil,
  'the tool answers facts, by the calling session: ' .. json.encode(own))
check(#stop_calls == 0, 'and asks no node: the calling run reads the park itself')

print(string.format('ok session-park-stop: %d checks, %d failed', checks, failed))
if failed > 0 then error('session-park-stop failed') end
