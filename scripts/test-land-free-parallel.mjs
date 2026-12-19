#!/usr/bin/env node
// LAND-FREE, ITEM 1 (Victor 15/12): two TOP-LEVEL sessions land in parallel - no lease, no operator verb.
//
// MEASURED on avell 15/12: `wa factory land` on two GREEN branches answered "refused: the request names owner
// be99c6e8..., the lane is leased to orchestrator:224075fa... Nothing was queued." - only lane-owner.mjs grant moved
// it. This row drives the real admission (lib/lane-lease.mjs authority/admit), the real journal and the real runner
// (q-runner.mjs runTrain) against a scratch repository with a bare stub remote, while a seat lease is held by somebody
// else:
//   * two sessions ask AT ONCE, from two processes, and both are queued;
//   * the runner lands both on the stub remote's main, one merge at a time, with no operator verb in between;
//   * a worker (a child session) is refused by name and does not stop the lane;
//   * an operator HOLD pauses admission (the request keeps its place) and release-hold lets it land;
//   * `status` can say which sessions have requests in flight (inFlight).
// WHAT IT CAN FAIL ON: a lease that still excludes a top-level session; a hold that rejects instead of waiting;
// a worker's request that stops the lane; a runner that lands one and leaves the other.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {spawn, execFileSync} from 'node:child_process';
import {fileURLToPath} from 'node:url';
import {DatabaseSync} from 'node:sqlite';

const HERE = path.dirname(fileURLToPath(import.meta.url));
let checks = 0;
const fail = (m) => { console.error(`FAIL test-land-free-parallel: ${m}`); process.exit(1); };
const ok = (c, m) => { if (!c) fail(m); checks += 1; };
const eq = (a, b, m) => ok(Object.is(a, b), `${m} (got ${JSON.stringify(a)}, wanted ${JSON.stringify(b)})`);

const lease = await import('./lib/lane-lease.mjs');
ok(typeof lease.hold === 'function' && typeof lease.releaseHold === 'function', 'the lane has an operator HOLD (hold/releaseHold)');
ok(typeof lease.inFlight === 'function', 'the lane can say which sessions have requests in flight (inFlight)');
const {authority, admit, grant, hold, releaseHold, held, stopped, rejectionStopsTheLane, inFlight} = lease;
const {openJournal, submit, lastState, show} = await import('./lib/queue/journal.mjs');
const {runTrain} = await import('./q-runner.mjs');

const root = fs.mkdtempSync(path.join(process.env.TMPDIR || os.tmpdir(), 'wa-land-free-'));
process.on('exit', () => { try { fs.rmSync(root, {recursive: true, force: true}); } catch { /* best effort */ } });
const home = path.join(root, 'home');
fs.mkdirSync(path.join(home, '.wasm-agent'), {recursive: true});
const git = (cwd, ...args) => execFileSync('git', ['-C', cwd, ...args], {encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'],
  env: {...process.env, GIT_AUTHOR_NAME: 't', GIT_AUTHOR_EMAIL: 't@t', GIT_COMMITTER_NAME: 't', GIT_COMMITTER_EMAIL: 't@t'}}).trim();

// ---- the stub remote, the session's repo, two proven branches ----------------------------------------------------
const remote = path.join(root, 'remote.git');
execFileSync('git', ['init', '-q', '--bare', '-b', 'main', remote]);
const work = path.join(root, 'work');
execFileSync('git', ['init', '-q', '-b', 'main', work]);
fs.writeFileSync(path.join(work, 'README'), 'base\n');
git(work, 'add', '.'); git(work, 'commit', '-qm', 'base');
git(work, 'remote', 'add', 'origin', remote); git(work, 'push', '-q', 'origin', 'main');
const tips = {};
for (const name of ['a', 'b']) {
  git(work, 'checkout', '-q', '-b', `change/${name}`, 'main');
  fs.writeFileSync(path.join(work, `${name}.txt`), `${name}\n`);
  git(work, 'add', '.'); git(work, 'commit', '-qm', `change ${name}`);
  git(work, 'push', '-q', 'origin', `change/${name}`);
  tips[name] = git(work, 'rev-parse', 'HEAD');
}

// ---- the node ledger: two top-level sessions, a child; a SEAT holds the lease ------------------------------------
const ledgerFile = path.join(home, '.wasm-agent', 'memory.db');
const ledger = new DatabaseSync(ledgerFile);
ledger.exec('CREATE TABLE sessions(id TEXT PRIMARY KEY, parent_session_id TEXT, objective TEXT)');
const A = '11111111-1111-4111-8111-111111111111', B = '22222222-2222-4222-8222-222222222222', CHILD = '33333333-3333-4333-8333-333333333333';
for (const [id, parent] of [[A, null], [B, null], [CHILD, A]]) ledger.prepare('INSERT INTO sessions VALUES(?,?,?)').run(id, parent, null);
ledger.close();
process.env.WASM_AGENT_DB = ledgerFile;
const now = Date.now() / 1000;
grant({home, session: 'orchestrator:224075fa-0000-4000-8000-000000000000', hours: 1, now, by: 'row'});

for (const s of [A, B]) {
  const who = authority({home, owner: s, now});
  eq(who.ok, true, `session ${s.slice(0, 8)} may ask while a seat holds the lease (${who.why})`);
  eq(who.basis, 'role', 'by its role, not a lease');
}
const child = authority({home, owner: CHILD, now});
eq(child.ok, false, 'a child session may not ask');
eq(child.cause, 'not_top_level', 'and the refusal is named not_top_level');
ok(/top-level/.test(String(child.why)), 'and says only a top-level session lands its own work');
ok(!/leased to/.test(String(child.why)), 'and never names a lease as the reason');
const seat = authority({home, owner: 'orchestrator:224075fa-0000-4000-8000-000000000000', now});
eq(seat.basis, 'lease', 'the seat that holds the lease is still admitted by it');

// ---- two sessions ask AT ONCE, from two processes -----------------------------------------------------------------
const dbFile = path.join(home, '.wasm-agent', 'lane', 'landing-queue.db');
fs.mkdirSync(path.dirname(dbFile), {recursive: true});
openJournal(dbFile).close();
const asker = (session, branch, sha) => new Promise((resolve) => {
  const code = `
    const {authority} = await import(${JSON.stringify(path.join(HERE, 'lib', 'lane-lease.mjs'))});
    const {openJournal, submit} = await import(${JSON.stringify(path.join(HERE, 'lib', 'queue', 'journal.mjs'))});
    const who = authority({home: ${JSON.stringify(home)}, owner: ${JSON.stringify(session)}});
    if (!who.ok) { console.log(JSON.stringify({refused: who.why})); process.exit(3); }
    const db = openJournal(${JSON.stringify(dbFile)});
    const out = submit(db, {branch: ${JSON.stringify(branch)}, sha: ${JSON.stringify(sha)}, mission: ${JSON.stringify(branch)}, note: 'owner:' + ${JSON.stringify(session)}});
    db.close(); console.log(JSON.stringify(out));`;
  const child = spawn(process.execPath, ['--input-type=module', '-e', code], {env: {...process.env, WASM_AGENT_DB: ledgerFile}});
  let out = ''; child.stdout.on('data', (d) => { out += d; }); child.stderr.on('data', (d) => { out += d; });
  child.on('close', (status) => resolve({status, out: out.trim()}));
});
const asked = await Promise.all([asker(A, 'change/a', tips.a), asker(B, 'change/b', tips.b)]);
for (const r of asked) eq(r.status, 0, `both sessions are queued at once: ${r.out}`);

const db = openJournal(dbFile);
const flight = inFlight(db);
eq(flight.length, 2, 'status names two sessions with requests in flight');
ok(flight.some((f) => f.session === A) && flight.some((f) => f.session === B), 'and they are A and B');

// ---- the runner lands both; it serializes only the merge ----------------------------------------------------------
const lander = path.join(root, 'lander');
execFileSync('git', ['clone', '-q', remote, lander]);
const landed = [];
const steps = {
  merge: async ({request}) => {
    git(lander, 'fetch', '-q', 'origin');
    git(lander, 'checkout', '-q', '-B', 'main', 'origin/main');
    git(lander, 'merge', '-q', '--no-edit', `origin/${request.branch}`);
    git(lander, 'push', '-q', 'origin', 'main');
    landed.push(request.branch);
    return {ok: true, detail: 'merged and pushed'};
  },
  rows: async () => ({ok: true}), push: async () => ({ok: true, mainSha: git(lander, 'rev-parse', 'HEAD').slice(0, 12)}),
};
const proofs = [{verdict: 'green', sha: tips.a, seconds: 1}, {verdict: 'green', sha: tips.b, seconds: 1}];
const gate = async (row) => admit({home, request: row, proofs, tip: row.sha});
const onRejected = (row, payload) => { if (rejectionStopsTheLane(payload).stop) lease.stop(home, {why: `#${row.id} (${payload.cause})`, request: row.id}); };

// An operator HOLD pauses admission: nothing lands, nothing is rejected.
hold(home, {why: 'row: pause the lane', by: 'row'});
let done = await runTrain(db, {canonical: null, steps, gate, onRejected});
eq(done.outcome, 'waiting', 'a HELD lane waits'); eq(done.cause, 'lane_held', 'named lane_held');
eq(landed.length, 0, 'and merged nothing');
releaseHold(home, {by: 'row'});
eq(held(home), null, 'release-hold lifts it');

for (let i = 0; i < 2; i += 1) {
  done = await runTrain(db, {canonical: null, steps, gate, onRejected});
  ok(done && done.members.every((m) => m.outcome === 'landed'), `turn ${i + 1} landed: ${JSON.stringify(done)}`);
}
eq(landed.length, 2, 'both branches landed');
for (const name of ['a', 'b']) {
  ok(execFileSync('git', ['-C', remote, 'merge-base', '--is-ancestor', tips[name], 'main']).length >= 0, `${name} is on the stub remote's main`);
}
for (const r of asked) eq(show(db, JSON.parse(r.out).id).verdict.verdict, 'landed', `#${JSON.parse(r.out).id} is landed in the journal`);
eq(stopped(home), null, 'the lane never stopped');

// ---- a worker's request, if it reaches the runner, is refused by name and does not stop the lane ------------------
const w = submit(db, {branch: 'change/a', sha: 'c'.repeat(40), mission: 'w', note: `owner:${CHILD}`});
done = await runTrain(db, {canonical: null, steps, gate: async (row) => admit({home, request: row, proofs: [{verdict: 'green', sha: row.sha}], tip: row.sha}), onRejected});
eq(done.outcome, 'rejected', 'a worker request is rejected'); eq(done.cause, 'not_top_level', 'as not_top_level');
eq(stopped(home), null, 'and the lane is not stopped by it');
eq(lastState(db, w.id) !== null, true, 'its record stays');
db.close();

// ---- the door no longer has a lease precondition ------------------------------------------------------------------
const door = fs.readFileSync(path.join(HERE, 'lane-owner.mjs'), 'utf8');
ok(/WASM_AGENT_PROVENANCE/.test(door), 'the door refuses a subagent task by its provenance');
ok(/cmd === 'hold'/.test(door) && /cmd === 'release-hold'/.test(door), 'the door has hold and release-hold');
const leaseSrc = fs.readFileSync(path.join(HERE, 'lib', 'lane-lease.mjs'), 'utf8');
ok(!/the lane is leased to \$\{/.test(leaseSrc), 'the lease-as-precondition refusal is deleted (law 21)');

// ---- status runs (15/12: a local `held` shadowed the imported held() and status crashed on main 050dbd6f3) --------
{
  const h = fs.mkdtempSync(path.join(os.tmpdir(), 'lane-owner-status-'));
  let out = '', rc = 0;
  try { out = execFileSync(process.execPath, [path.join(HERE, 'lane-owner.mjs'), 'status', '--json'], {env: {...process.env, HOME: h, WASM_AGENT_HOME: path.join(h, '.wasm-agent')}, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe']}); }
  catch (e) { rc = e.status ?? 1; out = String(e.stderr || e.message); }
  eq(rc, 0, `lane-owner status answers (${out.slice(0, 160)})`);
  let j = null; try { j = JSON.parse(out); } catch { /* reported below */ }
  ok(j && 'held' in j && 'lease' in j, 'and its --json names the lease and the hold');
  fs.rmSync(h, {recursive: true, force: true});
}

console.log(`land-free-parallel: ${checks} checks ok`);
