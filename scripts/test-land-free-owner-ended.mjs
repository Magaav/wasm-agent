#!/usr/bin/env node
// LAND-FREE, ITEM 2 (Victor 15/12): once the lane admits a request, it owns it to the end - the owner may end.
//
// MEASURED: #205 was approved, then `rejected policy_refused owner_stale: session 9346380d has not been active for
// 3631s (limit 900s)`. The lane re-asked, at merge, whether the session that asked was still alive. Now:
//   * an owner that ENDED (no presence, quiet for 3631 s) is still refused by a plain `land --owner` (a session's own
//     landing still proves it is the one asking) - and RESOLVED when the lane passes --lane-admitted <request>;
//   * --lane-admitted still refuses an id that is not a session of this node's ledger;
//   * the lane's admission of an ended top-level session is ok (the tip and the proof are re-checked, not liveness);
//   * the lander passes --owner and --lane-admitted <request id> to landing-queue land;
//   * landing-queue honours --lane-admitted only off a dry run (past requireTheLane);
//   * the owner is TOLD the verdict (wa steer <owner> ...), and a seat is told nothing.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {execFileSync} from 'node:child_process';
import {fileURLToPath} from 'node:url';
import {DatabaseSync} from 'node:sqlite';

const HERE = path.dirname(fileURLToPath(import.meta.url));
let checks = 0;
const fail = (m) => { console.error(`FAIL test-land-free-owner-ended: ${m}`); process.exit(1); };
const ok = (c, m) => { if (!c) fail(m); checks += 1; };
const eq = (a, b, m) => ok(Object.is(a, b), `${m} (got ${JSON.stringify(a)}, wanted ${JSON.stringify(b)})`);

const {resolveOwner} = await import('./lib/landing-queue.mjs');
const {admit} = await import('./lib/lane-lease.mjs');
const {landingQueueLand} = await import('./lib/queue/steps.mjs');
const wake = await import('./lib/queue/wake.mjs');

const root = fs.mkdtempSync(path.join(process.env.TMPDIR || os.tmpdir(), 'wa-land-free-owner-'));
process.on('exit', () => { try { fs.rmSync(root, {recursive: true, force: true}); } catch { /* best effort */ } });
const home = path.join(root, 'home');
fs.mkdirSync(path.join(home, '.wasm-agent'), {recursive: true});
const ledgerFile = path.join(home, '.wasm-agent', 'memory.db');
const ledger = new DatabaseSync(ledgerFile);
ledger.exec('CREATE TABLE sessions(id TEXT PRIMARY KEY, parent_session_id TEXT, objective TEXT, started_at INTEGER, updated_at INTEGER, ended_at INTEGER)');
const S = '93460000-0000-4000-8000-000000000205';
const t = Math.floor(Date.now() / 1000);
ledger.prepare('INSERT INTO sessions VALUES(?,?,?,?,?,?)').run(S, null, null, t - 7200, t - 3631, t - 3600);
ledger.close();

// ---- the wall, then the fix ---------------------------------------------------------------------------------------
let error = null;
try { resolveOwner({owner: S, ledger: ledgerFile, env: {}}); } catch (e) { error = e; }
ok(error && /owner_(ended|stale)/.test(String(error.code || error.message)), `a plain land still proves its owner is alive: ${error && error.message}`);
let owner = null; error = null;
try { owner = resolveOwner({owner: S, ledger: ledgerFile, env: {}, laneAdmitted: '205'}); } catch (e) { error = e; }
ok(owner, `an admitted request resolves an ended owner: ${error && error.message}`);
eq(owner && owner.source, 'lane-admitted', 'by its admission');
eq(owner && owner.evidence.request, '205', 'naming the request');
error = null;
try { resolveOwner({owner: '00000000-0000-4000-8000-000000000000', ledger: ledgerFile, env: {}, laneAdmitted: '205'}); } catch (e) { error = e; }
ok(error && /owner_unknown_to_harness/.test(error.message), 'an id the ledger does not know is still refused');

// ---- the lane's admission of an ended session -----------------------------------------------------------------------
process.env.WASM_AGENT_DB = ledgerFile;
const sha = 'e'.repeat(40);
const admitted = admit({home, request: {id: 205, branch: 'change/x', sha, note: `owner:${S}`}, proofs: [{verdict: 'green', sha, seconds: 1}], tip: sha});
eq(admitted.ok, true, `the lane admits an ended top-level session's proven tip (${admitted.why})`);
const moved = admit({home, request: {id: 205, branch: 'change/x', sha, note: `owner:${S}`}, proofs: [{verdict: 'green', sha, seconds: 1}], tip: 'f'.repeat(40)});
eq(moved.cause, 'stale_sha', 'and still re-checks the exact tip');

// ---- the lander passes the admission --------------------------------------------------------------------------------
const canonical = path.join(root, 'canonical');
execFileSync('git', ['init', '-q', '-b', 'main', canonical]);
fs.writeFileSync(path.join(canonical, 'f'), 'x\n');
const env = {...process.env, GIT_AUTHOR_NAME: 't', GIT_AUTHOR_EMAIL: 't@t', GIT_COMMITTER_NAME: 't', GIT_COMMITTER_EMAIL: 't@t'};
execFileSync('git', ['-C', canonical, 'add', '.'], {env}); execFileSync('git', ['-C', canonical, 'commit', '-qm', 'x'], {env});
execFileSync('git', ['-C', canonical, 'branch', 'change/x'], {env});
const tip = execFileSync('git', ['-C', canonical, 'rev-parse', 'HEAD'], {encoding: 'utf8'}).trim();
const argsFile = path.join(root, 'args.json');
const stub = path.join(root, 'stub.mjs');
fs.writeFileSync(stub, `import fs from 'node:fs'; fs.writeFileSync(${JSON.stringify(argsFile)}, JSON.stringify(process.argv.slice(2))); console.log('landing-queue: refused: stub'); process.exit(3);\n`);
const result = await landingQueueLand({canonical, script: stub})({request: {id: 205, branch: 'change/x', sha: tip, note: `owner:${S}`}});
eq(result.ok, false, 'the stub lands nothing');
const args = JSON.parse(fs.readFileSync(argsFile, 'utf8'));
const at = (flag) => { const i = args.indexOf(flag); return i < 0 ? null : args[i + 1]; };
eq(at('--owner'), S, 'the lander names the owner');
eq(at('--lane-admitted'), '205', 'and passes its admission (the request id)');

const lq = fs.readFileSync(path.join(HERE, 'landing-queue.mjs'), 'utf8');
ok(/laneAdmitted: options\.dryRun \? null : \(options\.laneAdmitted \|\| null\)/.test(lq), 'landing-queue honours --lane-admitted only off a dry run');
const gate = lq.indexOf("if (!options.dryRun) requireTheLane('land', options);");
ok(gate > 0 && gate < lq.indexOf('laneAdmitted: options.dryRun'), 'and only after requireTheLane (the lane unit, with its token)');

// ---- the owner is told --------------------------------------------------------------------------------------------
ok(typeof wake.notifyOwner === 'function', 'the lane has one carrier that tells an owner its verdict (notifyOwner)');
const calls = [];
const fake = (bin, argv) => { calls.push([bin, ...argv]); return {status: 0, stdout: '', stderr: ''}; };
const told = wake.notifyOwner({owner: S, text: 'lane: #205 change/x landed', spawnSync: fake});
eq(told.sent, true, 'the owner is told');
eq(JSON.stringify(calls[0]), JSON.stringify(['wa', 'steer', S, 'lane: #205 change/x landed']), 'through wa steer <owner> <line>');
const seat = wake.notifyOwner({owner: 'orchestrator:224075fa-0000-4000-8000-000000000000', text: 'x', spawnSync: fake});
eq(seat.sent, false, 'a seat is told nothing'); eq(calls.length, 1, 'and nothing ran for it');
const gone = wake.notifyOwner({owner: S, text: 'x', spawnSync: () => ({status: 1, stderr: 'no such session run'})});
eq(gone.sent, false, 'an ended session that cannot be steered is said, not thrown');
const runner = fs.readFileSync(path.join(HERE, 'q-runner.mjs'), 'utf8');
ok(/event: 'owner_notified'/.test(runner), 'the runner writes what the telling did to the lane audit');

console.log(`land-free-owner-ended: ${checks} checks ok`);
