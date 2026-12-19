#!/usr/bin/env node
// LAND-FREE, ITEM 3 (Victor 15/12): every rejection carries a class, and an ENVIRONMENT one re-queues the same sha.
//
// MEASURED: #199 `landing-queue land hit its 30 min cap` and #206 a GitHub outage (`git ls-remote` silent 20 s) were
// both `rejected other`, then "was rejected and stays closed ... Nothing was queued" - a new commit and a new proof
// was the only way back. This row drives the real runner (q-runner.mjs runOnce) with scripted steps:
//   * the cap and the remote are `environment`; a conflict, a red row, a refused policy are `branch`;
//   * an environment failure puts the SAME request back (no verdict, nothing delivered), with the cause
//     `re-queued: <cause> (<kind>), attempt n/N`, and it waits out its backoff before it is runnable again;
//   * after N attempts it is rejected with class environment - and the owner's next request reopens it;
//   * a branch failure is rejected at once and stays closed; neither class of these stops the lane;
//   * landing-queue names an empty ls-remote answer remote_unreachable instead of "origin/main moved to ".
import fs from 'node:fs';
import assert from 'node:assert/strict';
import {allocateScratch, queueFixture} from './fixtures/queue-scratch.mjs';
import path from 'node:path';
import {fileURLToPath} from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
let checks = 0;
const fail = (m) => { console.error(`FAIL test-land-free-requeue: ${m}`); process.exit(1); };
const ok = (c, m) => { if (!c) fail(m); checks += 1; };
const eq = (a, b, m) => ok(Object.is(a, b), `${m} (got ${JSON.stringify(a)}, wanted ${JSON.stringify(b)})`);

const lease = await import('./lib/lane-lease.mjs');
ok(typeof lease.rejectionClass === 'function', 'every rejection has a class (lib/lane-lease.mjs rejectionClass)');
const {rejectionClass, rejectionStopsTheLane, reopenRejected, ENVIRONMENT_ATTEMPTS} = lease;
const journal = await import('./lib/queue/journal.mjs');
const {submit, lastState, show, nextRunnable} = journal;
const {runOnce} = await import('./q-runner.mjs');

// ---- the classes ----------------------------------------------------------------------------------------------------
const cap = {cause: 'other', detail: 'landing-queue land hit its 30 min cap'};
const outage = {cause: 'policy_refused', detail: 'landing-queue: #206 refused: remote_unreachable: git ls-remote origin answered nothing; rolled back'};
const oldOutage = {cause: 'policy_refused', detail: 'push_range_foreign: origin/main moved to  while this landing held the lease (its base is 0f9e665cfa31)'};
for (const [p, kind] of [[cap, 'cap'], [outage, 'network'], [oldOutage, 'network'], [{cause: 'other', detail: 'fatal: unable to access \'https://github.com/x/\': Could not resolve host: github.com'}, 'network'],
  [{cause: 'other', detail: 'write error: No space left on device'}, 'disk'], [{cause: 'policy_refused', detail: 'owner_stale: session s ...'}, 'lane bug']]) {
  const c = rejectionClass(p);
  eq(c.klass, 'environment', `${p.detail.slice(0, 60)} is environment`); eq(c.kind, kind, `of kind ${kind}`);
}
for (const p of [{cause: 'conflict', detail: 'CONFLICT (content): Merge conflict in a.txt'}, {cause: 'own_rows_red', detail: 'FAIL scripts/test-x.lua'},
  {cause: 'own_rows_red', detail: 'FAIL scripts/test-paused-child-restart.lua: child killed by signal SIGKILL'}, {cause: 'own_rows_red', detail: 'FAIL scripts/test-x.lua: database is locked'},
  {cause: 'conflict', detail: 'CONFLICT (content) in a.txt; fatal: unable to access \'https://x/\': Could not resolve host: x'},
  {cause: 'policy_refused', detail: 'no green proof of abc'}, {cause: 'stale_sha', detail: 'the branch moved'}, {cause: 'not_top_level', detail: 'x'}, {cause: 'other', detail: 'something nobody named'}]) {
  eq(rejectionClass(p).klass, 'branch', `${p.cause}: ${p.detail.slice(0, 40)} is branch`);
}

// THE DEPLOY GATE REFUSES BEFORE THE PUSH (15/12, #230): no stop, and still the branch's (closed for its owner).
{
  const gate = {cause: 'policy_refused', detail: 'landing-queue: #620 deploy gate REFUSED: compiled-inputs - the deploy\'s classifier and the queue\'s disagree about 16 path(s)'};
  eq(rejectionStopsTheLane(gate).stop, false, 'a deploy-gate refusal (before any push) does not stop the lane');
  eq(rejectionClass(gate).klass, 'branch', 'and it is the branch\'s to fix');
  eq(rejectionStopsTheLane({cause: 'policy_refused', detail: 'pushed main a..b; then the readback disagreed'}).stop, true, 'a refusal with no named pre-push cause still stops');
}

// Exercise allocation without requiring Linux, a writable tmpfs, or a particular host load.
{
  const dir = {isDirectory: () => true, uid: 0, mode: 0o1777};
  const space = {type: 0x01021994, bsize: 4096, bavail: 32768, ffree: 1024};
  const io = {
    lstatSync: () => dir, statfsSync: () => space, realpathSync: p => p,
    mkdirSync: (_, opts) => assert.equal(opts.mode, 0o700), mkdtempSync: () => 'disk',
  };
  const choose = (overrides = {}, options = {}) => allocateScratch('land-free-requeue', {
    io: {...io, ...overrides}, platform: 'linux', enabled: true, uid: () => 42, free: () => 2 ** 30, ...options,
  });
  assert.equal(choose(), '/dev/shm/wa-land-free-requeue-42');
  for (const change of [{type: 0}, {bavail: 1}, {ffree: 0}]) {
    assert.equal(choose({statfsSync: () => ({...space, ...change})}), 'disk');
  }
  for (const change of [{uid: 42}, {mode: 0o777}, {isDirectory: () => false}]) {
    assert.equal(choose({lstatSync: () => ({...dir, ...change})}), 'disk');
  }
  assert.equal(choose({mkdirSync: () => { throw new Error('occupied'); }}), 'disk');
  assert.equal(choose({statfsSync: undefined}), 'disk');
  assert.equal(choose({}, {enabled: false}), 'disk');
  assert.equal(choose({}, {platform: 'win32'}), 'disk');
  assert.equal(choose({}, {free: () => 1}), 'disk');
  assert.throws(() => allocateScratch('../other'), /unknown queue fixture/);
}

// ---- the runner re-queues an environment failure, with backoff -------------------------------------------------------
const {root, db} = queueFixture('land-free-requeue');
assert.equal(db.prepare('PRAGMA max_page_count').get().max_page_count, 256);
const SHA = 'a'.repeat(40);
const req = submit(db, {branch: 'change/x', sha: SHA, mission: 'x', note: 'owner:s'});
let script = [];
const steps = {merge: async () => script.shift(), rows: async () => ({ok: true}), push: async () => ({ok: true, mainSha: 'c0ffee'})};
const stops = [];
const onRejected = (row, payload) => { if (rejectionStopsTheLane(payload).stop) stops.push(payload); };
let now = 1_800_000_000;
for (let attempt = 1; attempt <= ENVIRONMENT_ATTEMPTS; attempt += 1) {
  script = [{ok: false, cause: 'other', detail: 'landing-queue land hit its 30 min cap'}];
  const done = await runOnce(db, {repo: root, steps, onRejected, now});
  eq(done.outcome, 'requeued', `attempt ${attempt}: the cap re-queues the same sha`);
  eq(show(db, req.id).verdict, null, 'with no verdict');
  eq(lastState(db, req.id), 'queued', 'and it is queued again');
  const last = show(db, req.id).transitions.at(-1);
  eq(last.cause, `re-queued: other (cap), attempt ${attempt}/${ENVIRONMENT_ATTEMPTS}`, 'the journal says re-queued: <cause>, attempt n/N');
  const nb = JSON.parse(last.evidence).not_before;
  ok(nb > now, 'with a backoff');
  eq(nextRunnable(db, now), null, 'and it is not runnable before its backoff ends');
  eq(await runOnce(db, {repo: root, steps, onRejected, now}), null, 'the runner takes nothing meanwhile');
  now = nb + 1;
  eq(nextRunnable(db, now)?.id, req.id, 'and it is runnable once the backoff ends');
}
script = [{ok: false, cause: 'other', detail: 'landing-queue land hit its 30 min cap'}];
let done = await runOnce(db, {repo: root, steps, onRejected, now});
eq(done.outcome, 'rejected', `after ${ENVIRONMENT_ATTEMPTS} attempts it is rejected`);
const v = JSON.parse(show(db, req.id).verdict.payload);
eq(v.class, 'environment', 'with its class in the record');
ok(/attempts spent/.test(v.detail), 'and the record says the attempts were spent');
eq(stops.length, 0, 'the lane did not stop for the machine');
const back = reopenRejected(db, req.id, {why: 'requested again by its owner s', home: root, by: 'its owner'});
eq(back.ok, true, `the owner's next request reopens an environment rejection (${back.why})`);
eq(lastState(db, req.id), 'queued', 'and the same sha is queued again');

// ---- a branch failure closes the sha at once --------------------------------------------------------------------------
script = [{ok: false, cause: 'conflict', detail: 'CONFLICT (content): Merge conflict in a.txt'}];
done = await runOnce(db, {repo: root, steps, onRejected, now});
eq(done.outcome, 'rejected', 'a conflict is rejected at once');
eq(JSON.parse(show(db, req.id).verdict.payload).class, 'branch', 'class branch');
const closed = reopenRejected(db, req.id, {why: 'requested again by its owner s', home: root, by: 'its owner'});
eq(closed.ok, false, 'and the sha stays closed');
ok(/class branch/.test(closed.why), 'saying its class');
const red = submit(db, {branch: 'change/y', sha: 'b'.repeat(40), mission: 'y', note: 'owner:s'});
script = [{ok: false, cause: 'own_rows_red', detail: 'FAIL scripts/test-y.lua'}];
done = await runOnce(db, {repo: root, steps, onRejected, now});
eq(done.outcome, 'rejected', 'a red row is rejected at once');
eq(stops.length, 0, 'and a red before the push does not stop the lane (factory-root 15/12: main is untouched)');
eq(lastState(db, red.id), 'rejected', 'closed');
db.close();

// ---- the source: remote_unreachable, and the door says re-queued ------------------------------------------------------
const lq = fs.readFileSync(path.join(HERE, 'landing-queue.mjs'), 'utf8');
ok(/if \(!remoteNow\) \{[\s\S]{0,400}remote_unreachable/.test(lq), 'landing-queue names an empty ls-remote answer remote_unreachable');
const door = fs.readFileSync(path.join(HERE, '..', 'lua', 'core', 'factory_door.lua'), 'utf8');
ok(/\^re%-queued:/.test(door), 'wa factory land says re-queued: <cause>, attempt n/N');
const owner = fs.readFileSync(path.join(HERE, 'lane-owner.mjs'), 'utf8');
ok(/startsWith\('re-queued:'\)/.test(owner), 'and so does lane-owner request');

console.log(`land-free-requeue: ${checks} checks ok`);
