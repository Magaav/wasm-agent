#!/usr/bin/env node
// One queue and its classes, and the merge train: a later speed landing granted before an earlier feature, three
// cars landed on one run of the checks, a red train split by reach, and a flaky name that ejects a rider instead
// of refusing it.
//
// Row: `check landing-queue-train node scripts/test-landing-queue-train.mjs` (scripts/fast.sh). Every part builds its own fixture
// repository, ledger and home (scripts/lib/landing-queue-fixture.mjs), so the parts run in parallel and share nothing.
import fs from 'node:fs';
import path from 'node:path';
import {spawnSync} from 'node:child_process';
import {createQueueFixture, detachUnderWaCli} from './lib/landing-queue-fixture.mjs';

await detachUnderWaCli(import.meta.url);
const fx = createQueueFixture({part: 'train'});
const {WORK, ORIGIN, CANONICAL, SESSION, check, git, q, qJson, rowIdOf, lander, waitFor, release, fixture, branch, waitUntilFree, endHolder} = fx;

// ONE QUEUE, CLASSES (Fable 01/12: the reach fix that made six landings cheap sat fourth behind them). A holder keeps
// the lease; a feature queues, then a speed landing queues AFTER it. On release the speed landing is granted first,
// and the feature lands after it, on top of it. An unknown class is refused before anything queues.
async function classes() {
  // The class is judged on a branch that exists: in the one-file suite this branch was made by the withdrawn-waiter
  // case, and this part owns its own fixture.
  branch('change/next-waiter', 'docs/next-waiter.md', '# next\n');
  const bad = q(['land', '--branch', 'change/next-waiter', '--owner', SESSION, '--class', 'urgent', '--checks', 'echo fixture-checks-ran']);
  check('an unknown class is refused by name', bad.status === 75 && /unknown_class: --class urgent/.test(bad.stdout + bad.stderr), bad.stdout + bad.stderr);
  // The cases above end their holders by the acquire's own timeout: wait until the queue is free before holding.
  await waitUntilFree();
  const hold = lander(['acquire', '--branch', 'change/c-holds', '--owner', SESSION, '--wait-seconds', '60']);
  const holdId = rowIdOf(await waitFor(hold, /GRANTED/, 'the holder to be granted'));
  branch('change/c-feature', 'docs/c-feature.md', '# feature\n');
  branch('change/c-speed', 'docs/c-speed.md', '# speed\n');
  const feature = lander(['land', '--branch', 'change/c-feature', '--owner', SESSION, '--checks', 'echo fixture-checks-ran']);
  await waitFor(feature, /#(\d+)[^\n]*waiting/, 'the feature to queue first');
  const speed = lander(['land', '--branch', 'change/c-speed', '--owner', SESSION, '--class', 'speed', '--checks', 'echo fixture-checks-ran']);
  await waitFor(speed, /#(\d+)[^\n]*waiting/, 'the speed landing to queue second');
  const st = qJson(['status']);
  check('status puts the later speed landing first, and says each class',
    st.waiting[0]?.branch === 'change/c-speed' && st.waiting[0]?.class === 'speed' && st.waiting[1]?.class === 'feature', JSON.stringify(st.waiting));
  endHolder(holdId);
  await speed.ended; await feature.ended;
  check('...both land', speed.code === 0 && feature.code === 0, speed.out + feature.out);
  const order = git(ORIGIN, 'log', '--format=%s', '--first-parent', 'refs/heads/main').split('\n');
  const iSpeed = order.findIndex(s => /c-speed/.test(s)), iFeature = order.findIndex(s => /c-feature/.test(s));
  check('...the speed landing first: the feature merged on top of it', iSpeed > iFeature && iFeature >= 0, order.slice(0, 6).join(' | '));
  const enq = qJson(['history', '--limit', '40']).filter(e => e.action === 'enqueued' && /change\/c-(speed|feature)/.test(e.detail || ''));
  check('...and the log records each class', enq.some(e => /c-speed.*class speed/.test(e.detail)) && enq.some(e => /c-feature.*class feature/.test(e.detail)), JSON.stringify(enq));
}

// THE MERGE TRAIN (Fable 01/12). Three landings wait behind a holder; when it lets go, the first is granted, takes the
// other two onto its train, runs the checks ONCE on the three merges, and lands all three in one push - each with its
// own merge commit and its own decision record; the riders' landers exit 0 naming the train.
async function train() {
  await waitUntilFree();
  git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
  const TRAIN = {WA_LANDING_TRAIN: '1'};
  const runs = path.join(WORK, 'train-check-runs');
  const checks = `echo "$(git rev-parse HEAD)" >> ${runs}; echo fixture-checks-ran`;
  const hold = lander(['acquire', '--branch', 'change/t-holds', '--owner', SESSION, '--wait-seconds', '60']);
  const holdId = rowIdOf(await waitFor(hold, /GRANTED/, 'the holder to be granted'));
  const cars = ['t1', 't2', 't3'].map(n => { branch(`change/train-${n}`, `scripts/train-${n}.sh`, `echo ${n}\n`); return n; });
  const landers = [];
  for (const n of cars) {
    const l = lander(['land', '--branch', `change/train-${n}`, '--owner', SESSION, '--checks', checks], TRAIN);
    await waitFor(l, /#(\d+)[^\n]*waiting/, `train-${n} to queue`);
    landers.push(l);
  }
  endHolder(holdId);
  for (const l of landers) await l.ended;
  check('a train lands every car', landers.every(l => l.code === 0), landers.map(l => l.out).join('\n----\n'));
  check('...the riders\' landers say which train carried them', /landed on train #\d+/.test(landers[1].out) && /landed on train #\d+/.test(landers[2].out), landers[1].out + landers[2].out);
  const ranOn = fs.existsSync(runs) ? fs.readFileSync(runs, 'utf8').trim().split('\n') : [];
  check('...the checks ran ONCE, on the three merges', ranOn.length === 1, JSON.stringify(ranOn));
  const fp = git(ORIGIN, 'log', '--format=%s', '--first-parent', '-3', 'refs/heads/main').trim().split('\n');
  check('...each car keeps its own merge commit, in queue order', /train-t3/.test(fp[0]) && /train-t2/.test(fp[1]) && /train-t1/.test(fp[2]), fp.join(' | '));
  const hist = qJson(['history', '--limit', '80']);
  check('...and each has its own decision record', ['t1', 't2', 't3'].every(n => {
    const row = hist.find(e => e.action === 'enqueued' && new RegExp(`change/train-${n} `).test(e.detail || ''));
    return row && hist.some(e => e.action === 'push-decided' && e.queue_id === row.queue_id);
  }), JSON.stringify(hist.filter(e => /push-decided|train/.test(e.action))));
}

// A RED TRAIN IS SPLIT BY REACH: the failing name reads what one rider changed; that rider is refused, the rest run
// again and land.
async function redTrain() {
  await waitUntilFree();
  git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
  const TRAIN = {WA_LANDING_TRAIN: '1'};
  const checks = 'if [ -e scripts/test-bad-train.lua ]; then printf "lua\\tscripts/test-bad-train.lua\\n" >> "$WA_SHIP_FAILED"; echo "FAIL scripts/test-bad-train.lua"; exit 1; fi; echo fixture-checks-ran';
  const hold = lander(['acquire', '--branch', 'change/r-holds', '--owner', SESSION, '--wait-seconds', '60']);
  const holdId = rowIdOf(await waitFor(hold, /GRANTED/, 'the holder to be granted'));
  branch('change/red-g1', 'scripts/red-g1.sh', 'echo g1\n');
  branch('change/red-bad', 'scripts/test-bad-train.lua', 'print("bad")\n');
  branch('change/red-g2', 'scripts/red-g2.sh', 'echo g2\n');
  const ls = [];
  for (const b of ['change/red-g1', 'change/red-bad', 'change/red-g2']) {
    const l = lander(['land', '--branch', b, '--owner', SESSION, '--checks', checks], TRAIN);
    await waitFor(l, /#(\d+)[^\n]*waiting/, `${b} to queue`);
    ls.push(l);
  }
  endHolder(holdId);
  for (const l of ls) await l.ended;
  const all = ls.map(l => l.out).join('\n----\n');
  const h2 = qJson(['history', '--limit', '120']);
  const badRow = h2.find(e => e.action === 'enqueued' && /change\/red-bad /.test(e.detail || ''));
  check('a red train EJECTS the rider its failing name reads (a record, not a refusal)', badRow && h2.some(e => e.queue_id === badRow.queue_id && e.action === 'ejected' && /test-bad-train\.lua/.test(e.detail)), JSON.stringify(h2.filter(e => badRow && e.queue_id === badRow.queue_id)));
  check('...and only its own lone run refuses it', ls[1].code === 75 && /checks_failed/.test(ls[1].out) && !/ended while waiting/.test(ls[1].out), ls[1].out);
  check('...and the rest land', ls[0].code === 0 && ls[2].code === 0, all);
  check('...main has the good cars and not the bad one',
    spawnSync('git', ['-C', ORIGIN, 'cat-file', '-e', 'refs/heads/main:scripts/red-g1.sh']).status === 0
    && spawnSync('git', ['-C', ORIGIN, 'cat-file', '-e', 'refs/heads/main:scripts/red-g2.sh']).status === 0
    && spawnSync('git', ['-C', ORIGIN, 'cat-file', '-e', 'refs/heads/main:scripts/test-bad-train.lua']).status !== 0, all);
}

// A FLAKY NAME NEVER CONVICTS A RIDER (Fable 01/12). The first train run is red on a name that reads rider X's change;
// X is ejected (not refused), the rest land, and X - whose lone run is green - lands too. While X rides, withdraw on
// it is refused: the train may already have decided its push.
async function flakyName() {
  await waitUntilFree();
  git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
  const TRAIN = {WA_LANDING_TRAIN: '1'};
  const flag = path.join(WORK, 'flaky-flag'); fs.writeFileSync(flag, 'red');
  const slept = path.join(WORK, 'flaky-slept');
  const goOn = path.join(WORK, 'flaky-go');
  // THE TRAIN'S FIRST RUN WAITS FOR THIS CASE, NOT FOR A CLOCK (measured 01/12): a `sleep 8` held the window open for
  // the `riding` poll below and cost 8 s; the `sleep 3` this mission first cut it to was narrow enough that the poll
  // missed it and burned its whole 120 s bound (run 3 of the first measurement triple did exactly that - a flaky
  // check, which is a weakened one). The stub now holds its run until this case has made the withdraw attempt.
  const checks = `if [ -e ${flag} ] && [ -e scripts/flaky-x.sh ]; then [ -e ${slept} ] || { touch ${slept}; while [ ! -e ${goOn} ]; do sleep 0.05; done; }; rm -f ${flag}; printf "lua\\tscripts/flaky-x.sh\\n" >> "$WA_SHIP_FAILED"; echo "FAIL scripts/flaky-x.sh"; exit 1; fi; echo fixture-checks-ran`;
  const hold = lander(['acquire', '--branch', 'change/f-holds', '--owner', SESSION, '--wait-seconds', '60']);
  const holdId = rowIdOf(await waitFor(hold, /GRANTED/, 'the holder to be granted'));
  branch('change/flaky-h', 'scripts/flaky-h.sh', 'echo h\n');
  branch('change/flaky-x', 'scripts/flaky-x.sh', 'echo x\n');
  branch('change/flaky-y', 'scripts/flaky-y.sh', 'echo y\n');
  const ls = []; const ids = [];
  for (const b of ['change/flaky-h', 'change/flaky-x', 'change/flaky-y']) {
    const l = lander(['land', '--branch', b, '--owner', SESSION, '--checks', checks], TRAIN);
    const w = await waitFor(l, /#(\d+)[^\n]*waiting/, `${b} to queue`);
    ids.push(Number(/#(\d+)[^\n]*waiting/.exec(w)[1])); ls.push(l);
  }
  endHolder(holdId);
  // While the train's first run sleeps, X rides: a withdraw is refused by name.
  let riding = false;
  for (let i = 0; i < 1200 && !riding; i++) { riding = /riding: .*flaky-x on train/.test(q(['status']).stdout); if (!riding) await new Promise(r => setTimeout(r, 100)); }
  const wd = q(['withdraw', '--id', String(ids[1]), '--owner', SESSION, '--evidence', 'fixture: withdraw while riding']);
  // LET THE RUN FINISH WHATEVER HAPPENED: opened before the check, so a red here can never leave the train's stub
  // waiting for a case that has already thrown.
  fs.writeFileSync(goOn, 'go\n');
  check('withdraw on a riding row is refused: it is the train\'s until it returns', riding && wd.status === 75 && /riding: #\d+ is riding train #\d+; withdraw it after it returns/.test(wd.stdout + wd.stderr), wd.stdout + wd.stderr);
  // The flake clears once X is ejected (its lone run is green).
  for (let i = 0; i < 120; i++) {
    if (qJson(['history', '--limit', '60']).some(e => e.queue_id === ids[1] && e.action === 'ejected')) break;
    await new Promise(r => setTimeout(r, 500));
  }
  fs.rmSync(flag, {force: true});
  for (const l of ls) await l.ended;
  const all = ls.map(l => l.out).join('\n----\n');
  const hx = qJson(['history', '--limit', '120']).filter(e => e.queue_id === ids[1]);
  check('a flaky name ejects rider X - never refuses it', hx.some(e => e.action === 'ejected') && !hx.some(e => e.action === 'refused'), JSON.stringify(hx));
  check('...the others land on the train, and X lands alone at its turn', ls.every(l => l.code === 0) && !/landed on train/.test(ls[1].out), all);
}

// PROVEN BRANCHES RIDE (golden path 12/12). Every factory branch is proven off the lease before it queues, and a proven
// row was barred from riding - so trains never formed and parallel workers landed one at a time. Two of three cars here
// carry an off-lease proof of their own tip; they ride anyway, and the checks still run once, on the merged tree.
async function provenRide() {
  await waitUntilFree();
  git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
  const TRAIN = {WA_LANDING_TRAIN: '1'};
  const runs = path.join(WORK, 'proven-check-runs');
  const checks = `echo "$(git rev-parse HEAD)" >> ${runs}; echo fixture-checks-ran`;
  const hold = lander(['acquire', '--branch', 'change/p-holds', '--owner', SESSION, '--wait-seconds', '60']);
  const holdId = rowIdOf(await waitFor(hold, /GRANTED/, 'the holder to be granted'));
  const cars = ['p1', 'p2', 'p3'];
  for (const n of cars) branch(`change/proven-${n}`, `scripts/proven-${n}.sh`, `echo ${n}\n`);
  const {DatabaseSync} = await import('node:sqlite');
  const db = new DatabaseSync(path.join(git(CANONICAL, 'rev-parse', '--absolute-git-dir').trim(), 'wa-landing-queue', 'queue.sqlite'));
  for (const n of ['p2', 'p3']) {
    const tip = git(CANONICAL, 'rev-parse', `change/proven-${n}`).trim();
    db.prepare('INSERT INTO log(at,queue_id,action,detail) VALUES(?,?,?,?)').run(Math.floor(Date.now() / 1000), 0, 'offlease-proven',
      JSON.stringify({branch: `change/proven-${n}`, tip, merged: tip}));
  }
  db.close();
  const landers = [];
  for (const n of cars) {
    const l = lander(['land', '--branch', `change/proven-${n}`, '--owner', SESSION, '--checks', checks], TRAIN);
    await waitFor(l, /#(\d+)[^\n]*waiting/, `proven-${n} to queue`);
    landers.push(l);
  }
  endHolder(holdId);
  for (const l of landers) await l.ended;
  check('proven cars ride the train and every car lands', landers.every(l => l.code === 0) && /landed on train #\d+/.test(landers[1].out) && /landed on train #\d+/.test(landers[2].out),
    landers.map(l => l.out).join('\n----\n'));
  const ranOn = fs.existsSync(runs) ? fs.readFileSync(runs, 'utf8').trim().split('\n') : [];
  check('...and the checks ran once, on the merged tree of all three', ranOn.length === 1, JSON.stringify(ranOn));
}

// THE LANE HANDS OVER A TRAIN (13/12: #177 and #178, both proven, queued 1 s apart, landed one at a time). The lane
// runner itself (scripts/q-runner.mjs runTrain, the step the land lane runs: landing-queue land) and NO holder keeping
// the lease while they queue: two requests in the lane's journal land in ONE train - one checks run, one push - and a
// request that touches the landing path is handed over alone and lands alone. Each landing's train decision is logged.
async function laneHandover() {
  await waitUntilFree();
  git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
  const {openJournal, submit} = await import('./lib/queue/journal.mjs');
  const {runTrain} = await import('./q-runner.mjs');
  const {landingQueueLand, noopStep} = await import('./lib/queue/steps.mjs');
  const runs = path.join(WORK, 'lane-check-runs');
  const checks = `echo "$(git rev-parse HEAD)" >> ${runs}; echo fixture-checks-ran`;
  branch('change/lane-h1', 'scripts/lane-h1.sh', 'echo h1\n');
  branch('change/lane-h2', 'scripts/lane-h2.sh', 'echo h2\n');
  branch('change/lane-alone', 'scripts/landing-queue-note.txt', 'alone\n');
  const db = openJournal(path.join(WORK, 'lane-journal.db'));
  const req = {};
  for (const b of ['change/lane-h1', 'change/lane-h2', 'change/lane-alone']) {
    req[b] = submit(db, {branch: b, sha: git(CANONICAL, 'rev-parse', b).trim(), mission: 'lane', note: `owner:${SESSION}`}).id;
  }
  // The step's child inherits this process's environment under the one it is given: the fixture's ENV DELETES the worker
  // markers, so they are blanked here (an empty marker is not a worker), or the lander refuses this row's own landings.
  const blank = Object.fromEntries(['WASM_AGENT_SESSION_ID', 'WA_SESSION_ID', 'WA_SESSION', 'WA_MISSION', 'WASM_AGENT_IN_TURN', 'WA_LANDING_QUEUE_DIR'].map(k => [k, '']));
  const step = landingQueueLand({canonical: CANONICAL, script: fx.CLI, env: {...fx.ENV, ...blank, WA_LANDING_TRAIN: '1'}, args: ['--checks', checks]});
  const steps = {merge: step, rows: noopStep('rows'), push: noopStep('push')};
  const lines = [];
  const log = (line) => lines.push(line);
  const ranOn = () => (fs.existsSync(runs) ? fs.readFileSync(runs, 'utf8').trim().split('\n').filter(Boolean) : []);

  const first = await runTrain(db, {canonical: CANONICAL, steps, log});
  const members = first && first.members ? first.members : [];
  const said = `lane log:\n${lines.join('\n')}\nmembers: ${JSON.stringify(members.map(m => ({id: m.id, branch: m.branch, outcome: m.outcome, cause: m.cause, train: m.train})))}`;
  check('the lane hands over the two that can ride together, and not the landing-path one',
    members.map(m => m.branch).join(' ') === 'change/lane-h1 change/lane-h2'
    && lines.some(l => new RegExp(`#${req['change/lane-h1']} change/lane-h1: handed over with #${req['change/lane-h2']} change/lane-h2`).test(l))
    && lines.some(l => new RegExp(`#${req['change/lane-alone']} change/lane-alone: not with #${req['change/lane-h1']}: it touches the landing path`).test(l)), said);
  check('...both land', members.length === 2 && members.every(m => m.outcome === 'landed'), said);
  check('...in ONE train: one holds the other, and each says so',
    members.some(m => /^holding #\d+ change\/lane-h[12]/.test(m.train || '')) && members.some(m => /^riding #\d+/.test(m.train || '')), said);
  check('...the checks ran ONCE, on the merged tree of both', ranOn().length === 1, JSON.stringify(ranOn()));
  const hist = qJson(['history', '--limit', '200']);
  const decided = b => {
    const row = hist.find(e => e.action === 'enqueued' && (e.detail || '').includes(`branch ${b} on `));
    return row ? hist.filter(e => e.queue_id === row.queue_id && e.action === 'push-decided').map(e => e.detail) : [];
  };
  const h1 = decided('change/lane-h1'), h2 = decided('change/lane-h2');
  check('...and ONE push: both decided on the same merged tree', h1.length === 1 && h2.length === 1 && h1[0] === h2[0], JSON.stringify({h1, h2}));

  lines.length = 0;
  const second = await runTrain(db, {canonical: CANONICAL, steps, log});
  const said2 = `lane log:\n${lines.join('\n')}\nresult: ${JSON.stringify(second && second.members)}`;
  check('a landing-path request is handed over alone and lands alone, saying why',
    second && second.members.length === 1 && second.members[0].branch === 'change/lane-alone' && second.outcome === 'landed'
    && /^alone: it touches the landing path/.test(second.train || '')
    && lines.some(l => /change\/lane-alone: handed over alone: it touches the landing path/.test(l)), said2);
  check('...with its own checks run', ranOn().length === 2, JSON.stringify(ranOn()));
  check('...and then the lane has nothing left', (await runTrain(db, {canonical: CANONICAL, steps, log})) === null);
  db.close();
}

await fx.run(async () => {
  fixture();
  await classes();
  await train();
  await provenRide();
  await laneHandover();
  await redTrain();
  await flakyName();
});
