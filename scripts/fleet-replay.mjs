#!/usr/bin/env node
// Replay real landings through the fleet lane: does it build the trees main really reached?
//
//   node scripts/fleet-replay.mjs --repo <wasm-agent clone> [--count 12] [--provers 3] [--shards 1]
//        [--cmd '<proof command>'] [--work <dir>]
//
// Takes the last --count landings on main (its first-parent steps), puts the main before the first of them and each
// landed branch tip into a scratch "origin", and runs scripts/fleet-lane.mjs with --provers scripts/fleet-prove.mjs
// processes over it. With every proof green, the lane must land all of them, in the same order, and the tree it ends
// on must be the tree real main had after the last of them (the merge commits differ: the lane's are its own; the
// tree may not). That checks the lane's merge construction against the repository's own history, on its own files.
// The default proof command is the static door (seconds: orphan-tests, wit-lint, wit-async), a dry run of the
// machinery, not a proof; on a node, pass the real one (e.g. WA_FAST_ROWS="$WA_FLEET_ITEMS" WA_FAST_ALONE=1 bash scripts/fast.sh).
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {spawn, spawnSync} from 'node:child_process';
import {fileURLToPath} from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const args = process.argv.slice(2);
const opt = (n, d) => { const i = args.indexOf(n); return i >= 0 ? args[i + 1] : d; };
const repo = path.resolve(opt('--repo', '.'));
const count = Number(opt('--count', 12));
const provers = Number(opt('--provers', 3));
const shards = Number(opt('--shards', 1));
const cmd = opt('--cmd', 'node scripts/test-orphan-tests.mjs >/dev/null && bash scripts/wit-lint.sh >/dev/null && node scripts/lint-wit-async.mjs >/dev/null');
const work = path.resolve(opt('--work', fs.mkdtempSync(path.join(os.tmpdir(), 'wa-fleet-replay-'))));
const run = (c, a, o = {}) => { const r = spawnSync(c, a, {encoding: 'utf8', maxBuffer: 1 << 26, ...o}); if (r.status !== 0) throw new Error(`${c} ${a.join(' ')}: ${r.stderr}`); return r.stdout.trim(); };
const git = (...a) => run('git', ['-C', repo, ...a]);

// Every first-parent step of main is one landing: a merge lands its second parent, a direct commit (a release
// note) lands itself.
const steps = git('log', '--first-parent', '--format=%H %P', '-n', String(count), 'main').split('\n')
  .map(l => l.split(' ')).reverse();
const base = steps[0][1];
const realEnd = steps[steps.length - 1][0];
const branches = steps.map((m, i) => ({name: `replay/${String(i + 1).padStart(2, '0')}`, tip: m.length === 3 ? m[2] : m[0], real: m[0]}));
console.log(`replay: ${branches.length} landings, base ${base.slice(0, 12)}, real main after them ${realEnd.slice(0, 12)}; work ${work}`);

const origin = path.join(work, 'origin.git'); const mirror = path.join(work, 'mirror.git'); const lane = path.join(work, 'lane');
// Both bare repositories borrow the clone's objects (alternates) instead of receiving them: a node's clone is
// usually shallow, and a shallow repository cannot push its history into an empty one.
for (const r of [origin, mirror]) {
  run('git', ['clone', '-q', '--bare', '--shared', repo, r]);
  run('git', ['-C', r, 'config', 'receive.shallowUpdate', 'true']);
  for (const ref of run('git', ['-C', r, 'for-each-ref', '--format=%(refname)']).split('\n').filter(Boolean)) run('git', ['-C', r, 'update-ref', '-d', ref]);
  run('git', ['-C', r, 'update-ref', 'refs/heads/main', base]);
  run('git', ['-C', r, 'symbolic-ref', 'HEAD', 'refs/heads/main']);
}
for (const b of branches) run('git', ['-C', origin, 'update-ref', `refs/heads/${b.name}`, b.tip]);
run('git', ['clone', '-q', origin, lane]);
fs.writeFileSync(path.join(work, 'queue'), branches.map(b => b.name).join('\n') + '\n');
fs.writeFileSync(path.join(work, 'items.tsv'), 'static-door\t10\n');

const board = path.join(work, 'board');
const procs = Array.from({length: provers}, (_, i) => spawn(process.execPath, [path.join(here, 'fleet-prove.mjs'), '--board', board, '--node', `node${i + 1}`,
  '--mirror', mirror, '--tree', path.join(work, `tree-node${i + 1}`), '--cmd', cmd, '--ttl-ms', '60000', '--beat-ms', '1000'], {stdio: ['ignore', 'inherit', 'inherit']}));
await new Promise(r => setTimeout(r, 1500));
const t0 = Date.now();
const laneProc = spawn(process.execPath, [path.join(here, 'fleet-lane.mjs'), '--board', board, '--repo', lane, '--mirror', mirror,
  '--queue', path.join(work, 'queue'), '--items', path.join(work, 'items.tsv'), '--shards', String(shards), '--p-green', '0.9',
  '--ttl-ms', '60000', '--until-empty', '--log', path.join(work, 'lane.jsonl')], {stdio: ['ignore', 'inherit', 'inherit']});
const status = await new Promise(r => laneProc.on('close', c => r(c)));
const wall = (Date.now() - t0) / 1000;
for (const p of procs) p.kill('SIGTERM');
const laneMain = run('git', ['-C', origin, 'rev-parse', 'main']);
const sameTree = run('git', ['-C', repo, 'rev-parse', `${realEnd}^{tree}`]) === (() => { try { git('fetch', '-q', origin, `+refs/heads/main:refs/fleet-replay/main`); } catch {} return git('rev-parse', 'refs/fleet-replay/main^{tree}'); })();
const order = run('git', ['-C', origin, 'log', '--first-parent', '--format=%s', 'main']).split('\n').filter(l => l.startsWith('merge(replay/')).reverse().map(l => l.slice(6, l.indexOf(')')));
const events = fs.readFileSync(path.join(work, 'lane.jsonl'), 'utf8').split('\n').filter(Boolean).map(l => JSON.parse(l));
const res = {landings: branches.length, lane_exit: status, wall_s: +wall.toFixed(1), landed: order.length, in_order: JSON.stringify(order) === JSON.stringify(branches.map(b => b.name)),
  same_tree_as_real_main: sameTree, candidates: events.filter(e => e.ev === 'start').length, pushes: events.filter(e => e.ev === 'land').length,
  red: events.filter(e => e.ev === 'eject').map(e => e.branch), lane_main: laneMain.slice(0, 12), real_main: realEnd.slice(0, 12)};
console.log(JSON.stringify(res, null, 2));
try { git('update-ref', '-d', 'refs/fleet-replay/main'); } catch {}
process.exit(status === 0 && res.in_order && sameTree ? 0 : 1);
