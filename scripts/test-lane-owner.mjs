#!/usr/bin/env node
// The owned land lane (change/wa-owns-the-lane): a wa session may OWN the lane, never execute it.
//
// WHAT THIS CAN FAIL ON:
//   * an operator verb (grant, clear, install-unit) that runs inside a wa session - a model granting itself the lane;
//   * a lease that is expired, foreign, world-readable or malformed and still admits a landing;
//   * a request admitted with no green proof, a red proof, a proof of another commit, or a moved tip;
//   * a STOPPED lane, or a lane with no owner, that takes a request instead of waiting;
//   * a rejection that does not stop the lane;
//   * the lane's own files missing from the review list (a lane that could land a change to its own rules);
//   * landing-queue losing its session guard in the move to lib/lane-guard.mjs.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {spawnSync} from 'node:child_process';
import {fileURLToPath} from 'node:url';
import {grant, revoke, leaseActive, stopped, stop, clearStop, hold, releaseHold, admit, greenProof, ownerOf, leasePath, auditPath, MAX_HOURS} from './lib/lane-lease.mjs';
import {sessionContext, LANE_MARKERS, operatorVerdict, callerSession, waSubcommand} from './lib/lane-guard.mjs';
import {authority} from './lib/lane-lease.mjs';
import {openJournal, submit, lastState, show, verdict} from './lib/queue/journal.mjs';
import {runOnce} from './q-runner.mjs';
import {loadPolicy, evaluate} from './lib/queue/policy.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(HERE, '..');
let checks = 0;
const fail = (message) => { console.error(`FAIL test-lane-owner: ${message}`); process.exit(1); };
const ok = (condition, message) => { if (!condition) fail(message); checks += 1; };
const eq = (actual, expected, message) => ok(Object.is(actual, expected), `${message} (got ${JSON.stringify(actual)}, wanted ${JSON.stringify(expected)})`);

const home = fs.mkdtempSync(path.join(process.env.TMPDIR || os.tmpdir(), 'wa-lane-owner-'));
process.on('exit', () => { try { fs.rmSync(home, {recursive: true, force: true}); } catch { /* best effort */ } });
const now = 1_800_000_000;
const SHA = 'a'.repeat(40), OTHER = 'b'.repeat(40);
const request = (extra = {}) => ({id: 1, branch: 'change/x', sha: SHA, note: 'owner:sess-1', ...extra});
const greenOf = (sha) => [{verdict: 'green', sha, seconds: 300}];

// ---- 1. the guard is one rule, and it still refuses a session ------------------------------------------
for (const marker of LANE_MARKERS) ok(sessionContext({env: {[marker]: 'x'}, ppidWalk: () => null}) !== null, `${marker} marks a session`);
ok(sessionContext({env: {WASM_AGENT_IN_TURN: '1'}, ppidWalk: () => null}) !== null, 'WASM_AGENT_IN_TURN=1 marks a session');
ok(sessionContext({env: {}, ppidWalk: () => 'wa chat'}) !== null, 'a wa chat ancestor marks a session');
eq(sessionContext({env: {}, ppidWalk: () => null}), null, 'a plain operator shell is not a session');
const lq = fs.readFileSync(path.join(ROOT, 'scripts', 'landing-queue.mjs'), 'utf8');
ok(/import \{sessionContext\} from '\.\/lib\/lane-guard\.mjs'/.test(lq), 'landing-queue takes its session guard from lib/lane-guard.mjs');
ok(/const worker = sessionContext\(extra\)/.test(lq), 'and still refuses land/reconcile with it');
ok(!/function sessionContext|function waAncestor|const LANE_MARKERS/.test(lq), 'and holds no second copy of it (no zombies)');

// ---- 1a. status answers (factory-unjam 15/12): a local named `held` shadowed the imported held() and every
// `status` died "TypeError: held is not a function" on main 050dbd6f3, with every other row green.
{
  const statusHome = fs.mkdtempSync(path.join(process.env.TMPDIR || os.tmpdir(), 'wa-lane-status-'));
  const run = (args) => spawnSync(process.execPath, [path.join(ROOT, 'scripts', 'lane-owner.mjs'), 'status', ...args],
    {encoding: 'utf8', env: {...process.env, HOME: statusHome}});
  const plain = run([]);
  eq(plain.status, 0, `status exits 0 (stderr: ${String(plain.stderr).trim().slice(0, 300)})`);
  ok(/who lands: any top-level session/.test(plain.stdout) && /admitting: not held/.test(plain.stdout), `status says who lands and whether the lane is held: ${plain.stdout}`);
  hold(statusHome, {why: 'fixture hold'});
  const asJson = run(['--json']);
  eq(asJson.status, 0, `status --json exits 0 (stderr: ${String(asJson.stderr).trim().slice(0, 300)})`);
  let parsed = null; try { parsed = JSON.parse(asJson.stdout); } catch { parsed = null; }
  ok(parsed && parsed.held && parsed.held.why === 'fixture hold' && parsed.lease === null, `status --json carries the hold and no lease: ${asJson.stdout}`);
  fs.rmSync(statusHome, {recursive: true, force: true});
}

// ---- 1b. who may use an operator's verb (Victor, 04/12) -------------------------------------------------
// A wa he typed at his own prompt may; anything spawned may not. The lineage is injected: a row cannot manufacture a
// terminal, a second wa or a subagent, and a rule nobody can test is a rule that rots.
{
  const TTY = 34818;
  const shell = (argv = ['/usr/bin/bash']) => ({pid: 10, base: 'bash', argv, tty: TTY});
  const wa = (pid, argv = ['wa'], tty = TTY) => ({pid, base: 'wa', argv, tty});
  const term = {pid: 5, base: 'foot', argv: ['foot'], tty: 0};
  const tool = {pid: 30, base: 'bash', argv: ['/bin/bash', '-c', 'node scripts/lane-owner.mjs clear'], tty: TTY};
  const sup = {pid: 25, base: 'wa-operations-supervisor', argv: ['wa-operations-supervisor', '--port', '0'], tty: TTY};
  const top = () => [tool, sup, wa(20), shell(), term];
  const verdictOf = (env, lineage) => operatorVerdict({env, lineage});

  const plain = verdictOf({}, () => []);
  ok(plain.allowed && plain.who === 'operator', 'a shell with no wa above it is the operator');
  const typed = verdictOf({}, top);
  ok(typed.allowed && typed.who === 'top-level session', `a wa typed at a prompt on a terminal may (${typed.why})`);
  ok(verdictOf({}, () => [tool, sup, wa(20), shell(['-bash']), term]).allowed, 'a login shell is a prompt too');
  ok(verdictOf({WASM_AGENT_PROVENANCE: 'orchestrator'}, top).allowed, 'provenance orchestrator alone does not make a session spawned');

  for (const marker of LANE_MARKERS) ok(!verdictOf({[marker]: 'x'}, top).allowed, `${marker} makes it a spawned session, whatever is above it`);
  // AMENDED 08/12 (Victor: 'top session should not need me for anything'): the turn marker says a turn is running,
  // not who is asking - every tool call inside a session carries it. The lineage above decides.
  const inTurnTyped = verdictOf({WASM_AGENT_IN_TURN: '1'}, top);
  ok(inTurnTyped.allowed && inTurnTyped.who === 'top-level session' && inTurnTyped.in_turn === true,
    `a top-level session's own turn may use the operator's verb, and is named a session (${inTurnTyped.why})`);
  const child = verdictOf({WASM_AGENT_PROVENANCE: 'child'}, top);
  ok(!child.allowed && /subagent/.test(child.why), `WASM_AGENT_PROVENANCE=child - a subagent task - is spawned (${child.why})`);
  const nested = verdictOf({}, () => [tool, sup, wa(40, ['wa', 'chat', '--once', 'do it']), tool, sup, wa(20), shell(), term]);
  ok(!nested.allowed && /under another wa session/.test(nested.why), `a wa started under another wa is spawned (${nested.why})`);
  ok(!verdictOf({}, () => [tool, sup, wa(20, ['wa'], 0), shell(), term]).allowed, 'a wa with no terminal is spawned');
  ok(!verdictOf({}, () => [tool, sup, wa(20), shell(['/usr/bin/bash', 'factory/worker.sh']), term]).allowed, 'a wa started by a script is spawned');
  ok(!verdictOf({}, () => [tool, sup, wa(20), shell(['bash', '-c', 'wa chat --once x']), term]).allowed, 'a wa started by bash -c is spawned');
  ok(!verdictOf({}, () => [tool, sup, wa(20), {pid: 9, base: 'node', argv: ['node', 'runner.mjs'], tty: TTY}]).allowed, 'a wa started by a program is spawned');
  ok(!verdictOf({}, () => [tool, sup, wa(20)]).allowed, 'a wa whose parent cannot be read is spawned: unknown is never top-level');
  const node = verdictOf({}, () => [tool, {pid: 20, base: 'wa', argv: ['wa', 'serve', '--port', '8799'], tty: 0}]);
  ok(node.allowed && node.who === 'operator', 'the node (wa serve) is not a session, as before: its turns carry WASM_AGENT_IN_TURN');

  const owner = fs.readFileSync(path.join(ROOT, 'scripts', 'lane-owner.mjs'), 'utf8');
  const queue = fs.readFileSync(path.join(ROOT, 'scripts', 'queue.mjs'), 'utf8');
  ok(/const verdict = operatorVerdict\(\)/.test(owner), 'lane-owner decides its operator verbs with operatorVerdict');
  ok(/const asker = operatorVerdict\(\)/.test(queue) && /a spawned session cannot approve/.test(queue), 'and queue.mjs approve refuses a spawned session with the same rule');
  // THE LANDER'S OWN PATH (measured 05/12): after a reboot the unit inherited a PATH with no ~/.local/bin,
  // so `wa` was missing, the component gate answered `unknown` and every landing was refused. The unit now
  // states the PATH it runs with; this row fails if it goes back to inheriting whatever started it.
  ok(/Environment="PATH=%h\/\.local\/bin:/.test(owner), 'the lane unit names a PATH with the operator bin dir (wa) on it');
  ok(!/Environment="?\$PATH/.test(owner), 'and not the caller PATH: a unit that inherits one cannot say what it ran with');
}

// ---- 2. the operator verbs refuse SPAWNED work, by the CLI itself ---------------------------------------
// AMENDED 08/12 (Victor): a top-level session own turn may use these verbs, so the caller that must still be
// refused is the one that is spawned, and WASM_AGENT_PROVENANCE=child is how the host stamps that (a subagent
// task). The turn marker alone no longer refuses anything - see operatorVerdict.
const cli = path.join(ROOT, 'scripts', 'lane-owner.mjs');
for (const verb of [['grant', '--session', 'sess-1'], ['clear'], ['install-unit']]) {
  const out = spawnSync(process.execPath, [cli, ...verb], {encoding: 'utf8', env: {...process.env, HOME: home, WASM_AGENT_PROVENANCE: 'child', WASM_AGENT_IN_TURN: '1'}});
  eq(out.status, 3, `${verb[0]} in a subagent task exits 3`);
  ok(/refused inside a wa session/.test(out.stderr), `${verb[0]} says why: ${out.stderr.trim()}`);
}
// ...and the same verbs are NOT refused for a turn in a top-level session: that is the ruling, and the audit
// line is what says a session used them (lane-owner.mjs audits who !== operator).
const allowedTurn = spawnSync(process.execPath, [cli, 'clear'], {encoding: 'utf8', env: {...process.env, HOME: home, WASM_AGENT_IN_TURN: '1'}});
eq(allowedTurn.status, 0, `clear from a top-level session turn is allowed (stderr: ${allowedTurn.stderr.trim()})`);
ok(!fs.existsSync(leasePath(home)), 'and no lease was written by the refused grant');

// ---- 3. the lease ---------------------------------------------------------------------------------------
eq(leaseActive({home, now}).ok, false, 'no lease, no owner');
let threw = null;
try { grant({home, session: 'sess-1', hours: MAX_HOURS + 1, now}); } catch (e) { threw = e.message; }
ok(threw && /at most/.test(threw), 'a lease longer than the cap is refused');
threw = null;
try { grant({home, session: 'bad id!', now}); } catch (e) { threw = e.message; }
ok(threw !== null, 'a malformed session id is refused');
grant({home, session: 'sess-1', hours: 1, now, by: 'row'});
eq((fs.statSync(leasePath(home)).mode & 0o777), 0o600, 'the lease is 0600');
eq(leaseActive({home, now}).ok, true, 'a granted lease is active');
eq(leaseActive({home, now: now + 3601}).ok, false, 'and expires on time');
fs.chmodSync(leasePath(home), 0o644);
eq(leaseActive({home, now}).ok, false, 'a world-readable lease is not a lease');
fs.chmodSync(leasePath(home), 0o600);
eq(ownerOf('owner:sess-1'), 'sess-1', 'the owner is read from the note');
eq(ownerOf('needs_review'), null, 'a note with no owner has none');

// ---- 4. admission ---------------------------------------------------------------------------------------
eq(admit({home, request: request(), proofs: greenOf(SHA), tip: SHA, now}).ok, true, 'owner + tip + green proof is admitted');
let a = admit({home, request: request({note: 'owner:sess-2'}), proofs: greenOf(SHA), tip: SHA, now});
eq(a.ok, false, 'a foreign owner is refused'); eq(a.wait, undefined, 'and rejected, not left waiting');
a = admit({home, request: request(), proofs: [], tip: SHA, now});
eq(a.ok, false, 'no proof is refused');
a = admit({home, request: request(), proofs: [{verdict: 'red', sha: SHA}], tip: SHA, now});
eq(a.ok, false, 'a red proof is refused');
a = admit({home, request: request(), proofs: greenOf(OTHER), tip: SHA, now});
eq(a.ok, false, 'a green proof of another commit is refused');
a = admit({home, request: request(), proofs: greenOf(SHA), tip: OTHER, now});
eq(a.cause, 'stale_sha', 'a moved tip is stale_sha');
// LAND-FREE (15/12): an expired lease admits nobody by itself - and sess-1 is no ledger session, so it is refused by
// name instead of waiting for a lease nobody needs (a top-level session lands by its role: section 10).
a = admit({home, request: request(), proofs: greenOf(SHA), tip: SHA, now: now + 7200});
eq(a.cause, 'not_top_level', 'an expired lease is no admission: a non-session owner is refused by name');
eq(greenProof([{verdict: 'red', sha: SHA}, {verdict: 'green', sha: SHA, seconds: 9}], SHA).seconds, 9, 'the green proof is found past a red one');

// ---- 5. the runner: waits, rejects, stops, lands --------------------------------------------------------
const db = openJournal(path.join(home, 'journal.db'));
const calls = [];
const steps = {merge: async () => { calls.push('merge'); return {ok: true}; }, rows: async () => ({ok: true}), push: async () => ({ok: true, mainSha: 'c0ffee'})};
const gateFor = (proofs, tip) => async (row) => admit({home, request: row, proofs, tip, now});
const onRejected = (row, payload) => stop(home, {why: `#${row.id} rejected (${payload.cause})`, request: row.id});
const one = submit(db, {branch: 'change/x', sha: SHA, mission: 'x', note: 'owner:sess-1'});
// THE WAIT IS THE OPERATOR'S HOLD now (land-free 15/12), not a missing lease: a held lane takes nothing and rejects nothing.
hold(home, {why: 'row: pause', by: 'row'});
let done = await runOnce(db, {repo: home, steps, gate: gateFor(greenOf(SHA), SHA), onRejected});
eq(done.outcome, 'waiting', 'HELD: the runner waits'); eq(calls.length, 0, 'and the lander never ran');
eq(lastState(db, one.id), 'queued', 'and the request is still queued');
releaseHold(home, {by: 'row'});
grant({home, session: 'sess-1', hours: 1, now, by: 'row'});
stop(home, {why: 'row'});
done = await runOnce(db, {repo: home, steps, gate: gateFor(greenOf(SHA), SHA), onRejected});
eq(done.outcome, 'waiting', 'STOPPED: the runner waits'); eq(calls.length, 0, 'and the lander never ran');
clearStop(home);
done = await runOnce(db, {repo: home, steps, gate: gateFor([], SHA), onRejected});
eq(done.outcome, 'rejected', 'no proof: rejected'); eq(calls.length, 0, 'and the lander never ran');
ok(stopped(home) !== null, 'a rejection STOPS the lane');
clearStop(home);
const two = submit(db, {branch: 'change/y', sha: OTHER, mission: 'y', note: 'owner:sess-1'});
done = await runOnce(db, {repo: home, steps, gate: gateFor(greenOf(OTHER), OTHER), onRejected});
eq(done.outcome, 'landed', 'owner + proof + tip: landed'); eq(calls.length, 1, 'the lander ran once');
eq(show(db, two.id).verdict.verdict, 'landed', 'the journal says landed');
const log = fs.readFileSync(auditPath(home), 'utf8');
ok(/"event":"granted"/.test(log) && /"event":"stopped"/.test(log) && /"event":"cleared"/.test(log), 'every lease decision is in the audit log');
db.close();

// ---- 6. self-protection: the lane's own files wait for a person ------------------------------------------
const policy = loadPolicy(path.join(ROOT, 'policies', 'landing-policy.json'));
for (const file of ['scripts/landing-queue.mjs', 'scripts/lane-owner.mjs', 'scripts/lib/lane-lease.mjs', 'scripts/lib/lane-guard.mjs', 'scripts/q-runner.mjs', 'scripts/lib/queue/steps.mjs', 'policies/landing-policy.json', 'vault/wa_vault.py']) {
  const answer = evaluate(policy, [file]);
  ok(answer.needsReview === true, `${file} needs review: ${JSON.stringify(answer)}`);
}
eq(evaluate(policy, ['lua/core/chat.lua']).needsReview, false, 'an ordinary file does not');

// ---- 7. the lander lands on behalf of the owner, and says an owner refusal as one (04/12) ----------------
const stepsSrc = fs.readFileSync(path.join(ROOT, 'scripts', 'lib', 'queue', 'steps.mjs'), 'utf8');
ok(/'--owner', owner]/.test(stepsSrc), 'the lander passes --owner to landing-queue land');
ok(/owner_required|owner_stale/.test(stepsSrc), 'an owner refusal is policy_refused, not own_rows_red');
const {landingQueueLand} = await import('./lib/queue/steps.mjs');
const noOwner = await landingQueueLand({canonical: home})({request: {id: 9, branch: 'change/x', sha: SHA, note: ''}});
eq(noOwner.ok, false, 'a request with no owner is refused');
eq(noOwner.cause, 'policy_refused', 'and named as policy_refused');

// ---- 8. a request the lane rejected for its own bug can be reopened; any other rejection stays closed (04/12) ----
const {reopenRejected, LANE_BUG_CAUSES} = await import('./lib/lane-lease.mjs');
const rdb = openJournal(path.join(home, 'reopen.db'));
const bug = submit(rdb, {branch: 'change/bugged', sha: 'c'.repeat(40), mission: 'b', note: 'owner:sess-1'});
verdict(rdb, bug.id, {verdict: 'rejected', cause: 'own_rows_red', payload: {cause: 'own_rows_red', detail: 'owner_required: no harness session id'}});
const real = submit(rdb, {branch: 'change/real', sha: 'd'.repeat(40), mission: 'r', note: 'owner:sess-1'});
verdict(rdb, real.id, {verdict: 'rejected', cause: 'own_rows_red', payload: {cause: 'own_rows_red', detail: 'scripts/test-x.lua failed an assertion'}});
let why = null;
why = reopenRejected(rdb, bug.id, {why: 'short', home}).why;
ok(/at least 8/.test(why), 'a reopen needs a real reason');
why = reopenRejected(rdb, real.id, {why: 'the reviewed rejection stands', home});
ok(why.ok === false && /not a lane bug/.test(why.why), 'a rejection for a real failure is not reopened');
ok(show(rdb, real.id).verdict !== null, 'and its verdict is still there');
const ok1 = reopenRejected(rdb, bug.id, {why: 'lane passed no --owner (fixed in aacefefd6)', home});
eq(ok1.ok, true, 'a lane-bug rejection reopens');
eq(show(rdb, bug.id).verdict, null, 'its verdict is removed');
eq(lastState(rdb, bug.id), 'queued', 'and it is queued again');
ok(/"event":"reopened"/.test(fs.readFileSync(auditPath(home), 'utf8')), 'the reopen is in the audit log');
eq(reopenRejected(rdb, bug.id, {why: 'again please', home}).ok, false, 'a second reopen of an open request is refused');
rdb.close();
ok(LANE_BUG_CAUSES.includes('owner_required'), 'owner_required is a lane-bug cause');

// ---- 9. the lane stops for a red landing, never for its own owner check (06/12) ----------------------------------
// MEASURED 06/12, session cc092340: #31 and #32 were rejected `policy_refused` with the detail `owner_ended: ...`
// on a session that was working, and each wrote STOPPED until the operator cleared it.
const {rejectionStopsTheLane} = await import('./lib/lane-lease.mjs');
const ownerEnded = {cause: 'policy_refused', detail: 'landing-queue: owner_ended: owner_ended: session s ended at 2026-12-06T15:27:54.139Z and its last heartbeat was 953s ago from pid 238875'};
eq(rejectionStopsTheLane(ownerEnded).stop, false, 'a rejection for the lane\'s own owner check does not stop the lane');
eq(rejectionStopsTheLane(ownerEnded).lane_bug, 'owner_ended', 'and it is named');
// A RED BEFORE THE PUSH IS THE BRANCH'S (factory-root 15/12): nothing reached main, so the lane serves the next request.
eq(rejectionStopsTheLane({cause: 'rows_red', detail: 'FAIL scripts/test-x.lua'}).stop, false, 'a branch red before the push does not stop the lane');
// A CONFLICT MERGES NOTHING (06/12): #37 was rejected because the branch did not apply to main; main was untouched
// and the only work left was a rebase by its owner - and the lane stopped and waited for the operator.
const conflict = rejectionStopsTheLane({cause: 'conflict', detail: '#37 change/x rejected (conflict)'});
eq(conflict.stop, false, 'a conflict rejection does not stop the lane');
eq(conflict.lane_bug, null, 'and it is not a lane bug: the owner rebases');
ok(/rebase/.test(String(conflict.why)), 'the audit line says what to do about it', conflict.why);

// ---- 10. authority by role: a top-level session lands without a lease; a worker never (06/12) ------------------
// The lane reads the ROLE from the node's ledger, not from the request's own note: any process can type owner:<id>.
const {sessionRole} = await import('./lib/lane-lease.mjs');
const {DatabaseSync} = await import('node:sqlite');
const ledgerHome = fs.mkdtempSync(path.join(process.env.TMPDIR || os.tmpdir(), 'wa-lane-role-'));
process.on('exit', () => { try { fs.rmSync(ledgerHome, {recursive: true, force: true}); } catch { /* best effort */ } });
fs.mkdirSync(path.join(ledgerHome, '.wasm-agent'), {recursive: true});
const ledger = new DatabaseSync(path.join(ledgerHome, '.wasm-agent', 'memory.db'));
ledger.exec('CREATE TABLE sessions(id TEXT PRIMARY KEY, parent_session_id TEXT, objective TEXT)');
ledger.prepare('INSERT INTO sessions(id, parent_session_id, objective) VALUES(?,?,?)').run('top-1', null, null);
ledger.prepare('INSERT INTO sessions(id, parent_session_id, objective) VALUES(?,?,?)').run('top-2', null, null);
ledger.prepare('INSERT INTO sessions(id, parent_session_id, objective) VALUES(?,?,?)').run('child-1', 'top-1', null);
ledger.prepare('INSERT INTO sessions(id, parent_session_id, objective) VALUES(?,?,?)').run('sub-1', null, 'subagent');
ledger.close();
process.env.WASM_AGENT_DB = path.join(ledgerHome, '.wasm-agent', 'memory.db');
const topRole = sessionRole({home: ledgerHome, owner: 'top-1'});
eq(topRole.top_level, true, 'a session with no parent and no subagent objective is top-level (' + topRole.why + ')');
eq(sessionRole({home: ledgerHome, owner: 'child-1'}).top_level, false, 'a child session is not');
ok(/child/.test(String(sessionRole({home: ledgerHome, owner: 'child-1'}).why)), 'and the refusal names the parent');
eq(sessionRole({home: ledgerHome, owner: 'sub-1'}).top_level, false, 'a subagent task is not');
eq(sessionRole({home: ledgerHome, owner: 'nobody'}).top_level, false, 'an id the ledger does not know is not');
// The admit path: no lease at all, a top-level owner, a green proof -> admitted by role; the child -> waited on.
revoke({home, why: 'the role test starts with no lease at all'});
const roleAdmit = admit({home, request: request({note: 'owner:top-1'}), proofs: greenOf(SHA), tip: SHA, now});
eq(roleAdmit.ok, true, 'with no lease, a top-level session is admitted by its role');
eq(roleAdmit.basis, 'role', 'and the lane says which authority it used');
eq(roleAdmit.ok, true, 'admitted by role (' + String(roleAdmit.why) + ')');
const childAdmit = admit({home, request: request({note: 'owner:child-1'}), proofs: greenOf(SHA), tip: SHA, now});
eq(childAdmit.ok, false, 'a child session is not admitted by role');
eq(childAdmit.cause, 'not_top_level', 'and the refusal names the role, never a lease');
const leased = grant({home, session: 'top-1', hours: 1, now});
// LAND-FREE (15/12): a lease excludes nobody - another top-level session is admitted while it stands.
const other = admit({home, request: request({note: 'owner:top-2'}), proofs: greenOf(SHA), tip: SHA, now});
eq(other.ok, true, 'a lease held by top-1 does not refuse top-2');
eq(other.basis, 'role', 'top-2 is admitted by its role');
const foreign = admit({home, request: request({note: 'owner:other-9'}), proofs: greenOf(SHA), tip: SHA, now});
eq(foreign.cause, 'not_top_level', 'an owner the ledger does not know is refused by name');
revoke({home, why: 'test over'});

eq(rejectionStopsTheLane({cause: 'policy_refused', detail: 'no green proof of abc'}).stop, true, 'a policy refusal that is not a lane bug stops it too');
eq(rejectionStopsTheLane({}).stop, true, 'a rejection that says nothing stops the lane (fail closed)');
// The owner's own re-request reopens such a rejection, and the journal says who did it.
const odb = openJournal(path.join(home, 'owner-reopen.db'));
const again = submit(odb, {branch: 'change/again', sha: 'c'.repeat(40), mission: 'again', note: 'owner:sess-1'});
verdict(odb, again.id, {verdict: 'rejected', cause: 'policy_refused', payload: ownerEnded});
const byOwner = reopenRejected(odb, again.id, {why: 'requested again by its owner sess-1', home, by: 'its owner'});
eq(byOwner.ok, true, 'the owner\'s re-request reopens a lane-bug rejection');
eq(lastState(odb, again.id), 'queued', 'and it is queued again');
ok(/"event":"reopened","id":\d+,"by":"its owner"/.test(fs.readFileSync(auditPath(home), 'utf8')), 'the audit log says the owner reopened it');
odb.close();

// ---- a door is not a session: `wa factory ...` is looked through (07/12) -------------------------------------------
// MEASURED while building the doors: every script a door runs has `wa factory land` above it, and the guard read
// that as a second wa session - so a top-level session's door was "a wa started under another wa", spawned.
{
  const shell = {pid: 10, base: 'bash', argv: ['bash'], tty: 5};
  const chat = {pid: 20, base: 'wa', argv: ['wa'], tty: 5};
  const doorProc = {pid: 30, base: 'wa', argv: ['wa', '--db', '/scratch/t.db', 'factory', 'land', 'change/x'], tty: 5};
  const inner = {pid: 40, base: 'bash', argv: ['bash', '-c', 'node x'], tty: 5};
  let v = operatorVerdict({env: {}, lineage: () => [inner, doorProc, chat, shell]});
  eq(v.allowed, true, 'a door under a top-level session is that session asking');
  eq(v.who, 'top-level session', 'and it is named top-level');
  v = operatorVerdict({env: {}, lineage: () => [inner, doorProc, shell]});
  eq(v.who, 'operator', 'a door typed at a prompt has no session above it: the operator');
  const worker = {pid: 25, base: 'wa', argv: ['wa', 'chat', '--once', 'x'], tty: 0};
  v = operatorVerdict({env: {}, lineage: () => [inner, doorProc, worker, chat, shell]});
  eq(v.allowed, false, 'a door under a spawned session is still a spawned session asking');
  // AMENDED 08/12 (Victor): a top-level session's own turn may approve its own work; a spawned worker's turn may not.
  v = operatorVerdict({env: {WASM_AGENT_IN_TURN: '1'}, lineage: () => [inner, doorProc, chat, shell]});
  eq(v.allowed, true, "a top-level session's own turn may use the operator's verb");
  eq(v.who, 'top-level session', 'and it is still named a session, never the operator');
  eq(v.in_turn, true, 'and the record says the call ran inside that session turn, so the audit line can be read as a self-review');
  eq(String(v.why).includes('own turn'), true, 'the evidence line says why it is allowed: ' + v.why);
  v = operatorVerdict({env: {WASM_AGENT_IN_TURN: '1'}, lineage: () => [inner, doorProc, worker, chat, shell]});
  eq(v.allowed, false, "but a worker's turn is still spawned work: the lineage decides, not the marker");
  v = operatorVerdict({env: {WASM_AGENT_IN_TURN: '1', WASM_AGENT_PROVENANCE: 'child'}, lineage: () => [inner, doorProc, chat, shell]});
  eq(v.allowed, false, 'and a subagent task is refused even inside a top-level session');
  eq(waSubcommand(['wa', '--db', '/scratch/t.db', 'factory', 'land']), 'factory', 'an option value is not the subcommand');
  eq(waSubcommand(['wa', '--db', '/scratch/t.db', 'serve']), 'serve', 'so the node on a named ledger is still the node');
  eq(waSubcommand(['wa']), '', 'and a bare wa has none');
}

// ---- the asking session is READ from the operation this process is, never typed (07/12) -------------------------
// MEASURED: no marker is set in a top-level session's shell, so every lane command needed an id the caller could
// not read, and a session asked the operator for a grant because of it. The lineage and the records are injected.
{
  const ops = [{name: 'op-1000000000-77-1', at: 1000.0, file: 'a'}, {name: 'op-1003000000-77-2', at: 1003.0, file: 'b'}, {name: 'op-1009000000-77-3', at: 1009.0, file: 'c'}];
  const sessionOf = (file) => ({a: 'sess-a', b: 'sess-b', c: 'sess-c'})[file] || null;
  const lin = [{pid: 500, base: 'bash', argv: ['bash', '-c', 'x'], tty: 0}, {pid: 77, base: 'wa-operations-supervisor', argv: [], tty: 0}, {pid: 70, base: 'wa', argv: ['wa'], tty: 1}];
  const ask = (extra = {}) => callerSession({home, env: {}, lineage: () => lin, start: () => 1003.2, operations: () => ops, sessionOf, ...extra});
  eq(ask().session, 'sess-b', 'the session is the one whose operation was accepted just before this shell started');
  eq(ask().operation, 'op-1003000000-77-2', 'and the answer names that operation');
  eq(ask({start: () => 2000}).session, null, 'no operation near the start of the shell: unknown, not a guess');
  ok(/recorded no operation/.test(ask({start: () => 2000}).why), 'and the answer says why');
  eq(ask({lineage: () => [lin[0], lin[2]]}).session, null, 'no operations supervisor above: not the shell of a session');
  eq(ask({start: () => null}).session, null, 'a start time that cannot be read is unknown');
  eq(ask({operations: () => [{name: 'x', at: 1003.0, file: 'a'}, {name: 'y', at: 1003.01, file: 'b'}]}).session, null, 'two operations that started together and name two sessions are a tie nobody breaks');
  eq(ask({operations: () => [{name: 'x', at: 1003.0, file: 'a'}, {name: 'y', at: 1003.01, file: 'a'}]}).session, 'sess-a', 'two that name the same session are no tie');
  eq(ask({sessionOf: () => null}).session, null, 'an operation that names no session is unknown');
  // A door's own supervisor is above its scripts, and its records name no session: it is looked through.
  const doorLin = [{pid: 900, base: 'bash', argv: ['bash', '-c', 'node x'], tty: 0}, {pid: 88, base: 'wa-operations-supervisor', argv: [], tty: 0},
    {pid: 87, base: 'wa', argv: ['wa', 'factory', 'land', 'change/x'], tty: 0}, ...lin];
  const doorOps = (h, pid) => (pid === 88 ? [{name: 'op-5000000000-88-1', at: 5000.0, file: 'door'}] : ops);
  const viaDoor = callerSession({home, env: {}, lineage: () => doorLin, start: (pid) => (pid === 900 ? 5000.1 : 1003.2), operations: doorOps, sessionOf});
  eq(viaDoor.session, 'sess-b', 'a script a door runs is asked by the session that ran the door');
  eq(callerSession({home, env: {}, lineage: () => doorLin.slice(0, 3), start: () => 5000.1, operations: doorOps, sessionOf}).session, null, 'a door no session ran names no session');
  // THE EXPORTED ID IS THE ANSWER (factory-boring item 10, 14/12: a managed operation's `wa factory land` was
  // "session unknown"): with WA_OPERATION_SESSION set, no lineage is needed at all.
  const exported = callerSession({home, env: {WA_OPERATION_SESSION: 'sess-op'}, lineage: () => [], start: () => null, operations: () => [], sessionOf});
  eq(exported.session, 'sess-op', 'the session the supervisor exported is the asking session, with no lineage to read');
  eq(callerSession({home, env: {WA_OPERATION_SESSION: '  '}, lineage: () => [lin[0], lin[2]], sessionOf}).session, null, 'a blank export is no answer');
  eq(callerSession({home, env: {}, self: 9, lineage: () => lin.slice(1), start: (pid) => (pid === 9 ? 1009.1 : null), operations: () => ops, sessionOf}).session, 'sess-c', 'a process started directly by the supervisor is itself the shell');
}

// ---- WHO MAY ASK has one owner: the door and the runner answer alike (07/12, law 17) ----------------------------
// MEASURED: lane-owner request demanded an active lease of the asking session, while admit took a top-level session
// by its role with no lease - the door refused what the lane would have landed.
{
  const home3 = fs.mkdtempSync(path.join(process.env.TMPDIR || os.tmpdir(), 'wa-lane-authority-'));
  const ledger = process.env.WASM_AGENT_DB;
  process.env.WASM_AGENT_DB = path.join(home3, 'no-ledger.db');
  try {
    let who = authority({home: home3, owner: 'sess-1', now});
    eq(who.ok, false, 'no lease and no ledger to read a role from: not allowed');
    eq(who.wait, undefined, 'and that is a refusal by name, not a wait for a lease (land-free 15/12)');
    eq(who.cause, 'not_top_level', 'named not_top_level');
    eq(admit({home: home3, request: request(), proofs: greenOf(SHA), tip: SHA, now}).cause, 'not_top_level', 'the runner gives the same answer');
    grant({home: home3, session: 'sess-1', hours: 1, now, by: 'row'});
    who = authority({home: home3, owner: 'sess-1', now});
    eq(who.ok, true, 'the lease holder may ask');
    eq(who.basis, 'lease', 'by its lease');
    who = authority({home: home3, owner: 'sess-2', now});
    eq(who.ok, false, 'a non-session owner may not, lease or none');
    eq(who.cause, 'not_top_level', 'and the refusal is its role, never "leased to" somebody else');
    eq(admit({home: home3, request: request({note: 'owner:sess-2'}), proofs: greenOf(SHA), tip: SHA, now}).cause, 'not_top_level', 'the runner gives the same answer');
    const owner = fs.readFileSync(path.join(ROOT, 'scripts', 'lane-owner.mjs'), 'utf8');
    ok(/const who = authority\(\{home, owner: session\}\)/.test(owner), 'lane-owner request asks authority(), not a copy of the rule');
    ok(!/held\.lease\.session !== session/.test(owner), 'and the stricter copy is gone');
  } finally {
    if (ledger === undefined) delete process.env.WASM_AGENT_DB; else process.env.WASM_AGENT_DB = ledger;
    fs.rmSync(home3, {recursive: true, force: true});
  }
}

console.log(`lane-owner: ${checks} checks ok`);
