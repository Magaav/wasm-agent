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
-- Moved by "a ship publishes nothing" (30/11): a landing's old release row is not the ship lane's any more.
check(ship.publish == nil, 'the ship lane carries no publish: ' .. json.encode(ship.publish))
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
check(screen:find('STUCK: #5', 1, true) and not screen:find('per-landing publish', 1, true), 'a stuck holder is on the screen, a per-landing publish never')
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
-- THE LAST GREEN (Fable 30/11): sha, landings behind, verdict age, and where the verdict's time went.
do
  local log = table.concat({
    '2026-11-30T20:00:00Z factory-health: measuring aaaaaaaaaaaa (previous 999999999999)',
    '2026-11-30T20:30:00Z factory-health: aaaaaaaaaaaa green: artifact requested for the release lane',
    '2026-11-30T21:00:00Z factory-health: bbbbbbbbbbbb green: 1 flaky row(s) not counted: artifact requested',
    '2026-11-30T21:10:00Z factory-health: measuring cccccccccccc (previous bbbbbbbbbbbb)' }, '\n')
  local g = factory.last_green(log)
  check(g and g.sha == 'bbbbbbbbbbbb', 'the newest green verdict is the last green: ' .. tostring(g and g.sha))
  check(g and g.at == 1796072400, 'its time is read as UTC: ' .. tostring(g and g.at))
  check(factory.last_green('2026-11-30T21:10:00Z factory-health: measuring cccccccccccc') == nil, 'no green verdict, no last green')
  local saved_read, saved_run = factory.read, factory.run
  factory.read = function(p)
    if p:find('health.log', 1, true) then return log end
    if p:find('health.phases', 1, true) then return '1796072400\tbbbbbbbbbbbb\twaited 0s, suite 600s, confirm 60s (1 alone run(s)), bisect 0s\n' end
  end
  local asked
  factory.run = function(c) asked = c; return { code = 0, stdout = '3\n' } end
  local hg = factory.health_green('/repo', 1796072400 + 1800)
  check(hg and hg.behind == 3 and asked:find('rev-list --count --first-parent bbbbbbbbbbbb..origin/main', 1, true), 'landings behind are counted on main: ' .. tostring(asked))
  report.green = hg
  local screen = factory.render(report)
  check(screen:find('last green bbbbbbbbbbbb, 3 landing(s) behind, verdict 30 min ago; waited 0s, suite 600s, confirm 60s', 1, true), 'the status line says it:\n' .. screen)
  report.green = nil; factory.read, factory.run = saved_read, saved_run
end
-- STUCK (30/11): health said so itself, or the tip sat without a verdict while nothing measured it.
do
  local read, run = factory.read, factory.run
  factory.read = function(p) if p:find('health.stuck', 1, true) then
    return (NOW - 600) .. '\t' .. ('a'):rep(40) .. '\tREFUSED(no_result): the fast path wrote no result file (exit 143)\n' end end
  local s = factory.health_stuck('/repo', NOW)
  check(s and s:find('no verdict for aaaaaaaaaaaa', 1, true) and s:find('(exit 143)', 1, true), 'health.stuck is read with its cause: ' .. tostring(s))
  factory.read = function(p) if p:find('health.json', 1, true) then return '{"sha":"bbbb"}' end end
  local age = 3600
  factory.run = function(c) if c:find('log -1', 1, true) then return { code = 0, stdout = ('c'):rep(40) .. ' ' .. (NOW - age) .. '\n' } end return { code = 1 } end
  s = factory.health_stuck('/repo', NOW)
  check(s and s:find('no verdict for cccccccccccc', 1, true) and s:find('no health run is alive', 1, true), 'an hour-old tip with no verdict and no run is STUCK: ' .. tostring(s))
  age = 60
  check(factory.health_stuck('/repo', NOW) == nil, 'a tip landed a minute ago is not stuck yet')
  factory.read, factory.run = read, run
  local before = report.health
  report.stuck = 'no verdict for cccccccccccc, landed 1 h ago, and no health run is alive (wa factory health)'
  check(factory.render(report):find('health   STUCK: no verdict for cccccccccccc', 1, true), 'STUCK leads the health line:\n' .. factory.render(report))
  check(factory.render(report):match('^[^\n]*\nSTUCK    no verdict for cccccccccccc'), 'and it is the first line under the title:\n' .. factory.render(report))
  report.stuck = nil; report.health = before
end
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
local measured_cmd
factory.run = function(command) measured_cmd = command; return { code = 0, stdout = 'started', stderr = '' } end
check(factory.measure('/repo') == 0 and measured_cmd:find("cd '/repo' && setsid -f bash measure/update-install.sh", 1, true), 'wa factory measure starts the measurement detached')

-- The release lane's artifacts: newest published, a waiting request, a newer failure.
local art = factory.artifacts(table.concat({
  (NOW - 900) .. '\trequested\taaaaaaaaaaaaaaaa\thealth green', (NOW - 800) .. '\tbuilt\taaaaaaaaaaaaaaaa\tnode-aaaa in 300s; installable by download: yes',
  (NOW - 100) .. '\trequested\tbbbbbbbbbbbbbbbb\thealth green', (NOW - 50) .. '\tfailed\tcccccccccccccccc\texit 8: release_not_signed',
  (NOW - 20) .. '\trequested\tdddddddddddddddd\thealth green' }, '\n'))
check(art.published.sha == 'aaaaaaaaaaaaaaaa' and art.waiting.sha == 'dddddddddddddddd' and art.failed.sha == 'cccccccccccccccc',
  'artifacts: newest published, newest waiting, newest failure')
art.published.behind = 3
report.artifacts = art
local s3 = factory.render(report)
check(s3:find('artifact newest published aaaaaaaaaaaa, 3 commit(s) behind main', 1, true) and s3:find('waiting dddddddddddd', 1, true)
  and s3:find('FAILED cccccccccccc: exit 8: release_not_signed', 1, true), 'the artifact line:\n' .. s3)
-- A published node that is NOT installable by download is not published (Fable 30/11).
local art2 = factory.artifacts(table.concat({
  (NOW - 800) .. '\tbuilt\taaaaaaaaaaaaaaaa\tnode-aaaa in 300s; installable by download: yes',
  (NOW - 60) .. '\tbuilt\teeeeeeeeeeeeeeee\tnode-eeee in 310s; installable by download: no (components-910b/agent-core.wasm missing)' }, '\n'))
check(art2.published.sha == 'aaaaaaaaaaaaaaaa' and art2.uninstallable.sha == 'eeeeeeeeeeeeeeee', 'an uninstallable build is not the newest published')
report.artifacts = art2
local s4 = factory.render(report)
check(s4:find('newest published aaaaaaaaaaaa', 1, true) and s4:find('NOT installable eeeeeeeeeeee: components-910b/agent-core.wasm missing', 1, true), 'the artifact line names it:\n' .. s4)
local art3 = factory.artifacts((NOW - 60) .. '\tbuilt\teeeeeeeeeeeeeeee\tnode-eeee in 310s')
check(art3.published == nil and art3.uninstallable.sha == 'eeeeeeeeeeeeeeee', 'a row that says nothing about installability (before 30/11) is not published')
report.artifacts = art
local art_cmd
factory.run = function(command) art_cmd = command; return { code = 0, stdout = 'started', stderr = '' } end
check(factory.artifact('/repo') == 0 and art_cmd:find("setsid -f bash '/repo/scripts/factory-artifact.sh' --repo '/repo' build", 1, true),
  'wa factory artifact starts the release lane build detached')

-- The live store's longest write hold in 24 h (wa-always-opens): an old row is ignored, the longest wins.
local longest = factory.store_locks(table.concat({
  (NOW - 90000) .. '\t70000\t1\theld\t/usr/bin/wa serve\t/\t-\tx',
  (NOW - 600) .. '\t1018\t3485155\theld\t/home/v/.local/bin/wa --db /home/v/.wasm-agent/memory.db idle-reads --session s \t/home/v\t-\tx',
  (NOW - 60) .. '\t300\t9\theld\twa serve\t/\t-\tx' }, '\n'), NOW)
check(longest and longest.ms == 1018 and longest.pid == 3485155, 'the longest hold inside 24 h wins')
report.store = { watched = true, longest = longest }
check(factory.render(report):find('| live store longest write 24 h: 1018 ms (idle-reads, pid 3485155)', 1, true), 'the health line carries the store:\n' .. factory.render(report))
check(select(2, factory.render(report):gsub('\n', '')) <= 12, 'still one screen')
report.store = { watched = false }
check(factory.render(report):find('live store not watched', 1, true), 'an unwatched store says so')

-- THE ARTIFACT ROW'S DEPLOYS (Fable 30/11, option D): one row per node from scripts/deploy-proven-trigger.sh; status shows
-- the newest (artifact row -> running), the last ten, and how far this ask node is behind the newest proven.
do
  local A = ('a'):rep(40)
  local rows = { (NOW - 900) .. '\tbuilt\t' .. A .. '\tnode-x in 9s; installable by download: yes; code x' }
  for i = 1, 11 do rows[#rows + 1] = (NOW - 800 + i) .. '\tdeploy\t' .. A .. '\tcanary: running in ' .. (40 + i) .. 's (artifact row -> running)' end
  rows[#rows + 1] = (NOW - 70) .. '\tdeploy\t' .. A .. '\tall: covered, nothing to install (an earlier release has these binaries)'
  rows[#rows + 1] = (NOW - 60) .. '\tdeploy\t' .. A .. '\tcanary: failed /health did not report aaaaaaaaaaaa within 120s; rolled back to the previous build'
  local art = factory.artifacts(table.concat(rows, '\n'))
  check(art.deploys and #art.deploys == 10, 'the newest ten deploy rows are kept')
  check(art.deploys[#art.deploys].why and art.deploys[#art.deploys].why:find('did not report', 1, true), 'a covered row is not a deploy: the newest is still the failure')
  check(art.published and art.published.sha == A, 'a deploy row does not change what is published')
  report.artifacts = art
  report.installed = { sha = ('b'):rep(40), behind = 3 }
  local text = factory.render(report)
  check(text:find('canary aaaaaaaaaaaa FAILED: /health did not report', 1, true), 'the newest deploy failed, and says why:\n' .. text)
  check(text:find('last 10: 43s 44s 45s 46s 47s 48s 49s 50s 51s fail', 1, true), 'the last ten, one word each:\n' .. text)
  check(text:find('this node: proven aaaaaaaaaaaa is 3 commit(s) ahead of installed (ask)', 1, true), 'the ask node is told, not sent:\n' .. text)
  report.installed = { sha = A, behind = 0 }
  check(factory.render(report):find('this node runs the newest proven', 1, true), 'a node on the newest proven says so')
  report.artifacts, report.installed = nil, nil
end

-- No checkout: the lane says how to name one instead of failing the whole screen.
factory.repo = function() return nil end
local bare = factory.collect({ data = '/scratch' })
check(bare.lanes.ship.error and bare.lanes.ship.error:find('WA_FACTORY_REPO', 1, true), 'no checkout names WA_FACTORY_REPO')
check(factory.render(bare):find('release', 1, true), 'and the other lanes still answer')
print('factory status ok (' .. checks .. ' checks)')
