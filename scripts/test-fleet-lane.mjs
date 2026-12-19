#!/usr/bin/env node
// The fleet lane's contract, on a fixture repository with real git and real processes (one process per "node").
//
//   node scripts/test-fleet-lane.mjs [--measure]
//
// Ten branches go through scripts/fleet-lane.mjs and N scripts/fleet-prove.mjs processes. Two are red (their change
// breaks a row), one does not merge after the branch before it lands. What must hold, whatever the timing:
//   1. main moves by fast-forward only, and its first-parent merges are exactly the green branches, in queue order,
//      each once - the order is one, however many nodes proved;
//   2. every red branch is named and handed back, and nothing red is ever on main;
//   3. the commit that lands is a commit some node proved green (no merge after the proof);
//   4. a prover killed in the middle of a job costs its lease: the job is put back and proved by another node;
//   5. a late verdict from a node that was put back is refused (exactly once).
// --measure also prints the wall time for 1, 2 and 4 provers and for 3 shards, on the same fixture.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {spawn, spawnSync} from 'node:child_process';
import {fileURLToPath} from 'node:url';
import {board as openBoard} from './lib/fleet-board.mjs';

const here = path.dirname(fileURLToPath(import.meta.url));
const measure = process.argv.includes('--measure');
let failures = 0; let passes = 0;
const check = (ok, what) => { if (ok) { passes++; console.log(`ok - ${what}`); } else { failures++; console.log(`FAIL - ${what}`); } };
const run = (cmd, a, o = {}) => { const r = spawnSync(cmd, a, {encoding: 'utf8', ...o}); if (r.status !== 0) throw new Error(`${cmd} ${a.join(' ')}: ${r.stderr}`); return r.stdout.trim(); };
const gitIn = (dir, ...a) => run('git', ['-C', dir, ...a], {env: {...process.env, GIT_AUTHOR_NAME: 't', GIT_AUTHOR_EMAIL: 't@t', GIT_COMMITTER_NAME: 't', GIT_COMMITTER_EMAIL: 't@t'}});

// items: six rows, the second one fails when anything sits in broken/
const ITEMS = [['t1', 0.6], ['t2', 1.2], ['t3', 0.8], ['t4', 0.4], ['t5', 0.5], ['t6', 0.5]];
const BRANCHES = ['feat-01', 'feat-02', 'feat-03', 'feat-04', 'feat-05', 'feat-06', 'feat-07', 'feat-08', 'feat-09', 'feat-10'];
const RED = new Set(['feat-04', 'feat-08']);
const CONFLICT = 'feat-06'; // edits the line feat-05 edits

function fixture() {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'wa-fleet-'));
  const origin = path.join(root, 'origin.git'); const mirror = path.join(root, 'mirror.git'); const seed = path.join(root, 'seed');
  run('git', ['init', '-q', '--bare', '-b', 'main', origin]); run('git', ['init', '-q', '--bare', '-b', 'main', mirror]);
  run('git', ['init', '-q', '-b', 'main', seed]);
  fs.mkdirSync(path.join(seed, 'tests'));
  fs.writeFileSync(path.join(seed, 'check.sh'), `#!/usr/bin/env bash
rc=0
while read -r item; do
  [ -n "$item" ] || continue
  if ! bash "tests/$item.sh"; then echo "$item" >> "$WA_FLEET_FAILED"; rc=1; fi
done < "$WA_FLEET_ITEMS"
exit $rc
`);
  for (const [n, s] of ITEMS) fs.writeFileSync(path.join(seed, 'tests', `${n}.sh`), n === 't2' ? `sleep ${s}; [ -z "$(ls broken 2>/dev/null)" ]\n` : `sleep ${s}\n`);
  fs.writeFileSync(path.join(seed, 'shared.txt'), 'line one\nline two\n');
  gitIn(seed, 'add', '-A'); gitIn(seed, 'commit', '-q', '-m', 'base');
  for (const b of BRANCHES) {
    gitIn(seed, 'checkout', '-q', '-b', b, 'main');
    fs.mkdirSync(path.join(seed, 'feat'), {recursive: true});
    fs.writeFileSync(path.join(seed, 'feat', `${b}.txt`), `${b}\n`);
    if (RED.has(b)) { fs.mkdirSync(path.join(seed, 'broken'), {recursive: true}); fs.writeFileSync(path.join(seed, 'broken', b), 'x\n'); }
    if (b === 'feat-05' || b === CONFLICT) fs.writeFileSync(path.join(seed, 'shared.txt'), `line one\nline two by ${b}\n`);
    gitIn(seed, 'add', '-A'); gitIn(seed, 'commit', '-q', '-m', `${b}: its change`);
    gitIn(seed, 'checkout', '-q', 'main');
  }
  gitIn(seed, 'push', '-q', origin, 'main', ...BRANCHES);
  const lane = path.join(root, 'lane');
  run('git', ['clone', '-q', origin, lane]);
  fs.writeFileSync(path.join(root, 'items.tsv'), ITEMS.map(([n, s]) => `${n}\t${s}`).join('\n') + '\n');
  fs.writeFileSync(path.join(root, 'queue'), BRANCHES.join('\n') + '\n');
  return {root, origin, mirror, lane};
}

function startProver(fx, name, extra = []) {
  return spawn(process.execPath, [path.join(here, 'fleet-prove.mjs'), '--board', path.join(fx.root, 'board'), '--node', name,
    '--mirror', fx.mirror, '--tree', path.join(fx.root, `tree-${name}`), '--cmd', 'bash check.sh', '--ttl-ms', '3000', '--beat-ms', '500', ...extra],
  {stdio: ['ignore', 'pipe', 'pipe']});
}

async function scenario({provers = 3, shards = 1, killOne = false, pGreen = 0.8}) {
  const fx = fixture();
  const logFile = path.join(fx.root, 'lane.jsonl');
  const procs = Array.from({length: provers}, (_, i) => startProver(fx, `node${i + 1}`));
  const out = {};
  procs.forEach((p, i) => { out[i] = ''; p.stdout.on('data', d => { out[i] += d; }); p.stderr.on('data', d => { out[i] += d; }); });
  await new Promise(r => setTimeout(r, 600)); // nodes announce themselves
  let killed = null;
  if (killOne) {
    // kill node1 the moment it holds a claim
    const claimed = path.join(fx.root, 'board', 'claimed');
    const t = setInterval(() => {
      let names = []; try { names = fs.readdirSync(claimed); } catch {}
      const mine = names.find(n => n.endsWith('@node1.json'));
      if (mine && !killed) { killed = mine; procs[0].kill('SIGKILL'); clearInterval(t); }
    }, 50);
  }
  const t0 = Date.now();
  const laneProc = spawn(process.execPath, [path.join(here, 'fleet-lane.mjs'), '--board', path.join(fx.root, 'board'), '--repo', fx.lane,
    '--mirror', fx.mirror, '--queue', path.join(fx.root, 'queue'), '--items', path.join(fx.root, 'items.tsv'), '--shards', String(shards),
    '--p-green', String(pGreen), '--ttl-ms', '3000', '--until-empty', '--log', logFile], {stdio: ['ignore', 'pipe', 'pipe']});
  let laneOut = '';
  laneProc.stdout.on('data', d => { laneOut += d; }); laneProc.stderr.on('data', d => { laneOut += d; });
  const status = await new Promise(r => laneProc.on('close', c => r(c)));
  const lane = {status, stdout: laneOut, stderr: ''};
  const wall = (Date.now() - t0) / 1000;
  for (const p of procs) p.kill('SIGTERM');
  const events = fs.readFileSync(logFile, 'utf8').split('\n').filter(Boolean).map(l => JSON.parse(l));
  return {fx, lane, wall, events, killed, out};
}

function contract(name, s) {
  const {fx, lane, events} = s;
  const merges = run('git', ['-C', fx.origin, 'log', '--first-parent', '--format=%s', 'main']).split('\n').reverse().filter(l => l.startsWith('merge('));
  const landedOrder = merges.map(l => l.slice(6, l.indexOf(')')));
  const expected = BRANCHES.filter(b => !RED.has(b) && b !== CONFLICT);
  check(lane.status === 0, `${name}: the lane ran to an empty queue (exit ${lane.status}${lane.status ? `: ${(lane.stdout + lane.stderr).slice(-400)}` : ''})`);
  check(JSON.stringify(landedOrder) === JSON.stringify(expected), `${name}: main holds exactly the green branches, in queue order, once each (${landedOrder.join(' ')})`);
  const ejected = events.filter(e => e.ev === 'eject').map(e => e.branch).sort();
  check(JSON.stringify(ejected) === JSON.stringify([...RED, CONFLICT].sort()), `${name}: the red and the conflicting branch are named (${ejected.join(' ')})`);
  const tree = run('git', ['-C', fx.origin, 'ls-tree', '-r', '--name-only', 'main']);
  check(!/^broken\//m.test(tree), `${name}: nothing red reached main`);
  const greens = new Set(events.filter(e => e.ev === 'result' && e.verdict === 'green').map(e => e.candidate));
  const startsByCand = new Map(events.filter(e => e.ev === 'start').map(e => [e.candidate, e.commit]));
  const lands = events.filter(e => e.ev === 'land');
  const provedLand = lands.every(l => [...greens].some(c => startsByCand.get(c) === l.commit));
  check(lands.length > 0 && provedLand, `${name}: every commit that landed is a commit a node proved green (${lands.length} landing(s))`);
  // fast-forward only: every main the lane pushed is an ancestor of the next
  let ff = true;
  for (let i = 1; i < lands.length; i++) if (spawnSync('git', ['-C', fx.origin, 'merge-base', '--is-ancestor', lands[i - 1].commit, lands[i].commit]).status !== 0) ff = false;
  check(ff, `${name}: main only moved forward`);
}

const base = await scenario({provers: 3});
contract('3 provers', base);
console.log(`   wall ${base.wall.toFixed(1)} s, ${base.events.filter(e => e.ev === 'start').length} candidates proved, ${base.events.filter(e => e.ev === 'land').length} pushes of main`);

const kill = await scenario({provers: 3, killOne: true});
contract('3 provers, node1 killed mid-job', kill);
check(Boolean(kill.killed) && kill.events.some(e => e.ev === 'requeue' && e.from === 'node1'), `the killed node's job was put back after its lease (${kill.killed || 'no claim seen'})`);

// exactly once: a second verdict for a job that already has one is refused
{
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'wa-fleet-board-'));
  const B = openBoard(dir);
  B.post({id: 'j1', items: []});
  const a = B.take('a');
  // a was declared dead: its claim is put back and b takes and settles the job
  fs.utimesSync(a.claim, new Date(0), new Date(0));
  B.sweep(10);
  const b = B.take('b');
  const first = B.result(b.claim, {id: 'j1', verdict: 'green', node: 'b'});
  fs.writeFileSync(a.claim, '{}'); // a wakes up and still has its file
  const late = B.result(a.claim, {id: 'j1', verdict: 'red', node: 'a'});
  check(first && !late && B.readResult('j1').node === 'b', 'a late verdict from a node that lost its lease is refused');
}

if (measure) {
  const rows = [];
  for (const [provers, shards] of [[1, 1], [2, 1], [4, 1], [3, 3], [4, 2]]) {
    const s = await scenario({provers, shards});
    contract(`${provers} prover(s), ${shards} shard(s)`, s);
    rows.push({provers, shards, wall: +s.wall.toFixed(1), candidates: s.events.filter(e => e.ev === 'start').length, pushes: s.events.filter(e => e.ev === 'land').length});
  }
  console.log('\nprovers shards  wall s  candidates  pushes of main');
  for (const r of rows) console.log(`${String(r.provers).padStart(7)} ${String(r.shards).padStart(6)} ${String(r.wall).padStart(7)} ${String(r.candidates).padStart(11)} ${String(r.pushes).padStart(15)}`);
  fs.writeFileSync(path.join(os.tmpdir(), 'fleet-lane-measure.json'), JSON.stringify(rows));
}
console.log(`\n${passes} passed, ${failures} failed`);
process.exit(failures ? 1 : 0);
