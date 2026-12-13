-- A process that execs never adopts the supervisor its previous image started, and a superseded supervisor goes
-- (mission connector-token-via-vault, item 3b).
--
-- MEASURED on avell 13/12: `/restart` is an exec - same pid - and a restarted chat adopted the supervisor its previous
-- image had started (owner_pid == own pid), whose environment was the old one: the node had a token the open chats
-- did not, and two supervisors per chat were alive. And the exec carried the variables the old image had read from
-- ~/.wasm-agent/env, which the new image's loader never overwrites, so a value replaced in the file stayed old.
--
-- This row execs ITSELF three times with host.cli_reexec (the /restart path). Before each exec it changes
-- ~/.wasm-agent/env and gives the exec one variable of its own; after it, a child prints both. It asserts:
--   * the child sees the file as it is now and the variable this exec set (a fresh environment, every time);
--   * each image talks to a supervisor of its own, never the previous image's;
--   * at the end exactly one supervisor of this home is alive: the superseded ones exited once their work settled.
-- Run: WASM_AGENT_HOME=<scratch>/home GATE_ROOT=<scratch> WASM_AGENT_LUA_ROOT=$PWD WA_SCRIPT=scripts/test-supervisor-exec.lua wa --db <scratch>/t.db
local json = dofile('lua/vendor/json.lua')
local guard = dofile('scripts/lib/test-home-guard.lua')
local reason_refused = guard.reason({ home = os.getenv('WASM_AGENT_HOME') or '',
  scratch = os.getenv('GATE_ROOT') or os.getenv('TMPDIR') or '' })
if reason_refused then error('this test refuses to run (' .. reason_refused .. ')') end
local SCRIPT = 'scripts/test-supervisor-exec.lua'
local function decode(raw) local ok, value = pcall(json.decode, tostring(raw or '')); return ok and value or nil end
local stage = tonumber(host.getenv('ROW_EXEC_STAGE') or '0') or 0
local home = host.paths().home
local data = home .. '/.wasm-agent'
local root = (os.getenv('GATE_ROOT') or os.getenv('TMPDIR')):gsub('/+$', '')
local state_path = root .. '/supervisor-exec.state'
local rendezvous = data .. '/operations-supervisor.json'
local state = decode(host.read_file(state_path)) or { failures = {}, supervisors = {}, checks = 0 }
local function save() assert(host.write_file(state_path, json.encode(state)), 'the row state is written') end
local function check(ok, label) state.checks = state.checks + 1; if not ok then state.failures[#state.failures + 1] = 'stage ' .. stage .. ': ' .. label end end
local function finish()
  for _, line in ipairs(state.failures) do print('FAIL ' .. line) end
  if #state.failures > 0 then print(string.format('supervisor-exec FAILED %d of %d checks', #state.failures, state.checks)); os.exit(1) end
  print(string.format('supervisor-exec ok (%d checks, 3 execs)', state.checks)); os.exit(0)
end
local function env_file(value) assert(host.write_file(data .. '/env', 'ROW_ENVFILE=' .. value .. '\n'), 'the env file is written') end
local function reexec(next_stage, variable)
  save()
  local raw = host.cli_reexec(json.encode({}), json.encode({ ROW_EXEC_STAGE = tostring(next_stage), WA_SCRIPT = SCRIPT, ROW_EXEC_VAR = variable }))
  check(false, 'the exec into stage ' .. next_stage .. ' happened: ' .. tostring(raw))
  finish()
end
-- One child through the supervisor, and what it printed.
local function child_says()
  local start = decode(host.operation('start', json.encode({ program = '/bin/sh', args = { '-c', 'printf "%s|%s" "$ROW_ENVFILE" "$ROW_EXEC_VAR"' },
    owner = 'row-exec', timeout_seconds = 30 }))) or {}
  if not start.operation_id then return 'not started: ' .. json.encode(start) end
  local owner = start.owner or 'row-exec'
  local settled
  for _ = 1, 30 do
    settled = decode(host.operation('await', json.encode({ id = start.operation_id, wait_for = 'settled', owner = owner, wait_ms = 1000 }))) or {}
    if settled.settled then break end
  end
  return settled and settled.stdout_path and host.read_file(settled.stdout_path) or ('unsettled: ' .. json.encode(settled))
end
local function supervisor() return (decode(host.read_file(rendezvous)) or {}).pid end
local function alive_supervisors()
  -- argv[0] is the supervisor program (the scanning shell's own command line names both words too).
  local answer = decode(host.exec('for p in /proc/[0-9]*; do a=$(tr "\\0" "\\n" < $p/cmdline 2>/dev/null | head -1); case "$a" in *wa-operations-supervisor) '
    .. 'grep -qaF -- ' .. string.format('%q', rendezvous) .. ' $p/cmdline 2>/dev/null && echo ${p#/proc/};; esac; done', '', 30, json.encode({ tool = 'bash' }))) or {}
  local list = {}
  for pid in tostring(answer.stdout or ''):gmatch('%d+') do list[#list + 1] = tonumber(pid) end
  return list
end

if stage == 0 then
  -- No operation yet in this image: the first supervisor belongs to stage 1.
  state = { failures = {}, supervisors = {}, checks = 0 }
  env_file('one')
  return reexec(1, 'a')
end
local expected = ({ 'one|a', 'two|b', 'three|c' })[stage]
local said = child_says()
check(said == expected, 'a child sees the env file as it is now and the variable this exec set: expected ' .. tostring(expected) .. ', got ' .. tostring(said))
local pid = supervisor()
check(type(pid) == 'number', 'the rendezvous names a supervisor: ' .. tostring(host.read_file(rendezvous)))
for _, earlier in ipairs(state.supervisors) do
  check(earlier ~= pid, 'this image talks to its own supervisor, not the previous image\'s (pid ' .. tostring(pid) .. ')')
end
if stage == 2 then
  -- The first image left work running when it exec'd: its supervisor finishes that work instead of cutting it.
  check(select(1, (function() local a = decode(host.exec('kill -0 ' .. tostring(state.supervisors[1]), '', 10, json.encode({ tool = 'bash' }))) or {}; return tonumber(a.code) end)()) == 0,
    'the superseded supervisor is still running the work it held (pid ' .. tostring(state.supervisors[1]) .. ')')
end
state.supervisors[#state.supervisors + 1] = pid
if stage == 1 then
  local left = decode(host.operation('start', json.encode({ program = '/bin/sh', args = { '-c', 'sleep 3' }, owner = 'row-exec', timeout_seconds = 30 }))) or {}
  check(left.operation_id ~= nil, 'work is left running across the exec: ' .. json.encode(left))
end
if stage < 3 then
  env_file(({ 'two', 'three' })[stage])
  return reexec(stage + 1, ({ 'b', 'c' })[stage])
end
-- The last image: the superseded supervisors have no owner image and no work, so they are gone (bounded wait).
local alive
for _ = 1, 60 do
  alive = alive_supervisors()
  if #alive == 1 then break end
  host.sleep(250)
end
check(#alive == 1 and alive[1] == pid, 'exactly one supervisor of this home is alive, this image\'s: ' .. json.encode(alive) .. ' (this image: ' .. tostring(pid) .. ', all: ' .. json.encode(state.supervisors) .. ')')
finish()
