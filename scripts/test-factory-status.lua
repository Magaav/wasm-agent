-- `wa factory status` (lua/core/factory.lua, five-lanes step 0): one screen, five lanes, each number against
-- its target, from the queue's own records and the release journals. Hermetic: the runner, the file reader and
-- the directory lister are seams, so no queue, no checkout and no node is touched.
local json = dofile('lua/vendor/json.lua')
local factory = dofile('lua/core/factory.lua')
local checks = 0
local function check(ok, label) assert(ok, label); checks = checks + 1 end

local NOW = 1796040000
factory.now = function() return NOW end
local h = 3600
-- Two attempts landed (5 and 3 min), one refused on a flaky row, one older than the window (ignored).
local history = {
  { queue_id = 1, action = 'enqueued', at = NOW - 30 * h, branch = 'old' },
  { queue_id = 1, action = 'landed', at = NOW - 30 * h + 60, branch = 'old' },
  { queue_id = 2, action = 'enqueued', at = NOW - 4 * h, branch = 'a' },
  { queue_id = 2, action = 'granted', at = NOW - 4 * h, branch = 'a' },
  { queue_id = 2, action = 'phases', at = NOW - 4 * h + 300, detail = '{"merge":2,"checks":200,"deploy_gate":5,"push":4,"rest":1}' },
  { queue_id = 2, action = 'landed', at = NOW - 4 * h + 300, branch = 'a', detail = 'a landed' },
  { queue_id = 3, action = 'enqueued', at = NOW - 3 * h, branch = 'b' },
  { queue_id = 3, action = 'refused', at = NOW - 3 * h + 600, branch = 'b',
    detail = 'checks_failed: worse on x: 1 new failing check(s) on the merged tree: esc-stops-pty (main passes)' },
  { queue_id = 4, action = 'enqueued', at = NOW - 2 * h, branch = 'c' },
  { queue_id = 4, action = 'landed', at = NOW - 2 * h + 180, branch = 'c' },
}
local status = { holder = { branch = 'd', id = 5, granted_at = NOW - 45 * 60 }, waiting = { {}, {} },
  previous_release = { id = 4, landed_at = NOW - 2 * h, release = { state = 'failed',
    targets = { x = { state = 'failed', detail = 'publish-node-binaries: signature_stale: the sums changed' } } } } }
local files = {}
factory.run = function(command)
  local out = command:match("> '([^']+)'$")
  if out then files[out] = json.encode(command:find(' status ', 1, true) and status or history) end
  return { code = 0, stdout = '', stderr = '' }
end
factory.read = function(path)
  if files[path] then return files[path] end
  if path:find('release%-2%/journal%.json$') then
    return json.encode({ created_at = NOW - 26 * h, base = 'abcdef1234567890', gate = { { seconds = 600 }, { seconds = 30 } },
      deploy = { { node = 'peer', seconds = 42, started_at = NOW - 25 * h, state = 'installed' } } })
  end
  return nil
end
factory.list = function() return { 'land-1', 'release-1', 'release-2', 'ring.json' } end
factory.data_dir = function() return '/scratch' end

local report = factory.collect({ repo = '/repo', data = '/scratch' })
local ship = report.lanes.ship
check(ship.attempts == 3, 'only attempts inside the 24 h window count: ' .. tostring(ship.attempts))
check(ship.landed == 2 and ship.refused == 1, 'two landed, one refused: ' .. json.encode(ship))
check(math.abs(ship.median_minutes - 5) < 0.01, 'the median attempt is 5 min (3, 5, 10): ' .. tostring(ship.median_minutes))
check(ship.phases and ship.phases.checks == 200 and ship.phases.deploy_gate == 5, 'a landed attempt\'s phases are read: ' .. json.encode(ship.phases))
check(ship.reasons['checks: esc-stops-pty'] == 1, 'a refusal is named by the check that failed: ' .. json.encode(ship.reasons))
check(ship.running and ship.running.id == 5 and ship.waiting == 2, 'what runs now and how many wait')
check(ship.stuck and ship.stuck.id == 5, 'a holder past 30 min is STUCK')
check(ship.publish and ship.publish.why == 'signature_stale', 'a failed per-landing publish is named: ' .. json.encode(ship.publish))
check(report.lanes.release.gate_s == 630 and report.lanes.release.run == 'release-2', 'the NEWEST release journal is read')
check(report.lanes.deploy.seconds == 42 and report.lanes.deploy.node == 'peer', 'deploy is the journal deploy step')
check(report.lanes.update.measured == false and report.lanes.install.measured == false and not factory.render(report):find('update   [%d]'),
  'update and install keep no record yet, and say so')
local screen = factory.render(report)
for _, lane in ipairs({ 'ship', 'deploy', 'release', 'update', 'install' }) do
  check(screen:find('\n' .. lane .. ' ', 1, true) ~= nil, 'the screen has the ' .. lane .. ' lane:\n' .. screen)
end
check(screen:find('median landed attempt: merge 2s, checks 200s, deploy_gate 5s', 1, true), 'the screen shows where a landing\'s seconds go:\n' .. screen)
check(screen:find('(target 10)', 1, true) and screen:find('(target 4)', 1, true), 'ship shows its targets')
check(screen:find('STUCK: #5', 1, true) and screen:find('signature_stale', 1, true), 'stuck things are on the screen')
check(select(2, screen:gsub('\n', '')) <= 12, 'one screen: at most 12 lines')

-- The factory's items: what a ship did not charge, inside the window only.
local items = factory.items(table.concat({
  (NOW - 60) .. '\tflaky\tesc-stops-pty\tmixed', (NOW - 30) .. '\tflaky\tesc-stops-pty\tmixed',
  (NOW - 90) .. '\tmain-red\tmission-amend\tabc', (NOW - 40 * h) .. '\tflaky\told-row\tx', (NOW - 5) .. '\tsuite-budget\t700s\tabc',
}, '\n'), NOW)
check(items.flaky['esc-stops-pty'] == 2 and items.flaky['old-row'] == nil, 'flaky rows are counted inside 24 h only')
check(items['main-red']['mission-amend'] == 1 and items['suite-budget'] == 1, 'main-red rows and budget reports are counted')
report.items = items
check(factory.render(report):find('flaky esc-stops-pty x2', 1, true), 'and the screen names them:\n' .. factory.render(report))

-- Health: the screen carries its last line, and the verb starts the script detached.
check(factory.render(report):find('health   never run', 1, true), 'no health log says how to start one')
report.health = '2026-11-30T14:00:00Z factory-health: x: reverted abc123 (factory/revert-abc123 landed)'
check(factory.render(report):find('health   x: reverted abc123', 1, true), 'the last health line is on the screen')
local started
factory.run = function(command) started = command; return { code = 0, stdout = 'started', stderr = '' } end
check(factory.health('/repo') == 0 and started:find("setsid -f nice -n 19 bash '/repo/scripts/factory-health.sh' --repo '/repo'", 1, true),
  'wa factory health starts the script detached at nice 19: ' .. tostring(started))

-- Update and install, from measure/update-install.sh's rows (newest per name wins).
local upd, ins = factory.measured(table.concat({
  (NOW - 99) .. '\tinstall\t20.0\t0', (NOW - 9) .. '\tinstall\t11.4\t0', (NOW - 9) .. '\tupdate\t1.7\t1',
  (NOW - 9) .. '\tupdate-installer-1\t2.84\t0', (NOW - 9) .. '\tcheck\t3.1\t0' }, '\n'))
check(ins.measured and ins.seconds == 11.4 and upd.seconds == 2.84 and upd.verb.code == 1, 'the newest install and update rows are read')
report.lanes.update, report.lanes.install = upd, ins
local s2 = factory.render(report)
check(s2:find('install  11.4 s fresh', 1, true) and s2:find('update   2.8 s installer --update, wa update REFUSED (exit 1)', 1, true),
  'update and install show their numbers, and a refusing update verb is named:\n' .. s2)
-- A publish running beside the train is not stuck.
report.lanes.ship.publish = { id = 9, state = 'running', why = '', at = NOW - 60 }
check(factory.render(report):find('publish of #9 running beside the train', 1, true) and not factory.render(report):find('STUCK: per-landing', 1, true),
  'a running publish is not STUCK')
local measured_cmd
factory.run = function(command) measured_cmd = command; return { code = 0, stdout = 'started', stderr = '' } end
check(factory.measure('/repo') == 0 and measured_cmd:find("cd '/repo' && setsid -f bash measure/update-install.sh", 1, true), 'wa factory measure starts the measurement detached')

-- No checkout: the lane says how to name one instead of failing the whole screen.
factory.repo = function() return nil end
local bare = factory.collect({ data = '/scratch' })
check(bare.lanes.ship.error and bare.lanes.ship.error:find('WA_FACTORY_REPO', 1, true), 'no checkout names WA_FACTORY_REPO')
check(factory.render(bare):find('release', 1, true), 'and the other lanes still answer')
print('factory status ok (' .. checks .. ' checks)')
