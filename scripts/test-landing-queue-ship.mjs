#!/usr/bin/env node
// A ship before the lease: a whole-suite plan proven off the lease, a narrow plan learned at the door, a narrow
// ship slower than the holder bound that is never a dead end, the off-lease trees and the line between them, and
// a static fact refused before a row queues.
//
// Row: `check landing-queue-ship node scripts/test-landing-queue-ship.mjs` (scripts/fast.sh). Every part builds its own fixture
// repository, ledger and home (scripts/lib/landing-queue-fixture.mjs), so the parts run in parallel and share nothing.
import fs from 'node:fs';
import path from 'node:path';
import {spawn, spawnSync} from 'node:child_process';
import {createQueueFixture, detachUnderWaCli} from './lib/landing-queue-fixture.mjs';

await detachUnderWaCli(import.meta.url);
const fx = createQueueFixture({part: 'ship'});
const {CLI, WORK, ORIGIN, CANONICAL, ENV, SESSION, check, git, q, qJson, lander, waitFor, fixture, branch, waitUntilFree} = fx;

// A WHOLE-SUITE SHIP IS PROVEN OFF THE LEASE (Fable 01/12). The fixture's ship check is a stub that plans "full":
// the lander runs it on origin/main + the branch in the off-lease tree before queuing, records the proof, and the
// landing then needs no retest - the lease is held for the merge and push only.
async function wholeSuiteShip() {
  await waitUntilFree();
  git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
  const runs = path.join(WORK, 'stub-ship-runs');
  branch('change/stub-ship', 'scripts/ship-check.sh', [
    '#!/usr/bin/env bash',
    'if [ "${1:-}" = --plan ]; then',
    '  if [ -n "${STUB_RETRY_PLAN:-}" ] && [ -s "${STUB_SHIP_RUNS:-}" ]; then STUB_PLAN=$STUB_RETRY_PLAN; fi',
    '  echo "plan ${STUB_PLAN:-full}"; exit 0',
    'fi',
    'echo "$PWD" >> "${STUB_SHIP_RUNS:-/dev/null}"',
    'case "$PWD" in *offlease-tree|*door-proof-tree) ;; *) [ "${STUB_SLOW_ON_LEASE:-0}" = 1 ] && sleep 6 ;; esac',
    'echo "stub ship-check green"; exit 0',
  ].join('\n') + '\n');
  const stub = q(['land', '--branch', 'change/stub-ship', '--owner', SESSION, '--checks', 'echo fixture-checks-ran']);
  check('(the fixture lands its stub ship check)', stub.status === 0, stub.stdout + stub.stderr);
  git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
  branch('change/whole-suite', 'scripts/whole-suite.sh', 'echo whole\n');
  const ship = q(['land', '--branch', 'change/whole-suite', '--owner', SESSION], {env: {STUB_SHIP_RUNS: runs}});
  const out = ship.stdout + ship.stderr;
  check('a ship whose plan is the whole suite runs it off the lease, before it queues',
    /off the lease: change\/whole-suite@[0-9a-f]+ reaches the WHOLE suite/.test(out) && out.indexOf('off the lease') < out.indexOf('enqueued'), out);
  const ran = fs.existsSync(runs) ? fs.readFileSync(runs, 'utf8').trim().split('\n') : [];
  check('...in the off-lease tree, once', ran.length === 1 && /wa-factory\/offlease-tree$/.test(ran[0]), JSON.stringify(ran));
  check('...and lands on that proof with no retest under the lease', ship.status === 0 && /retest skipped|already proven/.test(out) && !/retest required/.test(out), out);
  check('...the proof is a record (json)', qJson(['history', '--limit', '40']).some(e => { try { const f = JSON.parse(e.detail); return e.action === 'offlease-proven' && f.branch === 'change/whole-suite' && f.merged && f.digest; } catch { return false; } }));
  check('status names the off-lease tree and the unaccounted paths', /offlease: waiting \d+, oldest \d+ s, last proof \d+ s; unaccounted paths \(24 h\): \d+/.test(q(['status']).stdout), q(['status']).stdout);

  // A NARROW SHIP SLOWER THAN THE BOUND IS NEVER A DEAD END (Fable 01/12): stopped on the lease, it is proven off
  // the lease and re-enters; with main unmoved it then lands on that proof, no second on-lease run.
  git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
  const runs2 = path.join(WORK, 'stub-ship-runs-2');
  branch('change/slow-narrow', 'scripts/slow-narrow.sh', 'echo slow\n');
  const slowShip = q(['land', '--branch', 'change/slow-narrow', '--owner', SESSION], {env: {STUB_SHIP_RUNS: runs2, STUB_PLAN: 'narrow 1 row(s)', STUB_SLOW_ON_LEASE: '1', WA_LANDING_CHECKS_BOUND: '2'}});
  const o2 = slowShip.stdout + slowShip.stderr;
  const ran2 = fs.existsSync(runs2) ? fs.readFileSync(runs2, 'utf8').trim().split('\n') : [];
  // Moved by solo/lease-never-idles (Fable 01/12 07:47): a forced re-entry proves its OWN narrow plan at the door
  // (the static tree, minutes), never in the whole-suite off-lease line.
  check('a narrow ship stopped at the bound is proven on its own plan at the door and lands', slowShip.status === 0 && /checks_overrun/.test(o2) && /ran past the holder bound; proving its own plan/.test(o2), o2);
  check('...one on-lease run (stopped), one door run, nothing after', ran2.length === 2 && !/(offlease|static|door-proof)-tree$/.test(ran2[0]) && /door-proof-tree$/.test(ran2[1]), JSON.stringify(ran2));
  check('...and it is on main', spawnSync('git', ['-C', ORIGIN, 'cat-file', '-e', 'refs/heads/main:scripts/slow-narrow.sh']).status === 0);

  // If the planner falls back to full on re-entry, the door's successful run still proves that merge.
  // Forcing the ship off the lease must not also force the very same proof in an offlease-tree.
  const retryRuns = path.join(WORK, 'retry-full-runs');
  branch('change/retry-full', 'scripts/retry-full.sh', 'echo retry\n');
  const retry = q(['land', '--branch', 'change/retry-full', '--owner', SESSION], {env: {
    STUB_SHIP_RUNS: retryRuns, STUB_PLAN: 'narrow 1 row(s)', STUB_RETRY_PLAN: 'full', STUB_SLOW_ON_LEASE: '1', WA_LANDING_CHECKS_BOUND: '2',
  }});
  const retryOut = retry.stdout + retry.stderr;
  const attempts = fs.readFileSync(retryRuns, 'utf8').trim().split('\n');
  check('a forced full plan proven at the door is not run a second time off the lease',
    retry.status === 0 && /ran past the holder bound; proving its own plan \(plan full\)/.test(retryOut)
    && attempts.length === 2 && /door-proof-tree$/.test(attempts[1]), retryOut + JSON.stringify(attempts));
}

// A LANDING-PATH SHIP ARRIVES PROVEN (Fable 01/12, #262: 978 s of lease to learn two reds). A narrow ship that
// touches a path that rides alone is proven off the lease before it queues, not on the lease. Moved by
// solo/lease-never-idles (Fable 01/12 07:47: "proven means their OWN plan run off the lease, never the whole-suite
// tree line"): it is proven at the door, in the static tree, and never waits in the off-lease line. Moved again by
// solo/sqlite-open-helper: the proof runs in its own door-proof-tree, after the static tree is released.
async function landingPathShip() {
  await waitUntilFree();
  git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
  const runs = path.join(WORK, 'alone-ship-runs');
  branch('change/landing-path-ship', 'scripts/fast.sh', '#!/usr/bin/env bash\necho fixture-fast\n');
  const r = q(['land', '--branch', 'change/landing-path-ship', '--owner', SESSION], {env: {STUB_SHIP_RUNS: runs, STUB_PLAN: 'narrow 1 row(s)'}});
  const ranIn = fs.existsSync(runs) ? fs.readFileSync(runs, 'utf8').trim().split('\n') : [];
  check('a narrow ship that touches the landing path is proven off the lease before it queues', r.status === 0 && /touches the landing path/.test(r.stdout + r.stderr) && ranIn.length === 1 && /door-proof-tree$/.test(ranIn[0]), r.stdout + r.stderr + JSON.stringify(ranIn));
}

// THE PLAN BEFORE THE LEASE (Fable 01/12: four narrow ships waited behind one whole-suite proof). With the off-lease
// tree's lease held by someone else, a narrow ship still learns its plan at the door and queues at once.
async function narrowDoor() {
  await waitUntilFree();
  git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
  const items = path.join(CANONICAL, '.git', 'wa-factory');
  fs.mkdirSync(path.join(items, 'leases'), {recursive: true});
  const leaseLib = path.join(path.dirname(CLI), 'lib', 'sqlite-lease.mjs');
  const holder = spawn(process.execPath, ['-e', `import(${JSON.stringify(leaseLib)}).then(m => { m.holdLease(${JSON.stringify(items)}, 'offlease-tree'); console.log('held'); setInterval(() => {}, 1000); })`], {stdio: ['ignore', 'pipe', 'inherit']});
  await new Promise(r => holder.stdout.once('data', r));
  try {
    branch('change/narrow-door', 'scripts/narrow-door.sh', 'echo n\n');
    const started = Date.now();
    const r = q(['land', '--branch', 'change/narrow-door', '--owner', SESSION], {env: {STUB_PLAN: 'narrow 1 row(s)'}});
    check('a narrow ship learns its plan at the door and never waits for the off-lease tree', r.status === 0 && /learned at the door/.test(r.stdout + r.stderr) && Date.now() - started < 60000, r.stdout + r.stderr);
  } finally { holder.kill('SIGKILL'); }
}

// THE OFF-LEASE LINE (Fable 01/12): with the first tree busy and nothing heavy beside it, a whole-suite ship takes the
// SECOND tree; with both busy, the line is class order - a speed ship that came later is proven before a feature.
async function offLeaseLine() {
  await waitUntilFree();
  git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
  const items = path.join(CANONICAL, '.git', 'wa-factory');
  fs.mkdirSync(path.join(items, 'leases'), {recursive: true});
  const leaseLib = path.join(path.dirname(CLI), 'lib', 'sqlite-lease.mjs');
  const holdSlot = name => { const h = spawn(process.execPath, ['-e', `import(${JSON.stringify(leaseLib)}).then(m => { m.holdLease(${JSON.stringify(items)}, ${JSON.stringify(name)}); console.log('held'); setInterval(() => {}, 1000); })`], {stdio: ['ignore', 'pipe', 'inherit']}); return new Promise(r => h.stdout.once('data', () => r(h))); };
  const runs = path.join(WORK, 'slot-runs');
  const h1 = await holdSlot('offlease-tree');
  try {
    branch('change/slot-two', 'scripts/slot-two.sh', 'echo s\n');
    const r = q(['land', '--branch', 'change/slot-two', '--owner', SESSION], {env: {STUB_SHIP_RUNS: runs, STUB_PLAN: 'full'}});
    const ran = fs.existsSync(runs) ? fs.readFileSync(runs, 'utf8').trim().split('\n') : [];
    check('a whole-suite ship takes the second off-lease tree while the first is busy', r.status === 0 && ran.some(d => /offlease-tree-2$/.test(d)), r.stdout + r.stderr + JSON.stringify(ran));
    const h2 = await holdSlot('offlease-tree-2');
    try {
      git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
      branch('change/line-feature', 'scripts/line-feature.sh', 'echo f\n');
      branch('change/line-speed', 'scripts/line-speed.sh', 'echo s\n');
      const lf = lander(['land', '--branch', 'change/line-feature', '--owner', SESSION], {STUB_SHIP_RUNS: runs, STUB_PLAN: 'full'});
      await waitFor(lf, /waits for an off-lease tree/, 'the feature to wait for a tree');
      const ls = lander(['land', '--branch', 'change/line-speed', '--class', 'speed', '--owner', SESSION], {STUB_SHIP_RUNS: runs, STUB_PLAN: 'full'});
      await waitFor(ls, /waits for an off-lease tree/, 'the speed ship to wait for a tree');
      h2.kill('SIGKILL');
      await ls.ended; await lf.ended;
      const proven = qJson(['history', '--limit', '80']).filter(e => e.action === 'offlease-proven').map(e => JSON.parse(e.detail).branch);
      const iS = proven.indexOf('change/line-speed'), iF = proven.indexOf('change/line-feature');
      // history is newest first: the speed ship was proven first, so it sits LATER in this list
      check('...and the off-lease line is class order: the later speed ship is proven before the earlier feature', iS >= 0 && iF >= 0 && iS > iF && ls.code === 0 && lf.code === 0, JSON.stringify(proven) + ls.out + lf.out);
    } finally { h2.kill('SIGKILL'); }
  } finally { h1.kill('SIGKILL'); }
}

// STATIC FACTS AT THE DOOR (Fable 01/12: #242 held the lease 1944 s to learn orphan-tests). A branch that fails a
// static check is refused BEFORE it queues; with the door off, the lease runs the static checks FIRST, before the
// suite ever starts.
async function staticDoor() {
  await waitUntilFree();
  git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
  const ran = path.join(WORK, 'static-suite-ran');
  branch('change/static-red', 'scripts/wit-lint.sh', 'echo "wit-lint: fixture finding"; exit 1\n');
  const door = q(['land', '--branch', 'change/static-red', '--owner', SESSION, '--checks', `touch ${ran}`]);
  const enq = qJson(['history', '--limit', '40']).some(e => e.action === 'enqueued' && /change\/static-red /.test(e.detail || ''));
  check('a static finding is refused at the door, before the row queues', door.status === 75 && /static_failed: .*before it queues.*wit-lint: fixture finding/.test(door.stderr) && !enq && !fs.existsSync(ran), door.stdout + door.stderr);
  branch('change/static-red-lease', 'scripts/lint-wit-async.mjs', 'console.log("wit-async: fixture finding"); process.exit(1);\n');
  const onLease = spawnSync(process.execPath, [CLI, 'land', '--branch', 'change/static-red-lease', '--owner', SESSION, '--checks', `touch ${ran}`, '--repo', CANONICAL], {env: {...ENV, WA_LANDING_STATIC_DOOR: '0'}, encoding: 'utf8'});
  check('...and on the lease the static checks run first: refused before the suite starts', onLease.status === 75 && /static_failed/.test(onLease.stderr) && !fs.existsSync(ran), onLease.stdout + onLease.stderr);
  check('...and the board says a lease was spent on a static fact', /refused after holding the lease on a static check \(24 h\) 1 - RED/.test(q(['status']).stdout + q(['status']).stderr), q(['status']).stdout);
}

await fx.run(async () => {
  fixture();
  await wholeSuiteShip();
  await landingPathShip();
  await narrowDoor();
  await offLeaseLine();
  await staticDoor();
});
