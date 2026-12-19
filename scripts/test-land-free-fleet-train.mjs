#!/usr/bin/env node
// LAND-FREE-FLEET, ITEM 2 (Victor 15/12): ordinary branches ride full trains; only the landing path rides alone.
//
// MEASURED on the lane's journal of 15/12: 10 of 23 requests touched the old TRAIN_ALONE rule and were sent alone, 8 of
// them only for scripts/fast*, scripts/lib/fast-rows.sh or scripts/ship-check.sh - the checks' own selection, which a
// train judges like any other change (the checks run once on the merged tip, a red rider is bisected out). This row
// drives the real lane runner (q-runner.mjs runTrain) against a scratch repository with three admitted requests:
//   * change/ordinary-a edits scripts/fast.sh (alone under the old rule), change/ordinary-b edits a Lua file;
//   * change/deploy-path edits scripts/deploy.sh - the landing path itself;
//   -> the two ordinary ones are handed over as ONE train, and the deploy one alone, in its own turn, saying why.
// WHAT IT CAN FAIL ON: a TRAIN_ALONE that still sends a check-selection change alone; one that lets deploy.sh ride; a
// runner that hands the ordinary two over one at a time.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {execFileSync, spawn} from 'node:child_process';

let checks = 0;
const fail = (m) => { console.error(`FAIL test-land-free-fleet-train: ${m}`); process.exit(1); };
const ok = (c, m) => { if (!c) fail(m); checks += 1; };

const {openJournal, submit} = await import('./lib/queue/journal.mjs');
const {runTrain} = await import('./q-runner.mjs');
const {noopStep} = await import('./lib/queue/steps.mjs');
const lq = await import('./lib/landing-queue.mjs');

const root = fs.mkdtempSync(path.join(process.env.TMPDIR || os.tmpdir(), 'wa-land-train-'));
process.on('exit', () => { try { fs.rmSync(root, {recursive: true, force: true}); } catch { /* best effort */ } });
const git = (cwd, ...args) => execFileSync('git', ['-C', cwd, ...args], {encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'],
  env: {...process.env, GIT_AUTHOR_NAME: 't', GIT_AUTHOR_EMAIL: 't@t', GIT_COMMITTER_NAME: 't', GIT_COMMITTER_EMAIL: 't@t'}}).trim();
const origin = path.join(root, 'origin.git');
const canonical = path.join(root, 'canonical');
execFileSync('git', ['init', '-q', '--bare', '-b', 'main', origin]);
execFileSync('git', ['clone', '-q', origin, canonical], {stdio: 'ignore'});
for (const f of ['scripts/fast.sh', 'scripts/deploy.sh', 'lua/core/b.lua']) {
  fs.mkdirSync(path.join(canonical, path.dirname(f)), {recursive: true});
  fs.writeFileSync(path.join(canonical, f), 'base\n');
}
git(canonical, 'add', '.'); git(canonical, 'commit', '-qm', 'base'); git(canonical, 'push', '-q', 'origin', 'HEAD:main');
const branch = (name, file) => {
  git(canonical, 'checkout', '-qb', name, 'origin/main');
  fs.writeFileSync(path.join(canonical, file), `${name}\n`);
  git(canonical, 'commit', '-qam', name);
  const sha = git(canonical, 'rev-parse', 'HEAD');
  git(canonical, 'checkout', '-q', '--detach', 'origin/main');
  return sha;
};

const db = openJournal(path.join(root, 'journal.db'));
const req = {};
for (const [name, file] of [['change/ordinary-a', 'scripts/fast.sh'], ['change/ordinary-b', 'lua/core/b.lua'], ['change/deploy-path', 'scripts/deploy.sh']]) {
  req[name] = submit(db, {branch: name, sha: branch(name, file), mission: 'fleet', note: 'owner:s1'}).id;
}
// The steps record what the runner handed over: each member's train (who it was started with). Nothing is pushed.
const handed = [];
const steps = {
  merge: async ({request, train}) => { handed.push({branch: request.branch, with: train ? train.with : []}); return {ok: true, detail: 'merged (stub)'}; },
  rows: noopStep('rows'),
  push: async () => ({ok: true, mainSha: 'stub'}),
};
const lines = [];
const log = (line) => lines.push(line);

// A preview still closing from the prior batch must not consume the next
// candidate's only attempt. Keep the stub train active through a busy tick.
let prediction, calls = 0, approvals = 0, unblock;
const ready = new Promise(resolve => { unblock = resolve; });
const deadline = setTimeout(() => fail('no preview after busy slot cleared'), 5000);
const first = await runTrain(db, {canonical, log, staggerMs: 0, previewPollMs: 10,
  steps: {...steps, merge: async ctx => { await ready; return steps.merge(ctx); }},
  previewGate: async () => { approvals++; return {ok: true}; }, preview: next => {
    if (++calls === 1) return false;
    prediction = next; unblock(); return true;
  }});
clearTimeout(deadline);
ok(calls === 2 && approvals === 2, 'busy successor retried once with fresh approval');
ok(prediction?.next.branch === 'change/deploy-path'
  && prediction.predecessors.join() === ['change/ordinary-a', 'change/ordinary-b'].map(b => git(canonical, 'rev-parse', b)).join(),
  'lookahead receives the admitted train tips and the next queued request');
const said = `lane log:\n${lines.join('\n')}\nhanded: ${JSON.stringify(handed)}`;
const members = (first && first.members ? first.members : []).map(m => m.branch);
ok(members.join(' ') === 'change/ordinary-a change/ordinary-b', `the two ordinary branches ride ONE train - a scripts/fast.sh change too (got ${members.join(' ')})\n${said}`);
ok(handed.some(h => h.branch === 'change/ordinary-a' && h.with.includes('change/ordinary-b')), `...each is told the other (--train-with)\n${said}`);
ok(lines.some(l => new RegExp(`#${req['change/deploy-path']} change/deploy-path: not with #${req['change/ordinary-a']}: it touches the landing path`).test(l)),
  `...and the deploy.sh one is not with them, saying why\n${said}`);
ok((first.members || []).every(m => m.outcome === 'landed'), `...both land (stub)\n${said}`);

lines.length = 0; handed.length = 0;
const second = await runTrain(db, {canonical, steps, log, staggerMs: 0});
const said2 = `lane log:\n${lines.join('\n')}\nhanded: ${JSON.stringify(handed)}`;
ok(second && second.members.length === 1 && second.members[0].branch === 'change/deploy-path' && second.outcome === 'landed',
  `the landing-path branch lands alone in its own turn\n${said2}`);
ok(lines.some(l => /change\/deploy-path: handed over alone: it touches the landing path/.test(l)), `...saying why\n${said2}`);
ok((await runTrain(db, {canonical, steps, log})) === null, 'and then nothing is left');

// The rule itself, at its edges: what decides HOW a train lands rides alone; the checks' selection rides.
for (const p of ['scripts/landing-queue.mjs', 'scripts/lib/landing-queue.mjs', 'scripts/q-runner.mjs', 'scripts/lib/queue/steps.mjs',
  'scripts/lib/lane-lease.mjs', 'scripts/lane-owner.mjs', 'scripts/deploy.sh', 'rust/wa-sentinel/src/main.rs']) ok(lq.TRAIN_ALONE.test(p), `${p} rides alone`);
for (const p of ['scripts/fast.sh', 'scripts/ship-check.sh', 'scripts/lib/fast-rows.sh', 'scripts/required-rows.sh', 'scripts/lib/ship-select.mjs',
  'lua/core/b.lua']) ok(!lq.TRAIN_ALONE.test(p), `${p} rides a train`);
// ...and the check table's landing path is unchanged: the checks a landing-path change selects still include them.
ok(lq.LANDING_PATH && lq.LANDING_PATH.test('scripts/fast.sh') && lq.LANDING_PATH.test('scripts/lib/ship-select.mjs'), 'the check table still calls fast.sh and ship-select the landing path (LANDING_PATH)');
db.close();
// Exercise the same preview subprocess and static door that the owned runner invokes.
const {createQueueFixture} = await import('./lib/landing-queue-fixture.mjs');
for (const scenario of ['matching', 'changed', 'forgiven', 'in-flight']) {
  const fx = createQueueFixture({part: 'lookahead'});
  try {
    fx.fixture();
    const repo = fx.CANONICAL;
    const runLog = path.join(fx.WORK, 'proof-runs');
    fs.writeFileSync(path.join(repo, 'scripts/ship-check.sh'), [
      '#!/bin/bash', 'if [[ $1 = --plan ]]; then echo "plan narrow 1 row(s)"; exit; fi',
      'echo "$PWD" >> "$LOOKAHEAD_RUN_LOG"',
      'if [[ $PWD = *door-proof-tree-2 ]]; then',
      '  if [[ $SCENARIO = in-flight ]]; then',
      '    for ((n=0; n<300; n++)); do [[ -e "$LOOKAHEAD_RUN_LOG.joined" ]] && break; sleep 0.1; done',
      '    [[ -e "$LOOKAHEAD_RUN_LOG.joined" ]] || exit 2',
      '  fi',
      '  if [[ $SCENARIO = forgiven ]]; then echo "ship-check: green in 1s: no failure this branch adds"; exit; fi',
      'fi', 'echo "ship-check: green in 1s"', '',
    ].join('\n'));
    fx.git(repo, 'add', '.'); fx.git(repo, 'commit', '-qm', 'fixture ship check'); fx.git(repo, 'push', 'origin', 'main');
    fx.branch('change/a', 'lua/core/a.lua', 'return 1');
    fx.branch('change/b', 'lua/core/b.lua', 'return 2');
    const tip = fx.git(repo, 'rev-parse', 'change/b').trim();
    const store = lq.openQueue(lq.queueDir(repo));
    lq.logRow(store, 0, 'worker-proven', JSON.stringify({branch: 'change/b', merged: tip}));
    store.close();
    const env = {LOOKAHEAD_RUN_LOG: runLog, WA_DOOR_SLOTS: '2', SCENARIO: scenario};
    const args = ['preview', '--branch', 'change/b', '--tip', tip,
      '--base', fx.git(repo, 'rev-parse', 'main').trim(), '--predecessors', fx.git(repo, 'rev-parse', 'change/a').trim()];
    let done;
    if (scenario === 'in-flight') {
      const child = spawn(process.execPath, [fx.CLI, ...args, '--repo', repo], {stdio: 'ignore', env: {...fx.ENV, ...env}});
      done = new Promise((resolve, reject) => { child.on('error', reject); child.on('exit', resolve); });
      const deadline = Date.now() + 10000;
      while (!fs.existsSync(runLog) && child.exitCode === null && Date.now() < deadline) {
        await new Promise(resolve => setTimeout(resolve, 20));
      }
      ok(fs.existsSync(runLog), 'matching preview has started');
    } else {
      const run = fx.q(args, {env});
      ok(run.status === 0 && fs.existsSync(runLog), 'preview runs the candidate in a spare slot: ' + run.stderr);
    }
    ok(fx.git(repo, 'rev-parse', 'main') === fx.git(repo, 'rev-parse', 'origin/main'), 'preview leaves main alone');
    fx.git(repo, 'merge', '--no-ff', '-qm', 'actual predecessor', 'change/a');
    if (scenario === 'changed') {
      fs.writeFileSync(path.join(repo, 'lua/core/new.lua'), 'return 3');
      fx.git(repo, 'add', '.'); fx.git(repo, 'commit', '-qm', 'main moved');
    }
    fx.git(repo, 'push', 'origin', 'main');
    const argsLand = ['land', '--branch', 'change/b', '--owner', fx.SESSION];
    let land;
    if (done) {
      const file = path.join(fx.WORK, 'foreground.log');
      const fd = fs.openSync(file, 'w');
      const child = spawn(process.execPath, [fx.CLI, ...argsLand, '--repo', repo], {
        env: {...fx.ENV, ...env}, stdio: ['ignore', fd, fd],
      });
      fs.closeSync(fd);
      const exit = new Promise((resolve, reject) => { child.on('error', reject); child.on('exit', resolve); });
      const deadline = Date.now() + 20000;
      while (Date.now() < deadline && child.exitCode === null &&
             !fs.readFileSync(file, 'utf8').includes('joining the active predicted proof')) {
        await new Promise(resolve => setTimeout(resolve, 20));
      }
      fs.writeFileSync(runLog + '.joined', '');
      land = {status: await exit, stdout: fs.readFileSync(file, 'utf8'), stderr: ''};
    } else {
      land = fx.q(argsLand, {env});
    }
    ok(land.status === 0, 'fixture lands: ' + land.stdout + land.stderr);
    const reused = land.stdout.includes('reused the predicted merge proof');
    const expected = ['matching', 'in-flight'].includes(scenario);
    if (done) ok(await done === 0 && land.stdout.includes('joining the active predicted proof'), 'joins an in-flight proof');
    ok(reused === expected && fs.readFileSync(runLog, 'utf8').trim().split('\n').length === (expected ? 1 : 2),
      'only a matching prediction eliminates the second proof: ' + land.stdout);
  } finally { fs.rmSync(fx.WORK, {recursive: true, force: true}); }
}
console.log(`land-free-fleet-train: ${checks} checks ok`);
