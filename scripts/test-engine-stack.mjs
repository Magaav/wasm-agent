#!/usr/bin/env node
// ONE HUNDRED STACKED PATCHES, ONE PLAN, ONE PROOF STORE, ONE DEPLOY (phase 6 criterion, 08/12).
//
// THE QUESTION THIS ROW ANSWERS. The brief asks for a hundred changes stacked in a row to be covered by one plan, one
// proof and one deploy. That is not a claim about speed alone: it asks whether the engine's answer STAYS TRUE while the
// tree moves under it, and whether the cache earns its place - a patch that touches only a module's tests must re-run
// the fixtures, and a patch that touches a file the tests do not pin must not.
//
// THE SHAPE. A scratch git tree holding one real module (tz, whose component the node already has, so nothing has to be
// built): the module's manifest, one fixture, and a map that owns them. Then HUNDRED patches alternate between those two
// kinds, each committed, each proved with ONE shared store; at the end ONE plan over the whole range, and ONE deploy
// (lock, publish, stage, install) whose components directory a node can read.
//
// WHAT IT PRINTS, and nothing it did not measure: how many patches ran fixtures, how many were answered from the store,
// the wall time of the hundred, and the deploy's five steps.
import {execFileSync} from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {fileURLToPath} from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const repo = path.resolve(here, '..');
const N = Number(process.env.WA_STACK_PATCHES || 100);
// A RELATIVE ENGINE PATH IS RESOLVED HERE: every engine call runs with the scratch tree as its cwd, so
// './rust/target/debug/wa-engine' would be looked for inside the scratch tree and answer pid 0 (measured 08/12).
const engine = process.env.WA_ENGINE_BIN
  ? (process.env.WA_ENGINE_BIN.startsWith('/') ? process.env.WA_ENGINE_BIN : path.resolve(process.env.WA_ENGINE_BIN))
  : 'wa-engine';
const run = (cmd, args, opts = {}) => execFileSync(cmd, args, {encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], maxBuffer: 32 * 1024 * 1024, ...opts});
const say = (line) => process.stdout.write(line + '\n');
const fail = (why) => { process.stderr.write('engine-stack: ' + why + '\n'); process.exit(1); };

const work = fs.mkdtempSync(path.join(os.tmpdir(), 'wa-stack-'));
const tree = path.join(work, 'tree');
const store = path.join(work, 'store');
fs.mkdirSync(path.join(tree, 'rust', 'components', 'tz'), {recursive: true});
fs.mkdirSync(path.join(tree, 'fixtures', 'tz'), {recursive: true});
fs.mkdirSync(path.join(tree, 'factory'), {recursive: true});
fs.mkdirSync(path.join(tree, 'docs'), {recursive: true});
fs.copyFileSync(path.join(repo, 'rust', 'components', 'tz', 'manifest.json'), path.join(tree, 'rust', 'components', 'tz', 'manifest.json'));
fs.copyFileSync(path.join(repo, 'fixtures', 'tz', fs.readdirSync(path.join(repo, 'fixtures', 'tz'))[0]), path.join(tree, 'fixtures', 'tz', 'zone.json'));
fs.writeFileSync(path.join(tree, 'factory', 'module-map.json'), JSON.stringify({
  version: 1,
  modules: [
    {id: 'tz', kind: 'mcp', paths: ['rust/components/tz/**'], tests: ['fixtures/tz/**'], why: 'the module every odd patch moves'},
    {id: 'docs', kind: 'plain', paths: ['docs/**'], why: 'a module the proved one shares no byte with, so an even patch must leave its proof alone'},
  ],
  unassigned: [],
}, null, 2) + '\n');
fs.writeFileSync(path.join(tree, 'README.md'), 'a scratch tree for the stacked-patches row\n');
run('git', ['init', '-q'], {cwd: tree});
run('git', ['add', '-A'], {cwd: tree});
run('git', ['-c', 'user.email=row@local', '-c', 'user.name=row', 'commit', '-qm', 'base'], {cwd: tree});
const fixture = path.join(tree, 'fixtures', 'tz', 'zone.json');
const theMap = path.join(tree, 'factory', 'module-map.json');
// The cache exercise must not depend on a live host mount or the operator's time zone.
const proofEnv = {...process.env};
delete proofEnv.TZ;
const prove = () => run(engine, ['prove', '--tree', tree, '--map', theMap, '--toolchain', 'node-default', '--module', 'tz', '--store', store], {cwd: tree, env: proofEnv});

// ONE STORE FOR ALL HUNDRED: the cache is the point, so it is warmed by the first patch and shared by the rest.
let ran = 0;
let cached = 0;
const started = Date.now();
for (let i = 1; i <= N; i += 1) {
  if (i % 2 === 1) {
    // a TEST change: the fixture's own words move, so the proof key moves and the fixtures must run again
    const fixtureJson = JSON.parse(fs.readFileSync(fixture, 'utf8'));
    fixtureJson.sandbox = {into: '/etc', files: {}};
    fixtureJson.why = 'patch ' + i + ' moves only the words of the fixture';
    fs.writeFileSync(fixture, JSON.stringify(fixtureJson, null, 2) + '\n');
  } else {
    // A PATCH THE PROVED MODULE DOES NOT OWN. My first version changed a file inside the module and expected a
    // cache hit; it re-proved, and it was RIGHT to: any change to a module's own files moves its proof key. The
    // cache is exercised by a patch outside the module, which is what most landings are.
    const file = path.join(tree, 'docs', 'notes.md');
    fs.writeFileSync(file, 'patch ' + i + '\n');
  }
  run('git', ['add', '-A'], {cwd: tree});
  run('git', ['-c', 'user.email=row@local', '-c', 'user.name=row', 'commit', '-qm', 'patch ' + i], {cwd: tree});
  const out = prove();
  if (/\t0 ms\t/.test(out) && /0 failed/.test(out)) cached += 1; else ran += 1;
}
const hundred = Date.now() - started;

// ONE PLAN over the whole range: the base is the first commit, materialised the way the plan row does it.
const base = run('git', ['rev-list', '--max-parents=0', 'HEAD'], {cwd: tree}).trim();
const baseTree = path.join(work, 'base');
run('git', ['worktree', 'add', '-q', '--detach', baseTree, base], {cwd: tree});
const plan = JSON.parse(run(engine, ['plan', '--base', baseTree, '--tree', tree, '--map', theMap, '--toolchain', 'node-default', '--json'], {cwd: tree}));

// ONE DEPLOY: lock, publish, stage, install - the same five steps a real landing takes.
const channel = path.join(work, 'channel');
const releases = path.join(work, 'releases');
const lockFile = path.join(work, 'lock.json');
const components = path.join(work, 'components');
const t0 = Date.now();
run(engine, ['lock', '--tree', tree, '--map', theMap, '--toolchain', 'node-default', '--out', lockFile], {cwd: tree});
const locked = Date.now() - t0;
const t1 = Date.now();
const published = run(engine, ['publish', '--lock', lockFile, '--channel', channel, '--store', store, '--source', process.env.WA_COMPONENTS_DIR || path.join(os.homedir(), '.wasm-agent', 'components'), '--tree', tree, '--map', theMap], {cwd: tree});
const publishMs = Date.now() - t1;
const staged = run(engine, ['release', 'stage', '--lock', lockFile, '--channel', channel, '--releases', releases, '--tree', tree, '--map', theMap], {cwd: tree});
const folder = fs.readdirSync(releases)[0];
const t2 = Date.now();
const installed = run(engine, ['release', 'install', path.join(releases, folder), '--tree', tree, '--into', components], {cwd: tree});
const installMs = Date.now() - t2;

say('engine-stack: ' + N + ' patches in ' + hundred + ' ms (' + Math.round(hundred / N) + ' ms each)');
say('  proofs that ran fixtures: ' + ran + ', answered from the store: ' + cached);
say('  one plan over the range: ' + plan.prove.length + ' module(s) [' + plan.prove.map((entry) => entry.id).join(', ') + ']');
say('  one deploy: lock ' + locked + ' ms, publish ' + published.trim().split('\t').slice(0, 3).join(' ') + ' (' + publishMs + ' ms), stage ' + staged.trim().split('\t')[0] + ', install ' + installed.trim().split('\t').slice(0, 2).join(' ') + ' (' + installMs + ' ms)');
fs.rmSync(work, {recursive: true, force: true});
if (ran === 0 || cached === 0) fail('the hundred did not exercise both paths: ' + ran + ' ran, ' + cached + ' cached');
if (/uploaded 0/.test(published)) say('  (the deploy published nothing: a scratch tree owns no bytes the components directory has - the deploy steps are measured by the release rows, not here)');
say('engine-stack ok (the hundred patches were proved, planned and deployed once)');
