#!/usr/bin/env node
// LAND-FREE-FLEET, ITEM 1 (Victor 15/12): the land cap comes from the ledger, not a fixed 30/60 min.
//
// MEASURED 15/12: #212 capped at 30:00, #220 (the PQ branch) capped three times at 60:00 and was rejected, and every
// re-queue repeated the same timeout - the land step re-proves its plan at the door, and a full plan's p90 on avell is
// past 30 min. This row drives the real land step (lib/queue/steps.mjs landingQueueLand) with a stub lander against a
// scratch repository and a scratch proof-record file:
//   * a plan whose recorded p90 is 2100 s gets a cap ABOVE it (and above the old 30 min), and the step says why;
//   * a branch with no proof record falls back to the fixed cap BY NAME (LAND_CAP.fallback_s, 1800 s);
//   * a train covers two runs; a re-queue after a 60 min cap is never given 60 min again;
//   * the cap's rejection still reads as an environment cap (lib/lane-lease.mjs rejectionClass).
// WHAT IT CAN FAIL ON: a fixed cap (no lib/queue/land-cap.mjs, or a step that does not use it), a cap below the measured
// p90, a fallback that does not name itself, a re-queue that repeats the cap it hit.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {execFileSync} from 'node:child_process';

let checks = 0;
const fail = (m) => { console.error(`FAIL test-land-free-fleet-cap: ${m}`); process.exit(1); };
const ok = (c, m) => { if (!c) fail(m); checks += 1; };

let capMod;
try { capMod = await import('./lib/queue/land-cap.mjs'); } catch (error) { fail(`the land cap has one owner, scripts/lib/queue/land-cap.mjs (${error.code || error.message})`); }
const {LAND_CAP, landCap, capDetail} = capMod;
const {landingQueueLand} = await import('./lib/queue/steps.mjs');
const {proofRecordLine} = await import('./lib/proof-records.mjs');
const {openJournal, submit, transition} = await import('./lib/queue/journal.mjs');
const {rejectionClass} = await import('./lib/lane-lease.mjs');

const root = fs.mkdtempSync(path.join(process.env.TMPDIR || os.tmpdir(), 'wa-land-cap-'));
process.on('exit', () => { try { fs.rmSync(root, {recursive: true, force: true}); } catch { /* best effort */ } });
const git = (cwd, ...args) => execFileSync('git', ['-C', cwd, ...args], {encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'],
  env: {...process.env, GIT_AUTHOR_NAME: 't', GIT_AUTHOR_EMAIL: 't@t', GIT_COMMITTER_NAME: 't', GIT_COMMITTER_EMAIL: 't@t'}}).trim();

// ---- the ledger: 20 full-plan proofs of other branches (p90 2100 s), and one of the branch under test ------------------
const records = path.join(root, 'items.tsv');
const lines = [];
for (let i = 0; i < 20; i += 1) {
  const seconds = i < 17 ? 900 + i * 20 : 2100;   // three of twenty at 2100 s: the p90 is 2100
  lines.push(proofRecordLine({branch: `change/other-${i}`, sha: 'a'.repeat(40), ended_at: 1797300000 + i, seconds, verdict: 'green', narrowed: false}));
}
lines.push(proofRecordLine({branch: 'change/slow-plan', sha: 'b'.repeat(40), ended_at: 1797300100, seconds: 1900, verdict: 'green', narrowed: false}));
fs.writeFileSync(records, lines.join(''));
process.env.WA_PROOF_RECORDS = records;

// ---- a scratch canonical with a stub lander that answers at once ---------------------------------------------------
const origin = path.join(root, 'origin.git');
const canonical = path.join(root, 'canonical');
execFileSync('git', ['init', '-q', '--bare', '-b', 'main', origin]);
execFileSync('git', ['clone', '-q', origin, canonical], {stdio: 'ignore'});
fs.writeFileSync(path.join(canonical, 'README'), 'x\n');
git(canonical, 'add', '.'); git(canonical, 'commit', '-qm', 'base'); git(canonical, 'push', '-q', 'origin', 'HEAD:main');
const shaOf = (branch) => {
  git(canonical, 'checkout', '-qb', branch, 'origin/main');
  fs.writeFileSync(path.join(canonical, branch.replace(/\W/g, '_')), 'y\n');
  git(canonical, 'add', '.'); git(canonical, 'commit', '-qm', branch);
  const sha = git(canonical, 'rev-parse', 'HEAD');
  git(canonical, 'checkout', '-q', '--detach', 'origin/main');
  return sha;
};
const stub = path.join(root, 'lander.mjs');
fs.writeFileSync(stub, "console.log('stub lander: ' + process.argv.slice(2).join(' '));\n");
const step = landingQueueLand({canonical, script: stub});

// 1. the measured plan: a cap above its p90, and above the old 30 min
const slow = {id: 1, branch: 'change/slow-plan', sha: shaOf('change/slow-plan'), note: 'owner:s1'};
const a = await step({request: slow});
ok(a.cap && typeof a.cap.seconds === 'number', `the land step says the cap it used (got ${JSON.stringify(a.cap)})`);
ok(a.cap.basis === 'ledger' && a.cap.plan === 'full' && a.cap.p90 === 2100, `the cap comes from plan full's p90 2100 s (got ${JSON.stringify(a.cap)})`);
ok(a.cap.seconds > 2100 && a.cap.seconds > 1800, `a plan whose p90 is 2100 s gets a cap above it and above 30 min (got ${a.cap.seconds})`);
ok(/p90 2100 s/.test(a.cap.why), `the cap says why (got ${a.cap.why})`);

// 2. no record of the branch: the fixed fallback, by name
const fresh = {id: 2, branch: 'change/never-proven', sha: shaOf('change/never-proven'), note: 'owner:s1'};
const b = await step({request: fresh});
ok(b.cap && b.cap.basis === 'fallback' && b.cap.seconds === LAND_CAP.fallback_s && LAND_CAP.fallback_s === 1800,
  `an absent record falls back to the current fixed cap (got ${JSON.stringify(b.cap)})`);
ok(/LAND_CAP\.fallback_s/.test(b.cap.why), `...and names it (got ${b.cap.why})`);

// 3. a train covers two runs
const t = await step({request: slow, train: {head: 1, with: ['change/never-proven']}});
ok(t.cap.seconds === a.cap.seconds * LAND_CAP.train_runs, `a train's cap is ${LAND_CAP.train_runs} runs (got ${t.cap.seconds}, alone ${a.cap.seconds})`);

// 4. a re-queue after hitting a 60 min cap: never 60 min again (the journal's own re-queue record says what it hit)
const db = openJournal(path.join(root, 'journal.db'));
const {id} = submit(db, {branch: 'change/never-proven', sha: fresh.sha, note: 'owner:s1'});
transition(db, id, 'merging', 'runner took it');
transition(db, id, 'queued', 're-queued: other (cap), attempt 1/3', JSON.stringify({class: 'environment', kind: 'cap', attempt: 1, of: 3, not_before: 0,
  detail: 'landing-queue land hit its 60 min cap'}));
transition(db, id, 'merging', 'runner took it');
const c = await step({request: {...fresh, id}, db});
ok(c.cap.seconds >= 3600 * LAND_CAP.requeue_growth, `a re-queue after a 60 min cap gets at least ${LAND_CAP.requeue_growth}x it (got ${c.cap.seconds})`);
ok(/re-queued after hitting 60 min/.test(c.cap.why), `...and says so (got ${c.cap.why})`);

// 5. what a cap writes still reads as an environment cap, with its arithmetic
const detail = capDetail('landing-queue land', a.cap);
const klass = rejectionClass({cause: 'other', detail});
ok(klass.klass === 'environment' && klass.kind === 'cap', `the cap's rejection is an environment cap (got ${JSON.stringify(klass)} for ${detail})`);
ok(/p90 2100 s/.test(detail), `the rejection carries the arithmetic (got ${detail})`);

// 6. the pure rule at its edges: the floor, the ceiling, too few records
const few = landCap({records: [{branch: 'x', narrowed: true, verdict: 'green', seconds: 100}], branch: 'x'});
ok(few.basis === 'fallback' && few.seconds === LAND_CAP.fallback_s, `fewer than ${LAND_CAP.min_records} records is the fallback (got ${JSON.stringify(few)})`);
const quick = Array.from({length: 10}, () => ({branch: 'q', narrowed: true, verdict: 'green', seconds: 60}));
ok(landCap({records: quick, branch: 'q'}).seconds === LAND_CAP.floor_s, 'a quick plan is raised to the floor');
const huge = Array.from({length: 10}, () => ({branch: 'h', narrowed: false, verdict: 'red', seconds: 40000}));
ok(landCap({records: huge, branch: 'h'}).seconds === LAND_CAP.ceiling_s, 'a huge plan is held at the ceiling');
console.log(`land-free-fleet-cap: ${checks} checks ok`);
