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
local status = { holder = { branch = 'd', id = 5, started_at = NOW - 45 * 60, lease_held = true, owner = 'land-worker' }, waiting = { {}, {} },
  previous_release = { id = 4, landed_at = NOW - 2 * h, release = { state = 'failed',
    targets = { x = { state = 'failed', detail = 'publish-node-binaries: signature_stale: the sums changed' } } } } }
do
  local original = host.exec
  for _, case in ipairs({
    {function() error('supervisor unavailable') end, 'supervisor unavailable'},
    {function() return '{"error":"exec refused","code":1}' end, 'exec refused'},
    {function() return '{"stderr":"bind denied"}' end, 'bind denied'},
    {function() return '{}' end, 'missing exit code'},
    {function() return 'garbage' end, 'invalid execution response'},
  }) do
    host.exec = case[1]
    local result = factory.run("unused")
    check(result.code == 125 and result.stderr:find(case[2],1,true), 'host failure: ' .. case[2])
  end
  host.exec = function() return '{"code":1,"stderr":""}' end
  check(factory.run("unused").code == 1, 'ordinary process failure retains its exit code')
  host.exec = original
end
local files, serial, used = {}, 0, {}
factory.run = function(command)
  if command:find('&& mktemp ',1,true) then
    serial = serial + 1
    return { code=0, stdout='/scratch/tmp/factory-' .. serial .. '\n' }
  end
  local removed = command:match("^rm %-f '([^']+)'$")
  if removed then files[removed] = nil end
  local out = command:match("> '([^']+)'$")
  if out then check(not used[out], 'same-second readers have separate files'); used[out]=true; files[out] = json.encode(command:find(' status ', 1, true) and status or history) end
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
factory.list = function() return { 'land-1', 'release-1', 'release-2', 'release-lane', 'release-cut-v013.db', 'ring.json' } end
factory.data_dir = function() return '/scratch' end
-- The health record has its own reader; factory.read does not intercept it.
-- Exercise the populated health line without depending on the caller's main-health.json.
factory.health_record = function()
  return { sha = ('b'):rep(40), verdict = 'green', ok = true, at = '2026-11-30T14:00:00Z' }
end

local report = factory.collect({ repo = '/repo', data = '/scratch' })
check(serial == 2 and next(files) == nil, 'private scratch files are cleaned up')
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
do
  local runner, clipped = factory.run, false
  factory.run = function(command)
    if command:find('delivery.mjs', 1, true) then
      return { code = 0, stdout_truncated = clipped, stdout = json.encode({ active = 1, queued = 2, review = 4, unknown = 0,
        matched = 8, landed = 9, median_s = 777, p90_s = 1900, running_id = 55 }) }
    end
    return runner(command)
  end
  local measured = factory.collect({ repo = '/repo', data = '/scratch' })
  clipped = true
  local partial = factory.collect({ repo = '/repo', data = '/scratch' })
  check(partial.delivery.unavailable, 'must not trust a clipped stdout view even if it looks like valid JSON')
  factory.run = runner
  check(measured.delivery and measured.delivery.matched == 8, 'JSON includes the actual request lane')
  local line = factory.render(measured)
  check(line:find('1 active (#55), 2 queued, 4 need review', 1, true), 'request backlog, not just the final queue')
  check(line:find('8/9 matched', 1, true) and line:find('median 777s, p90 1900s', 1, true), 'exact revision coverage')
  check(not line:find('stage medians', 1, true), 'no fabricated stage timings on older journals')
  measured.delivery.stage_median_s = { samples=7, proof=90, handoff=1, admission=241, integration=87 }
  check(factory.render(measured):find('stage medians (7): proof 90s, handoff 1s, admission incl. review 241s, integration 87s; admission alone exceeds attempt target', 1, true), 'admission warning')
  measured.delivery.stage_median_s.admission = 240
  check(not factory.render(measured):find('admission alone exceeds', 1, true), 'at budget is not over budget')
  check(factory.render(report):find('requests unavailable', 1, true), 'no journal must not look like no requests')
end
local screen = factory.render(report)
for _, lane in ipairs({ 'ship', 'deploy', 'release', 'update', 'install' }) do
  check(screen:find('\n' .. lane .. ' ', 1, true) ~= nil, 'the screen has the ' .. lane .. ' lane:\n' .. screen)
end
check(screen:find('median landed attempt: merge 2s, checks 200s, deploy_gate 5s', 1, true), 'the screen shows where a landing\'s seconds go:\n' .. screen)
check(screen:find('(target 10)', 1, true) and screen:find('(target 4)', 1, true), 'ship shows its targets')
check(screen:find('STUCK: #5', 1, true) and not screen:find('per-landing publish', 1, true), 'a stuck holder is on the screen, a per-landing publish never')
check(screen:find('verdict bbbbbbbbbbbb green', 1, true), 'a populated health record is visible within the budget')
check(select(2, screen:gsub('\n', '')) <= 12, 'one screen: at most 12 lines')

check(screen:find('phase unknown; owner land-worker; granted ', 1, true), 'a real holder has an owner and grant time, not an inferred inner phase')
local function current(snapshot)
  local lane = factory.ship({}, snapshot, NOW)
  return lane, factory.render({ at = NOW, lanes = { ship = lane } })
end
local lane, rendered = current({ holder = { id = 7, phase = 'checking', owner = 'worker', blocker = 'waiting for proof' } })
check(lane.running.since == nil and not rendered:find('; granted ', 1, true), 'no grant time is invented')
check(rendered:find('phase checking; owner worker', 1, true) and rendered:find('blocker: waiting for proof', 1, true), 'explicit current details reach the screen')
lane, rendered = current(nil)
check(lane.waiting == nil and rendered:find('queue state unknown, ? waiting', 1, true), 'unreadable status is not idle')
lane, rendered = current({ verdict = 'free', waiting = {}, recovery = { action = 'refused', reason = 'diverged' } })
check(rendered:find('queue free, 0 waiting; blocker: diverged', 1, true), 'a free lease does not hide a recovery blocker')
lane, rendered = current({ holder = { id = 8, lease_held = false, reason = 'orphaned' } })
check(lane.running.lease_held == false and rendered:find('blocker: orphaned', 1, true), 'an orphaned grant retains the queue reason')
local incomplete = factory.ship({
  { queue_id = 1, action = 'granted', at = NOW - 60 },
  { queue_id = 1, action = 'phases', detail = '{"checks":null,"merge":0}' },
  { queue_id = 1, action = 'landed', at = NOW },
}, nil, NOW)
check(incomplete.landed == 1 and not incomplete.median_minutes and not incomplete.per_hour, 'a grant does not stand in for a missing enqueue timestamp')
check(incomplete.phases.merge == 0 and incomplete.phases.checks == nil, 'recorded zero is distinct from a missing phase sample')

do
  local read = factory.read
  factory.read = function() return '{"gate":[{"seconds":5},{}]}' end
  local cut = factory.release('/scratch', NOW)
  factory.read = read
  check(cut.measured and cut.gate_s == nil, 'a partial gate has no measured total')
end

-- A cut's wall clock and the independent local Sentinel request are different records.
do
  local list, read = factory.list, factory.read
  local dir, id = '/scratch/sentinel/', '1800000000000000000-42-00000000000000000000'
  local outcome = { schema=1, id=id, state='settled', outcome='success', requested_at=NOW-64,
    started_at=NOW-61, settled_at=NOW, prompt='private prompt', session='private session' }
  local result = { request_id=id, ok=true, verdict='installed', commit='04314f14a', expected_sha='',
    healthy_epoch=NOW-15, at_epoch=NOW-6 }
  local cut = { result='done', created_at=NOW-1524, updated_at=NOW, gate={{seconds=246}},
    steps={gate={started_at=NOW-1000, finished_at=NOW-704, seconds=296}}, publish={seconds_from_go=668} }
  local function snapshot()
    return factory.release('/scratch', NOW)
  end
  factory.list = function(path)
    if path == dir .. 'deploy-outcome' then return { id .. '.lock', id .. '.json', '../escape.json', 'older.json' } end
    return { 'release-2' }
  end
  factory.read = function(path)
    if path:find('..',1,true) then error('outcome filename escaped') end
    if path == '/scratch/land/release-2/journal.json' then return cut and json.encode(cut) end
    if path == dir .. 'deploy-outcome/' .. id .. '.json' then return json.encode(outcome) end
    if path == dir .. 'deploy-outcome/older.json' then return json.encode({schema=1,id='older',state='settled',
      requested_at=NOW-300,settled_at=NOW-10,outcome='success'}) end
    if path == dir .. 'deploy-protocol-retired/' .. id .. '/result.json' then return json.encode(result) end
  end
  local release, deploy = snapshot()
  local _
  check(release.gate_s == 296 and release.gate_checks_s == 246, 'wall clock is not the gate child sum')
  check(release.elapsed_s == 1524 and release.published_s == 668, 'publish and complete cut have separate clocks')
  check(deploy.measured and deploy.request_id == id and deploy.seconds == 64 and deploy.queue_s == 3, 'local queue to settlement')
  check(deploy.healthy_s == 49 and deploy.installer_s == 58, 'retired receipt clocks are relative to original intent')
  check(deploy.commit == '04314f14a' and not deploy.expected_sha, 'no inferred exact target from installed prefix')
  local text = factory.render({at=NOW, lanes={release=release,deploy=deploy}})
  check(text:find('healthy 49 s',1,true) and text:find('settled 64 s',1,true) and text:find('elapsed 1524 s',1,true), 'operator sees all clocks')
  check(not json.encode(deploy):find('private',1,true), 'no session data copied')
  cut = nil
  result.request_id = 'foreign'
  release, deploy = snapshot()
  check(not release.measured and deploy.seconds == 64 and not deploy.healthy_s, 'foreign results cannot supply health, missing release does not hide local settlement')
  check(deploy.receipt_error and not deploy.commit, 'no attribution from mismatched receipt')
  result.request_id, result.expected_sha = id, ('f'):rep(40)
  _, deploy = snapshot()
  check(deploy.receipt_error == 'target conflict' and not deploy.healthy_s, 'conflicting commit cannot supply health')
  result.expected_sha, result.ok = '', false
  _, deploy = snapshot()
  check(deploy.receipt_error == 'installer verdict conflict' and not deploy.healthy_s, 'watcher success is not installer verification')
  result.ok, result.healthy_epoch = true, NOW+1
  _, deploy = snapshot()
  check(deploy.seconds == 64 and not deploy.healthy_s, 'health after settlement is invalid')
  outcome.outcome = 'failure'
  _, deploy = snapshot()
  check(deploy.state == 'failure' and not deploy.healthy_s, 'never call a failed request healthy')
  outcome.state, outcome.outcome, outcome.settled_at = 'pending', nil, nil
  _, deploy = snapshot()
  check(not deploy.measured and deploy.state == 'pending' and not deploy.seconds, 'pending is not the previous success')
  outcome.state, outcome.outcome, outcome.settled_at = 'settled', 'success', NOW-70
  _, deploy = snapshot()
  check(not deploy.measured and not deploy.seconds, 'a reversed clock is not a duration')
  factory.list, factory.read = list, read
end

-- WHO PROVED, WHO APPROVED, WHO ACTED (session-control C, Victor 16/12: "just informative"): the queue's status carries
-- one entry per branch acted on (scripts/landing-queue.mjs recentWho), --json keeps every one, and the screen prints
-- the two newest - one line each - and names how many more there are.
status.who = {
  { branch = 'change/x', line = 'proof started by 7b270076 \u{b7} approved by 19fbb350 \u{b7} last 19fbb350 approved 3 min ago' },
  { branch = 'change/y', line = 'proof started by 19fbb350 \u{b7} approved by - \u{b7} last 19fbb350 proved (green) 1.0 h ago' },
  { branch = 'change/z', line = 'proof started by 7b270076 \u{b7} approved by - \u{b7} last 7b270076 proved (red) 2.0 h ago' },
}
local withWho = factory.collect({ repo = '/repo', data = '/scratch' })
check(type(withWho.who) == 'table' and #withWho.who == 3 and withWho.who[1].branch == 'change/x', 'the report (--json) carries every branch the queue named: ' .. json.encode(withWho.who))
local whoScreen = factory.render(withWho)
check(whoScreen:find('\nwho      change/x: proof started by 7b270076 \u{b7} approved by 19fbb350 \u{b7} last 19fbb350 approved 3 min ago\n', 1, true),
  'the screen prints one who line per branch:\n' .. whoScreen)
check(whoScreen:find('\nwho      change/y: proof started by 19fbb350 \u{b7} approved by - \u{b7} last 19fbb350 proved (green) 1.0 h ago (+1 more: wa factory status --json)\n', 1, true)
  and not whoScreen:find('change/z', 1, true), 'the two newest, and the rest named by count:\n' .. whoScreen)
status.who = nil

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
-- THE VERDICT IS THE RECORD'S (factory-boring item 4): sha, its judgement, landings behind, age, and where the
-- verdict's time went - read from main-health.json (factory.health_record), never from health.log's words.
do
  local B = ('b'):rep(40)
  local saved_read, saved_run, saved_record = factory.read, factory.run, factory.health_record
  factory.read = function(p)
    if p:find('health.log', 1, true) then return '2026-11-30T21:00:00Z factory-health: ' .. B:sub(1, 12) .. ' green: 1 flaky row(s) not counted' end
    if p:find('health.phases', 1, true) then return '1796072400\tbbbbbbbbbbbb\twaited 0s, suite 600s, confirm 60s (1 alone run(s)), bisect 0s\n' end
  end
  local asked
  factory.run = function(c) asked = c; return { code = 0, stdout = '3\n' } end
  factory.health_record = function() return { sha = B, verdict = 'green', ok = true, at = '2026-11-30T21:00:00Z' } end
  local v = factory.health_verdict('/repo', 1796072400 + 1800)
  check(v and v.state == 'green' and v.behind == 3 and asked:find('rev-list --count --first-parent ' .. B .. '..origin/main', 1, true), 'landings behind are counted on main: ' .. tostring(asked))
  report.verdict = v
  local screen = factory.render(report)
  check(screen:find('verdict bbbbbbbbbbbb green, 3 landing(s) behind, 30 min ago; waited 0s, suite 600s, confirm 60s', 1, true), 'the status line says it:\n' .. screen)
  -- 14/12: health.log said green, the record said red - the screen says what the record says.
  factory.health_record = function() return { sha = B, verdict = 'red', ok = false, at = '2026-11-30T21:00:00Z', failed = { { row = 'x' } } } end
  report.verdict = factory.health_verdict('/repo', 1796072400 + 1800)
  screen = factory.render(report)
  check(screen:find('verdict bbbbbbbbbbbb RED', 1, true) and not screen:find('last green', 1, true), 'a red record is red on the screen, whatever health.log says:\n' .. screen)
  factory.health_record = function() return nil end
  check(factory.health_verdict('/repo', NOW) == nil, 'no record, no verdict line')
  report.verdict = nil; factory.read, factory.run, factory.health_record = saved_read, saved_run, saved_record
end
-- STUCK (30/11): health said so itself, or the tip sat without a verdict while nothing measured it.
do
  local read, run = factory.read, factory.run
  factory.read = function(p) if p:find('health.stuck', 1, true) then
    return (NOW - 600) .. '\t' .. ('a'):rep(40) .. '\tREFUSED(no_result): the fast path wrote no result file (exit 143)\n' end end
  local s = factory.health_stuck('/repo', NOW)
  check(s and s:find('no verdict for aaaaaaaaaaaa', 1, true) and s:find('(exit 143)', 1, true), 'health.stuck is read with its cause: ' .. tostring(s))
  local saved_record = factory.health_record
  factory.read = function() return nil end
  factory.health_record = function() return { sha = 'bbbb' } end
  local age = 3600
  factory.run = function(c) if c:find('log -1', 1, true) then return { code = 0, stdout = ('c'):rep(40) .. ' ' .. (NOW - age) .. '\n' } end return { code = 1 } end
  s = factory.health_stuck('/repo', NOW)
  check(s and s:find('no verdict for cccccccccccc', 1, true) and s:find('no health run is alive', 1, true), 'an hour-old tip with no verdict and no run is STUCK: ' .. tostring(s))
  age = 60
  check(factory.health_stuck('/repo', NOW) == nil, 'a tip landed a minute ago is not stuck yet')
  -- 07/12: the verdict is read from the record health writes, never from a file left in the git dir. Measured: the
  -- tip was judged green in main-health.json while .git/wa-factory/health.json still named a commit of 02/12, and
  -- the screen said STUCK for 8.5 h.
  age = 3600
  local record = factory.health_record_path()
  check(record:sub(-17) == '/main-health.json' and not record:find('wa-factory', 1, true), 'the record is the one health writes: ' .. record)
  factory.health_record = function() return { sha = ('c'):rep(40), verdict = 'green' } end
  factory.read = function(p)
    if p:find('wa-factory/health.json', 1, true) then return '{"sha":"bbbb"}' end
  end
  check(factory.health_stuck('/repo', NOW) == nil, 'a tip the record judged is not STUCK, whatever a stale file in the git dir says')
  factory.health_record = function() return { sha = 'bbbb' } end
  factory.read = function(p)
    if p:find('wa-factory/health.json', 1, true) then return '{"sha":"' .. ('c'):rep(40) .. '"}' end
  end
  s = factory.health_stuck('/repo', NOW)
  check(s and s:find('no verdict for cccccccccccc', 1, true), 'and a stale git-dir file never hides a tip the record has not judged: ' .. tostring(s))
  factory.read, factory.run, factory.health_record = read, run, saved_record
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
check(s3:find('wa factory next', 1, true) and not s3:find('wa factory release --commit', 1, true),
  'artifact ledger requests cannot prescribe release when next may prescribe deploy')
check(s3:find('artifact ledger: newest recorded publication aaaaaaaaaaaa, 3 commit(s) behind main', 1, true) and s3:find('request recorded for dddddddddddd', 1, true)
  and s3:find('FAILED cccccccccccc: exit 8: release_not_signed', 1, true), 'the artifact line:\n' .. s3)
-- A published node that is NOT installable by download is not published (Fable 30/11).
local art2 = factory.artifacts(table.concat({
  (NOW - 800) .. '\tbuilt\taaaaaaaaaaaaaaaa\tnode-aaaa in 300s; installable by download: yes',
  (NOW - 60) .. '\tbuilt\teeeeeeeeeeeeeeee\tnode-eeee in 310s; installable by download: no (components-910b/agent-core.wasm missing)' }, '\n'))
check(art2.published.sha == 'aaaaaaaaaaaaaaaa' and art2.uninstallable.sha == 'eeeeeeeeeeeeeeee', 'an uninstallable build is not the newest published')
report.artifacts = art2
local s4 = factory.render(report)
check(s4:find('newest recorded publication aaaaaaaaaaaa', 1, true) and s4:find('NOT installable eeeeeeeeeeee: components-910b/agent-core.wasm missing', 1, true), 'the artifact line names it:\n' .. s4)
local art3 = factory.artifacts((NOW - 60) .. '\tbuilt\teeeeeeeeeeeeeeee\tnode-eeee in 310s')
check(art3.published == nil and art3.uninstallable.sha == 'eeeeeeeeeeeeeeee', 'a row that says nothing about installability (before 30/11) is not published')
report.artifacts = art
local art_cmd
factory.run = function(command) art_cmd = command; return { code = 0, stdout = 'started', stderr = '' } end
-- ONE RELEASE PATH (04/12): the verb used to start a second builder; it starts nothing and refuses by name.
check(factory.artifact == nil and factory.cli({ 'factory', 'artifact' }) == 2 and art_cmd == nil,
  'wa factory artifact starts nothing: a release is cut on command, by wa factory release')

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

-- No checkout: the lane says how to name one instead of failing the whole screen.
factory.repo = function() return nil end
local bare = factory.collect({ data = '/scratch' })
check(bare.lanes.ship.error and bare.lanes.ship.error:find('WA_FACTORY_REPO', 1, true), 'no checkout names WA_FACTORY_REPO')
check(factory.render(bare):find('release', 1, true), 'and the other lanes still answer')
print('factory status ok (' .. checks .. ' checks)')
