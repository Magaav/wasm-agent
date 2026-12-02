-- THE CLI IS NOT THE NODE (26/11, Fable item 2a).
--
-- `wa services status` asks this process kernel registry, and a name this process was never told about answers
-- not_running - measured 26/11, the CLI said not_running while the node said running. When another process serves
-- this node, the CLI must say "served by pid N; ask it" and never print its own empty registry as the node state.
-- A pid file that outlives its process is not evidence: liveness decides.
local cli = dofile('lua/core/services_cli.lua')
local checks, failed = 0, 0
local function ok(value, label) checks = checks + 1; if value then print('  ok   ' .. label) else failed = failed + 1; print('  FAIL ' .. label) end end
local function has(text, needle, label) ok(tostring(text):find(needle, 1, true) ~= nil, label .. ' (in ' .. tostring(text):sub(1, 100) .. ')') end

ok(type(cli.supervisor) == 'function', 'services_cli.supervisor is a named function')
ok(type(cli.served) == 'function', 'services_cli.served is the gate the CLI uses')

local PID_PATH = '/fixture/serve.pid'
local function fixture(files, options)
  options = options or {}
  return {
    paths = { PID_PATH },
    pid = options.pid or 100,
    -- THIS MACHINE HAS NO UNIT in these fixtures (02/12): the one answer asks the unit first, and a fixture
    -- that stayed silent would read the host's own node into the test.
    exec = function() return '{"code":1,"stdout":"","stderr":"no such unit"}' end,
    read_file = function(path)
      local value = files[path]
      if value == nil then error('no such file: ' .. tostring(path)) end
      return value
    end,
  }
end

-- 1. a live supervisor other than this process
local live = fixture({ [PID_PATH] = '4242\n', ['/proc/4242/cmdline'] = 'wa\0serve\0' })
local sup = cli.supervisor(live)
ok(sup ~= nil, 'a serve.pid naming a live pid is found')
ok(sup.pid == 4242, 'with the pid it names')
ok(sup.path == PID_PATH, 'and the file it came from')
local served = cli.served('status', live)
ok(served ~= nil, 'status is gated when another process serves the node')
ok(served.mutating == false, 'status is not a mutation')
has(served.line, 'served by pid 4242', 'and the line says who serves it')
has(served.line, 'ask it', 'with the way out: ask it')
ok(served.line:find('not_running', 1, true) == nil, 'and never says not_running')

-- 2. a verb that changes the node is refused, not run beside the supervisor
local start = cli.served('start', live)
ok(start ~= nil and start.mutating == true, 'start is refused while another process serves the node')
ok(cli.served('stop', live).mutating == true, 'and so is stop')
ok(cli.served('enable', live).mutating == true, 'and enable')

-- 3. list is not gated: its rows are the stored definitions
ok(cli.served('list', live) == nil, 'list still runs (stored definitions, not live state)')

-- 4. a pid file that outlives its process is not evidence
local stale = fixture({ [PID_PATH] = '4242\n' })
ok(cli.supervisor(stale) == nil, 'a stale serve.pid (no live pid) is not a supervisor')
ok(cli.served('status', stale) == nil, 'so status is not gated by it')

-- 5. this process is the node: its own pid is not another supervisor
local mine = fixture({ [PID_PATH] = '100\n', ['/proc/100/cmdline'] = 'wa\0serve\0' })
ok(cli.supervisor(mine) == nil, 'the CLI own pid in the file is not another supervisor')

-- 6. no pid file at all is the ordinary CLI case
local none = fixture({})
ok(cli.supervisor(none) == nil, 'no serve.pid means no supervisor claimed here')
ok(cli.served('status', none) == nil, 'and nothing is gated')

-- 7. the gate is wired into M.run, and its JSON names the refusal
local src = host.read_file('lua/core/services_cli.lua') or ''
has(src, 'local served = M.served(verb, options)', 'M.run asks the gate')
has(src, 'cli_is_not_the_node', 'and the machine answer carries its own error name')
has(src, 'served_by', 'with the pid that serves the node')

-- 8. the paths it looks at
local paths = cli.serve_pid_paths({})
ok(type(paths) == 'table', 'serve_pid_paths answers a list')

-- 9. A USER UNIT IS THE ANSWER TO "WHICH PID IS THE NODE" (02/12, Fable). Under a unit the CLI reads no pid
-- file at all: systemd's MainPID is the node, and a copy beside a unit goes stale the moment systemd restarts
-- the node on its own (measured on avell 02/12: the file named 2335382, the unit's MainPID was 1133). Before
-- this the CLI had no path to `~/.local/bin` at all, so on that machine it refused nothing and printed its own
-- empty registry as the node state.
local reads = {}
local function no_files(path)
  reads[#reads + 1] = path
  error('no such file: ' .. tostring(path))
end
-- The unit scope answers first: `--user` names the MainPID, the system manager has nothing.
local function user_unit(pid, options)
  options = options or {}
  options.exec = options.exec or function(command)
    if tostring(command):find('--user', 1, true) then
      return '{"code":0,"stdout":"' .. tostring(pid) .. '","stderr":""}'
    end
    return '{"code":1,"stdout":"","stderr":"no such unit"}'
  end
  options.read_file = options.read_file or no_files
  options.paths = options.paths or { PID_PATH }
  options.pid = options.pid or 100
  return options
end
local unit = user_unit(4242)
local who = cli.supervisor(unit)
ok(who ~= nil, 'a user unit that runs the node is a supervisor')
ok(who ~= nil and who.pid == 4242, 'with the unit MainPID')
ok(who ~= nil and who.source == 'unit', 'and says the answer came from the unit')
ok(#reads == 0, 'and no pid file was read (' .. #reads .. ' reads)')
local gated = cli.served('stop', user_unit(4242))
ok(gated ~= nil and gated.mutating == true, 'stop is refused while a unit runs the node')
has(gated and gated.line or '', 'served by pid 4242', 'and the line names the pid systemd reports')
local st = cli.served('status', user_unit(4242))
ok(st ~= nil and st.mutating == false, 'status is gated but not a mutation')
-- The unit wins over a file that names another live pid: a copy beside a unit is not an answer.
local both = user_unit(4242, { read_file = function(path)
  reads[#reads + 1] = path
  if path == PID_PATH then return '7777\n' end
  if path == '/proc/7777/cmdline' then return 'wa\0serve\0' end
  error('no such file: ' .. tostring(path))
end })
ok(cli.supervisor(both).pid == 4242, 'the unit answers even when a pid file names another live pid')
ok(#reads == 0, 'and the file is still not read while the unit answers')
-- A unit that reports no MainPID (a stopped unit) falls back to the file, which is the old rule.
local stopped = user_unit(0, { read_file = fixture({ [PID_PATH] = '4242\n', ['/proc/4242/cmdline'] = 'wa\0serve\0' }).read_file })
local fell = cli.supervisor(stopped)
ok(fell ~= nil and fell.pid == 4242 and fell.source == 'file', 'a stopped unit leaves the live pid file as the answer')


-- 12. A UNIT NAME IS NOT A COMMAND (Fable 02/12 14:40Z): the probe builds a `systemctl … show <unit>` line, so a
-- name carrying a space or a metacharacter would have become part of it. Only systemd's own name shape is
-- accepted, and anything else is refused BY NAME with nothing executed.
local calls = {}
local function recorder(command) calls[#calls + 1] = command; return '{"code":1,"stdout":"","stderr":""}' end
local evil = user_unit(4242, { exec = recorder })
evil.unit = 'wa-serve.service; rm -rf /'
local refusal = cli.node_pid(evil)
ok(refusal ~= nil and refusal.refused ~= nil, 'a unit name that is not a name is refused by name')
has(refusal and refusal.refused or '', 'ends in .service', 'and the refusal says the rule')
ok(#calls == 0, 'and no command line was built from it (' .. #calls .. ' calls)')
ok(cli.unit_name('wa-serve@x.service') == 'wa-serve@x.service', 'a real unit name is accepted')
ok(cli.unit_name('wa-serve.service; id') == nil, 'a name with a shell metacharacter is not a unit name')
ok(cli.unit_name('../../etc/passwd') == nil, 'and neither is a path')
ok(cli.unit_name('wa..service') == nil, 'and a name with a dot-dot in it is refused (a literal match, not a pattern)')
ok(cli.unit_name('wa serve.service') == nil, 'and neither is a name with a space in it')
-- A valid name does reach the probe, unchanged, so the rule is a filter and not a blanket refusal.
local seen = {}
local good = user_unit(4242, { exec = function(command)
  seen[#seen + 1] = command
  if tostring(command):find('--user', 1, true) then return '{"code":0,"stdout":"4242","stderr":""}' end
  return '{"code":1,"stdout":"","stderr":"no such unit"}'
end })
good.unit = 'wa-serve@blue.service'
ok(cli.supervisor(good) ~= nil and #seen == 1 and tostring(seen[1]):find('wa-serve@blue.service', 1, true) ~= nil,
  'a valid unit name is asked for exactly as given')

if failed > 0 then print(string.format('services cli served FAILED (%d checks, %d failed)', checks, failed)) return 1 end
print(string.format('services cli served ok (%d checks)', checks))
return 0
