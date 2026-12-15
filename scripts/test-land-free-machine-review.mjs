#!/usr/bin/env node
// LAND-FREE, ITEM 4 (Victor 15/12): a machine reviewer replaces the person for every path EXCEPT the lane-policy files.
//
// MEASURED: #205 `needs_review ... 2053 changed lines > 400: a person reads a diff this size` - only Victor could end
// it. This row drives lib/lane-lease.mjs recordMachineReview against the real policy file and a scratch ledger:
//   * a size-gated request lands on an INDEPENDENT machine APPROVE (queued again, the approval row for exactly this
//     branch/sha/policy, the mark `review: machine <session> APPROVE <sha12>`), and the runner can take it;
//   * the owner, a child of the owner, or a review RECORDED by the owner is refused - independence is the ledger's;
//   * a review of another sha is refused; APPROVE_WITH_FIXES / REJECT return it to the owner (rejected, class branch);
//   * a diff that touches the lane-policy guard (policies/landing-policy.json `person`, listed ONCE) still waits for
//     a person, and the refusal says so.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
import {DatabaseSync} from 'node:sqlite';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(HERE, '..');
let checks = 0;
const fail = (m) => { console.error(`FAIL test-land-free-machine-review: ${m}`); process.exit(1); };
const ok = (c, m) => { if (!c) fail(m); checks += 1; };
const eq = (a, b, m) => ok(Object.is(a, b), `${m} (got ${JSON.stringify(a)}, wanted ${JSON.stringify(b)})`);

const lease = await import('./lib/lane-lease.mjs');
ok(typeof lease.recordMachineReview === 'function', 'the lane records an independent machine review (recordMachineReview)');
const {recordMachineReview, rejectionClass, rejectionStopsTheLane} = lease;
const {openJournal, submit, transition, lastState, show, nextRunnable, approvalFor} = await import('./lib/queue/journal.mjs');
const {loadPolicy, evaluate, policyHash, policyPath} = await import('./lib/queue/policy.mjs');

// ---- the lane-policy guard is listed ONCE ----------------------------------------------------------------------------
const policy = loadPolicy(policyPath(ROOT));
ok(Array.isArray(policy.person) && policy.person.length > 0, 'policies/landing-policy.json lists the lane-policy guard in `person`');
const laneFiles = ['scripts/lib/lane-guard.mjs', 'scripts/lib/lane-lease.mjs', 'scripts/landing-queue.mjs', 'scripts/q-runner.mjs', 'scripts/lane-owner.mjs', 'scripts/lib/queue/journal.mjs', 'policies/landing-policy.json'];
for (const f of laneFiles) {
  const a = evaluate(policy, [f]);
  eq(a.needsPerson, true, `${f} needs a person`); eq(a.needsReview, true, 'and stops at needs_review');
  ok(!(policy.review || []).some((r) => r.glob === f), `${f} is not listed a second time in review`);
}
eq(evaluate(policy, ['scripts/deploy.sh']).needsPerson, false, 'the installer is reviewed, but by a machine reviewer too');
eq(evaluate(policy, ['lua/core/chat.lua']).needsReview, false, 'an ordinary file is not reviewed by path');

// ---- a ledger: owner O, its child OC; coordinator C, its reviewer R --------------------------------------------------
const root = fs.mkdtempSync(path.join(process.env.TMPDIR || os.tmpdir(), 'wa-land-free-review-'));
process.on('exit', () => { try { fs.rmSync(root, {recursive: true, force: true}); } catch { /* best effort */ } });
const ledgerFile = path.join(root, 'memory.db');
const led = new DatabaseSync(ledgerFile);
led.exec('CREATE TABLE sessions(id TEXT PRIMARY KEY, parent_session_id TEXT, objective TEXT)');
const O = 'o0000000-0000-4000-8000-000000000001', OC = 'o0000000-0000-4000-8000-000000000002', C = 'c0000000-0000-4000-8000-000000000003', R = 'r0000000-0000-4000-8000-000000000004', X = 'x0000000-0000-4000-8000-000000000005';
for (const [id, parent, obj] of [[O, null, null], [OC, O, 'subagent'], [C, null, null], [R, C, 'subagent'], [X, null, null]]) led.prepare('INSERT INTO sessions VALUES(?,?,?)').run(id, parent, obj);
led.close();
process.env.WASM_AGENT_DB = ledgerFile;

const db = openJournal(path.join(root, 'journal.db'));
const SHA = 'a'.repeat(40);
const big = submit(db, {branch: 'change/big', sha: SHA, mission: 'big', note: `owner:${O}`, files: ['lua/core/chat.lua', 'scripts/deploy.sh']});
transition(db, big.id, 'needs_review', 'policy_refused', '2053 changed lines > 400: an independent reviewer reads a diff this size');
const rec = (extra) => recordMachineReview(db, {home: root, id: big.id, sha: SHA, reviewer: R, recorder: C, verdict: 'APPROVE', findings: 'read the whole diff', repo: ROOT, ...extra});

let a = rec({reviewer: O, recorder: O});
eq(a.ok, false, 'the owner cannot review its own diff'); ok(/not independent/.test(a.why), a.why);
a = rec({reviewer: OC, recorder: O});
eq(a.ok, false, 'a child of the owner cannot review it'); ok(/descendant of the owner/.test(a.why), a.why);
a = rec({reviewer: R, recorder: O});
eq(a.ok, false, 'the owner cannot record a review under another name'); ok(/author does not record/.test(a.why), a.why);
a = rec({reviewer: R, recorder: X});
eq(a.ok, false, 'a session that neither is nor started the reviewer cannot record its verdict'); ok(/neither the reviewer/.test(a.why), a.why);
a = rec({reviewer: 'nobody-0000', recorder: C});
eq(a.ok, false, 'a reviewer the ledger does not know is refused');
a = rec({sha: 'b'.repeat(40)});
eq(a.ok, false, 'a review of another sha is refused'); ok(/exact proven sha/.test(a.why), a.why);
a = rec({verdict: 'LGTM'});
eq(a.ok, false, 'an unknown verdict word is refused');
eq(lastState(db, big.id), 'needs_review', 'nothing refused moved the request');
eq(nextRunnable(db), null, 'and the runner does not take it');

a = rec({});
eq(a.ok, true, `an independent reviewer's APPROVE is recorded (${a.why})`);
eq(a.mark, `review: machine ${R} APPROVE ${SHA.slice(0, 12)}`, 'with the mark review: machine <session> <verdict> <sha>');
eq(lastState(db, big.id), 'queued', 'the request is queued again');
eq(show(db, big.id).transitions.at(-1).cause, a.mark, 'and the queue record carries the review');
ok(approvalFor(db, {branch: 'change/big', sha: SHA, policyHash: policyHash(policyPath(ROOT))}), 'the approval names exactly this branch, sha and policy');
eq(nextRunnable(db)?.id, big.id, 'the runner takes it: a size-gated diff lands on a machine APPROVE');

// the reviewer recording its own verdict is fine too
const two = submit(db, {branch: 'change/two', sha: 'c'.repeat(40), mission: 'two', note: `owner:${O}`, files: ['lua/core/chat.lua']});
transition(db, two.id, 'needs_review', 'policy_refused', '900 changed lines > 400');
a = recordMachineReview(db, {home: root, id: two.id, sha: 'c'.repeat(40), reviewer: R, recorder: R, verdict: 'APPROVE_WITH_FIXES', repo: ROOT});
eq(a.ok, false, 'a verdict other than APPROVE needs its findings');
a = recordMachineReview(db, {home: root, id: two.id, sha: 'c'.repeat(40), reviewer: R, recorder: R, verdict: 'APPROVE_WITH_FIXES', findings: 'rename x; the cap is wrong', repo: ROOT});
eq(a.ok, true, 'the reviewer itself may record');
eq(lastState(db, two.id), 'rejected', 'APPROVE WITH FIXES returns it to the owner');
const payload = JSON.parse(show(db, two.id).verdict.payload);
eq(payload.class, 'branch', 'as a branch rejection (it closes this sha)');
ok(/APPROVE_WITH_FIXES/.test(payload.review) && /cap is wrong/.test(payload.detail), 'carrying the review and its findings');
eq(rejectionClass(payload).klass, 'branch', 'rejectionClass agrees');
eq(rejectionStopsTheLane(payload).stop, true, 'a returned review is not a lane bug or the machine');

// ---- the lane-policy guard still waits for a person ---------------------------------------------------------------------
const lane = submit(db, {branch: 'change/lane', sha: 'd'.repeat(40), mission: 'lane', note: `owner:${O}`, files: ['scripts/lib/lane-guard.mjs', 'lua/core/chat.lua']});
transition(db, lane.id, 'needs_review', 'policy_refused', 'scripts/lib/lane-guard.mjs (the land lane itself ... only a person reviews it (land-free 15/12))');
a = recordMachineReview(db, {home: root, id: lane.id, sha: 'd'.repeat(40), reviewer: R, recorder: C, verdict: 'APPROVE', findings: 'x', repo: ROOT});
eq(a.ok, false, 'a machine review of a lane-policy diff is refused');
ok(/lane-policy guard needs the operator or a top-level session's own self-review, never a machine review/.test(a.why) && /scripts\/lib\/lane-guard\.mjs/.test(a.why) && /queue\.mjs approve/.test(a.why), `and the refusal says who approves (operator or a top-level self-review), naming the file: ${a.why}`);
eq(lastState(db, lane.id), 'needs_review', 'it still waits');
db.close();

// ---- the doors say who ends the wait ------------------------------------------------------------------------------------
const owner = fs.readFileSync(path.join(HERE, 'lane-owner.mjs'), 'utf8');
ok(/cmd === 'review'/.test(owner), 'lane-owner.mjs has the review verb');
ok(!/a person reads a diff this size/.test(owner), 'the size gate no longer asks for a person');
ok(/callerSession\(\)[\s\S]{0,600}reviewer = flags\.reviewer \|\| asking\.session/.test(owner), 'the recorder is read from the lineage, never typed');
const door = fs.readFileSync(path.join(ROOT, 'lua', 'core', 'factory_door.lua'), 'utf8');
ok(/an independent machine review lands it/.test(door) && /the lane-policy guard: the operator or a top-level session's own self-review approves/.test(door), 'wa factory land says which review ends the wait');

console.log(`land-free-machine-review: ${checks} checks ok`);
