-- The operator's service door (lua/core/services_cli.lua) and the master-only peer half of it.
--
-- Why this test exists: `wa services` answered "unknown command" while the only way to stop a service
-- component was a turn - which a model-less node cannot run (`docs/MODEL-LESS.md`). The failure this
-- door prevents was live on 11/11: a component that had started twice had to be stopped by hand.
--
-- What it proves, in order:
--   * every verb refuses with an exit code and a word, never silently: no verb, unknown verb, a verb
--     without a name, a name this node does not store;
--   * the CLI is dispatched from the one place `wa` dispatches commands (`lua/core/init.lua`), so the
--     verb exists in the binary an operator actually runs - not only as a module;
--   * the registry gate is the door's gate: a guest and a child agent are refused `start`/`stop` by the
--     same function the CLI and the peer capability call;
--   * with a service fixture installed, the whole lifecycle runs through the CLI: start, status, stop,
--     enable, disable - and `start`/`stop` do not change what happens at boot.
-- A fixture that is not installed is reported as a skip of the lifecycle half, never as a pass.
local json = dofile('lua/vendor/json.lua')
local services = dofile('lua/core/services.lua')
local cli = dofile('lua/core/services_cli.lua')
local checks = 0
local function check(value, label)
  checks = checks + 1
  if not value then error('SERVICES CLI CHECK FAILED: ' .. label) end
end
assert(json.decode(host.sql_exec('CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY,value TEXT NOT NULL)', '[]')).ok)
local master = { role = 'master' }
-- THIS MACHINE HAS NO UNIT for these checks (02/12): the one answer asks the unit first, and a test that stayed
-- silent would read the host's own wa-serve.service into the fixture (measured: the run was gated with "served
-- by pid 1133 (the unit wa-serve.service)" and every lifecycle check after it failed).
local function run(argv)
  return cli.run(argv, {
    exec = function() return '{"code":1,"stdout":"","stderr":"no such unit"}' end,
    read_file = function(path) error('no such file: ' .. tostring(path)) end,
    paths = {},
  })
end


-- Refusals: each one is a code AND a reason, because a script that stops a service must not read
-- "it refused" as "it stopped".
check(run({}) == 2, 'no verb is a usage refusal')
check(run({ 'help' }) == 0, 'help is a request, never a change')
check(run({ 'frobnicate' }) == 2, 'an unknown verb is refused')
check(run({ 'start' }) == 2, 'start without a name is refused')
check(run({ 'status', 'no-such-service' }) == 1, 'status of a service this node does not store is refused')
check(run({ 'stop', 'no-such-service' }) == 1, 'stop of a service this node does not store is refused')
check(run({ 'enable', 'no-such-service' }) == 1, 'enable of a service this node does not store is refused')

-- The verb exists in the CLI an operator runs: `lua/core/init.lua` is the dispatch table `wa` falls
-- through to ("unknown command" came from there), and it must route `services` to this module.
local init = host.read_file('lua/core/init.lua') or ''
check(init:find('command == "services"', 1, true) ~= nil, 'wa dispatches a `services` command')
check(init:find('services_cli', 1, true) ~= nil, 'and sends it to lua/core/services_cli.lua')
check(init:find('services list|status|start|stop|enable|disable', 1, true) ~= nil, 'and names it in `wa help`')

-- The peer half is a capability of this node, gated by the same registry function: the gate that a
-- remote caller meets is the gate a guest meets here.
local server = host.read_file('lua/core/server.lua') or ''
check(server:find('capability == "services"', 1, true) ~= nil, 'the `services` peer capability has a branch')
check(server:find('services=true', 1, true) ~= nil, 'and is in the managed-capability list')
check(server:find('services = true', 1, true) ~= nil, 'and is graded `control` for the mesh')
check(services.control({ action = 'start', name = 'x' }, { role = 'guest' }).error == 'forbidden', 'a guest cannot start a service')
check(services.control({ action = 'stop', name = 'x' }, { role = 'guest' }).error == 'forbidden', 'a guest cannot stop one')
check(services.control({ action = 'start', name = 'x' }, { role = 'master', subagent = {} }).error == 'services_management_forbidden_for_subagent', 'a child agent cannot start one')
check(services.control({ action = 'stop', name = 'x' }, { role = 'master', subagent = {} }).error == 'services_management_forbidden_for_subagent', 'a child agent cannot stop one')

-- A missing optional fixture skips only the lifecycle. An invalid installation is a failure.
local fixture
for _, c in ipairs(host.components and json.decode(host.components()) or {}) do
  if c.name == 'svc-echo' or c.name == 'svc-echo-v1' then
    assert(c.ok and c.sha256, c.name .. ': ' .. tostring(c.error))
    fixture = fixture or c
  end
end
if not fixture then
  assert((host.getenv('WA_SVC_ECHO_COMPONENT_WASM') or '') == '', 'requested svc-echo not installed')
  print('services cli checks: ' .. checks .. ' (no service fixture installed; lifecycle checks skipped)')
  return
end
local name = fixture.name

-- A running handle alone does not prove the guest ran. Both kernel contracts emit a heartbeat
-- after startup. The service log survives stop, so enable must produce its own heartbeat.
local function logs()
  local reply = services.control({ action = 'logs', name = name }, master)
  assert(reply.ok and reply.log, name .. ': ' .. tostring(reply.error))
  return reply.log, reply.bytes or 0
end
local function launch(verb, label)
  local _, offset = logs()
  check(run({ verb, name }) == 0, label)
  local deadline = host.monotonic_ms() + 5000
  repeat
    local log, size = logs()
    if size < offset then offset = 0 end -- rotated at start
    local fresh = log:sub(math.max(1, #log - (size - offset) + 1))
    if fresh:find('heartbeat\n', 1, true) then break end
    assert(host.monotonic_ms() < deadline, verb .. ': no new heartbeat: ' .. fresh)
    host.sleep('50')
  until false
  local row = services.inventory().services[1]
  assert(row.name == name and row.live.sha256 == fixture.sha256, verb .. ': wrong service or pin')
  return row
end

local put = services.control({ action = 'put', definition = { name = name }, expected_revision = services.inventory().revision }, master)
check(put.ok and put.enabled == false, 'the fixture is stored disabled')

check(run({ 'list' }) == 0, 'list prints')
check(run({ 'list', '--json' }) == 0, 'list --json prints the registry answer')
local row = launch('start', 'start runs it')
check(row.live.state == 'running', 'running after `wa services start`: ' .. tostring(row.live.state))
check(row.enabled == false, 'start does not decide the boot question')
check(run({ 'status', name }) == 0, 'status prints')
check(run({ 'status', name, '--json' }) == 0, 'status --json prints the host answer')
check(run({ 'stop', name }) == 0, 'stop stops it')
row = services.inventory().services[1]
check(row.live.state == 'not_running', 'stopped after `wa services stop`: ' .. tostring(row.live.state))
check(row.enabled == false, 'stop does not decide the boot question either')

row = launch('enable', 'enable')
check(row.enabled == true and row.live.state == 'running', 'enable starts it and remembers the boot decision')
check(services.autostart().started[name] ~= nil, 'and autostart finds it already running')
check(run({ 'disable', name }) == 0, 'disable')
row = services.inventory().services[1]
check(row.enabled == false and row.live.state == 'not_running', 'disable stops it and forgets the boot decision')
check(services.control({ action = 'remove', name = name, expected_revision = services.inventory().revision }, master).ok, 'the fixture is removed again')

print('services cli ok: ' .. checks .. ' checks')
